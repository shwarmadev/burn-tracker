import Foundation
import Testing
@testable import BurnAccounts

/// The live auth.json can change outside Burn at any time (a sign-in to another account), so a
/// switch never saves bytes whose token claims name another account, on either side.
@Suite("Codex switch owner checks")
struct CodexSwitchOwnerTests {
    @Test("a switch never saves live bytes that name another account as the outgoing account")
    func switchRefusesOutgoingLoginOfAnotherAccount() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "active", credential: fixture.activeCredential)
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        // A sign-in outside Burn put another account's login live.
        let other = resetLogin(account: "other", expiresIn: 3_600, from: fixture.now)
        try other.write(to: fixture.baseHome.appending(path: "auth.json"))
        let credentialChanges = RecordingCredentialChanges()
        let service = fixture.service(vault: vault, api: StubCodexAPI(), credentialChanges: credentialChanges)

        // About the login in use, never the target: `identityMismatch` would write the healthy target off.
        await #expect(throws: CodexAccountServiceError.liveLoginNotSaved) {
            try await service.switchCodex(to: fixture.configuration.codexProfiles[1], configuration: fixture.configuration)
        }

        // Refused before anything changed.
        #expect(try await vault.load(accountID: "active") == fixture.activeCredential)
        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == other)
        #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == "active")
        #expect(await credentialChanges.operations.isEmpty)
    }

    @Test("a sign-in to another account during the target check is never saved or overwritten")
    func switchRefusesOutsideSignInDuringTargetCheck() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let other = resetLogin(account: "other", expiresIn: 3_600, from: fixture.now)
        let authPath = fixture.baseHome.appending(path: "auth.json")
        let credentialChanges = RecordingCredentialChanges()
        let service = fixture.service(vault: vault, api: TargetThenSwapAPI(authPath: authPath, replacement: other),
                                      credentialChanges: credentialChanges)

        await #expect(throws: CodexAccountServiceError.liveLoginChanged) {
            try await service.switchCodex(to: fixture.configuration.codexProfiles[1], configuration: fixture.configuration)
        }

        #expect(try await vault.load(accountID: "target") == fixture.targetCredential)
        // Only the bytes secured before the check were saved, never the sign-in.
        #expect(try await vault.load(accountID: "active") == fixture.activeCredential)
        #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == "active")
        #expect(try Data(contentsOf: authPath) == other)
        #expect(await credentialChanges.operations == ["prepare", "cancel"])
    }

    @Test("a target Codex reports as another account is refused, and an outside sign-in meanwhile stays live")
    func switchRefusesTargetThatAnswersAsAnotherAccount() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let other = resetLogin(account: "other", expiresIn: 3_600, from: fixture.now)
        let authPath = fixture.baseHome.appending(path: "auth.json")
        let credentialChanges = RecordingCredentialChanges()
        let api = TargetThenSwapAPI(authPath: authPath, replacement: other, answerAs: "other")
        let service = fixture.service(vault: vault, api: api, credentialChanges: credentialChanges)

        await #expect(throws: CodexAccountServiceError.identityMismatch) {
            try await service.switchCodex(to: fixture.configuration.codexProfiles[1], configuration: fixture.configuration)
        }

        #expect(try await vault.load(accountID: "target") == fixture.targetCredential)
        #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == "active")
        #expect(try Data(contentsOf: authPath) == other)
        #expect(await credentialChanges.operations.isEmpty)
    }

    /// Without an active account the live login was never saved, so a login Burn has no copy of is
    /// never overwritten. Here the live login is stored (or absent), so the check runs, and a
    /// sign-in lands during it.
    @Test("without an active account an outside sign-in during the target check stays live",
          arguments: [true, false])
    func firstSwitchNeverDestroysOutsideSignIn(liveLoginBefore: Bool) async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let configuration = try fixture.withoutActiveAccount()
        let authPath = fixture.baseHome.appending(path: "auth.json")
        let vault = fixture.vault()
        if liveLoginBefore {
            try await vault.save(accountID: "active", credential: fixture.activeCredential)
        } else {
            try FileManager.default.removeItem(at: authPath)
        }
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let other = resetLogin(account: "other", expiresIn: 3_600, from: fixture.now)
        let api = TargetThenSwapAPI(authPath: authPath, replacement: other)
        let service = fixture.service(vault: vault, api: api)

        await #expect(throws: CodexAccountServiceError.liveLoginChanged) {
            try await service.switchCodex(to: configuration.codexProfiles[1], configuration: configuration)
        }

        #expect(try Data(contentsOf: authPath) == other)
        #expect(try await vault.load(accountID: "target") == fixture.targetCredential)
        // A live login naming "active" in every token is recorded as active by the repair.
        #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == (liveLoginBefore ? "active" : nil))
    }
}

extension CodexServiceFixture {
    func service(
        vault: CodexCredentialVault,
        api: any CodexAccountAPI,
        credentialChanges: (any CodexCredentialChangeRecording)? = nil
    ) -> CodexAccountService {
        CodexAccountService(vault: vault, api: api, configurationStore: ConfigurationStore(path: configPath),
            baseHome: baseHome, cachePath: cachePath, credentialChanges: credentialChanges,
            checkHomes: directory.appending(path: "checks", directoryHint: .isDirectory), sleepHold: .awake, now: { [now] in now })
    }
}

/// Replaces the live auth.json with another account's login, as a sign-in outside Burn could,
/// then answers as `answerAs`: "target" when the sign-in lands after Codex read the login, the
/// other account when it lands before.
private struct TargetThenSwapAPI: CodexAccountAPI {
    let authPath: URL
    let replacement: Data
    var answerAs = "target"

    func read(home: URL) async throws -> CodexReadResult {
        try replacement.write(to: authPath)
        return codexAnswer(as: answerAs)
    }
}
