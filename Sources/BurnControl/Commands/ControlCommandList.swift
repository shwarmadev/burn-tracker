// Every `burn` command a person or agent runs, in one list. `help` prints it, and
// ControlCommand finds a command here by name.
//
// To add a command: write a `ControlCommandEntry` in its own file (see ControlInfoCommands
// for local ones; a service command also needs a `ControlAction` and the service's
// handler), then add it to `ControlCommandList.all`. `--json` is handled for you.
//
// `run` is not here: it is the service, started by launchd, never by a person.
import Foundation

/// The name people type; the app's own binary is `burn-control`.
let burn = "burn"
/// Asks the service to stop, and launchd starts it again. It finishes a switch it is in first.
let restartService = "launchctl kill TERM gui/$(id -u)/\(Setup.serviceLabel)"

struct ControlCommandEntry: Sendable {
    /// The first word on the command line.
    let name: String
    /// Help lines, each without the leading `burn ` and without `[--json]`.
    let usage: [String]
    /// Hidden from `help` (still runs).
    var hidden = false
    /// `arguments` come after the name, with every `--json` taken out. Nil means bad usage.
    let parse: @Sendable (_ arguments: [String]) -> ControlCommandKind?

    /// A command that is one request to the service, parsed by ControlCommandLine.
    static func request(_ name: String, usage: [String], hidden: Bool = false) -> ControlCommandEntry {
        ControlCommandEntry(name: name, usage: usage, hidden: hidden) { arguments in
            ControlCommandLine.request(from: [name] + arguments).map(ControlCommandKind.request)
        }
    }

    /// A command answered in this process that takes no arguments.
    static func local(_ name: String, answer: @escaping @MainActor @Sendable (ControlContext) async -> ControlAnswer) -> ControlCommandEntry {
        ControlCommandEntry(name: name, usage: [name]) { $0.isEmpty ? .local(answer) : nil }
    }
}

/// What running a command means.
enum ControlCommandKind: Sendable {
    /// Sent to the running service, which answers (ControlResponse).
    case request(ControlRequest)
    /// Answered in this process, with or without the service.
    case local(@MainActor @Sendable (ControlContext) async -> ControlAnswer)
}

/// What a local command may read. Paths only: no command reads a login. The clock and the
/// sleep are injected so tests never wait.
struct ControlContext: Sendable {
    let folder: ControlFolder
    var home = FileManager.default.homeDirectoryForCurrentUser
    /// `--json` was asked for: a command may skip building text nobody prints.
    var json = false
    var clock: @Sendable () -> Date = { Date() }
    var sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    var now: Date { clock() }
}

enum ControlCommandList {
    /// Help order. One line per command.
    static let all: [ControlCommandEntry] = [
        .help,
        .status,
        .request("switch", usage: ["switch claude|codex <email or ID>"]),
        .request("add", usage: ["add claude|codex [<email>]", "add claude|codex --existing <ID from status found>"]),
        .request("remove", usage: ["remove claude|codex <email or ID>"]),
        .request("reauth", usage: ["reauth claude|codex <email or ID>"]),
        ControlAgentSignIn.entry,
        .request("reset", usage: ["reset codex <email or ID>"]),
        .request("refresh", usage: ["refresh"]),
        .permissions,
        .allow,
        .deny,
        .budget,
        .config,
        .doctor,
        .hook,
        .paths,
        .version,
        SetupCommand.entry,
        SetupCommand.uninstallEntry,
        .request("recheck-codex-sessions", usage: ["recheck-codex-sessions"], hidden: true),
    ]

    static func entry(named name: String) -> ControlCommandEntry? {
        all.first { $0.name == name }
    }

    /// The help text: every command that is not hidden, then the rules every command keeps.
    static func help() -> String {
        let lines = all.filter { !$0.hidden }.flatMap(\.usage).map { "\(burn) \($0) [--json]" }
        return (["usage: \(burn) <command> [--json]", ""] + lines.map { "  " + $0 } + [
            "",
            "--json prints one JSON object as the last line: ok, code, message, fix when something is left to do, and the command's own fields.",
            "Exit codes: 0 done, 1 the action failed, 2 bad usage, 3 the service is not running or is too old, 4 no answer in time, 130 interrupted.",
        ]).joined(separator: "\n")
    }
}
