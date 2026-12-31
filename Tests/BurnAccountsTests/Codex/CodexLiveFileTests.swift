import Foundation
import Testing
@testable import BurnAccounts

@Suite("Codex's live login file: its lock, its owner and a stop at any point")
struct CodexLiveFileTests {
    @Test("a standby check with no Codex home yet makes it 0700 and runs")
    func standbyCheckWithNoHome() async throws {
        let home = try OrderHome(active: "a")
        defer { home.remove() }
        try FileManager.default.removeItem(at: home.codexHome)
        try await home.vault.save(accountID: "b", credential: orderLogin("b", iat: 1))

        let polled = await home.service(OrderAPI()).accounts(configuration: try home.store.load(), now: Date())

        let standbyB = try #require(polled.first { $0.accountID == "b" })
        #expect(standbyB.issue == nil && standbyB.checkSkipped == nil)
        #expect(permissions(at: home.codexHome) == 0o700)
    }

    @Test("Codex's lock makes a missing home, nested too, and leaves an existing one's mode")
    func lockMakesOnlyAMissingHome() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let custom = root.appending(path: "x/codex", directoryHint: .isDirectory)
        try CodexAuthLock.withLock(home: custom) {}
        #expect(permissions(at: custom) == 0o700)
        let existing = root.appending(path: "existing", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        try CodexAuthLock.withLock(home: existing) {}
        #expect(permissions(at: existing) == 0o755)
    }

    @Test("the repair after a check keeps the live file's newer copy of another account")
    func checkRepairKeepsLiveOtherSessions() async throws {
        let a = codexDocument(orderLogin("a", iat: 1), others: [orderLogin("b", iat: 1)])
        let renewed = codexDocument(orderLogin("a", iat: 5), others: [orderLogin("b", iat: 1)])
        let moved = codexDocument(orderLogin("a", iat: 1), others: [orderLogin("b", iat: 9)])
        let home = try OrderHome(live: orderLogin("c", iat: 2), active: "c", profiles: ["a", "b", "c"])
        defer { home.remove() }
        try plantCodexSlot(home.root.appending(path: "vault"), "a", a)
        let api = RenewingAPI(base: home.codexHome, renewed: renewed, moved: moved)

        _ = await home.service(api).accounts(configuration: try home.store.load(), now: Date())

        #expect(try json(home.live()) == json(codexDocument(orderLogin("a", iat: 5), others: [orderLogin("b", iat: 9)])))
    }

    @Test("the active login: missing or empty is signed out; an API key is another login; unreadable or an unknown shape is its own reason",
          arguments: [(nil as String?, CodexUsageIssue.signedOut, nil as CodexCheckSkip?), ("{}", .signedOut, nil),
                      (#"{"tokens":null}"#, .signedOut, nil),
                      (#"{"OPENAI_API_KEY":"key","tokens":null}"#, .identityMismatch, nil),
                      ("not json", .unknown, .liveFileUnreadable), (#"{"tokens":"x"}"#, .unknown, .liveFileUnreadable)])
    func activeLiveFileReason(live: String?, issue: CodexUsageIssue, skip: CodexCheckSkip?) async throws {
        let home = try OrderHome(live: live.map { Data($0.utf8) }, active: "a")
        defer { home.remove() }

        let accounts = await home.service(OrderAPI()).accounts(configuration: try home.store.load(), now: Date())

        let active = try #require(accounts.first { $0.accountID == "a" })
        #expect(active.issue == issue)
        #expect(active.checkSkipped == skip)
    }

    /// The poll reports no account in use then, and an automatic switch is decided for none.
    @Test("a switch out of a signed-out Codex goes ahead, with or without an active account, and keeps the file's other accounts",
          arguments: [nil, "{}", #"{"tokens":null}"#, #"{"OPENAI_API_KEY":null,"tokens":null}"#], ["a", nil])
    func switchOutOfASignedOutCodex(live: String?, active: String?) async throws {
        let c = orderLogin("c", iat: 1)
        let text = live.map { $0 == "{}" ? $0 : $0.dropLast() + #","other_sessions":[\#(String(decoding: c, as: UTF8.self))]}"# }
        let home = try OrderHome(live: text.map { Data($0.utf8) }, active: active)
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: orderLogin("a", iat: 1))
        try home.plantSlot("b", codexDocument(orderLogin("b", iat: 1), others: [orderLogin("a", iat: 1)]))

        try await home.service(OrderAPI()).switchCodex(to: OrderHome.profileB, configuration: try home.store.load())

        let b = orderLogin("b", iat: 1), keepsOthers = live != nil && live != "{}"
        #expect(try json(home.live()) == json(keepsOthers ? codexDocument(b, others: [c]) : b))
        #expect(try home.store.load().activeCodexAccountID == "b")
        #expect(try await home.vault.load(accountID: "a") == orderLogin("a", iat: 1))
    }

    @Test("a live file without tokens that Burn can't prove empty is never replaced: an API key, or a shape it doesn't know",
          arguments: [(#"{"OPENAI_API_KEY":"key","tokens":null}"#, CodexAccountServiceError.liveLoginNotSaved),
                      (#"{"OPENAI_API_KEY":"key"}"#, .liveLoginNotSaved), (#"{"later_token":"key"}"#, .liveLoginNotSaved),
                      (#"{"tokens":{"access_token":"x"}}"#, .liveLoginNotSaved),
                      (#"{"tokens":"x"}"#, .liveLoginUnreadable),
                      ("not json", .liveLoginUnreadable)], ["a", nil])
    func unprovenLiveFileStays(row: (live: String, error: CodexAccountServiceError), active: String?) async throws {
        let home = try OrderHome(live: Data(row.live.utf8), active: active)
        defer { home.remove() }
        try await home.vault.save(accountID: "b", credential: orderLogin("b", iat: 1))
        // With no active account, A's saved login is one the live file could belong to.
        let saved = active == nil ? orderLogin("a", iat: 5) : nil
        if let saved { try await home.vault.save(accountID: "a", credential: saved) }
        let changes = RecordingCredentialChanges()

        await #expect(throws: row.error) {
            try await home.service(OrderAPI(), credentialChanges: changes)
                .switchCodex(to: OrderHome.profileB, configuration: try home.store.load())
        }

        #expect(await changes.operations.isEmpty)
        #expect(try await home.vault.load(accountID: "a") == saved)
        #expect(try home.live() == Data(row.live.utf8))
        #expect(try home.store.load().activeCodexAccountID == active)
    }

    @Test("a login in use that is no added account's, or can't be told, is unknown",
          arguments: [(nil as Data?, false), (Data("{}".utf8), false), (orderLogin("a", iat: 1), false),
                      (orderLogin("b", iat: 1), false), (orderLogin("c", iat: 1), true),
                      (Data(#"{"OPENAI_API_KEY":"key","tokens":null}"#.utf8), true), (Data("not json".utf8), true)])
    func loginUnknown(row: (live: Data?, unknown: Bool)) async throws {
        let home = try OrderHome(live: row.live)
        defer { home.remove() }

        #expect(await home.service(OrderAPI()).isLoginUnknown(among: try home.store.load().codexProfiles) == row.unknown)
    }

    @Test("the last standby guard holds Codex's lock: while Codex holds it, no check starts")
    func standbyGuardTakesCodexLock() async throws {
        let home = try OrderHome(live: orderLogin("b", iat: 2), active: "b")
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: orderLogin("a", iat: 1))
        let held = try LockHolder(home.codexHome.appending(path: "auth.lock"))
        let api = OrderAPI()

        let accounts = await home.service(api).accounts(configuration: try home.store.load(), now: Date())
        held.stop()

        #expect(await api.homesRead == [home.codexHome.path])
        #expect(accounts.first { $0.accountID == "a" }?.issue == .unknown)
        #expect(accounts.first { $0.accountID == "a" }?.checkSkipped == .codexBusy)
    }

    @Test("a switch to the checked account during its check gets the renewed login live",
          arguments: [true, false])
    func switchDuringCheckGetsTheRenewedLogin(oldToken: Bool) async throws {
        let a = orderLogin("a", iat: 1)
        let renewed = orderLogin("a", iat: 5)
        // Live moves to A mid-check: its old slot login, or a fresh sign-in with its own token.
        let moved = oldToken ? codexDocument(a, others: [orderLogin("b", iat: 2)]) : orderLogin("a", iat: 3)
        let home = try OrderHome(live: orderLogin("b", iat: 2), active: "b")
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: a)
        let api = RenewingAPI(base: home.codexHome, renewed: renewed, moved: moved)

        _ = await home.service(api).accounts(configuration: try home.store.load(), now: Date())

        #expect(try await home.vault.load(accountID: "a") == renewed)
        if oldToken {
            #expect(try json(home.live()) == json(codexDocument(renewed, others: [orderLogin("b", iat: 2)])))
        } else {
            #expect(try home.live() == moved)
        }
    }

    @Test("the lock sidecar is named as Codex names it",
          arguments: [("auth.json", "auth.json.lock"), ("creds", "creds.json.lock"), ("creds.txt", "creds.json.lock"),
                      (".hidden", ".hidden.json.lock"), ("a.b.json", "a.b.json.lock")])
    func sidecarName(target: String, sidecar: String) throws {
        let home = try OrderHome()
        defer { home.remove() }
        let real = home.root.appending(path: "real", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: real.appending(path: target))
        // Two links, the second relative: Codex follows each and joins a relative target to the link's folder.
        try FileManager.default.createSymbolicLink(atPath: real.appending(path: "hop").path, withDestinationPath: target)
        try FileManager.default.createSymbolicLink(atPath: home.codexHome.appending(path: "auth.json").path,
                                                   withDestinationPath: real.appending(path: "hop").path)

        #expect(try CodexAuthLock.sidecarPath(home.codexHome).path == real.appending(path: sidecar).path)
    }

    /// Each row is the state one crash leaves: the writes an operation made before it stopped.
    /// After it a poll (which repairs the active account), a reauth of the other account and
    /// another poll run, and each account's newest login must still be somewhere.
    @Test("after a crash at any write, recovery keeps every account's newest login",
          arguments: CrashPoint.all)
    func crashPoints(point: CrashPoint) async throws {
        let home = try OrderHome(live: point.live, active: point.active)
        defer { home.remove() }
        for (account, login) in point.saved { try await home.vault.save(accountID: account, credential: login) }
        let service = home.service(OrderAPI())

        _ = await service.accounts(configuration: try home.store.load(), now: Date())
        let other = try home.store.load().activeCodexAccountID == "a" ? OrderHome.profileB : OrderHome.profileA
        let signedIn = orderLogin(other.accountID, iat: 50)
        let livePath = home.codexHome.appending(path: "auth.json")
        let liveSignIn = point.liveSignIn
        let during: @Sendable () throws -> Void = { try liveSignIn?.write(to: livePath) }
        _ = try? await home.authenticator().reauthenticateCodex(other, runner: SignIn(signedIn, during: during),
                                                                configurationStore: home.store)
        _ = await service.accounts(configuration: try home.store.load(), now: Date())

        let live = try? home.live()
        // A live sign-in of the person's own during the reauth is newer than Burn's (iat 60 > 50).
        let othersNewest = point.liveSignIn ?? signedIn
        for (account, newest) in point.newest.merging([other.accountID: othersNewest], uniquingKeysWith: { $1 }) {
            let saved = try await home.vault.load(accountID: account)
            #expect(saved == newest || live == newest, "\(point.name): \(account) lost its newest login")
        }
    }
}
