// Another computer with Burn, one of those `other_computers` in config.json names, reached over ssh. Three things cross:
// sign-in alerts (AlertRelay), the tokens each computer logged by hour (SharedHours), and what the providers said each account
// had used (SharedReadings), by the account's ID. No login, email or content does.
import BurnCore
import Foundation
import ProcessExit

struct OtherComputer: Sendable {
    static let timeout: Duration = .seconds(20)
    /// The most either says at once.
    static let maxBytes = KnownHours.maxBytes

    enum Answer: Equatable, Sendable {
        case said(Data)
        /// Its Burn doesn't know the command.
        case unknown
        case failed
    }
    typealias Ask = @Sendable (_ host: String, _ mine: Data) async -> Answer

    /// Its Burn, quoted for its shell.
    let burn: String
    var ssh = URL(filePath: "/usr/bin/ssh")

    /// This Burn's path, relative to the home folder when it is inside it, as the other's home may differ. One a
    /// single quote could break out of is looked up by name instead.
    init(executable: String, home: String) {
        let prefix = home.hasSuffix("/") ? home : home + "/"
        let path = executable.hasPrefix(prefix) ? String(executable.dropFirst(prefix.count)) : executable
        burn = path.contains("'") ? "burn" : "'\(path)'"
    }

    /// An ssh host name: no leading dash (it would read as an option), no spaces or shell characters.
    static func validHost(_ host: String) -> String? {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_@:")
        guard (1...253).contains(host.count), !host.hasPrefix("-"), host.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return host
    }

    /// The computers `other_computers` names, with commas between: any number, each once. Nil when it isn't such a list.
    static func hosts(_ list: String) -> [String]? {
        let names = list.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard names.allSatisfy({ validHost($0) != nil }), Set(names).count == names.count else { return nil }
        return names
    }

    /// Says something to a host's `command` and hears its answer, if it is one. Only a Burn that doesn't know the command
    /// ends with 2, as with any bad usage.
    func asking(_ command: String, isAnswer: @escaping @Sendable (Data) -> Bool = { _ in true }) -> Ask {
        { host, mine in
            switch await run(command, on: host, input: mine) {
            case (0, let output)?: isAnswer(output) ? .said(output) : .failed
            case (2, _)?: .unknown
            default: .failed
            }
        }
    }

    /// Runs one of its commands with key auth only, a 5 second connect limit and a hard stop. Nil when it didn't finish.
    /// What goes in and out is held in files with no name, so neither side can stall the other. Nothing the person's own
    /// ssh settings forward (their keys, ports, a command) goes with it.
    func run(_ command: String, on host: String, input: Data) async -> (status: Int32, output: Data)? {
        guard !Task.isCancelled, let host = Self.validHost(host), let stdin = Self.scratch(input),
              let stdout = Self.scratch() else { return nil }
        let process = Process()
        process.executableURL = ssh
        process.arguments = ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
                             "-o", "ClearAllForwardings=yes", "-o", "PermitLocalCommand=no", "--", host, "\(burn) \(command)"]
        (process.standardInput, process.standardOutput, process.standardError) = (stdin, stdout, FileHandle.nullDevice)
        do {
            try process.run()
            // A stopping service cancels this task and is gone before it could ask the child nicely and wait.
            nonisolated(unsafe) let child = process
            try await withTaskCancellationHandler {
                try await child.finish(within: Self.timeout)
            } onCancel: {
                child.killHard()
            }
            guard !Task.isCancelled else { return nil }
            try stdout.seek(toOffset: 0)
            return (process.terminationStatus, try stdout.read(upToCount: Self.maxBytes + 1) ?? Data())
        } catch {
            return nil
        }
    }

    private static func scratch(_ data: Data = Data()) -> FileHandle? {
        guard let file = tmpfile() else { return nil }
        defer { fclose(file) }
        let handle = FileHandle(fileDescriptor: dup(fileno(file)), closeOnDealloc: true)
        guard (try? handle.write(contentsOf: data)) != nil, (try? handle.seek(toOffset: 0)) != nil else { return nil }
        return handle
    }
}
