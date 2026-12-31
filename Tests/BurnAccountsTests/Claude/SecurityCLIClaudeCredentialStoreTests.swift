import Foundation
import Testing
@testable import BurnAccounts

@Suite("Claude shared credential boundary")
struct SecurityCLIClaudeCredentialStoreTests {
    private let credential = Data(#"{"claudeAiOauth":{"accessToken":"access","refreshToken":"refresh"}}"#.utf8)

    @Test("writes the complete credential as hex on standard input, never in the arguments")
    func writesCompleteHexCredential() async throws {
        let runner = RecordingCommandRunner(results: [
            CommandResult(standardOutput: Data(), exitCode: 0),
        ])
        let store = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner)
        let secret = Data((0..<1_600).map { UInt8($0 & 0xFF) })

        try await store.write(secret)

        let request = try #require(await runner.requests.first)
        #expect(request.executable.path == "/usr/bin/security")
        #expect(request.arguments == ["-i"])
        let line = try #require(request.standardInput.flatMap { String(data: $0, encoding: .utf8) })
        let prefix = #"add-generic-password -U -s "Claude Code-credentials" -a "tester" -X "#
        #expect(line.hasPrefix(prefix))
        #expect(line.hasSuffix("\n"))
        let encoded = String(line.dropFirst(prefix.count).dropLast())
        #expect(encoded.count == 3_200)
        #expect(Data(hex: encoded) == secret)
        #expect(line.utf8.count <= 4_000)
        #expect(request.timeout == 10)
    }

    @Test("a login whose line would pass 4000 bytes, or a name that needs quoting, goes in the arguments")
    func fallsBackToArguments() async throws {
        // 1_965 bytes is the most that fits: 68 bytes of command, 3_930 of hex and a newline.
        for (account, size, interactive) in [("tester", 1_965, true), ("tester", 1_966, false),
                                              (#"te"ster"#, 10, false), (#"te\ster"#, 10, false), ("te\nster", 10, false)] {
            let runner = RecordingCommandRunner(results: [CommandResult(standardOutput: Data(), exitCode: 0)])
            let store = SecurityCLIClaudeCredentialStore(account: account, runner: runner)
            let secret = Data(repeating: 0x78, count: size)
            try await store.write(secret)
            let request = try #require(await runner.requests.first)
            if interactive {
                #expect(request.arguments == ["-i"], "\(size)")
                #expect(request.standardInput?.count == 3_999)
            } else {
                #expect(request.standardInput == nil, "\(account) \(size)")
                #expect(request.arguments.prefix(6) == ["add-generic-password", "-U", "-s", "Claude Code-credentials", "-a", account])
                #expect(request.arguments.last.flatMap { Data(hex: $0) } == secret)
            }
        }
    }

    @Test("a failing interactive write is a failed write")
    func failingInteractiveWriteFails() async throws {
        let runner = RecordingCommandRunner(results: [CommandResult(standardOutput: Data(), exitCode: 2)])
        let store = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner)
        await #expect(throws: ClaudeSharedCredentialError.unavailable) { try await store.write(Data("x".utf8)) }
        #expect(await runner.requests.first?.arguments == ["-i"])
    }

    @Test("reads once and returns the exact shared document")
    func readsOnce() async throws {
        let runner = RecordingCommandRunner(results: [
            CommandResult(standardOutput: credential + Data([0x0A]), exitCode: 0),
        ])
        let store = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner)

        #expect(try await store.read() == credential)
        #expect(await runner.requests.count == 1)
    }

    @Test("a login the tool prints as hex, because of a line break or an accent, is read whole")
    func decodesHexOutput() async throws {
        let login = Data("{\n\"claudeAiOauth\":{\"name\":\"Zo\u{eb}\"}}".utf8)
        let hex = login.map { String(format: "%02x", $0) }.joined() + "\n"
        let runner = RecordingCommandRunner(results: [CommandResult(standardOutput: Data(hex.utf8), exitCode: 0)])

        #expect(try await SecurityCLIClaudeCredentialStore(account: "tester", runner: runner).read() == login)
    }

    @Test("a retry closes the circuit, so the login can be read once more")
    func retryClosesCircuit() async throws {
        let runner = RecordingCommandRunner(
            results: [CommandResult(standardOutput: credential, exitCode: 0)],
            errors: [.timedOut]
        )
        let store = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner)

        await #expect(throws: ClaudeSharedCredentialError.timedOut) { _ = try await store.read() }
        await #expect(throws: ClaudeSharedCredentialError.disabled) { _ = try await store.read() }
        await store.retryReads()
        #expect(try await store.read() == credential)
        #expect(await runner.requests.count == 2)
    }

    @Test("a retried read that fails opens the circuit again")
    func failedRetryReopensCircuit() async throws {
        let runner = RecordingCommandRunner(errors: [.timedOut, .timedOut])
        let store = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner)

        await #expect(throws: ClaudeSharedCredentialError.timedOut) { _ = try await store.read() }
        await store.retryReads()
        await #expect(throws: ClaudeSharedCredentialError.timedOut) { _ = try await store.read() }
        await #expect(throws: ClaudeSharedCredentialError.disabled) { _ = try await store.read() }
        #expect(await runner.requests.count == 2)
    }

    @Test("a failed check read does not open the circuit")
    func checkReadFailureKeepsStoreOn() async throws {
        let runner = RecordingCommandRunner(
            results: [CommandResult(standardOutput: credential, exitCode: 0)],
            errors: [.timedOut]
        )
        let store = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner)

        await #expect(throws: ClaudeSharedCredentialError.timedOut) { _ = try await store.checkRead() }
        #expect(try await store.read() == credential)
        #expect(await runner.requests.count == 2)
    }

    @Test("a check read honours an open circuit, so it never prompts again")
    func checkReadRespectsOpenCircuit() async throws {
        let runner = RecordingCommandRunner(errors: [.timedOut])
        let store = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner)

        await #expect(throws: ClaudeSharedCredentialError.self) { _ = try await store.read() }
        await #expect(throws: ClaudeSharedCredentialError.disabled) { _ = try await store.checkRead() }
        #expect(await runner.requests.count == 1)
    }

    @Test("a broken pipe reads as unavailable, never as a missing or bad login")
    func brokenPipeIsUnavailable() async {
        let broken = SecurityCLIClaudeCredentialStore(account: "tester", runner: RecordingCommandRunner(errors: [.pipeFailed]))
        await #expect(throws: ClaudeSharedCredentialError.unavailable) { _ = try await broken.checkRead() }
    }

    @Test("a failure pauses the store for 5 minutes, then doubles the pause up to 1 hour")
    func failurePausesWithBackoff() async throws {
        let clock = KeychainClock()
        let runner = RecordingCommandRunner(
            results: Array(repeating: CommandResult(standardOutput: credential, exitCode: 0), count: 2),
            errors: Array(repeating: .timedOut, count: 6)
        )
        let store = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner, now: { clock.now })

        var pause: TimeInterval = 300
        for attempt in 1...6 {
            await #expect(throws: ClaudeSharedCredentialError.timedOut) { _ = try await store.read() }
            clock.advance(pause - 1)
            // Still paused: answers off without asking the Keychain.
            await #expect(throws: ClaudeSharedCredentialError.disabled) { _ = try await store.read() }
            #expect(await runner.requests.count == attempt)
            clock.advance(1)
            pause = min(pause * 2, 3_600)
        }
        #expect(try await store.read() == credential)
        // A success clears the backoff: the next failure pauses for 5 minutes again.
        await runner.fail(.timedOut)
        await #expect(throws: ClaudeSharedCredentialError.timedOut) { _ = try await store.read() }
        clock.advance(300)
        #expect(try await store.read() == credential)
    }

    /// Signed out: the item is gone, or it is there and empty. A new sign-in shows on the next read.
    /// `read` and `checkRead` each get their own store, or one could clear the backoff for both.
    @Test(
        "a missing or empty item is an answer, not a failure: it never pauses the store and clears the backoff",
        arguments: [
            (CommandResult(standardOutput: Data(), exitCode: 44), ClaudeSharedCredentialError.notFound),
            (CommandResult(standardOutput: Data([0x0A]), exitCode: 0), .invalidCredential),
        ],
        [true, false]
    )
    func signedOutAnswerDoesNotPause(
        _ answer: (result: CommandResult, error: ClaudeSharedCredentialError),
        isCheck: Bool
    ) async throws {
        let clock = KeychainClock()
        let runner = RecordingCommandRunner(
            results: [answer.result, answer.result, CommandResult(standardOutput: credential, exitCode: 0)],
            errors: [.timedOut]
        )
        let store = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner, now: { clock.now })
        await #expect(throws: ClaudeSharedCredentialError.timedOut) { _ = try await store.read() }
        clock.advance(300)

        for _ in 1...2 {
            await #expect(throws: answer.error) { _ = try await isCheck ? store.checkRead() : store.read() }
        }
        // The next failure pauses for 5 minutes again, not 10.
        await runner.fail(.timedOut)
        await #expect(throws: ClaudeSharedCredentialError.timedOut) { _ = try await store.read() }
        clock.advance(300)
        #expect(try await store.read() == credential)
        #expect(await runner.requests.count == 5)
    }

    @Test("any other exit code is a failure and pauses the store")
    func otherExitCodesPause() async throws {
        let runner = RecordingCommandRunner(results: [CommandResult(standardOutput: Data(), exitCode: 36)])
        let store = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner)

        await #expect(throws: ClaudeSharedCredentialError.unavailable) { _ = try await store.read() }
        await #expect(throws: ClaudeSharedCredentialError.disabled) { _ = try await store.read() }
        #expect(await runner.requests.count == 1)
    }

    @Test("a failed write pauses the store and a later good write clears the backoff")
    func failedWritePauses() async throws {
        let clock = KeychainClock()
        let runner = RecordingCommandRunner(
            results: Array(repeating: CommandResult(standardOutput: Data(), exitCode: 0), count: 2),
            errors: [.timedOut]
        )
        let store = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner, now: { clock.now })

        await #expect(throws: ClaudeSharedCredentialError.timedOut) { try await store.write(Data("x".utf8)) }
        await #expect(throws: ClaudeSharedCredentialError.disabled) { try await store.write(Data("x".utf8)) }
        clock.advance(300)
        try await store.write(Data("x".utf8))
        // The next failure pauses for 5 minutes again, not 10.
        await runner.fail(.timedOut)
        await #expect(throws: ClaudeSharedCredentialError.timedOut) { try await store.write(Data("x".utf8)) }
        clock.advance(300)
        try await store.write(Data("x".utf8))
        #expect(await runner.requests.count == 4)
    }
}

actor RecordingCommandRunner: SecureCommandRunning {
    private var results: [CommandResult]
    private var errors: [CommandRunnerError]
    private(set) var requests: [CommandRequest] = []

    init(results: [CommandResult] = [], errors: [CommandRunnerError] = []) {
        self.results = results
        self.errors = errors
    }

    func fail(_ error: CommandRunnerError) {
        errors.append(error)
    }

    func run(_ request: CommandRequest) throws -> CommandResult {
        requests.append(request)
        if !errors.isEmpty { throw errors.removeFirst() }
        return results.removeFirst()
    }
}

/// A fake `security` for `SecurityCLIClaudeCredentialStore`: one item, read with
/// `find-generic-password` and written with `add-generic-password -X <hex>`.
actor FakeKeychainRunner: SecureCommandRunning {
    /// What one read answers instead of the item.
    enum Fault: Sendable { case timesOut, missing, empty }

    /// nil while there is no item; empty while it is there without a value.
    private(set) var item: Data?
    private(set) var writeCount = 0
    private var faultAfterWrite: Fault?
    private var nextReadFault: Fault?
    private var readsBeforeFault = 0

    init(item: Data?) { self.item = item }

    /// Changes the item as another program would, without counting as Burn's write.
    func replace(_ item: Data?) { self.item = item }

    /// The next read fails, or the one after `reads` more.
    func failNextRead(_ fault: Fault, after reads: Int = 0) { (nextReadFault, readsBeforeFault) = (fault, reads) }

    /// The first read after the next write fails, as a switch's check of what it just wrote.
    func failReadAfterNextWrite(_ fault: Fault) { faultAfterWrite = fault }

    func run(_ request: CommandRequest) throws -> CommandResult {
        // `security -i` reads `add-generic-password ... -X <hex>` and a newline.
        let words = request.arguments == ["-i"]
            ? String(decoding: request.standardInput ?? Data(), as: UTF8.self).split(whereSeparator: \.isWhitespace).map(String.init)
            : request.arguments
        if words.first == "add-generic-password" {
            writeCount += 1
            item = words.last.flatMap { Data(hex: $0) }
            nextReadFault = faultAfterWrite
            faultAfterWrite = nil
            return CommandResult(standardOutput: Data(), exitCode: 0)
        }
        var fault: Fault?
        if readsBeforeFault > 0 { readsBeforeFault -= 1 } else { (fault, nextReadFault) = (nextReadFault, nil) }
        if fault == .timesOut { throw CommandRunnerError.timedOut }
        // 44 is `security`'s "item not found".
        guard let item, fault != .missing else { return CommandResult(standardOutput: Data(), exitCode: 44) }
        return CommandResult(standardOutput: (fault == .empty ? Data() : item) + Data([0x0A]), exitCode: 0)
    }
}

/// A settable clock for the store's pause; tests advance it by hand.
final class KeychainClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)

    var now: Date { lock.withLock { current } }

    func advance(_ seconds: TimeInterval) {
        lock.withLock { current += seconds }
    }
}

extension Data {
    init?(hex: String) {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var data = Data()
        data.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        self = data
    }
}
