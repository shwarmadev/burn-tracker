import CryptoKit
import Foundation
import Testing
@testable import BurnAccounts

/// Standby checks run in a scratch home inside Burn's data folder. A login Codex renewed there
/// must survive a crash before it reaches the vault, and nothing else may ever be saved from it.
@Suite("Codex check recovery")
struct CodexCheckRecoveryTests {
    @Test("a login renewed in a check home before a crash is saved at the next start, whatever its issue time says, then removed",
          arguments: [50, 100, 200])
    func recoversRenewalLostToCrash(issuedAt: Int) async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        try await fixture.vault().save(accountID: "target", credential: orderLogin("target", iat: 100))
        let renewed = withRefresh(orderLogin("target", iat: issuedAt), "renewed")
        let home = try fixture.leftover(account: "target", login: renewed)

        _ = await fixture.service(api: FailingCodexAPI()).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(try await fixture.vault().load(accountID: "target") == renewed)
        #expect(!FileManager.default.fileExists(atPath: home.path))
    }

    @Test("a leftover never replaces a login saved after its check began, and stays on disk", arguments: [50, 900])
    func laterSignInWins(issuedAt: Int) async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let saved = orderLogin("target", iat: 100)
        try await fixture.vault().save(accountID: "target", credential: saved)
        let home = try fixture.leftover(account: "target", login: orderLogin("target", iat: issuedAt, tag: "other"),
                                        from: orderLogin("target", iat: 10))

        _ = await fixture.service(api: FailingCodexAPI()).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(try await fixture.vault().load(accountID: "target") == saved)
        #expect(FileManager.default.fileExists(atPath: home.appending(path: "auth.json").path))
    }

    @Test("a leftover identical to the saved login is just removed")
    func identicalLeftoverRemoved() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let saved = orderLogin("target", iat: 100)
        try await fixture.vault().save(accountID: "target", credential: saved)
        let home = try fixture.leftover(account: "target", login: saved)

        _ = await fixture.service(api: FailingCodexAPI()).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(try await fixture.vault().load(accountID: "target") == saved)
        #expect(!FileManager.default.fileExists(atPath: home.path))
    }

    @Test("a leftover holding other accounts is saved without them, and its folder removed")
    func leftoverWithOtherSessions() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        try await fixture.vault().save(accountID: "target", credential: orderLogin("target", iat: 100))
        let renewed = codexDocument(orderLogin("target", iat: 900), others: [orderLogin("other", iat: 1)])
        let home = try fixture.leftover(account: "target", login: renewed)

        _ = await fixture.service(api: FailingCodexAPI()).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(try await fixture.vault().load(accountID: "target") == CodexIdentity.ownLogin(renewed))
        #expect(!FileManager.default.fileExists(atPath: home.path))
    }

    @Test("a leftover naming another account, or an account Burn does not know, is never saved")
    func mismatchedLeftoverKept() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let saved = orderLogin("target", iat: 100)
        try await fixture.vault().save(accountID: "target", credential: saved)
        let wrong = try fixture.leftover(account: "target", login: orderLogin("intruder", iat: 900))
        let unknown = try fixture.leftover(account: "stranger", login: orderLogin("stranger", iat: 900))
        let unreadable = try fixture.leftover(account: "target", login: Data("not json".utf8))
        let mixed = try fixture.leftover(account: "target",
                                         login: orderLogin("intruder", iat: 900, idTokenAccount: "target", workspace: "target"))

        _ = await fixture.service(api: FailingCodexAPI()).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(try await fixture.vault().load(accountID: "target") == saved)
        #expect(try await fixture.vault().load(accountID: "stranger") == nil)
        for home in [wrong, unknown, unreadable, mixed] {
            #expect(FileManager.default.fileExists(atPath: home.appending(path: "auth.json").path))
        }
    }

    @Test("a linked check folder, a linked home and folders Burn did not make are left alone")
    func linksAndStrangersLeftAlone() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let files = FileManager.default
        let outside = fixture.directory.appending(path: "outside", directoryHint: .isDirectory)
        let stranger = outside.appending(path: "usage-watch-poll-\(UUID().uuidString)", directoryHint: .isDirectory)
        try files.createDirectory(at: stranger, withIntermediateDirectories: true)

        // The whole folder is a link.
        try files.createSymbolicLink(at: fixture.checks, withDestinationURL: outside)
        _ = await fixture.service(api: FailingCodexAPI()).accounts(configuration: fixture.configuration, now: fixture.now)
        #expect(files.fileExists(atPath: stranger.path))

        // One home is a link, another folder is not Burn's.
        try files.removeItem(at: fixture.checks)
        let foreign = fixture.checks.appending(path: "usage-watch-poll-backup", directoryHint: .isDirectory)
        try files.createDirectory(at: foreign, withIntermediateDirectories: true)
        let link = fixture.checks.appending(path: "usage-watch-poll-\(UUID().uuidString)")
        try files.createSymbolicLink(at: link, withDestinationURL: outside)
        _ = await fixture.service(api: FailingCodexAPI()).accounts(configuration: fixture.configuration, now: fixture.now)
        #expect(files.fileExists(atPath: stranger.path))
        #expect(files.fileExists(atPath: foreign.path))
        #expect(files.fileExists(atPath: link.path))
    }

    @Test("a renewed login that cannot be read back stays in its check home and is saved at the next start")
    func unreadableRenewalKept() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        try await fixture.vault().save(accountID: "target", credential: orderLogin("target", iat: 100))

        let accounts = await fixture.service(api: RenewingCheckAPI(unreadable: true))
            .accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts[1].freshness != .fresh)
        let home = try #require(fixture.checkHomes().first)
        try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                              ofItemAtPath: fixture.checks.appending(path: "\(home)/auth.json").path)

        _ = await fixture.service(api: FailingCodexAPI()).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(try await fixture.vault().load(accountID: "target") == orderLogin("target", iat: 101))
        #expect(fixture.checkHomes().isEmpty)
    }

    @Test("a reset copy with a blanked refresh token is never saved as a login")
    func blankedResetCopyNeverSaved() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let saved = orderLogin("target", iat: 100)
        try await fixture.vault().save(accountID: "target", credential: saved)
        let blanked = try fixture.leftover(account: "target", login: withRefresh(orderLogin("target", iat: 900), ""))
        let missing = try fixture.leftover(account: "target", login: withRefresh(orderLogin("target", iat: 900), nil))

        _ = await fixture.service(api: FailingCodexAPI()).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(try await fixture.vault().load(accountID: "target") == saved)
        #expect(FileManager.default.fileExists(atPath: blanked.path))
        #expect(FileManager.default.fileExists(atPath: missing.path))
    }

    @Test("a reset's copy is in the private checks folder, never saved, and gone at the next start after a crash")
    func leftoverResetHome() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let stored = orderLogin("target", iat: 100, exp: Int(fixture.now.timeIntervalSince1970) + 86_400)
        try await fixture.vault().save(accountID: "target", credential: stored)
        let api = RecordingCodexAPI(outcome: .reset)

        _ = try? await fixture.service(api: api).consumeCredit(profile: fixture.configuration.codexProfiles[1],
                                                                        requestID: "r") { _, _ in nil }

        let homes = await api.consumeHomes
        let home = try #require(homes.first)
        #expect(homes.count == 1)
        #expect(home.deletingLastPathComponent().standardizedFileURL.path == fixture.checks.standardizedFileURL.path)
        #expect(fixture.checkHomes().isEmpty)

        // The same folder, as a crash leaves it. One that only looks like it stays.
        for folder in [home, fixture.checks.appending(path: "burn-reset-mine")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try withRefresh(stored, "").write(to: folder.appending(path: "auth.json"))
        }
        _ = await fixture.service(api: FailingCodexAPI()).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(fixture.checkHomes() == ["burn-reset-mine"])
        #expect(try await fixture.vault().load(accountID: "target") == stored)
    }

    @Test("a failed vault save keeps the leftover for the next start")
    func failedRecoverySaveKeepsLeftover() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let saved = orderLogin("target", iat: 100)
        try await fixture.vault().save(accountID: "target", credential: saved)
        let home = try fixture.leftover(account: "target", login: orderLogin("target", iat: 200))
        try lock(fixture.vaultDirectory)
        defer { fixture.unlockVault() }

        _ = await fixture.service(api: FailingCodexAPI()).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(try await fixture.vault().load(accountID: "target") == saved)
        #expect(FileManager.default.fileExists(atPath: home.appending(path: "auth.json").path))
    }

    @Test("a normal check that renews the login saves it and leaves nothing behind")
    func normalCheckLeavesNothing() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        try await fixture.vault().save(accountID: "target", credential: orderLogin("target", iat: 100))

        let accounts = await fixture.service(api: RenewingCheckAPI()).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts[1].freshness == .fresh)
        #expect(try await fixture.vault().load(accountID: "target") == orderLogin("target", iat: 101))
        #expect(fixture.checkHomes().isEmpty)
    }

    @Test("a renewed login the vault refuses stays in its check home and is saved at the next start")
    func failedSaveInCheckKeepsRenewal() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        try await fixture.vault().save(accountID: "target", credential: orderLogin("target", iat: 100))

        let accounts = await fixture.service(api: RenewingCheckAPI(lockVault: fixture.vaultDirectory))
            .accounts(configuration: fixture.configuration, now: fixture.now)
        fixture.unlockVault()

        #expect(accounts[1].freshness != .fresh)
        #expect(try await fixture.vault().load(accountID: "target") == orderLogin("target", iat: 100))
        #expect(fixture.checkHomes().count == 1)

        // The next start, holding the lock, saves the kept renewal.
        _ = await fixture.service(api: FailingCodexAPI()).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(try await fixture.vault().load(accountID: "target") == orderLogin("target", iat: 101))
        #expect(fixture.checkHomes().isEmpty)
    }
}

private extension CodexServiceFixture {
    var checks: URL { directory.appending(path: "codex-checks", directoryHint: .isDirectory) }

    func service(api: any CodexAccountAPI) -> CodexAccountService {
        CodexAccountService(vault: vault(), api: api, configurationStore: ConfigurationStore(path: configPath),
                            baseHome: baseHome, cachePath: cachePath, checkHomes: checks, sleepHold: .awake, now: { [now] in now })
    }

    /// A check home as a crash leaves it: where it came from, then the login. `origin` defaults
    /// to the login every test saves first.
    func leftover(account: String, login: Data, from origin: Data = orderLogin("target", iat: 100)) throws -> URL {
        let home = checks.appending(path: "usage-watch-poll-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let digest = SHA256.hash(data: origin).map { String(format: "%02x", $0) }.joined()
        try Data("\(account)\n\(digest)".utf8).write(to: home.appending(path: "origin"))
        try login.write(to: home.appending(path: "auth.json"))
        return home
    }

    func checkHomes() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: checks.path)) ?? []
    }

    func unlockVault() {
        try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: vaultDirectory.path)
    }
}

/// The user immutable flag: loads still work, but the vault's chmod of its folder fails, so its save throws.
private func lock(_ directory: URL) throws {
    try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: directory.path)
}

/// Renews a standby login (access token issued one second later), as Codex does near expiry.
/// With `lockVault`, the vault then refuses writes, as a full disk or bad permissions would.
/// With `unreadable`, the renewed login cannot be read back.
private struct RenewingCheckAPI: CodexAccountAPI {
    var lockVault: URL?
    var unreadable = false

    func read(home: URL) async throws -> CodexReadResult {
        let result = codexAnswer(as: try CodexIdentity.accountID(fromCredential: Data(contentsOf: home.appending(path: "auth.json"))))
        guard result.identity.accountID == "target" else { return result }
        let authPath = home.appending(path: "auth.json")
        try orderLogin("target", iat: 101).write(to: authPath)
        if unreadable {
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: authPath.path)
        }
        if let lockVault {
            try lock(lockVault)
        }
        return result
    }
}
