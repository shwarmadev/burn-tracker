import Foundation
import Testing
@testable import BurnAccounts

/// A switch checks the target in a private temporary CODEX_HOME, then writes the live auth.json
/// once, only if it still holds the bytes Burn just secured. There is no rollback: nothing live
/// changes until that one write.
@Suite("Codex switch target check")
struct CodexSwitchTargetCheckTests {
    @Test("the target is checked in a private temporary home that is removed afterwards", arguments: [true, false])
    func targetCheckedInPrivateTemporaryHome(succeeds: Bool) async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let api = HomeRecordingAPI(answerAs: succeeds ? "target" : "somebody-else")
        let service = fixture.service(vault: vault, api: api)

        do {
            try await service.switchCodex(to: fixture.configuration.codexProfiles[1], configuration: fixture.configuration)
            #expect(succeeds)
        } catch {
            #expect(!succeeds)
            #expect(error as? CodexAccountServiceError == .identityMismatch)
        }

        let seen = try #require(await api.seen)
        #expect(seen.home.standardizedFileURL != fixture.baseHome.standardizedFileURL)
        #expect(seen.homeMode == 0o700)
        #expect(seen.loginMode == 0o600)
        #expect(seen.login == fixture.targetCredential)
        // The only place the target's tokens were written for the check is gone.
        #expect(!FileManager.default.fileExists(atPath: seen.home.path))
        let live = try Data(contentsOf: fixture.baseHome.appending(path: "auth.json"))
        #expect(live == (succeeds ? fixture.targetCredential : fixture.activeCredential))
    }

    @Test("a target check that fails leaves the live login, the target's saved login and the configuration alone")
    func failedTargetCheckTouchesNothingLive() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let credentialChanges = RecordingCredentialChanges()
        let service = fixture.service(vault: vault, api: FailingCodexAPI(), credentialChanges: credentialChanges)

        await #expect(throws: CodexAppServerError.timedOut) {
            try await service.switchCodex(to: fixture.configuration.codexProfiles[1], configuration: fixture.configuration)
        }

        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == fixture.activeCredential)
        #expect(try await vault.load(accountID: "active") == fixture.activeCredential)
        #expect(try await vault.load(accountID: "target") == fixture.targetCredential)
        #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == "active")
        #expect(await credentialChanges.operations.isEmpty)
    }

    @Test("a target login Codex rotated during the check is saved and becomes the live login")
    func rotatedTargetIsSavedAndWritten() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let service = fixture.service(vault: vault, api: RotatingCodexAPI())

        try await service.switchCodex(to: fixture.configuration.codexProfiles[1], configuration: fixture.configuration)

        let rotated = RotatingCodexAPI.rotated(fixture.targetCredential)
        #expect(try await vault.load(accountID: "target") == rotated)
        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == rotated)
        #expect(try await vault.load(accountID: "active") == fixture.activeCredential)
    }

    /// Rotation voids the old refresh token, so the rotated copy is the target's only working one.
    /// The temporary home is private, so only Codex wrote it: it is kept even when the check fails.
    @Test("a target login Codex rotated before failing its check is still saved, and nothing live changes")
    func rotatedTargetIsSavedWhenCheckFails() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let service = fixture.service(vault: vault, api: RotateThenAnswerAPI(answerAs: "somebody-else"))

        await #expect(throws: CodexAccountServiceError.identityMismatch) {
            try await service.switchCodex(to: fixture.configuration.codexProfiles[1], configuration: fixture.configuration)
        }

        #expect(try await vault.load(accountID: "target") == RotatingCodexAPI.rotated(fixture.targetCredential))
        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == fixture.activeCredential)
        #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == "active")
    }

    /// The last await before the write. Any change to the live bytes, even one with no readable
    /// owner or the active account's own Codex session refreshing, stops the write.
    @Test("a live login that changes after the outgoing save is never overwritten",
          arguments: [true, false])
    func outsideSignInAfterOutgoingSaveStaysLive(ownerless: Bool) async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let authPath = fixture.baseHome.appending(path: "auth.json")
        let other = ownerless
            ? Data(#"{"tokens":{"access_token":"outside-token"}}"#.utf8)
            : resetLogin(account: "other", expiresIn: 3_600, from: fixture.now)
        let credentialChanges = RecordingCredentialChanges(onPrepare: { try other.write(to: authPath) })
        let service = fixture.service(vault: vault, api: StubCodexAPI(), credentialChanges: credentialChanges)

        await #expect(throws: CodexAccountServiceError.liveLoginChanged) {
            try await service.switchCodex(to: fixture.configuration.codexProfiles[1], configuration: fixture.configuration)
        }

        #expect(try Data(contentsOf: authPath) == other)
        // The outgoing login was secured before the change, and only its bytes.
        #expect(try await vault.load(accountID: "active") == fixture.activeCredential)
        #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == "active")
        #expect(await credentialChanges.operations == ["prepare", "cancel"])
    }

    @Test("a live write that fails leaves the live login and the configuration as they were")
    func failedLiveWriteChangesNothing() async throws {
        let fixture = try CodexServiceFixture()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.baseHome.path)
            fixture.remove()
        }
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        // Codex's lock files already exist, so the locks open; the live folder then refuses new files,
        // so the atomic write can't stage its copy.
        for name in ["auth.lock", "auth.json.lock"] {
            try Data().write(to: fixture.baseHome.appending(path: name))
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: fixture.baseHome.path)
        let credentialChanges = RecordingCredentialChanges()
        let service = fixture.service(vault: vault, api: StubCodexAPI(), credentialChanges: credentialChanges)

        await #expect(throws: (any Error).self) {
            try await service.switchCodex(to: fixture.configuration.codexProfiles[1], configuration: fixture.configuration)
        }

        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == fixture.activeCredential)
        #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == "active")
        #expect(await credentialChanges.operations == ["prepare", "cancel"])
    }

    @Test("without an active account, a live login of an added account is saved and replaced")
    func firstSwitchReplacesStoredLiveLogin() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let configuration = try fixture.withoutActiveAccount()
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let credentialChanges = RecordingCredentialChanges()
        let service = fixture.service(vault: vault, api: StubCodexAPI(), credentialChanges: credentialChanges)

        try await service.switchCodex(to: configuration.codexProfiles[1], configuration: configuration)

        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == fixture.targetCredential)
        #expect(try await vault.load(accountID: "active") == fixture.activeCredential)
        #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == "target")
        #expect(await credentialChanges.operations == ["prepare", "commit"])
    }

    @Test("a target login Codex rotated before its check threw is still saved, and nothing live changes")
    func rotatedTargetIsSavedWhenCheckThrows() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let service = fixture.service(vault: vault, api: RotateThenThrowAPI())

        await #expect(throws: CodexAppServerError.timedOut) {
            try await service.switchCodex(to: fixture.configuration.codexProfiles[1], configuration: fixture.configuration)
        }

        #expect(try await vault.load(accountID: "target") == RotatingCodexAPI.rotated(fixture.targetCredential))
        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == fixture.activeCredential)
        #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == "active")
    }

    @Test("a standby poll that rotates a login and then fails still saves the rotation")
    func standbyPollKeepsRotationAfterFailure() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let service = fixture.service(vault: vault, api: RotateThenThrowAPI())

        let accounts = await service.accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts[1].issue == .timedOut)
        #expect(try await vault.load(accountID: "target") == RotatingCodexAPI.rotated(fixture.targetCredential))
    }

    /// The outgoing save is the first write, so a vault save that fails stops the switch before
    /// Codex runs: Codex never gets the chance to rotate a login Burn couldn't keep.
    @Test("a failed outgoing save stops the switch before Codex checks the target")
    func failedOutgoingSaveStopsBeforeTargetCheck() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        // The vault refuses to write through a link, so the active account's save fails.
        try FileManager.default.createSymbolicLink(
            at: fixture.vaultDirectory.appending(path: "active.json"),
            withDestinationURL: fixture.directory.appending(path: "elsewhere.json"))
        let api = HomeRecordingAPI(answerAs: "target")
        let service = fixture.service(vault: vault, api: api)

        await #expect(throws: CredentialVaultError.unsafePath) {
            try await service.switchCodex(to: fixture.configuration.codexProfiles[1], configuration: fixture.configuration)
        }

        #expect(await api.seen == nil)
        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == fixture.activeCredential)
        #expect(try await vault.load(accountID: "target") == fixture.targetCredential)
    }

    /// The live login names the target, so the target is already live: it is saved as active and
    /// Codex never checks (and renews away) that login.
    @Test("without an active account a live login naming the target only makes the target active")
    func firstSwitchToTheLiveLoginsOwnAccount() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let configuration = try fixture.withoutActiveAccount()
        let authPath = fixture.baseHome.appending(path: "auth.json")
        let target = resetLogin(account: "target", expiresIn: 3_600, from: fixture.now)
        try target.write(to: authPath)
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: target)
        let api = HomeRecordingAPI(answerAs: "target")
        let service = fixture.service(vault: vault, api: api)

        try await service.switchCodex(to: configuration.codexProfiles[1], configuration: configuration)

        #expect(await api.seen == nil)
        #expect(try Data(contentsOf: authPath) == target)
        #expect(try await vault.load(accountID: "target") == target)
        #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == "target")
    }
}

extension CodexServiceFixture {
    /// Rewrites the configuration with the same profiles and no active account.
    func withoutActiveAccount() throws -> BurnConfiguration {
        try Data(
            #"{"codex":{"profiles":[{"account_id":"active","email":"active@example.com","plan":"pro"},{"account_id":"target","email":"target@example.com","plan":"pro"}]}}"#.utf8
        ).write(to: configPath)
        return try ConfigurationStore(path: configPath).load()
    }
}

/// Records the home Codex ran in, its mode, its login's mode and bytes, then answers as `answerAs`.
private actor HomeRecordingAPI: CodexAccountAPI {
    struct Seen {
        let home: URL
        let homeMode: mode_t?
        let loginMode: mode_t?
        let login: Data
    }

    let answerAs: String
    private(set) var seen: Seen?

    init(answerAs: String) {
        self.answerAs = answerAs
    }

    func read(home: URL) async throws -> CodexReadResult {
        let authPath = home.appending(path: "auth.json")
        seen = Seen(home: home, homeMode: permissions(at: home), loginMode: permissions(at: authPath),
                    login: try Data(contentsOf: authPath))
        return codexAnswer(as: answerAs)
    }
}

/// Rotates the login in the home it runs in, then answers as `answerAs`.
private struct RotateThenAnswerAPI: CodexAccountAPI {
    let answerAs: String

    func read(home: URL) async throws -> CodexReadResult {
        let authPath = home.appending(path: "auth.json")
        try RotatingCodexAPI.rotated(try Data(contentsOf: authPath)).write(to: authPath)
        return codexAnswer(as: answerAs)
    }
}

/// Rotates the login in the home it runs in, then times out, as a refresh followed by a failed
/// usage read would.
private struct RotateThenThrowAPI: CodexAccountAPI {
    func read(home: URL) async throws -> CodexReadResult {
        let authPath = home.appending(path: "auth.json")
        try RotatingCodexAPI.rotated(try Data(contentsOf: authPath)).write(to: authPath)
        throw CodexAppServerError.timedOut
    }
}
