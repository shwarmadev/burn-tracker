// `burn doctor`: a read-only health check an agent can run at any time, with or without the service.
// Each failed check names one command to fix it. It reads status.json, report.json, config.json and Claude
// Code's settings.json, runs `launchctl` and `codesign`, and never reads a login. Everything it reads from
// the Mac comes through `ControlDoctorProbe`, so tests use fakes.
import BurnAccounts
import BurnCore
import Foundation

public struct ControlDoctorCheck: Equatable, Sendable {
    public let id: String
    public let ok: Bool
    /// What is wrong, for a person. Nil when `ok`.
    public let problem: String?
    /// One command to run, or what to ask the person. Nil when `ok`.
    public let fix: String?
    public let needsPerson: Bool
    /// Not healthy yet, but not broken: the service has just started.
    public var starting = false
    /// Something a person may decline (the limit hook). `ok` stays true;
    /// `problem` and `fix` say what is offered. Never a failure.
    public var note = false

    static func pass(_ id: String) -> ControlDoctorCheck {
        ControlDoctorCheck(id: id, ok: true, problem: nil, fix: nil, needsPerson: false)
    }

    static func fail(_ id: String, _ problem: String, fix: String, needsPerson: Bool = false) -> ControlDoctorCheck {
        ControlDoctorCheck(id: id, ok: false, problem: problem, fix: fix, needsPerson: needsPerson)
    }

    static func starting(_ id: String, _ problem: String) -> ControlDoctorCheck {
        var check = fail(id, problem, fix: "Wait a few minutes, then run `\(burn) doctor` again.")
        check.starting = true
        return check
    }

    static func note(_ id: String, _ problem: String, fix: String) -> ControlDoctorCheck {
        var check = ControlDoctorCheck(id: id, ok: true, problem: problem, fix: fix, needsPerson: true)
        check.note = true
        return check
    }

    var json: ControlJSON {
        var fields: [String: ControlJSON] = ["id": .string(id), "ok": .bool(ok)]
        if let problem { fields["problem"] = .string(problem) }
        if let fix { fields["fix"] = .string(fix) }
        if needsPerson { fields["needsPerson"] = .bool(true) }
        if starting { fields["starting"] = .bool(true) }
        if note { fields["note"] = .bool(true) }
        return .object(fields)
    }
}

enum ControlDoctor {
    /// A heartbeat this old means the service is gone.
    static let answeringWithin = ControlStatusRead.staleAfter
    /// A heartbeat or report dated further ahead than this was not written by this clock's present.
    static let futureSlack: TimeInterval = 60
    /// Three polls: the service writes its report after each.
    static let reportLimit: TimeInterval = 15 * 60
    /// Four tries of another computer: each is asked twice an hour.
    static let silentAfter: TimeInterval = 2 * 3_600

    /// The app doctor checks: the one this binary runs from, else ~/Applications/Burn.app.
    static func appURL(home: URL) -> URL {
        let bundle = Bundle.main.bundleURL
        return bundle.pathExtension == "app" ? bundle : home.appending(path: "Applications/Burn.app", directoryHint: .isDirectory)
    }

    static func answer(_ context: ControlContext, probe: ControlDoctorProbe = .live, app: URL? = nil) async -> ControlAnswer {
        let checks = await checks(context, probe: probe, app: app ?? appURL(home: context.home))
        let failed = checks.filter { !$0.ok }
        let data: [String: ControlJSON] = ["checks": .array(checks.map(\.json))]
        let text = checks.map { check in
            if check.note { return "note  \(check.id): \(check.problem ?? "")\n      offer: \(check.fix ?? "")" }
            return check.ok ? "ok    \(check.id)" : "FAIL  \(check.id): \(check.problem ?? "")\n      fix: \(check.fix ?? "")"
        }.joined(separator: "\n")
        guard let first = failed.first else {
            let notes = checks.filter(\.note).map(\.id)
            let message = notes.isEmpty ? "Burn is healthy." : "Burn is healthy. Notes: \(notes.joined(separator: ", "))."
            return ControlAnswer(ok: true, code: "healthy", message: message, data: data).withText(text)
        }
        if failed.allSatisfy(\.starting) {
            return ControlAnswer(ok: false, code: "starting", message: "Burn is still starting: \(failed.map(\.id).joined(separator: ", ")).", fix: first.fix, data: data).withText(text)
        }
        let message = failed.count == 1 ? "1 check failed: \(first.id)." : "\(failed.count) checks failed: \(failed.map(\.id).joined(separator: ", "))."
        return ControlAnswer(
            ok: false,
            code: "unhealthy",
            message: message,
            fix: first.fix,
            needsPerson: first.needsPerson ? true : nil,
            data: data
        ).withText(text)
    }

    static func checks(_ context: ControlContext, probe: ControlDoctorProbe, app: URL) async -> [ControlDoctorCheck] {
        let status = probe.read(context.folder.status).flatMap { try? JSONDecoder.control.decode(ControlStatus.self, from: $0) }
        var service: LaunchdJob?, isTold = true
        do { service = try await probe.job(Setup.serviceLabel) } catch { isTold = false }
        /// What every check that rests on launchd's answer says without one.
        func untold(_ id: String) -> ControlDoctorCheck? {
            isTold ? nil : .fail(id, "macOS did not say whether Burn's service is running.", fix: "Run `\(burn) doctor` again.")
        }
        let serviceStart = service?.pid.flatMap(probe.processStart)
        let answering = untold("service_answering")
            ?? answeringCheck(status, serviceStart: serviceStart, installedVersion: installedVersion(app, probe: probe), now: context.now)
        // Only a live status says anything about the service now.
        let live = answering.ok ? status : nil
        let paths = AppPaths(home: context.home)
        // A refused account folder is never read: `config_valid` says why instead.
        let saved = paths.accountFolder.refusal == nil ? probe.read(paths.configuration) : nil
        let configuration = configurationCheck(paths, data: saved)

        var checks: [ControlDoctorCheck] = []
        checks.append(await appCheck(app, probe: probe))
        checks.append(untold("service_loaded") ?? (service == nil
            ? .fail("service_loaded", "Burn's service is not loaded.", fix: "Turn Burn on in System Settings > General > Login Items, then run `\(burn) setup`.", needsPerson: true)
            : .pass("service_loaded")))
        checks.append(answering)
        checks.append(stateCheck(live, answering: answering, configuration: configuration.check))
        checks.append(untold("report")
            ?? reportCheck(BurnPaths(home: context.home).report, serviceStart: serviceStart, now: context.now))
        checks.append(probe.appRunning(app)
            ? .pass("app_running")
            : .fail("app_running", "The menu-bar app is not running.", fix: "Run `open '\(app.path)'`."))
        checks.append(configuration.check)
        checks.append(configValuesCheck(saved, user: getuid()))
        checks += toolChecks(live) { probe.refusedCLI($0, context.home) }
        checks.append(signInCheck(live))
        checks.append(codexLiveFileCheck(live))
        checks.append(credentialFoldersCheck(context.home))
        checks.append(hookCheck(context.home, live: live, configuration: configuration.value, probe: probe))
        checks.append(otherComputersCheck(configuration.value, hours: context.folder.hours, now: context.now))
        return checks
    }

    static func appCheck(_ app: URL, probe: ControlDoctorProbe) async -> ControlDoctorCheck {
        let id = "app_installed"
        guard FileManager.default.fileExists(atPath: app.path) else {
            return .fail(id, "Burn.app is not at \(app.path).", fix: "Run `\(burn) setup`.")
        }
        guard await probe.signatureVerifies(app) else {
            return .fail(id, "Burn.app's signature does not verify.", fix: "Run `\(burn) setup`.")
        }
        return .pass(id)
    }

    /// The app's own version (CFBundleShortVersionString), when it has one.
    static func installedVersion(_ app: URL, probe: ControlDoctorProbe) -> String? {
        probe.read(app.appending(path: "Contents/Info.plist"))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }?["CFBundleShortVersionString"] as? String
    }

    /// Healthy: a heartbeat under two minutes old and not in the future, written after the
    /// running service started (so a file an earlier run left behind does not count), by a
    /// service running the installed version.
    static func answeringCheck(_ status: ControlStatus?, serviceStart: Date?, installedVersion: String?, now: Date) -> ControlDoctorCheck {
        let id = "service_answering"
        let fix = "Run `\(burn) setup`."
        guard let status, let checkedAt = status.checkedAt else { return .fail(id, "Burn's service has written no status.", fix: fix) }
        guard checkedAt.timeIntervalSince(now) <= futureSlack else {
            return datedAhead(id, "status")
        }
        guard now.timeIntervalSince(checkedAt) <= answeringWithin else {
            return .fail(id, "Burn's service has not answered for over two minutes.", fix: fix)
        }
        guard let serviceStart else {
            return .fail(id, "Burn's service is not running.", fix: fix)
        }
        guard checkedAt >= serviceStart else {
            return .starting(id, "Burn's service has not written its status since it started.")
        }
        if let running = status.version, let installedVersion, running != installedVersion {
            return .fail(id, "The running service is Burn \(running), but the installed app is Burn \(installedVersion).", fix: fix)
        }
        return .pass(id)
    }

    private static func datedAhead(_ id: String, _ what: String) -> ControlDoctorCheck {
        .fail(id, "Burn's \(what) is dated in the future, so the Mac's clock may have moved.", fix: "Check the date and time in System Settings > General > Date & Time, then run `\(burn) doctor` again.", needsPerson: true)
    }

    /// Unknown while the service is not answering, so it fails with the same fix.
    static func stateCheck(_ status: ControlStatus?, answering: ControlDoctorCheck, configuration: ControlDoctorCheck) -> ControlDoctorCheck {
        let id = "service_state"
        guard let status else {
            var check = ControlDoctorCheck.fail(id, "Burn's service is not answering, so its state is unknown.", fix: answering.fix ?? "", needsPerson: answering.needsPerson)
            check.starting = answering.starting
            return check
        }
        switch status.state {
        case "watching":
            guard let unread = status.unread, !unread.isEmpty else { return .pass(id) }
            let which = unread.sorted { $0.key < $1.key }.map { "\($0.key) since \($0.value.formatted(date: .abbreviated, time: .shortened))" }
            return .fail(id, "Burn hasn't read \(which.joined(separator: " or ")).",
                         fix: "Check the Mac is online. If it stays so, run `\(restartService)`.")
        case "starting": return .starting(id, "Burn's service is still starting.")
        case _ where !configuration.ok:
            return .fail(id, "Burn's service cannot run until config.json can be read.", fix: configuration.fix ?? "", needsPerson: true)
        // A service that has never polled did not start, and only a running one can refresh.
        default: return .fail(id, status.message ?? "Burn's service is \(status.state).", fix: "Run `\(status.polledAt == nil ? restartService : "\(burn) refresh")`.")
        }
    }

    /// The running service wrote report.json lately. One an earlier run left behind does not count.
    static func reportCheck(_ file: URL, serviceStart: Date?, now: Date) -> ControlDoctorCheck {
        let id = "report"
        guard let serviceStart else { return .fail(id, "Burn's service is not running, so nothing writes its report.", fix: "Run `\(burn) setup`.") }
        let written: Date?
        do {
            written = try Report.read(file).writtenAt
        } catch Report.ReadError.missing {
            written = nil
        } catch {
            return .fail(id, "Burn's report could not be read (\(error)).", fix: "Run `\(restartService)`.")
        }
        if let written, written.timeIntervalSince(now) > futureSlack { return datedAhead(id, "report") }
        let since = now.timeIntervalSince(max(written ?? serviceStart, serviceStart))
        if since > reportLimit {
            return .fail(id, "Burn's service has written no report for \(Int(since / 60)) minutes.", fix: "Run `\(restartService)`.")
        }
        return written.map { $0 >= serviceStart } == true ? .pass(id) : .starting(id, "Burn's service has written no report since it started.")
    }

    /// The config decodes the way the service reads it. No file is an empty config.
    static func configurationCheck(_ paths: AppPaths, data: Data?) -> (check: ControlDoctorCheck, value: BurnConfiguration?) {
        let id = "config_valid"
        if let refusal = paths.accountFolder.refusal {
            return (.fail(id, refusal, fix: "Fix the account folder, then run `\(burn) doctor`.", needsPerson: true), nil)
        }
        let file = paths.configuration
        guard let data else {
            guard FileManager.default.fileExists(atPath: file.path) else { return (.pass(id), nil) }
            return (.fail(id, "config.json is there but cannot be read.", fix: "Make \(file.path) a file you can read, then run `\(restartService)`.", needsPerson: true), nil)
        }
        do {
            return (.pass(id), try BurnConfiguration.decode(data))
        } catch {
            return (.fail(id, "config.json could not be read: \(error.localizedDescription)", fix: "Fix \(file.path), then run `\(restartService)`.", needsPerson: true), nil)
        }
    }

    /// A note naming each saved `config` key that `config set` would refuse, and each switch point Burn does not read.
    /// No file, or one Burn cannot read, passes here: `config_valid` reports that.
    static func configValuesCheck(_ data: Data?, user: uid_t) -> ControlDoctorCheck {
        let id = "config_values"
        guard let data, let state = try? BurnConfiguration.decode(data),
              let saved = try? JSONDecoder().decode(SavedKeys.self, from: data) else { return .pass(id) }
        let bad = ControlConfigKey.allCases.filter { key in saved.values[key].map { key.shown($0, user: user) == nil } ?? false }
        var problems = bad.map { key in
            "\(key.rawValue) must be \(key.allowed)" + (key == .threshold ? ", so Burn uses \(ControlSettings.number(state.threshold))" : "")
        }
        var fixes = bad.map { "`\(burn) config set \($0.rawValue) <value>`" }
        if !saved.retired.isEmpty {
            problems.append("\(saved.retired.joined(separator: ", ")): threshold is the one switch point, for both tools")
            if !bad.contains(.threshold) { fixes.append("Leave them, or set the switch point with `\(burn) config set threshold <\(ControlConfigKey.thresholds)>`.") }
        }
        guard !problems.isEmpty else { return .pass(id) }
        return .note(id, "Burn ignores these saved settings: \(problems.joined(separator: "; ")).", fix: fixes.joined(separator: "\n"))
    }

    /// `tools` in status is the CLI the service found for each provider. A missing one only
    /// matters when an account needs it.
    /// `refused` is a file the search skipped as unsafe (BinaryTrust), if any. One of the person's
    /// own that is only too open is fixed with `chmod go-w`; anything else with `*_cli_path`.
    static func toolChecks(_ status: ControlStatus?, refused: (String) -> BinaryTrust.Refusal?) -> [ControlDoctorCheck] {
        let needed: [(provider: String, needed: Bool)] = [
            ("claude", !(status?.claudeAccounts.isEmpty ?? true)),
            ("codex", !(status?.codexAccounts.isEmpty ?? true)),
        ]
        return needed.map { provider, needed in
            let id = "\(provider)_cli"
            // No `tools` at all (an older service, or setup failed) counts as not found.
            guard let status, needed, status.tools?[provider] == nil else { return .pass(id) }
            let refusal = refused(provider)
            let why = refusal.map { " \($0)." } ?? ""
            let fix = refusal?.fix.map { "`\($0)`" } ?? "`\(burn) config set \(provider)_cli_path <path>`"
            return .fail(id, "Burn's service cannot find the \(provider) CLI.\(why)", fix: fix)
        }
    }

    /// The accounts that only a new sign-in brings back, as the service judged them.
    static func signInsDue(_ status: ControlStatus) -> [(provider: String, email: String, id: String)] {
        guard let needs = status.needsSignIn else { return [] }
        return status.claudeAccounts.filter { needs.claude.contains($0.accountUUID.lowercased()) }
            .map { (provider: "claude", email: $0.email, id: $0.accountUUID) }
            + status.codexAccounts.filter { needs.codex.contains($0.accountID) }
            .map { (provider: "codex", email: $0.email, id: $0.accountID) }
    }

    static func signInCheck(_ status: ControlStatus?) -> ControlDoctorCheck {
        guard let due = status.map(signInsDue), !due.isEmpty else { return .pass("sign_ins") }
        // The command names each account by ID: two accounts may share an email.
        return .fail(
            "sign_ins",
            "\(due.count == 1 ? "1 account needs" : "\(due.count) accounts need") a new sign-in: \(due.map(\.email).joined(separator: ", ")).",
            fix: due.map { "`\(burn) reauth \($0.provider) \($0.id) --json`" }.joined(separator: "\n"),
            needsPerson: true
        )
    }

    /// Codex's live login file can't be read or has a shape Burn doesn't know, so no standby Codex
    /// account is checked. A Burn sign-in can't fix that; Codex can.
    static func codexLiveFileCheck(_ status: ControlStatus?) -> ControlDoctorCheck {
        let id = "codex_live_file"
        guard status?.codexAccounts.contains(where: { $0.checkSkipped == .liveFileUnreadable }) == true else { return .pass(id) }
        return .fail(
            id,
            "Codex's login file (auth.json in your Codex folder, ~/.codex unless CODEX_HOME is set) can't be read or has a shape Burn doesn't know, so standby Codex accounts are not checked.",
            fix: "Open Codex once, or sign in again in Codex itself.",
            needsPerson: true
        )
    }

    /// The hook only matters while Burn may switch accounts, and the person may decline it, so
    /// a missing hook is a note, never a failure.
    static func hookCheck(_ home: URL, live: ControlStatus?, configuration: BurnConfiguration?, probe: ControlDoctorProbe) -> ControlDoctorCheck {
        let id = "limit_hook"
        let usageOnly = live?.usageOnly ?? configuration?.usageOnly ?? true
        guard !usageOnly else { return .pass(id) }
        let settings = ClaudeHookInstallation.settingsFile(home: home), install = "`\(burn) hook install` (ask the person first)"
        switch ClaudeHookInstallation.status(settings: probe.read(settings)) {
        case .installed: return .pass(id)
        case .disabled(let installed):
            return .note(id, "Claude Code runs no hooks, so Burn learns of a limit only at its next poll.",
                         fix: ControlHook.enableHooks(settings) + (installed ? "" : "\nThen \(install)."))
        case .missing:
            return .note(id, "Claude Code's limit hook is not installed, so Burn learns of a limit only at its next poll.", fix: install)
        }
    }

    /// Each computer named that hasn't answered for a few tries. It may only be asleep, so a note, never a failure.
    static func otherComputersCheck(_ configuration: BurnConfiguration?, hours: SharedHours, now: Date) -> ControlDoctorCheck {
        let id = "other_computers"
        let silent = (configuration?.hosts ?? []).compactMap { host -> (host: String, what: String)? in
            guard let last = hours.lastAnswer(from: host) else { return (host, "\(host) has not answered yet") }
            guard now.timeIntervalSince(last) > silentAfter else { return nil }
            return (host, "\(host) has not answered since \(last.formatted(date: .abbreviated, time: .shortened))")
        }
        guard !silent.isEmpty else { return .pass(id) }
        return .note(id, "\(silent.map(\.what).joined(separator: "; ")).",
                     fix: silent.map { "`ssh -o BatchMode=yes \($0.host) true`" }.joined(separator: "\n")
                         + "\nIf that works, run `\(burn) doctor` there. A computer that sleeps answers once it wakes.")
    }
}

extension ControlCommandEntry {
    static let doctor = local("doctor") { await ControlDoctor.answer($0) }
}
