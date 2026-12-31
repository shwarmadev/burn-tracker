import BurnCore
import Foundation
import os
import Testing
@testable import BurnAccounts

/// The rules that keep every Codex account's newest login somewhere: live logins are saved only
/// over older copies, saved logins are used only when they name their account, the live config
/// fails closed, and the live replace takes Codex's own lock.
@Suite("Codex login order")
struct CodexLoginOrderTests {
    @Test("newer means a later access-token issue time, then a later last_refresh; otherwise unknown",
          arguments: [
              (orderLogin("a", iat: 2), orderLogin("a", iat: 1), true as Bool?),
              (orderLogin("a", iat: 1), orderLogin("a", iat: 2), false),
              (orderLogin("a", iat: 1, refreshed: "2027-01-02T00:00:00Z"), orderLogin("a", iat: 1, refreshed: "2027-01-01T00:00:00Z"), true),
              (orderLogin("a", iat: 1, refreshed: "2027-01-01T00:00:00.364964Z"), orderLogin("a", iat: 1, refreshed: "2027-01-01T00:00:00.964964Z"), false),
              (orderLogin("a", iat: 1, tag: "x"), orderLogin("a", iat: 1, tag: "y"), nil),
              (orderLogin("a", iat: 2), orderLogin("b", iat: 1), nil),
              (orderLogin("b", iat: 2), orderLogin("a", iat: 1), nil),
              (orderLogin("a", iat: nil), orderLogin("a", iat: 1), nil),
              // A workspace switch inside Codex leaves the ID token naming the old workspace.
              (orderLogin("a", iat: 2, idTokenAccount: "b"), orderLogin("a", iat: 1), true),
              (orderLogin("a", iat: 2, workspace: "b"), orderLogin("a", iat: 1), nil),
          ])
    func ordering(login: Data, saved: Data, newer: Bool?) {
        #expect(CodexIdentity.isNewer(login, than: saved, accountID: "a") == newer)
    }

    @Test("a live login is saved only over an older copy of the same account")
    func saveLiveLogin() async throws {
        let home = try OrderHome()
        defer { home.remove() }
        #expect(try await home.vault.saveLiveLogin(accountID: "a", login: orderLogin("a", iat: 2)) == .saved)
        #expect(try await home.vault.saveLiveLogin(accountID: "a", login: orderLogin("a", iat: 1)) == .savedIsNewer)
        #expect(try await home.vault.saveLiveLogin(accountID: "a", login: orderLogin("a", iat: 2, tag: "twin")) == .unclear)
        #expect(try await home.vault.saveLiveLogin(accountID: "a", login: orderLogin("b", iat: 9)) == .unclear)
        #expect(try await json(#require(home.vault.load(accountID: "a"))) == json(orderLogin("a", iat: 2)))
        #expect(try await home.vault.saveLiveLogin(accountID: "a", login: orderLogin("a", iat: 3)) == .saved)
        #expect(try await json(#require(home.vault.load(accountID: "a"))) == json(orderLogin("a", iat: 3)))
    }

    @Test("a reauth of one account never saves an expired live login over the other account's renewed copy")
    func reauthKeepsTheOtherAccountsNewerCopy() async throws {
        // B's reauth saved its renewed login, then stopped before replacing the live file.
        let home = try OrderHome(live: orderLogin("b", iat: 1), active: "b")
        defer { home.remove() }
        try await home.vault.save(accountID: "b", credential: orderLogin("b", iat: 2))

        let changed = try await home.authenticator().reauthenticateCodex(
            OrderHome.profileA, runner: SignIn(orderLogin("a", iat: 5)), configurationStore: home.store)

        #expect(!changed)
        #expect(try await json(#require(home.vault.load(accountID: "b"))) == json(orderLogin("b", iat: 2)))
        #expect(try json(home.live()) == json(orderLogin("b", iat: 1)))
        #expect(try await json(#require(home.vault.load(accountID: "a"))) == json(orderLogin("a", iat: 5)))
    }

    @Test("a saved login naming another account is never checked or switched to, and its bytes stay")
    func foreignSavedLoginIsNeverSent() async throws {
        let home = try OrderHome(live: orderLogin("a", iat: 1), active: "a")
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: orderLogin("a", iat: 1))
        try home.plantSlot("b", orderLogin("a", iat: 3))
        let api = OrderAPI()
        let service = home.service(api)

        let accounts = await service.accounts(configuration: try home.store.load(), now: Date())
        #expect(accounts.first { $0.accountID == "b" }?.issue == .credentialUnavailable)
        await #expect(throws: CodexAccountServiceError.credentialUnavailable) {
            try await service.switchCodex(to: OrderHome.profileB, configuration: try home.store.load())
        }

        #expect(await api.homesRead.allSatisfy { $0 == home.codexHome.path })
        #expect(try await json(#require(home.vault.load(accountID: "b"))) == json(orderLogin("a", iat: 3)))
        #expect(try json(home.live()) == json(orderLogin("a", iat: 1)))
    }

    @Test("a live switch is refused unless every config layer has only the plain file line",
          arguments: [
              (#"cli_auth_credentials_store = "file""#, true),
              (#"cli_auth_credentials_store="file"  # Burn"#, true),
              ("model = \"o3\"\n[profiles.x]\nmodel = \"o4\"", true),
              (#""cli_auth_credentials_store" = "keyring""#, false),
              (#"'cli_auth_credentials_store' = "file""#, false),
              (#""cli_auth_credentials_st\u006fre" = "keyring""#, false),
              (#"cli_auth_credentials_store = "keyring""#, false),
              (#"cli_auth_credentials_store = "auto""#, false),
              (#"cli_auth_credentials_store = 'file'"#, false),
              ("[x]\ncli_auth_credentials_store = \"file\"", false),
              (#"x = { cli_auth_credentials_store = "keyring" }"#, false),
              (#"cli_auth_credentials_store = "file" = 1"#, false),
              // A comment sets nothing. A `#` inside a value starts none.
              (#"# cli_auth_credentials_store = "keyring""#, true),
              ("[x]\n  # cli_auth_credentials_store = \"file\"", true),
              ("# note\ncli_auth_credentials_store = \"keyring\"", false),
              (##"x = { a = "#", cli_auth_credentials_store = "keyring" }"##, false),
          ])
    func configText(text: String, allowed: Bool) {
        #expect(CodexLoginStore.allowsFile(text) == allowed)
    }

    @Test("system, managed, profile and managed-preference configs are checked too")
    func everyLayer() throws {
        let home = try OrderHome()
        defer { home.remove() }
        let system = home.root.appending(path: "etc", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: system, withIntermediateDirectories: true)
        let keyring = Data(#"cli_auth_credentials_store = "keyring""#.utf8)
        func usesFile(_ managed: String? = nil) -> Bool {
            CodexLoginStore.usesFile(home: home.codexHome, systemFolder: system, managedConfig: { managed.map { [$0] } ?? [] })
        }

        #expect(usesFile())
        #expect(!usesFile(keyring.base64EncodedString()))
        #expect(!usesFile("not base64!"))
        #expect(usesFile(Data(#"cli_auth_credentials_store = "file""#.utf8).base64EncodedString()))
        for file in [system.appending(path: "config.toml"), system.appending(path: "managed_config.toml"),
                     system.appending(path: "requirements.toml"),
                     home.codexHome.appending(path: "work.config.toml")] {
            try keyring.write(to: file)
            #expect(!usesFile(), "\(file.lastPathComponent)")
            try FileManager.default.removeItem(at: file)
        }
        let unreadable = home.codexHome.appending(path: "config.toml")
        try Data([0xFF, 0xFE]).write(to: unreadable)
        #expect(!usesFile())
    }

    @Test("Burn waits for Codex's login lock and refuses when another process keeps it",
          arguments: ["auth.lock", "auth.json.lock"])
    func lockHeldElsewhere(file: String) async throws {
        let home = try OrderHome()
        defer { home.remove() }
        let holder = try LockHolder(home.codexHome.appending(path: file))
        defer { holder.stop() }

        #expect(throws: CodexAccountServiceError.liveLoginBusy) {
            try CodexAuthLock.withLock(home: home.codexHome, timeout: .milliseconds(200)) { Issue.record("ran") }
        }
        holder.stop()
        #expect(try CodexAuthLock.withLock(home: home.codexHome, timeout: .seconds(3)) { true })
    }

    @Test("the lock sits beside the resolved auth.json, as Codex takes it")
    func lockFollowsTheLink() async throws {
        let home = try OrderHome(live: orderLogin("a", iat: 1))
        defer { home.remove() }
        let elsewhere = home.root.appending(path: "real", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let live = home.codexHome.appending(path: "auth.json")
        try FileManager.default.moveItem(at: live, to: elsewhere.appending(path: "auth.json"))
        try FileManager.default.createSymbolicLink(at: live, withDestinationURL: elsewhere.appending(path: "auth.json"))
        let holder = try LockHolder(elsewhere.appending(path: "auth.json.lock"))
        defer { holder.stop() }

        #expect(throws: CodexAccountServiceError.liveLoginBusy) {
            try CodexAuthLock.withLock(home: home.codexHome, timeout: .milliseconds(200)) {}
        }
    }

    @Test("a switch while Codex holds its lock changes nothing live")
    func switchWaitsForCodex() async throws {
        let home = try OrderHome(live: orderLogin("a", iat: 1), active: "a")
        defer { home.remove() }
        try await home.vault.save(accountID: "b", credential: orderLogin("b", iat: 1))
        // Codex takes its lock only once the switch is about to write.
        let lock = home.codexHome.appending(path: "auth.json.lock"), holder = OSAllocatedUnfairLock<LockHolder?>(initialState: nil)
        defer { holder.withLock { $0?.stop() } }
        let changes = RecordingCredentialChanges(onPrepare: {
            let held = try LockHolder(lock)
            holder.withLock { $0 = held }
        })

        await #expect(throws: CodexAccountServiceError.liveLoginBusy) {
            try await home.service(OrderAPI(), credentialChanges: changes)
                .switchCodex(to: OrderHome.profileB, configuration: try home.store.load())
        }
        #expect(await changes.operations == ["prepare", "cancel"])
        #expect(try json(home.live()) == json(orderLogin("a", iat: 1)))
        #expect(try home.store.load().activeCodexAccountID == "a")
    }

    @Test("an active reauth replaces a live login of the same account, whatever its tokens",
          arguments: [60, 40])
    func reauthReplacesASameAccountLiveSignIn(personIat: Int) async throws {
        let home = try OrderHome(live: orderLogin("b", iat: 1), active: "b")
        defer { home.remove() }
        try await home.vault.save(accountID: "b", credential: orderLogin("b", iat: 1))
        let person = orderLogin("b", iat: personIat)
        let livePath = home.codexHome.appending(path: "auth.json")

        let changed = try await home.authenticator().reauthenticateCodex(
            OrderHome.profileB, runner: SignIn(orderLogin("b", iat: 50), during: { try person.write(to: livePath) }),
            configurationStore: home.store)

        #expect(changed)
        #expect(try json(home.live()) == json(orderLogin("b", iat: 50)))
        #expect(try await json(#require(home.vault.load(accountID: "b"))) == json(orderLogin("b", iat: 50)))
    }

    @Test("a link in place of another account's saved login stops the switch, and is no reason to sign in to that account")
    func linkedSlotIsNotCalledDamaged() async throws {
        let live = orderLogin("b", iat: 2), home = try OrderHome(live: live, active: "b", profiles: ["a", "b", "c"])
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: orderLogin("a", iat: 1))
        let elsewhere = home.root.appending(path: "elsewhere.json")
        try Data("{}".utf8).write(to: elsewhere)
        try FileManager.default.createSymbolicLink(at: home.root.appending(path: "vault/c.json"), withDestinationURL: elsewhere)
        let service = home.service(OrderAPI()), configuration = try home.store.load()

        await #expect(throws: CodexAccountServiceError.otherLoginUnreadable(accountID: "c", damaged: false)) {
            try await service.switchCodex(to: OrderHome.profileA, configuration: configuration)
        }
        #expect(await service.accounts(configuration: configuration, now: Date()).filter(\.needsSignIn).isEmpty)
        #expect(try home.live() == live)
    }

    @Test("a switch to the account in use signs Codex back in when it was signed out", arguments: [true, false])
    func switchSignsBackIn(fileLeft: Bool) async throws {
        let home = try OrderHome(live: fileLeft ? Data(#"{"auth_mode":null,"tokens":null}"#.utf8) : nil, active: "a")
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: orderLogin("a", iat: 1))
        // The settings a switch was decided on say B is in use: the poll saw it live and could not save that.
        var decided = try home.store.load()
        decided.activeCodexAccountID = "b"
        try await home.vault.save(accountID: "b", credential: orderLogin("b", iat: 1))

        try await home.service(OrderAPI()).switchCodex(to: OrderHome.profileB, configuration: decided)

        #expect(try json(home.live())["tokens"] as? NSDictionary == json(orderLogin("b", iat: 1))["tokens"] as? NSDictionary)
        #expect(try home.store.load().activeCodexAccountID == "b")
    }

    @Test("a reauth of the account Codex runs as goes live, also when the settings still name another")
    func reauthFollowsTheLiveLogin() async throws {
        let home = try OrderHome(live: orderLogin("b", iat: 1), active: "a")
        defer { home.remove() }

        let changed = try await home.authenticator().reauthenticateCodex(
            OrderHome.profileB, runner: SignIn(orderLogin("b", iat: 50)), configurationStore: home.store)

        #expect(changed)
        #expect(try json(home.live()) == json(orderLogin("b", iat: 50)))
    }

    @Test("a reauth replaces a live file that holds Burn's copy, however it is formatted")
    func reauthReplacesBurnsCopyReformatted() async throws {
        let saved = orderLogin("b", iat: 1)
        let object = try #require(try JSONSerialization.jsonObject(with: saved) as? [String: Any])
        let reformatted = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        #expect(reformatted != saved)
        let home = try OrderHome(live: reformatted, active: "b")
        defer { home.remove() }
        try await home.vault.save(accountID: "b", credential: saved)

        let changed = try await home.authenticator().reauthenticateCodex(
            OrderHome.profileB, runner: SignIn(orderLogin("b", iat: 50)), configurationStore: home.store)

        #expect(changed)
        #expect(try json(home.live()) == json(orderLogin("b", iat: 50)))
    }

    @Test("a reformatted live login with no iat is the same login: saved, and the poll stays fresh")
    func reformattedLoginWithoutIat() async throws {
        let saved = orderLogin("a", iat: nil)
        let object = try #require(try JSONSerialization.jsonObject(with: saved) as? [String: Any])
        let reformatted = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        let home = try OrderHome(live: reformatted, active: "a")
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: saved)
        try await home.vault.save(accountID: "b", credential: orderLogin("b", iat: 1))

        #expect(try await home.vault.saveLiveLogin(accountID: "a", login: reformatted) == .saved)
        let accounts = await home.service(OrderAPI()).accounts(configuration: try home.store.load(), now: Date())
        #expect(accounts.allSatisfy { $0.issue == nil })
    }

    @Test("every request needs the access token and account_id to name the account: usage, switch and reset")
    func strictIdentityForEveryRequest() async throws {
        // The access token names the account, account_id another: neither saved nor sent.
        let home = try OrderHome(live: orderLogin("a", iat: 2, workspace: "b"), active: "a")
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: orderLogin("a", iat: 1))
        try home.plantSlot("b", orderLogin("b", iat: 1, workspace: "a"))
        let api = OrderAPI()
        let service = home.service(api)
        let configuration = try home.store.load()

        let accounts = await service.accounts(configuration: configuration, now: Date())
        #expect(accounts.first { $0.accountID == "a" }?.issue == .identityMismatch)
        #expect(accounts.first { $0.accountID == "b" }?.issue == .credentialUnavailable)
        // The outgoing login isn't strictly A's: nothing is saved and there is no switch.
        // `identityMismatch` here would write the healthy target off.
        await #expect(throws: CodexAccountServiceError.liveLoginNotSaved) {
            try await service.switchCodex(to: OrderHome.profileB, configuration: configuration)
        }
        #expect(await api.homesRead.isEmpty)
        #expect(try await json(#require(home.vault.load(accountID: "a"))) == json(orderLogin("a", iat: 1)))
        #expect(try json(home.live()) == json(orderLogin("a", iat: 2, workspace: "b")))
    }

    @Test("a login Codex switched workspace on is the new workspace's, whatever its ID token says")
    func workspaceSwitchedLoginIsHealthy() async throws {
        // As Codex 0.180 writes it: access token and account_id name workspace b, the ID token still a.
        let switched = orderLogin("b", iat: 2, idTokenAccount: "a", exp: 4_000_000_000)
        let home = try OrderHome(live: switched, active: "b")
        defer { home.remove() }
        try await home.vault.save(accountID: "b", credential: orderLogin("b", iat: 1, idTokenAccount: "a"))
        let service = home.service(OrderAPI())
        let configuration = try home.store.load()

        let accounts = await service.accounts(configuration: configuration, now: Date())
        #expect(accounts.first { $0.accountID == "b" }?.issue == nil)
        #expect(try await home.vault.load(accountID: "b") == switched)

        try await home.vault.save(accountID: "a", credential: orderLogin("a", iat: 1))
        try await service.switchCodex(to: OrderHome.profileA, configuration: configuration)
        #expect(try json(home.live()) == json(orderLogin("a", iat: 1)))
        #expect(try await home.vault.load(accountID: "b") == switched)
    }

    @Test("a slot holds only its account's own login; the live file keeps other accounts across a switch")
    func slotHoldsOnlyItsOwnLogin() async throws {
        let live = codexDocument(orderLogin("a", iat: 1), others: [orderLogin("b", iat: 1), orderLogin("x", iat: 1)])
        let home = try OrderHome(live: live, active: "a")
        defer { home.remove() }
        try await home.vault.save(accountID: "b", credential: orderLogin("b", iat: 2))

        #expect(try await home.vault.saveLiveLogin(accountID: "a", login: live) == .saved)
        #expect(try await json(#require(home.vault.load(accountID: "a"))) == json(orderLogin("a", iat: 1)))

        // B's entry is the target's: dropped. X isn't enrolled: it stays live.
        try await home.service(OrderAPI()).switchCodex(to: OrderHome.profileB, configuration: try home.store.load())
        #expect(try json(home.live()) == json(codexDocument(orderLogin("b", iat: 2), others: [orderLogin("x", iat: 1)])))
    }
    @Test("a switch over a newer saved copy of the outgoing account goes on, the live file's other accounts kept")
    func switchOverNewerSavedCopy() async throws {
        let live = codexDocument(orderLogin("a", iat: 1), others: [orderLogin("x", iat: 1)])
        let home = try OrderHome(live: live, active: "a")
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: orderLogin("a", iat: 2))
        try await home.vault.save(accountID: "b", credential: orderLogin("b", iat: 2))

        try await home.service(OrderAPI()).switchCodex(to: OrderHome.profileB, configuration: try home.store.load())

        #expect(try json(home.live()) == json(codexDocument(orderLogin("b", iat: 2), others: [orderLogin("x", iat: 1)])))
        #expect(try await json(#require(home.vault.load(accountID: "a"))) == json(orderLogin("a", iat: 2)))
    }
    @Test("a reauth never replaces a live login of another account, even when the slot held a copy of it")
    func reauthNeedsTheLiveLoginToBeThisAccounts() async throws {
        // C is not enrolled; B's slot holds a copy of C's live login (an old mix-up).
        let home = try OrderHome(live: orderLogin("c", iat: 1), active: "b")
        defer { home.remove() }
        try home.plantSlot("b", orderLogin("c", iat: 1))

        let changed = try await home.authenticator().reauthenticateCodex(
            OrderHome.profileB, runner: SignIn(orderLogin("b", iat: 5)), configurationStore: home.store)

        #expect(!changed)
        #expect(try json(home.live()) == json(orderLogin("c", iat: 1)))
        #expect(try await json(#require(home.vault.load(accountID: "b"))) == json(orderLogin("b", iat: 5)))
    }

    @Test("a standby account's reauth never touches the live file, even if the account goes live during the sign-in")
    func standbyReauthNeverGoesLive() async throws {
        let home = try OrderHome(live: orderLogin("a", iat: 1), active: "a")
        defer { home.remove() }
        try await home.vault.save(accountID: "b", credential: orderLogin("b", iat: 1))
        let store = home.store
        let livePath = home.codexHome.appending(path: "auth.json")
        // Meanwhile a switch makes B live with Burn's own copy of it.
        let runner = SignIn(orderLogin("b", iat: 5)) {
            try orderLogin("b", iat: 1).write(to: livePath)
            try store.update(.init(activeCodexAccountID: "b"))
        }

        let changed = try await home.authenticator().reauthenticateCodex(OrderHome.profileB, runner: runner, configurationStore: store)

        #expect(!changed)
        #expect(try json(home.live()) == json(orderLogin("b", iat: 1)))
        #expect(try await json(#require(home.vault.load(accountID: "b"))) == json(orderLogin("b", iat: 5)))
    }

    @Test("an active reauth replaces only its own login: other accounts in the live file stay, the slot holds only its own")
    func activeReauthKeepsOtherSessions() async throws {
        let live = codexDocument(orderLogin("a", iat: 1), others: [orderLogin("c", iat: 1), orderLogin("a", iat: 0, tag: "old")])
        let home = try OrderHome(live: live, active: "a")
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: live)

        let changed = try await home.authenticator().reauthenticateCodex(
            OrderHome.profileA, runner: SignIn(orderLogin("a", iat: 5)), configurationStore: home.store)

        #expect(changed)
        #expect(try json(home.live()) == json(codexDocument(orderLogin("a", iat: 5), others: [orderLogin("c", iat: 1)])))
        #expect(try await json(#require(home.vault.load(accountID: "a"))) == json(orderLogin("a", iat: 5)))
    }

    @Test("a switch stops when Codex moved to another enrolled account since it was decided; that account is recorded")
    func switchStopsWhenTheLiveAccountMoved() async throws {
        let home = try OrderHome(live: orderLogin("c", iat: 2), active: "a", profiles: ["a", "b", "c"])
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: orderLogin("a", iat: 1))
        try await home.vault.save(accountID: "b", credential: orderLogin("b", iat: 1))
        let api = OrderAPI()

        await #expect(throws: CodexAccountServiceError.liveLoginChanged) {
            try await home.service(api).switchCodex(to: OrderHome.profileB, configuration: try home.store.load())
        }
        #expect(try json(home.live()) == json(orderLogin("c", iat: 2)))
        #expect(try home.store.load().activeCodexAccountID == "c")
        #expect(try await json(#require(home.vault.load(accountID: "c"))) == json(orderLogin("c", iat: 2)))
        #expect(try await json(#require(home.vault.load(accountID: "a"))) == json(orderLogin("a", iat: 1)))
        #expect(await api.homesRead.isEmpty)
    }

    @Test("an active reauth retried after a crash between its slot save and its live write renews the live login")
    func reauthRetryAfterCrashGoesLive() async throws {
        // The crash left A2 saved and the expired A1 live.
        let home = try OrderHome(live: orderLogin("a", iat: 1), active: "a")
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: orderLogin("a", iat: 2))

        let changed = try await home.authenticator().reauthenticateCodex(
            OrderHome.profileA, runner: SignIn(orderLogin("a", iat: 3)), configurationStore: home.store)

        #expect(changed)
        #expect(try json(home.live()) == json(orderLogin("a", iat: 3)))
        #expect(try await json(#require(home.vault.load(accountID: "a"))) == json(orderLogin("a", iat: 3)))
    }

    @Test("enrolling an account again saves only its own login")
    func enrolAgainSavesOnlyItsOwnLogin() async throws {
        let home = try OrderHome()
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: orderLogin("a", iat: 1))

        _ = try await home.authenticator().enrollCodex(runner: SignIn(codexDocument(orderLogin("a", iat: 5), others: [orderLogin("c", iat: 1)])))

        #expect(try await json(#require(home.vault.load(accountID: "a"))) == json(orderLogin("a", iat: 5)))
    }
    @Test("a standby reauth saves only its own login, whatever the slot holds when it ends")
    func reauthSavesOnlyItsOwnLogin() async throws {
        let home = try OrderHome(live: orderLogin("a", iat: 1), active: "a")
        defer { home.remove() }
        try await home.vault.save(accountID: "b", credential: orderLogin("b", iat: 1))
        let renewed = codexDocument(orderLogin("b", iat: 2), others: [orderLogin("c", iat: 1)])
        let runner = SignIn(orderLogin("b", iat: 5)) { [home] in try home.plantSlot("b", renewed) }

        _ = try await home.authenticator().reauthenticateCodex(OrderHome.profileB, runner: runner, configurationStore: home.store)

        #expect(try await json(#require(home.vault.load(accountID: "b"))) == json(orderLogin("b", iat: 5)))
    }
    @Test("no slot write takes a login that isn't strictly its account's")
    func everySlotWriteIsStrict() async throws {
        let home = try OrderHome()
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: orderLogin("a", iat: 1))
        for login in [orderLogin("b", iat: 2), orderLogin("a", iat: 2, workspace: "b"), Data(#"{"tokens":{"access_token":"x"}}"#.utf8)] {
            await #expect(throws: CredentialVaultError.identityMismatch) { try await home.vault.save(accountID: "a", credential: login) }
            await #expect(throws: CredentialVaultError.identityMismatch) {
                _ = try await home.vault.replace(accountID: "a") { _ in login }
            }
            #expect(try await home.vault.saveLiveLogin(accountID: "a", login: login) == .unclear)
        }
        #expect(try await json(#require(home.vault.load(accountID: "a"))) == json(orderLogin("a", iat: 1)))
    }

    @Test("a check that rotates a standby login into another account's is refused and kept in its check folder")
    func foreignRotationStaysInItsCheckFolder() async throws {
        let home = try OrderHome(live: orderLogin("a", iat: 1), active: "a")
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: orderLogin("a", iat: 1))
        try await home.vault.save(accountID: "b", credential: orderLogin("b", iat: 1))

        _ = await home.service(RenewingAPI(base: home.codexHome, renewed: orderLogin("c", iat: 9)))
            .accounts(configuration: try home.store.load(), now: Date())

        #expect(try await json(#require(home.vault.load(accountID: "b"))) == json(orderLogin("b", iat: 1)))
        let checks = home.root.appending(path: "checks", directoryHint: .isDirectory)
        let kept = try FileManager.default.contentsOfDirectory(at: checks, includingPropertiesForKeys: nil)
        #expect(try kept.map { try Data(contentsOf: $0.appending(path: "auth.json")) } == [orderLogin("c", iat: 9)])
    }

    @Test("no standby check runs on a login whose refresh token the live file or another slot holds; usage shows unknown")
    func sharedRefreshTokenIsNeverRenewed() async throws {
        // After a workspace switch inside Codex, A's slot and live B hold one refresh token.
        let live = withRefresh(orderLogin("b", iat: 2), "shared")
        let home = try OrderHome(live: live, active: "b", profiles: ["a", "b", "c", "d"])
        defer { home.remove() }
        try await home.vault.save(accountID: "b", credential: live)
        try await home.vault.save(accountID: "a", credential: withRefresh(orderLogin("a", iat: 1), "shared"))
        // C and D share one between their slots.
        try await home.vault.save(accountID: "c", credential: withRefresh(orderLogin("c", iat: 1), "pair"))
        try await home.vault.save(accountID: "d", credential: withRefresh(orderLogin("d", iat: 1), "pair"))
        let api = OrderAPI()

        let accounts = await home.service(api).accounts(configuration: try home.store.load(), now: Date())

        for id in ["a", "c", "d"] {
            #expect(accounts.first { $0.accountID == id }?.issue == .unknown)
            #expect(accounts.first { $0.accountID == id }?.checkSkipped == .sharedLogin)
        }
        #expect(accounts.first { $0.accountID == "b" }?.issue == nil)
        #expect(await api.homesRead == [home.codexHome.path])
        #expect(try home.live() == live)
    }

    @Test("no standby check while another account's saved login can't be read: it may hold the same refresh token")
    func unreadableSlotStopsTheCheck() async throws {
        let home = try OrderHome(live: orderLogin("b", iat: 2), active: "b", profiles: ["a", "b", "c", "d"])
        defer { home.remove() }
        for id in ["a", "c"] { try await home.vault.save(accountID: id, credential: orderLogin(id, iat: 1)) }
        try home.plantSlot("d", Data("not a login".utf8))
        let slot = home.root.appending(path: "vault/c.json")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: slot.path)
        let api = OrderAPI(), service = home.service(api), configuration = try home.store.load()

        let refused = await service.accounts(configuration: configuration, now: Date())
        #expect(refused.first { $0.accountID == "a" }?.checkSkipped == .sharedLogin)
        #expect(await api.homesRead == [home.codexHome.path])
        // Only a sign-in brings back C, or D, whose file holds no login at all.
        #expect(refused.filter(\.needsSignIn).map(\.accountID) == ["c", "d"])
        await #expect(throws: CodexAccountServiceError.otherLoginUnreadable(accountID: "c", damaged: true)) {
            try await service.switchCodex(to: OrderHome.profileA, configuration: configuration)
        }
        #expect(try home.live() == orderLogin("b", iat: 2))

        // It does: the damaged file is moved aside and A is checked again.
        try await home.vault.save(accountID: "c", credential: orderLogin("c", iat: 3))
        let checked = await service.accounts(configuration: configuration, now: Date())
        #expect(checked.filter { $0.freshness == .fresh }.map(\.accountID) == ["a", "b", "c"])
    }

    @Test("a folder of saved logins that can't be opened is no reason to sign in: nothing could be saved there")
    func closedFolderAsksForNoSignIn() async throws {
        let live = orderLogin("b", iat: 2), home = try OrderHome(live: live, active: "b", profiles: ["a", "b"])
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: orderLogin("a", iat: 1))
        let folder = home.root.appending(path: "vault")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }

        let accounts = await home.service(OrderAPI()).accounts(configuration: try home.store.load(), now: Date())

        #expect(accounts.first { $0.accountID == "a" }?.issue == .unknown)
        #expect(accounts.filter(\.needsSignIn).isEmpty)
    }

    @Test("the account in use is still read while its saved copy is damaged: the copy is moved aside, whole, and saved anew", arguments: [true, false])
    func damagedCopyOfTheActiveAccount(canBeRead: Bool) async throws {
        let live = orderLogin("b", iat: 2), damaged = Data("not a login".utf8)
        let home = try OrderHome(live: live, active: "b")
        defer { home.remove() }
        try home.plantSlot("b", damaged)
        let folder = home.root.appending(path: "vault"), slot = folder.appending(path: "b.json"), before = try Data(contentsOf: slot)
        if !canBeRead { try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: slot.path) }

        let accounts = await home.service(OrderAPI()).accounts(configuration: try home.store.load(), now: Date())

        #expect(accounts.first { $0.accountID == "b" }?.freshness == .fresh)
        #expect(try await home.vault.load(accountID: "b") == live)
        let kept = try FileManager.default.contentsOfDirectory(at: folder.appending(path: "set-aside"), includingPropertiesForKeys: nil)
        let file = try #require(kept.first)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try kept.count == 1 && Data(contentsOf: file) == before)
    }

    @Test("the accounts a poll began with are compared, also when the settings can't be read any more")
    func unreadableSettingsHideNoSharedLogin() async throws {
        let home = try OrderHome(live: orderLogin("b", iat: 2), active: "b", profiles: ["b", "c", "d"])
        defer { home.remove() }
        for id in ["c", "d"] {
            try await home.vault.save(accountID: id, credential: withRefresh(orderLogin(id, iat: 1), "pair"))
        }
        let configuration = try home.store.load(), api = OrderAPI()
        try Data("{".utf8).write(to: home.root.appending(path: "config.json"))

        let accounts = await home.service(api).accounts(configuration: configuration, now: Date())
        #expect(accounts.filter { $0.checkSkipped == .sharedLogin }.map(\.accountID) == ["c", "d"])
        #expect(await api.homesRead == [home.codexHome.path])
    }

    @Test("an old slot file's other accounts are never used, and are dropped at its next write; other slots stay as they are")
    func oldSlotSessionsAreIgnored() async throws {
        let home = try OrderHome(profiles: ["a", "b"])
        defer { home.remove() }
        let b = orderLogin("b", iat: 2, exp: 100)
        try home.plantSlot("a", codexDocument(orderLogin("a", iat: 1), others: [orderLogin("b", iat: 3, exp: 300)]))
        try home.plantSlot("b", b)

        #expect(try await home.vault.saveLiveLogin(accountID: "a", login: orderLogin("a", iat: 2)) == .saved)

        #expect(try await home.vault.load(accountID: "a") == orderLogin("a", iat: 2))
        #expect(try await home.vault.load(accountID: "b") == b)
    }
    @Test("no standby check when the slot's refresh token is in the live file and its access token has no known expiry, or the live file can't be read")
    func liveOtherSessionTokenIsNeverRenewed() async throws {
        let a = orderLogin("a", iat: 1)
        let home = try OrderHome(live: orderLogin("b", iat: 2), active: "b")
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: a)
        let api = OrderAPI()
        let service = home.service(api)
        // A clear first poll leaves a reading for A.
        _ = await service.accounts(configuration: try home.store.load(), now: Date())
        #expect(await api.homesRead.count == 2)

        // The person moved to B inside Codex, which kept A in other_sessions; then shapes Burn can't read.
        for (live, skipped) in [(codexDocument(orderLogin("b", iat: 2), others: [a]), CodexCheckSkip.sharedLogin),
                                (Data("not json".utf8), .liveFileUnreadable),
                                (Data(#"{"tokens":{"refresh_token":"x"},"other_sessions":"x"}"#.utf8), .liveFileUnreadable),
                                (Data(#"{"tokens":{"refresh_token":"x"},"other_sessions":[{"tokens":"x"}]}"#.utf8), .liveFileUnreadable)] {
            try live.write(to: home.codexHome.appending(path: "auth.json"))
            let before = await api.homesRead.filter { $0 != home.codexHome.path }.count
            let accounts = await service.accounts(configuration: try home.store.load(), now: Date())
            #expect(await api.homesRead.filter { $0 != home.codexHome.path }.count == before)
            // Its last reading stays, marked old; not a sign-in.
            let standby = try #require(accounts.first { $0.accountID == "a" })
            #expect(standby.issue == .unknown)
            #expect(standby.freshness == .stale)
            #expect(standby.readAt != nil)
            #expect(standby.checkSkipped == skipped)
            #expect(try home.live() == live)
        }
        #expect(try await home.vault.load(accountID: "a") == a)
    }
}
