// `burn doctor`: one case per check, passing and failing, against a scratch home and
// a fake probe. Nothing here runs launchctl or codesign, or reads a real file outside the scratch.
@testable import BurnAccounts
import BurnCore
import BurnProfile
import Foundation
import Testing
@testable import BurnControl

@Suite struct ControlDoctorTests {
    /// A scratch home with an app folder, and a fake Mac where everything is healthy.
    final class Fixture: @unchecked Sendable {
        let home: URL
        let app: URL
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var jobs: [String: LaunchdJob] = ["dev.burn.control": .init(program: "burn-control", pid: 42)]
        /// launchctl hangs or fails.
        var silent = false
        var serviceStart: Date
        var signed = true
        var running = true
        private let lock = NSLock()
        private var reads: [String] = []

        init() throws {
            home = FileManager.default.temporaryDirectory.appending(path: "doctor-\(UUID().uuidString)", directoryHint: .isDirectory)
            app = home.appending(path: "Applications/Burn.app", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: app.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
            serviceStart = now.addingTimeInterval(-600)
            try writeReport(ago: 30)
        }

        deinit { try? FileManager.default.removeItem(at: home) }

        var folder: ControlFolder { ControlFolder(home: home) }
        var readPaths: [String] { lock.withLock { reads } }

        var probe: ControlDoctorProbe {
            ControlDoctorProbe(
                job: { [self] label in
                    if silent { throw CocoaError(.executableLoad) }
                    return jobs[label]
                },
                processStart: { [self] pid in pid == 42 ? serviceStart : nil },
                signatureVerifies: { [self] _ in signed },
                appRunning: { [self] _ in running },
                read: { [self] url in
                    lock.withLock { reads.append(url.path) }
                    return try? Data(contentsOf: url)
                }
            )
        }

        func writeReport(ago: TimeInterval) throws {
            let written = now.addingTimeInterval(-ago)
            try write("", to: BurnPaths(home: home).report)
            try Report(writtenAt: written, zone: "Australia/Melbourne", tools: []).write(BurnPaths(home: home).report)
        }

        func writeStatus(
            state: String = "watching",
            usageOnly: Bool = true,
            checkedAgo: TimeInterval = 10,
            claude: [ClaudeAccountUsage] = [],
            codex: [CodexAccountUsage] = [],
            tools: [String: String]? = ["claude": "/opt/homebrew/bin/claude", "codex": "/opt/homebrew/bin/codex"],
            version: String? = nil,
            polled: Bool = true,
            unread: [String: Date]? = nil
        ) throws {
            var status = ControlStatus(
                state: state, message: nil, usageOnly: usageOnly, busy: false,
                codexSessions: nil, polledAt: polled ? now : nil,
                claudeAccounts: claude, codexAccounts: codex
            )
            status.checkedAt = now.addingTimeInterval(-checkedAgo)
            status.tools = tools
            status.version = version
            status.unread = unread
            status.needsSignIn = ControlStatus.NeedsSignIn(LastRead(claude: claude, codex: codex))
            try FileManager.default.createDirectory(at: folder.directory, withIntermediateDirectories: true)
            try JSONEncoder.control.encode(status).write(to: folder.status)
        }

        func write(_ text: String, to url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }

        func run() async -> ControlAnswer {
            await ControlDoctor.answer(ControlContext(folder: folder, home: home, clock: { [now] in now }), probe: probe, app: app)
        }

        func check(_ id: String) async -> ControlDoctorCheck? {
            await ControlDoctor.checks(ControlContext(folder: folder, home: home, clock: { [now] in now }), probe: probe, app: app).first { $0.id == id }
        }
    }

    static let ids = [
        "app_installed", "service_loaded", "service_answering", "service_state", "report", "app_running",
        "config_valid", "config_values", "claude_cli", "codex_cli", "sign_ins", "codex_live_file", "credential_folders", "limit_hook",
        "other_computers",
    ]

    /// Both vaults refuse a linked folder, so the doctor names it and says how to put back a real one.
    @Test("doctor names a linked credentials folder and how to put back a real folder")
    func namesLinkedCredentialFolder() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "doctor-links-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: home) }
        let paths = AppPaths(home: home)
        try FileManager.default.createDirectory(at: paths.claudeCredentials, withIntermediateDirectories: true)
        #expect(ControlDoctor.credentialFoldersCheck(home).problem == nil)
        let elsewhere = home.appending(path: "elsewhere", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: paths.codexCredentials, withDestinationURL: elsewhere)
        let check = ControlDoctor.credentialFoldersCheck(home)
        #expect(!check.ok)
        #expect(check.problem?.contains("credentials/codex is a link") == true, "\(check.problem ?? "")")
        #expect(check.fix?.contains("mkdir -m 700") == true && check.needsPerson)
    }

    @Test("doctor names a saved setting that is out of range, by the config table")
    func namesOutOfRangeSettings() {
        func check(_ json: String) -> ControlDoctorCheck {
            ControlDoctor.configValuesCheck(Data(json.utf8), user: getuid())
        }
        #expect(check(#"{"threshold": 97, "hotkey": "on", "time_zone": "Australia/Melbourne"}"#).problem == nil)
        let bad = check(#"{"threshold": 150, "hotkey": "yes", "time_zone": "Nowhere/Else", "claude_cli_path": "relative/claude"}"#)
        #expect(bad.ok, "a note, not a failure")
        let problem = bad.problem ?? ""
        for key in ["threshold", "hotkey", "time_zone", "claude_cli_path"] {
            #expect(problem.contains(key), "\(key) is named")
        }
        #expect(problem.contains("a number from 95 to 99"))
        // A switch point Burn does not read is named. Setting the one it does read leaves it there.
        let old = check(#"{"weekly_threshold": 90, "codex": {"thresholds": {"weekly": 91}}}"#)
        #expect(old.note && old.problem?.contains("weekly_threshold, codex.thresholds") == true)
        #expect(old.fix == "Leave them, or set the switch point with `burn config set threshold <95 to 99>`.")
        #expect(check(#"{"threshold": 97, "codex": {"home": "/x"}}"#).problem == nil)
        #expect(check("not json").problem == nil, "config_valid reports an unreadable file")
        #expect(ControlDoctor.configValuesCheck(nil, user: getuid()).problem == nil)
    }

    static func claudeAccount(_ freshness: UsageFreshness = .fresh) -> ClaudeAccountUsage {
        ClaudeAccountUsage(accountUUID: "u1", email: "one@example.com", isActive: true, freshness: freshness, fiveHour: nil, weekly: nil, fable: nil)
    }

    static func codexAccount(_ issue: CodexUsageIssue? = nil) -> CodexAccountUsage {
        CodexAccountUsage(accountID: "acct-a", email: "c@example.com", isActive: true, freshness: .fresh, shortWindow: nil, weekly: nil, issue: issue)
    }

    // MARK: Whole answer

    @Test func zeroAccountsIsHealthy() async throws {
        let fixture = try Fixture()
        try fixture.writeStatus()
        let answer = await fixture.run()
        #expect(answer.ok, "\(answer.json)")
        #expect(answer.code == "healthy")
        #expect(answer.exitCode == 0)
        guard case .array(let checks)? = answer.data["checks"] else { Issue.record("no checks"); return }
        #expect(checks.compactMap { if case .object(let f) = $0, case .string(let id)? = f["id"] { id } else { nil } } == Self.ids)
    }

    @Test func doctorWorksWithNoService() async throws {
        let fixture = try Fixture()
        fixture.jobs = [:]
        fixture.running = false
        let answer = await fixture.run()
        #expect(!answer.ok)
        #expect(answer.exitCode == 1)
        #expect(answer.code == "unhealthy")
        let loaded = await fixture.check("service_loaded")
        #expect(loaded?.ok == false)
        #expect(loaded?.fix?.contains("Login Items") == true)
        #expect(loaded?.needsPerson == true)
        #expect(await fixture.check("service_answering")?.ok == false)
        // Checks that need nothing from the service still pass.
        #expect(await fixture.check("config_valid")?.ok == true)
        #expect(answer.json.contains("\"checks\":["))
    }

    @Test func everyFailureCarriesAFix() async throws {
        let fixture = try Fixture()
        fixture.jobs = [:]
        fixture.signed = false
        fixture.running = false
        try fixture.write("{", to: AppPaths(home: fixture.home).configuration)
        let checks = await ControlDoctor.checks(ControlContext(folder: fixture.folder, home: fixture.home, clock: { [now = fixture.now] in now }), probe: fixture.probe, app: fixture.app)
        for check in checks where !check.ok {
            #expect(check.problem?.isEmpty == false, "\(check.id)")
            #expect(check.fix?.isEmpty == false, "\(check.id)")
        }
        #expect(checks.filter { !$0.ok }.count == 7)
    }

    @Test func doctorReadsNoLogin() async throws {
        let fixture = try Fixture()
        // Invented logins where Burn and the CLIs keep them; doctor must open none.
        let paths = AppPaths(home: fixture.home)
        try fixture.write("{\"token\":\"invented\"}", to: paths.support.appending(path: "credentials/claude/u1.json"))
        try fixture.write("{\"token\":\"invented\"}", to: fixture.home.appending(path: ".codex/auth.json"))
        try fixture.write("{\"token\":\"invented\"}", to: fixture.home.appending(path: ".claude/.credentials.json"))
        try fixture.write("{}", to: fixture.home.appending(path: ".claude.json"))
        try fixture.writeStatus(usageOnly: false, claude: [Self.claudeAccount()], codex: [Self.codexAccount()])
        _ = await fixture.run()
        #expect(!fixture.readPaths.isEmpty)
        for path in fixture.readPaths {
            #expect(!path.contains("/credentials/"), "\(path)")
            #expect(!path.contains("/.codex/"), "\(path)")
            #expect(!path.hasSuffix(".credentials.json"), "\(path)")
            #expect(!path.hasSuffix("/.claude.json"), "\(path)")
        }
    }

    // MARK: One case per check

    @Test func appInstalled() async throws {
        let fixture = try Fixture()
        #expect(await fixture.check("app_installed")?.ok == true)
        fixture.signed = false
        #expect(await fixture.check("app_installed")?.problem?.contains("signature") == true)

        try FileManager.default.removeItem(at: fixture.app)
        #expect(await fixture.check("app_installed")?.fix == "Run `burn setup`.")
    }

    @Test("when launchd does not answer, doctor says so and never sends anyone to Login Items")
    func launchdSilent() async throws {
        let fixture = try Fixture()
        try fixture.writeStatus()
        fixture.silent = true

        let failed = await ControlDoctor.checks(ControlContext(folder: fixture.folder, home: fixture.home, clock: { [now = fixture.now] in now }),
                                                probe: fixture.probe, app: fixture.app).filter { !$0.ok }

        #expect(failed.map(\.id) == ["service_loaded", "service_answering", "service_state", "report"])
        #expect(failed.allSatisfy { $0.fix?.contains("doctor") == true && !$0.needsPerson })
    }

    @Test func serviceAnswering() async throws {
        let fixture = try Fixture()
        #expect(await fixture.check("service_answering")?.ok == false)
        try fixture.writeStatus()
        #expect(await fixture.check("service_answering")?.ok == true)
        // Over two minutes old.
        try fixture.writeStatus(checkedAgo: 121)
        #expect(await fixture.check("service_answering")?.ok == false)
    }

    @Test func aHeartbeatFromBeforeTheServiceStartedDoesNotCount() async throws {
        let fixture = try Fixture()
        try fixture.writeStatus(checkedAgo: 30)
        fixture.serviceStart = fixture.now.addingTimeInterval(-5)
        let check = await fixture.check("service_answering")
        #expect(check?.ok == false)
        #expect(check?.problem?.contains("since it started") == true)
        // Loaded but not running: no pid.
        fixture.jobs = ["dev.burn.control": .init(program: "burn-control", pid: nil)]
        #expect(await fixture.check("service_answering")?.ok == false)
    }

    @Test func aHeartbeatInTheFutureIsNotHealthy() async throws {
        let fixture = try Fixture()
        try fixture.writeStatus(checkedAgo: -30)
        #expect(await fixture.check("service_answering")?.ok == true)
        try fixture.writeStatus(checkedAgo: -61)
        let check = await fixture.check("service_answering")
        #expect(check?.ok == false)
        #expect(check?.problem?.contains("future") == true)
    }

    @Test func theRunningServiceMustBeTheInstalledVersion() async throws {
        let fixture = try Fixture()
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "1.3"], format: .xml, options: 0)
        try plist.write(to: fixture.app.appending(path: "Contents/Info.plist"))
        try fixture.writeStatus(version: "1.3")
        #expect(await fixture.check("service_answering")?.ok == true)
        try fixture.writeStatus(version: "1.2")
        let check = await fixture.check("service_answering")
        #expect(check?.problem == "The running service is Burn 1.2, but the installed app is Burn 1.3.")
        #expect(check?.fix == "Run `burn setup`.")
    }

    /// Fresh and written since the service started; a new service gets the same time to write its first.
    @Test(arguments: [
        (30.0, 600.0, true, false), (899, 3600, true, false), (901, 3600, false, false),
        (700, 600, false, true), (1200, 901, false, false),
    ])
    func report(ago: TimeInterval, up: TimeInterval, ok: Bool, starting: Bool) async throws {
        let fixture = try Fixture()
        fixture.serviceStart = fixture.now.addingTimeInterval(-up)
        try fixture.writeReport(ago: ago)
        let check = await fixture.check("report")
        #expect(check?.ok == ok && check?.starting == starting)
        if !ok, !starting { #expect(check?.fix?.contains("launchctl kill TERM") == true) }
    }

    @Test func aReportInTheFutureIsNotHealthy() async throws {
        let fixture = try Fixture()
        try fixture.writeReport(ago: -30)
        #expect(await fixture.check("report")?.ok == true)
        try fixture.writeReport(ago: -61)
        let check = await fixture.check("report")
        #expect(check?.ok == false && check?.fix?.contains("Date & Time") == true)
    }

    @Test func aReportDoctorCannotUse() async throws {
        let fixture = try Fixture()
        let file = BurnPaths(home: fixture.home).report
        try fixture.write(#"{"version": 99}"#, to: file)
        #expect(await fixture.check("report")?.problem?.contains("could not be read") == true)
        try FileManager.default.removeItem(at: file)
        #expect(await fixture.check("report")?.starting == true)
        try fixture.writeStatus()
        #expect(await fixture.run().code == "starting")
        fixture.jobs = [:]
        #expect(await fixture.check("report")?.fix == "Run `burn setup`.")
    }

    @Test func serviceState() async throws {
        let fixture = try Fixture()
        try fixture.writeStatus()
        #expect(await fixture.check("service_state")?.ok == true)
        try fixture.writeStatus(unread: ["codex": fixture.now.addingTimeInterval(-1_200)])
        #expect(await fixture.check("service_state")?.problem?.hasPrefix("Burn hasn't read codex since ") == true)
        try fixture.writeStatus(state: "starting")
        #expect(await fixture.run().code == "starting")
        // It has polled, so it runs and can refresh.
        try fixture.writeStatus(state: "failed")
        #expect(await fixture.check("service_state")?.fix == "Run `burn refresh`.")
        try fixture.writeStatus(state: "failed", polled: false)
        #expect(await fixture.check("service_state")?.fix == "Run `\(restartService)`.")
        // The config stopped it: that first, then a restart.
        let config = AppPaths(home: fixture.home).configuration
        try fixture.write(#"{"claude_profiles":5}"#, to: config)
        let stopped = await fixture.check("service_state")
        #expect(stopped?.fix == "Fix \(config.path), then run `\(restartService)`." && stopped?.needsPerson == true)
    }

    /// Two accounts with one email: each command names its own account.
    @Test func reauthNamesTheAccountByID() async throws {
        let fixture = try Fixture()
        let first = ClaudeAccountUsage(accountUUID: "u1", email: "same@example.com", isActive: true, freshness: .rejected, fiveHour: nil, weekly: nil, fable: nil)
        let second = ClaudeAccountUsage(accountUUID: "u2", email: "same@example.com", isActive: false, freshness: .rejected, fiveHour: nil, weekly: nil, fable: nil)
        try fixture.writeStatus(claude: [first, second])
        #expect(await fixture.check("sign_ins")?.fix == "`burn reauth claude u1 --json`\n`burn reauth claude u2 --json`")
    }

    @Test func appRunning() async throws {
        let fixture = try Fixture()
        #expect(await fixture.check("app_running")?.ok == true)
        fixture.running = false
        #expect(await fixture.check("app_running")?.fix == "Run `open '\(fixture.app.path)'`.")
    }

    @Test func configValid() async throws {
        let fixture = try Fixture()
        let config = AppPaths(home: fixture.home).configuration
        // There, but not readable: never a pass.
        try fixture.write("{}", to: config)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: config.path)
        let check = await fixture.check("config_valid")
        #expect(check?.ok == false && check?.needsPerson == true)
        // Whatever is wrong with the account folder, the fix is one a person can carry out.
        let folder = AccountFolder.folder(home: fixture.home), moved = fixture.home.appending(path: "moved")
        try FileManager.default.moveItem(at: folder, to: moved)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: moved)
        #expect(await fixture.check("config_valid")?.fix == "Fix the account folder, then run `burn doctor`.")
    }

    @Test func cliChecks() async throws {
        let fixture = try Fixture()
        // No accounts: a missing CLI is fine.
        try fixture.writeStatus(tools: [:])
        #expect(await fixture.check("claude_cli")?.ok == true)
        #expect(await fixture.check("codex_cli")?.ok == true)
        // An account that needs it.
        try fixture.writeStatus(claude: [Self.claudeAccount()], codex: [Self.codexAccount()], tools: ["codex": "/opt/homebrew/bin/codex"])
        let claude = await fixture.check("claude_cli")
        #expect(claude?.ok == false)
        #expect(claude?.fix == "`burn config set claude_cli_path <path>`")
        #expect(await fixture.check("codex_cli")?.ok == true)
        // No tools reported at all (an older service, or setup failed) is not found either.
        try fixture.writeStatus(claude: [Self.claudeAccount()], tools: nil)
        #expect(await fixture.check("claude_cli")?.fix == "`burn config set claude_cli_path <path>`")
    }

    @Test func signIns() async throws {
        let fixture = try Fixture()
        try fixture.writeStatus(claude: [Self.claudeAccount()], codex: [Self.codexAccount()])
        #expect(await fixture.check("sign_ins")?.ok == true)
        try fixture.writeStatus(claude: [Self.claudeAccount(.rejected)], codex: [Self.codexAccount(.signedOut)])
        let check = await fixture.check("sign_ins")
        #expect(check?.ok == false)
        #expect(check?.problem?.contains("one@example.com, c@example.com") == true)
        #expect(check?.fix == "`burn reauth claude u1 --json`\n`burn reauth codex acct-a --json`")
        #expect(check?.needsPerson == true)
    }

    @Test("a skipped Codex standby check is never a sign-in; only an unreadable live file gets its own check",
          arguments: [CodexCheckSkip.sharedLogin, .liveFileUnreadable, .codexBusy])
    func skippedCodexCheck(skip: CodexCheckSkip) async throws {
        let fixture = try Fixture()
        var standby = CodexAccountUsage(accountID: "acct-b", email: "b@example.com", isActive: false, freshness: .stale,
                                        shortWindow: nil, weekly: nil, issue: .unknown)
        standby.checkSkipped = skip
        // Even with an issue that would otherwise ask for one.
        var signedOut = CodexAccountUsage(accountID: "acct-c", email: "c2@example.com", isActive: false, freshness: .stale,
                                      shortWindow: nil, weekly: nil, issue: .credentialUnavailable)
        signedOut.checkSkipped = skip
        try fixture.writeStatus(codex: [Self.codexAccount(), standby, signedOut])
        #expect(await fixture.check("sign_ins")?.ok == true)
        let live = await fixture.check("codex_live_file")
        #expect(live?.ok == (skip != .liveFileUnreadable))
        if skip == .liveFileUnreadable {
            #expect(live?.problem?.contains("auth.json") == true)
            #expect(live?.fix?.contains("Open Codex once") == true)
        }
    }

    @Test func aCodexStandbyWithNoSavedLoginNeedsASignIn() async throws {
        let fixture = try Fixture()
        let standby = CodexAccountUsage(accountID: "acct-b", email: "b@example.com", isActive: false, freshness: .unavailable, shortWindow: nil, weekly: nil, issue: .credentialUnavailable)
        try fixture.writeStatus(codex: [Self.codexAccount(), standby])
        #expect(await fixture.check("sign_ins")?.fix == "`burn reauth codex acct-b --json`")
        // The active account reads the live login: not a sign-in matter here.
        try fixture.writeStatus(codex: [Self.codexAccount(.credentialUnavailable)])
        #expect(await fixture.check("sign_ins")?.ok == true)
    }

    @Test func limitHook() async throws {
        let fixture = try Fixture()
        // Switching off: no hook needed.
        try fixture.writeStatus(usageOnly: true)
        #expect(await fixture.check("limit_hook")?.ok == true)
        try fixture.writeStatus(usageOnly: false)
        let missing = await fixture.check("limit_hook")
        #expect(missing?.ok == true)
        #expect(missing?.note == true)
        #expect(missing?.fix?.contains("burn hook install") == true)
        // Installed, with a helper that runs.
        let helper = fixture.app.appending(path: "Contents/MacOS/burn-claude")
        try fixture.write("#!/bin/sh\n", to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let settings = ClaudeHookInstallation.settingsFile(home: fixture.home)
        _ = try ClaudeHookInstallation.edit(.install, helper: helper.path, settings: settings)
        #expect(await fixture.check("limit_hook") == .pass("limit_hook"))
        // Installed, but Claude Code runs no hooks: installing it again would change nothing.
        try fixture.write(#"{"disableAllHooks": true}"#, to: settings)
        for code in ["added", "already"] {
            let answer = ControlHook.answer(.install, helper: helper.path, settings: settings, now: fixture.now)
            #expect(answer.code == "hooks_disabled" && !answer.ok && answer.needsPerson == true, "\(code)")
            #expect(answer.fix?.contains("disableAllHooks") == true)
        }
        let disabled = await fixture.check("limit_hook")
        #expect(disabled?.note == true && disabled?.fix?.contains("disableAllHooks") == true)
        #expect(disabled?.fix?.contains("burn hook install") == false)
        // Neither: hooks back on alone would run nothing of Burn's.
        try fixture.write(#"{"disableAllHooks": true}"#, to: settings)
        let neither = await fixture.check("limit_hook")
        #expect(neither?.fix?.contains("disableAllHooks") == true && neither?.fix?.contains("burn hook install") == true)
        _ = try ClaudeHookInstallation.edit(.install, helper: helper.path, settings: settings)
        #expect(ControlHook.answer(.remove, helper: helper.path, settings: settings, now: fixture.now + 1).code == "removed")
    }

    /// A computer that is asleep is no fault of this one: a note, with what to try.
    @Test func aComputerThatDoesNotAnswerIsNoted() async throws {
        let fixture = try Fixture(), hours = fixture.folder.hours
        try fixture.writeStatus()
        #expect(await fixture.check("other_computers") == .pass("other_computers"))
        try fixture.write(#"{"other_computers": "studio.example.com,mini.example.com"}"#, to: AppPaths(home: fixture.home).configuration)
        func answered(_ host: String, hoursAgo: Double) throws {
            try fixture.write("{}", to: hours.answered(by: host))
            try FileManager.default.setAttributes([.modificationDate: fixture.now - hoursAgo * 3_600],
                                                  ofItemAtPath: hours.answered(by: host).path)
        }
        try answered("studio.example.com", hoursAgo: 1)
        let new = await fixture.check("other_computers")
        #expect(new?.ok == true && new?.note == true && new?.problem == "mini.example.com has not answered yet.")
        #expect(new?.fix?.contains("ssh -o BatchMode=yes mini.example.com true") == true)
        try answered("mini.example.com", hoursAgo: 1)
        #expect(await fixture.check("other_computers") == .pass("other_computers"))
        try answered("studio.example.com", hoursAgo: 3)
        #expect(await fixture.check("other_computers")?.problem?.hasPrefix("studio.example.com has not answered since ") == true)
    }

    /// Yes to switching, no to the hook: doctor still passes, with a note.
    @Test func aDeclinedOfferIsANoteNotAFailure() async throws {
        let fixture = try Fixture()
        try fixture.writeStatus(usageOnly: false)
        let answer = await fixture.run()
        #expect(answer.ok, "\(answer.json)")
        #expect(answer.code == "healthy")
        #expect(answer.exitCode == 0)
        #expect(answer.message.contains("limit_hook"))
        #expect(answer.json.contains("\"note\":true"))
    }
}
