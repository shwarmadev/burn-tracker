// What Setup asks of the outside, and the real launchd and Mac behind it.
import BurnCore
import Darwin
import Foundation
import ProcessExit

public protocol Launchd: Sendable {
    func load(_ plist: URL) throws
    func remove(_ label: String) throws
    /// Nil when it isn't loaded. Throws when launchd can't tell, which is never the same as absent or stopped.
    func job(_ label: String) throws -> LaunchdJob?
}

/// A loaded job. No pid: it isn't running.
public struct LaunchdJob: Equatable, Sendable {
    public let program: String
    public let pid: Int32?
}

/// What Setup asks of the Mac besides launchd, so a test runs it in a throwaway home.
public protocol SetupMachine: Sendable {
    /// Pids of processes whose program is `program`, never counting this process.
    func processes(running program: URL) -> [Int32]
    func alive(_ pid: Int32) -> Bool
    /// Throws unless the bundle's signature holds.
    func verify(_ app: URL) throws
    /// The bundle's designated requirement; nil when it has none.
    func requirement(_ app: URL) -> String?
    /// Asks a process to quit (SIGTERM).
    func quit(_ pid: Int32)
    func open(_ app: URL)
    func pause(_ duration: Duration)
    /// Time since some fixed moment.
    var elapsed: Duration { get }
    /// Off, Ctrl-C, a closed terminal and a stop from launchd wait for the run to finish: one cut short between its
    /// steps would leave Burn stopped, or its app set aside.
    func interruptible(_ on: Bool)
    /// The installed service's `status`, per tool. Nil when it can't be read, or before the service has looked for logins.
    func logins(through service: URL) -> [Tool: Logins]?
    /// Adds a login found on the Mac through the installed command, within a time limit. False when it did not.
    func adopt(_ tool: Tool, id: String, through service: URL) -> Bool
    /// Called before every change Setup makes, so a test can end the run there as a kill would. The Mac's does nothing.
    func willChange(_ what: String) throws
}

public struct Logins: Equatable, Sendable {
    /// The service found the tool itself on this Mac.
    public var installed = true
    public let enrolled: Bool
    /// IDs of logins on the Mac that no account in Burn holds yet.
    public let found: [String]
    /// Why none can be found, and what to do, when the service says so.
    public var hidden: String? = nil
}

public struct Launchctl: Launchd {
    let domain = "gui/\(getuid())"
    private let limit: Duration

    public init(limit: Duration = .seconds(20)) { self.limit = limit }

    func run(_ arguments: [String]) -> (status: Int32, output: String)? {
        runTool("/bin/launchctl", arguments, within: limit)
    }

    public func load(_ plist: URL) throws {
        guard run(["bootstrap", domain, plist.path])?.status == 0 else { throw Refusals.step(CocoaError(.executableLoad)) }
    }

    public func remove(_ label: String) throws {
        _ = run(["bootout", "\(domain)/\(label)"])
    }

    /// launchctl answers 113 for a label it doesn't have, and only that means absent.
    public func job(_ label: String) throws -> LaunchdJob? {
        let answer = run(["print", "\(domain)/\(label)"])
        if answer?.status == 113 { return nil }
        guard let answer, answer.status == 0, let program = value("program", in: answer.output) else {
            throw Refusals.unknown(label)
        }
        return LaunchdJob(program: program, pid: value("pid", in: answer.output).flatMap { Int32($0) })
    }

    /// launchctl prints each value on a line of its own, unquoted: `program = /a path/with spaces`.
    func value(_ name: String, in output: String) -> String? {
        let lines = output.split(separator: "\n").map { $0.trimmingPrefix(while: \.isWhitespace) }
        return lines.first { $0.hasPrefix("\(name) = ") }.map { String($0.dropFirst(name.count + 3)) }
    }
}

public struct Mac: SetupMachine {
    private let limit: Duration

    public init(limit: Duration = .seconds(60)) { self.limit = limit }

    /// By each process's executable path, never its arguments, which can hold secrets.
    public func processes(running program: URL) -> [Int32] {
        // Room for as many again as run now, since more may start before the list is read.
        var pids = [Int32](repeating: 0, count: 2 * Int(max(proc_listallpids(nil, 0), 0)))
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.size)))
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return pids.prefix(max(count, 0)).filter { pid in
            pid > 0 && pid != getpid() && proc_pidpath(pid, &path, UInt32(path.count)) > 0
                && String(cString: path) == program.path
        }
    }

    public func alive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    public func verify(_ app: URL) throws {
        guard runTool("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path], within: limit)?.status == 0 else {
            throw Refusals.unsigned
        }
    }

    public func requirement(_ app: URL) -> String? {
        let lines = runTool("/usr/bin/codesign", ["-d", "-r-", app.path])?.output.split(separator: "\n") ?? []
        return lines.first { $0.hasPrefix("designated => ") }.map { String($0.dropFirst("designated => ".count)) }
    }

    public func quit(_ pid: Int32) { kill(pid, SIGTERM) }

    public func open(_ app: URL) { _ = runTool("/usr/bin/open", [app.path]) }

    public func pause(_ duration: Duration) {
        let parts = duration.components
        Thread.sleep(forTimeInterval: Double(parts.seconds) + 1e-18 * Double(parts.attoseconds))
    }

    private static let started = ContinuousClock.now
    public var elapsed: Duration { .now - Self.started }

    /// A handler rather than `SIG_IGN`, which the tools Setup runs would inherit. It does nothing: a write to a closed
    /// terminal would itself end the run.
    public func interruptible(_ on: Bool) {
        for name in [SIGINT, SIGTERM, SIGHUP] {
            signal(name, on ? SIG_DFL : { _ in })
        }
    }

    /// Through `status`, as any agent would read it: the accounts per tool and the logins `found` beside them.
    public func logins(through service: URL) -> [Tool: Logins]? {
        guard let answer = runTool(service.path, ["status", "--json"]), answer.status == 0,
              let line = answer.output.split(separator: "\n").last,
              let status = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let found = status["found"] as? [[String: Any]] else { return nil }
        return Dictionary(uniqueKeysWithValues: [Tool.claude, .codex].map { tool in
            let ids = found.filter { $0["provider"] as? String == tool.rawValue }.compactMap { $0["id"] as? String }
            let installed = (status["tools"] as? [String: Any]).map { $0[tool.rawValue] != nil } ?? true
            let enrolled = !((status["\(tool.rawValue)Accounts"] as? [Any]) ?? []).isEmpty
            return (tool, Logins(installed: installed, enrolled: enrolled, found: ids,
                                 hidden: status["\(tool.rawValue)Keychain"] as? String))
        })
    }

    public func adopt(_ tool: Tool, id: String, through service: URL) -> Bool {
        runTool(service.path, ["add", tool.rawValue, "--existing", id, "--json"], within: .seconds(120))?.status == 0
    }

    public func willChange(_ what: String) throws {}
}

/// Runs work that waits on a tool off the few threads Swift's tasks share, which a hung tool would hold.
func blocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { done in
        DispatchQueue.global().async { done.resume(with: Result(catching: work)) }
    }
}

/// Bounded: a tool that hangs reads as failed.
func runTool(_ program: String, _ arguments: [String], within limit: Duration = .seconds(60)) -> (status: Int32, output: String)? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: program)
    process.arguments = arguments
    let out = Pipe()
    process.standardOutput = out
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil, let drain = try? PipeDrain(out, keep: 1 << 20) else { return nil }
    // What a tool left running may hold the pipe open for good: stop reading with it.
    defer { drain.stop() }
    guard process.exited(within: limit) else {
        _ = process.stop()
        return nil
    }
    let output = String(decoding: (try? drain.read(within: .seconds(2))) ?? Data(), as: UTF8.self)
    return (process.terminationStatus, output)
}
