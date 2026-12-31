// The commands answered in this process: `help`, `status`, `paths`, `version`. None sends a
// request, and none reads a login.
import BurnCore
import Foundation

extension ControlCommandEntry {
    static let help = local("help") { _ in
        let names = ControlCommandList.all.filter { !$0.hidden }.map(\.name)
        return ControlAnswer(
            ok: true,
            code: "help",
            message: "Commands: \(names.joined(separator: ", ")).",
            data: ["commands": .array(names.map(ControlJSON.string))]
        ).withText(ControlCommandList.help())
    }

    static let status = local("status") { await ControlStatusRead.answer($0) }

    static let paths = local("paths") { context in
        let paths = ControlPaths(home: context.home, folder: context.folder)
        return ControlAnswer(
            ok: true,
            code: "paths",
            message: "Burn's folders and files.",
            data: Dictionary(uniqueKeysWithValues: paths.lines.map { ($0.key, ControlJSON.string($0.value)) })
        ).withText(paths.lines.map { "\($0.key): \($0.value)" }.joined(separator: "\n"))
    }

    static let version = local("version") { _ in ControlVersion.answer(ControlVersion.current) }
}

/// Burn's folders and files, for scripts. Folders may not exist yet on a new Mac.
struct ControlPaths {
    let lines: KeyValuePairs<String, String>

    init(home: URL, folder: ControlFolder) {
        let app = AppPaths(home: home), own = BurnPaths(home: home)
        lines = [
            "data": own.data.path,
            "accounts": app.support.path,
            "config": app.configuration.path,
            "control": folder.directory.path,
            "status": folder.status.path,
            "log": own.serviceLog.path,
            "output": own.output.path,
        ]
    }
}

/// The version of the Burn.app this binary is in, from its Info.plist. Nil outside an app
/// (a plain `swift build`): then the answer says it does not know, never a made-up number.
enum ControlVersion {
    static var current: String? {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    }

    static func answer(_ version: String?) -> ControlAnswer {
        guard let version else {
            return ControlAnswer(ok: true, code: "version", message: "Version unknown: this `\(burn)` is not inside Burn.app.")
        }
        return ControlAnswer(ok: true, code: "version", message: "Burn \(version)", data: ["version": .string(version)])
    }
}

/// `status`: what the service last wrote, and whether it is still alive.
enum ControlStatusRead {
    /// The service rewrites status.json at least every 30 seconds (ControlStatus.heartbeat).
    /// Older than this, it has stopped.
    static let staleAfter: TimeInterval = 120

    enum Liveness: Equatable {
        case missing
        case unreadable
        /// Written by a service that has not answered for `staleAfter`.
        case stale(ControlStatus, since: Date)
        case live(ControlStatus)
    }

    static func read(_ folder: ControlFolder, now: Date) -> (Liveness, [String: ControlJSON]) {
        guard let data = try? Data(contentsOf: folder.status) else { return (.missing, [:]) }
        guard let status = try? JSONDecoder.control.decode(ControlStatus.self, from: data), let checkedAt = status.checkedAt,
              case .object(let fields)? = try? JSONDecoder.control.decode(ControlJSON.self, from: data) else { return (.unreadable, [:]) }
        return (now.timeIntervalSince(checkedAt) > staleAfter ? .stale(status, since: checkedAt) : .live(status), fields)
    }

    /// After sleep a healthy service's file looks old until its next heartbeat, so it is read again, once a second for
    /// up to this long, before the service is called gone.
    static let heartbeatGrace: Duration = .seconds(20)

    static func liveness(_ context: ControlContext) async -> (Liveness, [String: ControlJSON]) {
        var result = read(context.folder, now: context.now)
        var waited: Duration = .zero
        while case .stale = result.0, waited < heartbeatGrace {
            await context.sleep(.seconds(1))
            waited += .seconds(1)
            result = read(context.folder, now: context.now)
        }
        return result
    }

    /// True when a request would surely go unanswered: no status, or one still stale after the grace.
    static func surelyDown(_ context: ControlContext) async -> Bool {
        switch await liveness(context).0 {
        case .missing, .stale: true
        case .unreadable, .live: false
        }
    }

    /// The JSON answer is status.json's own fields (what older readers parse) plus `ok`,
    /// `code` and `message`; the service's own `message` is used when it has one.
    static func answer(_ context: ControlContext) async -> ControlAnswer {
        let (liveness, fields) = await liveness(context)
        func report() -> Report? { try? Report.read(BurnPaths(home: context.home).report) }
        switch liveness {
        case .missing:
            return .notRunning
        case .unreadable:
            return ControlAnswer(ok: false, code: "status_unreadable", message: "The status file could not be read.", fix: "Run `\(restartService)`.", exitCode: 2)
        case .stale(let status, let checkedAt):
            var answer = ControlAnswer.notRunning
            answer.message = "Burn's service has not answered since \(checkedAt.formatted(date: .abbreviated, time: .shortened))."
            answer.data = fields
            guard !context.json else { return answer }
            let last = StatusText.render(status, report: report(), now: context.now)
            return answer.withText("\(answer.message)\n\(last)")
        case .live(let status):
            var answer = ControlAnswer(ok: true, code: "status", message: status.message ?? "Burn's service is \(status.state).", data: fields)
            let report = report()
            answer.fix = leftToDo(status, report: report, now: context.now)
            // The text is only built when it prints.
            return context.json ? answer : answer.withText(StatusText.render(status, report: report, now: context.now))
        }
    }

    /// The next command, when something is left for the person or their agent.
    static func leftToDo(_ status: ControlStatus, report: Report?, now: Date) -> String? {
        if let fix = ControlDoctor.signInCheck(status).fix { return fix }
        if let found = status.found?.first { return "Add a login already on this Mac: `\(burn) add \(found.provider) --existing \(found.id)`." }
        if status.codexAccounts.isEmpty, let reason = status.codexKeychain { return reason }
        if status.claudeAccounts.isEmpty, status.codexAccounts.isEmpty { return "Add an account: `\(burn) add claude` or `\(burn) add codex`." }
        let current = report.map { !StatusText.isOld($0, now: now) } ?? false
        return current ? nil : "Run `\(burn) doctor` to see why there is no new report."
    }
}

extension ControlAnswer {
    /// `status` prints its full text without `--json`, not just the message.
    func withText(_ text: String) -> ControlAnswer {
        var copy = self
        copy.textOverride = text
        return copy
    }
}
