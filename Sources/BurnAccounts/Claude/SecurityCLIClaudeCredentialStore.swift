import Darwin
import Foundation
import ProcessExit

public struct CommandRequest: Equatable, Sendable {
    public let executable: URL
    public let arguments: [String]
    public let standardInput: Data?
    public let timeout: TimeInterval
    /// Replaces the inherited environment when set. A GUI app's PATH is bare, and a
    /// tool such as npm needs node beside it to run at all.
    public let environment: [String: String]?

    public init(
        executable: URL,
        arguments: [String],
        standardInput: Data?,
        timeout: TimeInterval,
        environment: [String: String]? = nil
    ) {
        self.executable = executable
        self.arguments = arguments
        self.standardInput = standardInput
        self.timeout = timeout
        self.environment = environment
    }
}

public struct CommandResult: Equatable, Sendable {
    public let standardOutput: Data
    public internal(set) var standardError = Data()
    public let exitCode: Int32
}

public protocol SecureCommandRunning: Sendable {
    func run(_ request: CommandRequest) async throws -> CommandResult
}

public enum CommandRunnerError: Error, Equatable, Sendable {
    case launchFailed
    case timedOut
    /// A pipe to the child could not be set up or read.
    case pipeFailed
}

/// Runs a short tool with one deadline over launch, stdin and exit (`ProcessExit`), then up to
/// `outputGrace` for its output to end. Never waits unbounded: not on the child, its stdin or its
/// output. What it read is returned and never logged.
public struct FoundationSecureCommandRunner: SecureCommandRunning {
    /// How long the output may stay open after the child exits, for a grandchild that holds it.
    private static let outputGrace = Duration.seconds(5)
    /// Makes the child; tests keep it, to check the runner itself set its stdin.
    let makeProcess: @Sendable () -> Process

    public init() { self.init(makeProcess: { Process() }) }

    init(makeProcess: @escaping @Sendable () -> Process) { self.makeProcess = makeProcess }

    public func run(_ request: CommandRequest) async throws -> CommandResult {
        try await Task.detached(priority: .userInitiated) { [self] in
            try runSynchronously(request)
        }.value
    }

    private func runSynchronously(_ request: CommandRequest) throws -> CommandResult {
        let deadline = ContinuousClock.now + .milliseconds(Int(request.timeout * 1_000))
        let process = makeProcess()
        let output = Pipe()
        let errors = Pipe()
        let input = request.standardInput == nil ? nil : Pipe()

        process.executableURL = request.executable
        process.arguments = request.arguments
        if let environment = request.environment {
            process.environment = environment
        }
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = input ?? FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw CommandRunnerError.launchFailed
        }

        // Drain both pipes while the process runs. A pipe holds 64 KiB, and a tool that prints
        // more than that would otherwise block and never exit.
        let drains: (PipeDrain, PipeDrain)
        do {
            let standardOutput = try PipeDrain(output)
            do {
                drains = (standardOutput, try PipeDrain(errors))
            } catch {
                standardOutput.stop()
                throw error
            }
        } catch {
            process.stop()
            throw CommandRunnerError.pipeFailed
        }
        defer {
            drains.0.stop()
            drains.1.stop()
        }

        if let input, let standardInput = request.standardInput {
            // The child holds its own copy of the read end; ours would hide a child that exits
            // without reading, and the write would wait for the deadline.
            try? input.fileHandleForReading.close()
            do {
                try Self.feed(standardInput, to: input.fileHandleForWriting, until: deadline)
            } catch {
                process.stop()
                throw error
            }
        }
        guard process.exited(within: max(ContinuousClock.now.duration(to: deadline), .zero)) else {
            process.stop()
            throw CommandRunnerError.timedOut
        }
        // A child that exits while a grandchild holds a pipe leaves it open: give it `outputGrace`,
        // then keep what was read.
        let outputDeadline = ContinuousClock.now + Self.outputGrace
        return CommandResult(
            standardOutput: try collect(drains.0, until: outputDeadline),
            standardError: try collect(drains.1, until: outputDeadline),
            exitCode: process.terminationStatus
        )
    }

    private func collect(_ drain: PipeDrain, until deadline: ContinuousClock.Instant) throws -> Data {
        do {
            return try drain.read(until: deadline)
        } catch .stillOpen {
            return drain.stop()
        } catch {
            throw CommandRunnerError.pipeFailed
        }
    }

    /// Writes all of `data` to the child's stdin, then closes it. Throws `CommandRunnerError.timedOut` when the child
    /// has not taken it all by `deadline`. A child that closes its stdin early just gets less: its
    /// exit status says what that meant. Nonblocking, and never raises SIGPIPE.
    static func feed(_ data: Data, to handle: FileHandle, until deadline: ContinuousClock.Instant) throws {
        defer { try? handle.close() }
        let descriptor = handle.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0,
              fcntl(descriptor, F_SETNOSIGPIPE, 1) >= 0
        else { throw CommandRunnerError.pipeFailed }
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < bytes.count {
                // Before every write, so a deadline spent at launch or in a poll sends nothing more.
                guard ContinuousClock.now < deadline else { throw CommandRunnerError.timedOut }
                let count = Darwin.write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
                if count > 0 {
                    offset += count
                    continue
                }
                if count < 0, errno == EINTR { continue }
                if count < 0, errno == EPIPE { return }
                guard count < 0, errno == EAGAIN || errno == EWOULDBLOCK else { throw CommandRunnerError.pipeFailed }
                let left = max(ContinuousClock.now.duration(to: deadline), .zero)
                var state = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                _ = Darwin.poll(&state, 1, Int32(min(left / .milliseconds(1), 50)))
            }
        }
    }
}

public actor SecurityCLIClaudeCredentialStore: ClaudeSharedCredentialStoring {
    public static let service = "Claude Code-credentials"
    /// The longest `security -i` line written, newline included. macOS cuts lines at 4096 bytes.
    static let interactiveLineLimit = 4_000

    private let account: String
    private let service: String
    private let runner: any SecureCommandRunning
    private let now: @Sendable () -> Date
    /// While set and in the future, the store answers `.disabled` without asking the Keychain.
    private var pausedUntil: Date?
    /// The last pause: 5 minutes after the first failure, doubling up to 1 hour.
    private var pause: TimeInterval = 0

    /// `service` is Claude Code's default item. Tests pass the hashed name Claude Code
    /// uses for a custom `CLAUDE_CONFIG_DIR`, so the real login is never touched.
    public init(
        account: String,
        service: String = SecurityCLIClaudeCredentialStore.service,
        runner: any SecureCommandRunning = FoundationSecureCommandRunner(),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.account = account
        self.service = service
        self.runner = runner
        self.now = now
    }

    /// A failure pauses the store (see `recordFailure`), so a Keychain that prompts or hangs
    /// is not asked every poll.
    public func read() async throws -> Data {
        try await find(pausesOnFailure: true)
    }

    /// Refuses while paused, like `read()`, but a failure does not pause: a timeout on the
    /// poll's guard check must not break later active reads and switches.
    public func checkRead() async throws -> Data {
        try await find(pausesOnFailure: false)
    }

    /// A missing item (`.notFound`) or an empty one (`.invalidCredential`) is an answer from a
    /// working Keychain, not a failure, so neither pauses.
    private func find(pausesOnFailure: Bool) async throws -> Data {
        try ensureEnabled()
        do {
            let data = try await find()
            recordSuccess()
            return data
        } catch let answer as ClaudeSharedCredentialError where answer == .notFound || answer == .invalidCredential {
            recordSuccess()
            throw answer
        } catch {
            if pausesOnFailure { recordFailure() }
            throw error
        }
    }

    /// The next read runs once more, for a reauth that is about to replace the item or just
    /// did. If it fails, the store pauses again.
    public func retryReads() async {
        pausedUntil = nil
    }

    private func find() async throws -> Data {
        let result = try await security(["find-generic-password", "-s", service, "-a", account, "-w"])
        // 44 is `security`'s "item not found": Claude Code is signed out here.
        if result.exitCode == 44 { throw ClaudeSharedCredentialError.notFound }
        guard result.exitCode == 0 else { throw ClaudeSharedCredentialError.unavailable }
        let credential = Self.printedLogin(result.standardOutput)
        guard !credential.isEmpty else { throw ClaudeSharedCredentialError.invalidCredential }
        return credential
    }

    /// Runs `/usr/bin/security`; a run that fails throws `timedOut` or `unavailable`.
    private func security(_ arguments: [String], input: Data? = nil) async throws -> CommandResult {
        do {
            return try await runner.run(CommandRequest(
                executable: URL(filePath: "/usr/bin/security"), arguments: arguments, standardInput: input, timeout: 10))
        } catch CommandRunnerError.timedOut {
            throw ClaudeSharedCredentialError.timedOut
        } catch {
            throw ClaudeSharedCredentialError.unavailable
        }
    }

    public func write(_ data: Data) async throws {
        try ensureEnabled()
        guard !data.isEmpty, data.count <= 64 * 1_024 else {
            recordFailure()
            throw ClaudeSharedCredentialError.invalidCredential
        }
        do {
            let hex = Self.hexEncoded(data)
            // Through `security -i` on standard input when it fits, as Claude Code does, so the
            // login never shows in the process list. macOS cuts interactive lines at 4096 bytes,
            // so a longer line, or a name that needs quoting, falls back to arguments.
            let line = "add-generic-password -U -s \"\(service)\" -a \"\(account)\" -X \(hex)\n"
            let plainNames = [service, account].allSatisfy { name in
                !name.contains { "\"\\\n\r".contains($0) }
            }
            let result = if plainNames, line.utf8.count <= Self.interactiveLineLimit {
                try await security(["-i"], input: Data(line.utf8))
            } else {
                // Prompted -w input is silently truncated to 128 bytes by macOS. Non-prompted -X preserves the full document.
                try await security(["add-generic-password", "-U", "-s", service, "-a", account, "-X", hex])
            }
            guard result.exitCode == 0 else { throw ClaudeSharedCredentialError.unavailable }
            recordSuccess()
        } catch {
            recordFailure()
            throw error
        }
    }

    private func ensureEnabled() throws {
        if let pausedUntil, now() < pausedUntil {
            throw ClaudeSharedCredentialError.disabled
        }
    }

    /// Pauses for 5 minutes after the first failure, then twice as long each time, up to 1 hour.
    private func recordFailure() {
        pause = pause == 0 ? 300 : min(pause * 2, 3_600)
        pausedUntil = now() + pause
    }

    private func recordSuccess() {
        pause = 0
        pausedUntil = nil
    }

    /// The login in what `security -w` printed.
    static func printedLogin(_ output: Data) -> Data {
        var login = output
        while login.last == 0x0A || login.last == 0x0D {
            login.removeLast()
        }
        return decodedHex(login) ?? login
    }

    /// `security -w` prints a value with any unprintable byte (a line break, an accent) as bare hex.
    /// A login is JSON, which starts with `{`, so it is never mistaken for hex.
    private static func decodedHex(_ data: Data) -> Data? {
        guard !data.isEmpty, data.count.isMultiple(of: 2) else { return nil }
        var decoded = Data(capacity: data.count / 2)
        var high: UInt8?
        for byte in data {
            guard let digit = Character(UnicodeScalar(byte)).hexDigitValue else { return nil }
            if let first = high {
                decoded.append(first << 4 | UInt8(digit))
                high = nil
            } else {
                high = UInt8(digit)
            }
        }
        return decoded
    }

    private static func hexEncoded(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

public enum ClaudeSharedCredentialError: Error, Equatable, Sendable {
    case unavailable
    case invalidCredential
    case timedOut
    /// Paused after a failure (`SecurityCLIClaudeCredentialStore`); the Keychain was not asked.
    case disabled
    /// The Keychain has no such item: Claude Code is signed out on this Mac.
    case notFound
}
