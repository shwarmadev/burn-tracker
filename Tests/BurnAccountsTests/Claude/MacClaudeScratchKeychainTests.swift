import Foundation
import Security
import Testing
@testable import BurnAccounts

@Suite("Scratch Claude sign-in item")
struct MacClaudeScratchKeychainTests {
    static let service = "Claude Code-credentials-0a1b2c3d"

    @Test("reads and deletes the item through the security tool, by its own name only, and decodes the hex it may print")
    func usesTheSecurityTool() async throws {
        let runner = RecordingCommandRunner(results: [
            CommandResult(standardOutput: Data("7b22636c6175646541694f61757468223a7b7d7d\n".utf8), exitCode: 0),
            CommandResult(standardOutput: Data(), exitCode: 0),
        ])
        let keychain = MacClaudeScratchKeychain(runner: runner, isLocked: { false })

        #expect(try await keychain.read(service: Self.service) == Data("{\"claudeAiOauth\":{}}".utf8))
        try await keychain.delete(service: Self.service)

        let requests = await runner.requests
        #expect(requests.map(\.executable.path) == ["/usr/bin/security", "/usr/bin/security"])
        #expect(requests.map(\.arguments) == [
            ["find-generic-password", "-s", Self.service, "-w"],
            ["delete-generic-password", "-s", Self.service],
        ])
        #expect(requests.allSatisfy { $0.timeout == 10 })
    }

    @Test("a missing item reads as nil and is already deleted; any other answer is an error")
    func missingAndRefused() async throws {
        let missing = CommandResult(standardOutput: Data(), exitCode: 44)
        let refused = CommandResult(standardOutput: Data(), exitCode: 36)
        let keychain = MacClaudeScratchKeychain(runner: RecordingCommandRunner(results: [missing, missing, refused, refused]), isLocked: { false })

        #expect(try await keychain.read(service: Self.service) == nil)
        try await keychain.delete(service: Self.service)
        await #expect(throws: ClaudeSharedCredentialError.unavailable) { try await keychain.read(service: Self.service) }
        await #expect(throws: ClaudeSharedCredentialError.unavailable) { try await keychain.delete(service: Self.service) }
    }

    @Test("never touches the live login, and asks nothing of a locked Keychain", arguments: [
        ("Claude Code-credentials", false, errSecParam),
        (service, true, errSecInteractionNotAllowed),
    ])
    func refusesLiveOrLocked(service: String, locked: Bool, status: OSStatus) async {
        let runner = RecordingCommandRunner()
        let keychain = MacClaudeScratchKeychain(runner: runner, isLocked: { locked })

        await #expect(throws: KeychainError(status: status)) { try await keychain.read(service: service) }
        await #expect(throws: KeychainError(status: status)) { try await keychain.delete(service: service) }
        #expect(await runner.requests.isEmpty)
    }

    /// On a scratch keychain file this test makes and deletes; the login keychain is never touched.
    @Test("tells a locked keychain from an open one")
    func seesTheLock() throws {
        let path = FileManager.default.temporaryDirectory.appending(path: "burn-\(UUID().uuidString).keychain-db").path
        let password = "isolated-test-password", length = UInt32(password.utf8.count)
        var made: SecKeychain?
        try #require(SecKeychainCreate(path, length, password, false, nil, &made) == errSecSuccess)
        let scratch = try #require(made)
        // Unlocked first, so the delete can never prompt.
        defer {
            SecKeychainUnlock(scratch, length, password, true)
            SecKeychainDelete(scratch)
        }

        #expect(!MacClaudeScratchKeychain.isLocked(scratch))
        try #require(SecKeychainLock(scratch) == errSecSuccess)
        #expect(MacClaudeScratchKeychain.isLocked(scratch))
    }

    /// Makes a throwaway item with fake data the way the CLI does, in the login Keychain. Opt-in:
    /// `BURN_LIVE_KEYCHAIN_TEST=1 swift test --filter MacClaudeScratchKeychainTests`.
    @Test("reads back and deletes a real item made by the security tool",
          .enabled(if: ProcessInfo.processInfo.environment["BURN_LIVE_KEYCHAIN_TEST"] == "1"),
          arguments: ["", "\n"])
    func realItem(lineBreak: String) async throws {
        let service = ClaudeSignIn.keychainService(configDirectory: "/burn-test/" + UUID().uuidString)
        // As long as a real login, so nothing is cut short.
        let login = Data(#"{\#(lineBreak)"claudeAiOauth":{"accessToken":"FAKE-\#(String(repeating: "x", count: 1_500))"}}"#.utf8)
        try await SecurityCLIClaudeCredentialStore(account: "burn-test", service: service).write(login)
        let keychain = MacClaudeScratchKeychain()

        let read = try? await keychain.read(service: service)
        try await keychain.delete(service: service)
        #expect(read == login)
        #expect(try await keychain.read(service: service) == nil)
    }
}
