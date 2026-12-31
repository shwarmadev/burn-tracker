// The Keychain runner (`security`) never waits unbounded on its child: not on its exit, its stdin or its output.
// Stand-in children only: no Keychain, no real CLI.
import Darwin
import Foundation
import Testing
@testable import BurnAccounts

/// A shell script that ignores SIGTERM, never reads stdin and writes its pid to `pidFile` once the trap is in.
/// It gives up on its own after 5 minutes, so a failed test leaves nothing running for long.
private func hung(_ pidFile: URL) -> [String] {
    ["-c", "trap '' TERM; echo $$ > \"$1\"; i=0; while [ $i -lt 300 ]; do sleep 1; i=$((i+1)); done", "sh", pidFile.path]
}

/// True once nothing answers at the pid in `pidFile`: the child was killed and reaped, not abandoned.
private func gone(_ pidFile: URL) throws -> Bool {
    let text = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    let pid = try #require(Int32(text))
    return kill(pid, 0) == -1 && errno == ESRCH
}

private func scratch() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appending(path: "burn-runner-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private let shell = URL(filePath: "/bin/sh")

/// A child whose exit Foundation never reports: `isRunning` stays true whatever happens, as `waitUntilExit()` saw it
/// on macOS 26. Nothing is launched, so its pid is 0 and a real signal must never be sent.
private final class LostExit: Process, @unchecked Sendable {
    private let lock = NSLock()
    private var terminations = 0
    var terminated: Int { lock.withLock { terminations } }
    override var isRunning: Bool { true }
    override var processIdentifier: Int32 { 0 }
    override func run() throws {}
    // Process is a class cluster: a subclass must supply what the runners set.
    override var executableURL: URL? { get { nil } set {} }
    override var arguments: [String]? { get { nil } set {} }
    override var environment: [String: String]? { get { nil } set {} }
    override var standardInput: Any? { get { nil } set {} }
    override var standardOutput: Any? { get { nil } set {} }
    override var standardError: Any? { get { nil } set {} }
    override func terminate() { lock.withLock { terminations += 1 } }
}

/// Keeps the real child a runner made, to check how it was set up.
private final class Made: @unchecked Sendable {
    private let lock = NSLock()
    private var made: Process?
    var process: Process? { lock.withLock { made } }
    func make() -> Process {
        let process = Process()
        lock.withLock { made = process }
        return process
    }
}

@Suite("Keychain command runner")
struct SecureCommandRunnerTests {
    @Test("feeds stdin and returns all of stdout, stderr and the exit code, past a pipe's 64 KiB")
    func roundTrip() async throws {
        let input = Data((0..<1_000_000).map { UInt8(truncatingIfNeeded: $0) })
        let result = try await FoundationSecureCommandRunner().run(CommandRequest(
            executable: shell,
            arguments: ["-c", "cat; echo oops >&2; exit 3"],
            standardInput: input,
            timeout: 120
        ))
        #expect(result.standardOutput == input)
        #expect(result.standardError == Data("oops\n".utf8))
        #expect(result.exitCode == 3)
    }

    @Test("no stdin given means /dev/null, never the parent's")
    func noStandardInput() async throws {
        let made = Made()
        let runner = FoundationSecureCommandRunner(makeProcess: { made.make() })
        // The child checks its own fd 0 is /dev/null...
        let result = try await runner.run(CommandRequest(
            executable: shell,
            arguments: ["-c", "[ \"$(stat -L -f %Z /dev/stdin)\" = \"$(stat -L -f %Z /dev/null)\" ]"],
            standardInput: nil,
            timeout: 120
        ))
        #expect(result.exitCode == 0)
        // ...and the runner set it, so it is not just this test run's own stdin passed through.
        // (A fresh Process holds FileHandle.standardInput, which it passes through.)
        let child = try #require(made.process)
        #expect(child.standardInput as? FileHandle !== FileHandle.standardInput)
    }

    @Test("a deadline already spent sends no stdin at all")
    func spentDeadline() throws {
        let pipe = Pipe()
        #expect(throws: CommandRunnerError.timedOut) {
            try FoundationSecureCommandRunner.feed(Data("secret".utf8), to: pipe.fileHandleForWriting, until: .now - .seconds(1))
        }
        // `feed` closed the write end, so this reads to the end at once.
        #expect(try pipe.fileHandleForReading.readToEnd() == nil)
    }

    @Test("a child that never reads its stdin is stopped at the timeout")
    func blockedStandardInput() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pidFile = directory.appending(path: "pid")
        let start = ContinuousClock.now
        // Far more than a pipe holds, so the write blocks until the child reads.
        await #expect(throws: CommandRunnerError.timedOut) {
            try await FoundationSecureCommandRunner().run(CommandRequest(
                executable: shell, arguments: hung(pidFile), standardInput: Data(count: 1_000_000), timeout: 1
            ))
        }
        // The timeout, then stop's 1 s of SIGTERM grace before SIGKILL.
        #expect(ContinuousClock.now - start < promptly)
        #expect(try gone(pidFile))
    }

    @Test("a child that exits without reading its stdin gives its own exit status, not a timeout")
    func exitsWithoutReading() async throws {
        // An exit status, not CommandRunnerError.timedOut, proves the write ended when the child did.
        let result = try await FoundationSecureCommandRunner().run(CommandRequest(
            executable: shell, arguments: ["-c", "exit 4"], standardInput: Data(count: 1_000_000), timeout: 120
        ))
        #expect(result.exitCode == 4)
    }

    @Test("a child that never exits is stopped at the timeout")
    func neverExits() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pidFile = directory.appending(path: "pid")
        let start = ContinuousClock.now
        await #expect(throws: CommandRunnerError.timedOut) {
            try await FoundationSecureCommandRunner().run(CommandRequest(
                executable: shell, arguments: hung(pidFile), standardInput: nil, timeout: 1
            ))
        }
        #expect(ContinuousClock.now - start < promptly)
        #expect(try gone(pidFile))
    }

    @Test("output a grandchild holds open costs at most the output grace, and keeps what was read")
    func heldOutput() async throws {
        let directory = try scratch()
        let pidFile = directory.appending(path: "pid")
        defer {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8), let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                kill(pid, SIGKILL)
            }
            try? FileManager.default.removeItem(at: directory)
        }
        let start = ContinuousClock.now
        // The child exits at once; its `sleep` keeps both pipes open for 5 minutes.
        let result = try await FoundationSecureCommandRunner().run(CommandRequest(
            executable: shell,
            arguments: ["-c", "echo early; sleep 300 & echo $! > \"$1\"", "sh", pidFile.path],
            standardInput: nil,
            timeout: 120
        ))
        // 5 s of output grace.
        #expect(ContinuousClock.now - start < promptly)
        #expect(result.standardOutput == Data("early\n".utf8))
        #expect(result.exitCode == 0)
    }

    @Test("a lost exit gives up at the timeout and never signals pid 0")
    func lostExit() async {
        let child = LostExit()
        let runner = FoundationSecureCommandRunner(makeProcess: { child })
        let start = ContinuousClock.now
        await #expect(throws: CommandRunnerError.timedOut) {
            try await runner.run(CommandRequest(
                executable: shell, arguments: [], standardInput: Data("in".utf8), timeout: 0.2
            ))
        }
        // 0.2 s, 1 s of SIGTERM grace, then 5 s to reap; a SIGKILL to pid 0 would have ended this test run.
        #expect(ContinuousClock.now - start < promptly)
        #expect(child.terminated == 1)
    }

    @Test("a tool that cannot start fails as a launch failure")
    func launchFails() async {
        await #expect(throws: CommandRunnerError.launchFailed) {
            try await FoundationSecureCommandRunner().run(CommandRequest(
                executable: URL(filePath: "/nonexistent/tool"), arguments: [], standardInput: nil, timeout: 1
            ))
        }
    }
}
