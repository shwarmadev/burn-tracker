import Foundation
import Testing
@testable import BurnAccounts

/// A switch writes the live auth.json, then saves the active account. A crash between the two
/// leaves the target live while the configuration still names the old account.
@Suite("Codex interrupted switch")
struct CodexInterruptedSwitchTests {
    struct Crash {
        let vault: CodexCredentialVault
        let active: Data
        let target: Data
        /// The target's login as Codex renewed it in the live home after the crash.
        let live: Data
    }

    /// The crash state: the target is live (renewed since, so not its saved bytes), the
    /// configuration still says "active".
    private static func crashedSwitch(_ fixture: CodexServiceFixture) async throws -> Crash {
        let vault = fixture.vault()
        let crash = Crash(vault: vault,
                          active: orderLogin("active", iat: 1),
                          target: orderLogin("target", iat: 1),
                          live: orderLogin("target", iat: 2))
        try await vault.save(accountID: "active", credential: crash.active)
        try await vault.save(accountID: "target", credential: crash.target)
        try crash.live.write(to: fixture.baseHome.appending(path: "auth.json"))
        return crash
    }

    @Test("a poll after the crash saves the live login's account as active and never checks it in a scratch home")
    func pollRepairsTheActiveAccount() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let crash = try await Self.crashedSwitch(fixture)
        let api = OrderAPI()
        let service = fixture.service(vault: crash.vault, api: api)

        let accounts = await service.accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == "target")
        #expect(accounts.map(\.isActive) == [false, true])
        #expect(accounts.allSatisfy { $0.issue == nil })
        // The target ran only in the live home; only the old account ran in a scratch home.
        let homes = await api.homesRead
        #expect(homes.filter { $0 == fixture.baseHome.path }.count == 1)
        #expect(homes.count == 2)
        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == crash.live)
        #expect(try await crash.vault.load(accountID: "target") == crash.live)
        #expect(try await crash.vault.load(accountID: "active") == crash.active)
    }

    @Test("a switch to the account already live after the crash only saves it as active")
    func switchToTheLiveAccountRepairsAndStops() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let crash = try await Self.crashedSwitch(fixture)
        let api = OrderAPI()
        let credentialChanges = RecordingCredentialChanges()
        let service = fixture.service(vault: crash.vault, api: api, credentialChanges: credentialChanges)

        try await service.switchCodex(to: fixture.configuration.codexProfiles[1], configuration: fixture.configuration)

        #expect(await api.homesRead.isEmpty)
        #expect(await credentialChanges.operations.isEmpty)
        #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == "target")
        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == crash.live)
        #expect(try await crash.vault.load(accountID: "active") == crash.active)
    }

    @Test("a switch back after the crash records the real account and stops; the next one secures under it")
    func switchBackSecuresUnderTheRealAccount() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let crash = try await Self.crashedSwitch(fixture)
        let service = fixture.service(vault: crash.vault, api: OrderAPI())

        // Decided while "active" was recorded, but "target" is live: no switch this round.
        await #expect(throws: CodexAccountServiceError.liveLoginChanged) {
            try await service.switchCodex(to: fixture.configuration.codexProfiles[0], configuration: fixture.configuration)
        }
        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == crash.live)
        let repaired = try ConfigurationStore(path: fixture.configPath).load()
        #expect(repaired.activeCodexAccountID == "target")

        try await service.switchCodex(to: fixture.configuration.codexProfiles[0], configuration: repaired)

        #expect(try await crash.vault.load(accountID: "active") == crash.active)
        #expect(try await crash.vault.load(accountID: "target") == crash.live)
        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == crash.active)
        #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == "active")
    }

    @Test("when the repair can't be saved, the live account is still read as the one in use, and no switch secures it as the stale account")
    func anUnsavedRepairStillReadsTheLiveAccount() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let crash = try await Self.crashedSwitch(fixture)
        // The configuration's folder refuses new files, so saving the active account fails. The check folder is there already.
        try FileManager.default.createDirectory(at: fixture.directory.appending(path: "checks"), withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: fixture.directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.directory.path) }
        let api = OrderAPI()
        let service = fixture.service(vault: crash.vault, api: api)

        let accounts = await service.accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == "active")
        #expect(accounts.map(\.isActive) == [false, true])
        #expect(accounts.allSatisfy { $0.issue == nil })
        // The target ran only in the live home; only the old account ran in a scratch home.
        let homes = await api.homesRead
        #expect(homes.filter { $0 == fixture.baseHome.path }.count == 1 && homes.count == 2)
        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == crash.live)
        #expect(try await crash.vault.load(accountID: "target") == crash.live)
        // A switch stops with nothing written, whether it was decided for the stale account or, as an automatic one, for
        // the live one: that one is still not saved as active.
        var decided = fixture.configuration
        for expected in ["active", "target"] {
            decided.activeCodexAccountID = expected
            // Writing the cache made the folder writable again.
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: fixture.directory.path)
            await #expect(throws: (any Error).self) {
                try await service.switchCodex(to: fixture.configuration.codexProfiles[0], configuration: decided)
            }
            #expect(await api.homesRead.count == 2)
            #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == "active")
        }
        #expect(try await crash.vault.load(accountID: "active") == crash.active)
        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == crash.live)
    }

    /// The identity decides, not the bytes.
    @Test("a standby's saved copy holding the live account's bytes never makes that standby active")
    func savedCopyOfAnotherAccountIsNotActive() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let active = resetLogin(account: "active", expiresIn: 3_600, from: fixture.now)
        try active.write(to: fixture.baseHome.appending(path: "auth.json"))
        let vault = fixture.vault()
        try plantCodexSlot(fixture.vaultDirectory, "target", active)
        let service = fixture.service(vault: vault, api: OrderAPI())

        let accounts = await service.accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == "active")
        #expect(accounts.map(\.isActive) == [true, false])
    }

    /// Live Codex runs on its Keychain login, so auth.json is stale: it decides nothing, is never
    /// saved, and a switch is refused because writing it would change nothing.
    @Test("with a keychain-configured live home a switch is refused and the stale auth.json is never used",
          arguments: [#"cli_auth_credentials_store = "keyring""#, #"cli_auth_credentials_store = 'auto' # Keychain"#])
    func keychainLiveHomeRefusesSwitch(setting: String) async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let crash = try await Self.crashedSwitch(fixture)
        try Data("model = \"o3\"\n\(setting)\n[profiles.x]\nmodel = \"o4\"\n".utf8)
            .write(to: fixture.baseHome.appending(path: "config.toml"))
        let api = OrderAPI()
        let credentialChanges = RecordingCredentialChanges()
        let service = fixture.service(vault: crash.vault, api: api, credentialChanges: credentialChanges)

        await #expect(throws: CodexAccountServiceError.liveLoginNotInFile) {
            try await service.switchCodex(to: fixture.configuration.codexProfiles[1], configuration: fixture.configuration)
        }
        #expect(await api.homesRead.isEmpty)
        #expect(await credentialChanges.operations.isEmpty)
        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == crash.live)

        // A poll keeps "active": the stale file names the target, but Codex doesn't use it. Nothing
        // names the account Codex runs as, so the active card is unreadable and asks for no sign-in.
        let accounts = await service.accounts(configuration: fixture.configuration, now: fixture.now)
        #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == "active")
        #expect(accounts[0].issue == .unknown)
        #expect(await service.isLoginUnknown(among: fixture.configuration.codexProfiles))
        #expect(try await crash.vault.load(accountID: "active") == crash.active)
        #expect(try await crash.vault.load(accountID: "target") == crash.target)
    }
}
