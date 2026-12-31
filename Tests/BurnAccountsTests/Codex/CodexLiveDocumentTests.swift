import BurnCore
import Foundation
import Testing
@testable import BurnAccounts

@Suite("What Burn writes to Codex's live login file")
struct CodexLiveDocumentTests {
    @Test("a switch builds live from the live file: its other accounts stay, the outgoing account keeps no entry, nothing comes from a slot")
    func switchBuildsTheLiveDocumentFromLive() async throws {
        // B is live holding C. A's old slot file holds C, an old B and a D.
        let liveB = codexDocument(orderLogin("b", iat: 4), others: [orderLogin("c", iat: 9)])
        let home = try OrderHome(live: liveB, active: "b", profiles: ["a", "b", "c"])
        defer { home.remove() }
        try home.plantSlot("a", codexDocument(orderLogin("a", iat: 2),
            others: [orderLogin("c", iat: 1), orderLogin("b", iat: 1), orderLogin("d", iat: 1)]))

        try await home.service(OrderAPI()).switchCodex(to: OrderHome.profileA, configuration: try home.store.load())

        #expect(try json(home.live()) == json(codexDocument(orderLogin("a", iat: 2), others: [orderLogin("c", iat: 9)])))
        #expect(try await json(#require(home.vault.load(accountID: "b"))) == json(orderLogin("b", iat: 4)))
    }

    @Test("B to A to B works at once, with a poll between")
    func switchBackAtOnce() async throws {
        let home = try OrderHome(live: orderLogin("b", iat: 4), active: "b")
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: codexDocument(orderLogin("a", iat: 1), others: [orderLogin("b", iat: 1)]))
        let api = OrderAPI()
        let service = home.service(api)

        try await service.switchCodex(to: OrderHome.profileA, configuration: try home.store.load())
        #expect(CodexIdentity.sessionLogins(try home.live()).isEmpty)
        let polled = await service.accounts(configuration: try home.store.load(), now: Date())
        #expect(polled.allSatisfy { $0.issue == nil })
        try await service.switchCodex(to: OrderHome.profileB, configuration: try home.store.load())

        #expect(try json(home.live()) == json(orderLogin("b", iat: 4)))
        #expect(try home.store.load().activeCodexAccountID == "b")
    }

    @Test("B to A to C to A, a poll after each: no copy of B goes live, and B is checked and switchable throughout",
          arguments: [true, false])
    func heldLoginNeverComesBack(withID: Bool) async throws {
        let b = orderLogin("b", iat: 4)
        let home = try OrderHome(live: b, active: "b", profiles: ["a", "b", "c"])
        defer { home.remove() }
        // A's old slot file holds B's current login, as Codex leaves it after a workspace switch.
        try home.plantSlot("a", codexDocument(orderLogin("a", iat: 1), others: [withID ? b : withoutID(b)]))
        try await home.vault.save(accountID: "c", credential: orderLogin("c", iat: 1))
        let service = home.service(OrderAPI())
        let profileC = CodexProfile(accountID: "c", email: "c@example.com", plan: "pro")

        for target in [OrderHome.profileA, profileC, OrderHome.profileA] {
            try await service.switchCodex(to: target, configuration: try home.store.load())
            #expect(try #require(CodexIdentity.refreshTokens(in: home.live())).contains("r-b-4") == false)
            let polled = await service.accounts(configuration: try home.store.load(), now: Date())
            let standbyB = try #require(polled.first { $0.accountID == "b" })
            #expect(standbyB.issue == nil && standbyB.checkSkipped == nil)
        }
        try await service.switchCodex(to: OrderHome.profileB, configuration: try home.store.load())
        #expect(try json(home.live()) == json(b))
    }

    @Test("eight switches with a poll each leave one copy of an entry with no account")
    func keylessEntryNeverGrows() async throws {
        let keyless = Data(#"{"tokens":{"access_token":"keyless"}}"#.utf8)
        let liveB = codexDocument(orderLogin("b", iat: 4), others: [keyless, keyless])
        let home = try OrderHome(live: liveB, active: "b")
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: codexDocument(orderLogin("a", iat: 1), others: [keyless]))
        let service = home.service(OrderAPI())

        for target in [OrderHome.profileA, OrderHome.profileB, OrderHome.profileA, OrderHome.profileB,
                       OrderHome.profileA, OrderHome.profileB, OrderHome.profileA, OrderHome.profileB] {
            try await service.switchCodex(to: target, configuration: try home.store.load())
            _ = await service.accounts(configuration: try home.store.load(), now: Date())
        }

        #expect(CodexIdentity.sessionLogins(try home.live()).count == 1)
        for id in ["a", "b"] {
            #expect(try await CodexIdentity.sessionLogins(#require(home.vault.load(accountID: id))).isEmpty)
        }
    }

    @Test("the live document builder: live's other accounts minus the target and outgoing (by ID or refresh token), nothing from the slot")
    func liveDocumentRules() throws {
        let b = orderLogin("b", iat: 4)
        let live = codexDocument(b, others: [orderLogin("c", iat: 9), orderLogin("a", iat: 0, tag: "old"), withoutID(b), orderLogin("c", iat: 9)])
        let target = codexDocument(orderLogin("a", iat: 2), others: [orderLogin("c", iat: 1), orderLogin("d", iat: 1)])
        #expect(try json(CodexIdentity.liveDocument(target, live: live, accountID: "a", enrolled: []))
            == json(codexDocument(orderLogin("a", iat: 2), others: [orderLogin("c", iat: 9)])))
        // No live file: the target's own login alone. A signed-out one still holds its other accounts.
        #expect(try json(CodexIdentity.liveDocument(target, live: nil, accountID: "a", enrolled: [])) == json(orderLogin("a", iat: 2)))
        let signedOut = Data(#"{"tokens":null,"other_sessions":[{"tokens":{"account_id":"c"}}]}"#.utf8)
        #expect(try json(CodexIdentity.liveDocument(target, live: signedOut, accountID: "a", enrolled: []))
            == json(codexDocument(orderLogin("a", iat: 2), others: [Data(#"{"tokens":{"account_id":"c"}}"#.utf8)])))
        // Same other accounts: the target's own bytes.
        #expect(try CodexIdentity.liveDocument(orderLogin("a", iat: 2), live: orderLogin("a", iat: 1), accountID: "a", enrolled: []) == orderLogin("a", iat: 2))
        #expect(throws: CredentialVaultError.invalidCredential) {
            try CodexIdentity.liveDocument(Data("odd".utf8), live: live, accountID: "a", enrolled: [])
        }
    }
    @Test("a sign-in over a signed-out live file keeps its other accounts; over a shape Burn doesn't know it writes nothing live",
          arguments: [("null", true), (#""odd""#, false)])
    func otherAccountsOutliveASignedOutFile(tokens: String, goesLive: Bool) async throws {
        let b = orderLogin("b", iat: 1)
        let live = Data(#"{"tokens":\#(tokens),"other_sessions":[\#(String(decoding: b, as: UTF8.self))]}"#.utf8)
        let home = try OrderHome(live: live, active: "a")
        defer { home.remove() }

        let changed = try await home.authenticator().reauthenticateCodex(
            OrderHome.profileA, runner: SignIn(orderLogin("a", iat: 5)), configurationStore: home.store)

        #expect(changed == goesLive)
        #expect(try json(home.live()) == json(goesLive ? codexDocument(orderLogin("a", iat: 5), others: [b]) : live))
        #expect(try await home.vault.load(accountID: "a") == orderLogin("a", iat: 5))
    }

    @Test("a teammate's live login in A's workspace is not A's: never saved as A's, recorded as active or replaced by a switch",
          arguments: ["a", "b"])
    func teammateLiveInAWorkspaceOfBurns(active: String) async throws {
        let teammate = orderLogin("a", iat: 9, email: "teammate@example.com")
        let home = try OrderHome(live: teammate, active: active)
        defer { home.remove() }
        for id in ["a", "b"] { try await home.vault.save(accountID: id, credential: orderLogin(id, iat: 1)) }
        let service = home.service(OrderAPI()), other = active == "a" ? OrderHome.profileB : OrderHome.profileA

        let accounts = await service.accounts(configuration: try home.store.load(), now: Date())
        await #expect(throws: CodexAccountServiceError.liveLoginNotSaved) {
            try await service.switchCodex(to: other, configuration: try home.store.load())
        }

        #expect(accounts.first { $0.accountID == active }?.issue == .identityMismatch)
        #expect(try home.store.load().activeCodexAccountID == active)
        #expect(try home.live() == teammate)
        #expect(try await home.vault.load(accountID: "a") == orderLogin("a", iat: 1))
    }

    @Test("a teammate's session in A's workspace stays in the live file through a switch to A, and never takes A's slot")
    func teammatesSessionStaysLive() async throws {
        let teammate = orderLogin("a", iat: 9, exp: 900, email: "teammate@example.com")
        let a = orderLogin("a", iat: 1, exp: 100, email: "a@example.com")
        let home = try OrderHome(live: codexDocument(orderLogin("b", iat: 1), others: [teammate]), active: "b")
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: a)

        try await home.service(OrderAPI()).switchCodex(to: OrderHome.profileA, configuration: try home.store.load())

        #expect(try json(home.live()) == json(codexDocument(a, others: [teammate])))
        #expect(try await home.vault.load(accountID: "a") == a)
    }

    @Test("a newer login of an enrolled account in live is saved to its slot first, then the switch goes on and drops its entry")
    func newerLiveEntryIsSavedBeforeTheSwitch() async throws {
        let b1 = orderLogin("b", iat: 1, exp: 100), b2 = orderLogin("b", iat: 2, exp: 200)
        let live = codexDocument(orderLogin("a", iat: 1), others: [b2])
        let home = try OrderHome(live: live, active: "a")
        defer { home.remove() }
        try await home.vault.save(accountID: "b", credential: b1)

        try await home.service(OrderAPI()).switchCodex(to: OrderHome.profileB, configuration: try home.store.load())

        #expect(try json(home.live()) == json(b2))
        #expect(try await json(#require(home.vault.load(accountID: "b"))) == json(b2))
    }

    @Test("B kept in live other_sessions by Codex's picker: checked with a copy that can't renew while its access token lasts, then skipped",
          arguments: [3600, 300])
    func liveEntryIsCheckedWithoutRenewing(secondsLeft: Int) async throws {
        let b = orderLogin("b", iat: 2, exp: Int(Date().timeIntervalSince1970) + secondsLeft)
        let c = orderLogin("c", iat: 1)
        let live = codexDocument(orderLogin("a", iat: 1), others: [b, c])
        let home = try OrderHome(live: live, active: "a")
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: orderLogin("a", iat: 1))
        try await home.vault.save(accountID: "b", credential: b)
        let api = RenewingAPI(base: home.codexHome, renewed: orderLogin("b", iat: 3))

        let accounts = await home.service(api).accounts(configuration: try home.store.load(), now: Date())

        let standbyB = try #require(accounts.first { $0.accountID == "b" })
        if secondsLeft > Int(CodexAccountService.resetTokenMargin) {
            #expect(standbyB.issue == nil && standbyB.checkSkipped == nil)
            #expect(await api.standbyRefreshTokens == [""])
        } else {
            #expect(standbyB.checkSkipped == .sharedLogin)
            #expect(await api.standbyRefreshTokens.isEmpty)
        }
        #expect(try home.live() == live)
        #expect(try await home.vault.load(accountID: "b") == b)
        let checks = home.root.appending(path: "checks", directoryHint: .isDirectory)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: checks.path)) ?? []).isEmpty)
    }

    @Test("a switch to B, kept in live other_sessions: the check may renew it; live holds B as its own login and no B entry, C's entry and slot untouched")
    func switchToALiveEntry() async throws {
        let b = orderLogin("b", iat: 2), renewed = orderLogin("b", iat: 3)
        let c1 = orderLogin("c", iat: 1, exp: 100), c2 = orderLogin("c", iat: 2, exp: 200)
        let home = try OrderHome(live: codexDocument(orderLogin("a", iat: 1), others: [b, c2]), active: "a",
                                 profiles: ["a", "b", "c"])
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: orderLogin("a", iat: 1))
        try await home.vault.save(accountID: "b", credential: b)
        try home.plantSlot("c", c1)
        let api = RenewingAPI(base: home.codexHome, renewed: renewed)

        try await home.service(api).switchCodex(to: OrderHome.profileB, configuration: try home.store.load())

        #expect(await api.standbyRefreshTokens == ["r-b-2"])
        #expect(try json(home.live()) == json(codexDocument(renewed, others: [c2])))
        #expect(try await home.vault.load(accountID: "b") == renewed)
        #expect(try await json(#require(home.vault.load(accountID: "c"))) == json(c1))
    }

    @Test("a switch that stops after renewing B leaves live's B entry usable: it takes the renewed login, C's entry untouched")
    func stoppedSwitchRenewsTheLiveEntry() async throws {
        let b = orderLogin("b", iat: 2), renewed = orderLogin("b", iat: 3), c = orderLogin("c", iat: 1)
        let home = try OrderHome(live: codexDocument(orderLogin("a", iat: 1), others: [b, c]), active: "a")
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: orderLogin("a", iat: 1))
        try await home.vault.save(accountID: "b", credential: b)
        // Codex renews A during the check, so the switch stops at its compare.
        let moved = codexDocument(orderLogin("a", iat: 2), others: [b, c])
        let api = RenewingAPI(base: home.codexHome, renewed: renewed, moved: moved)

        await #expect(throws: CodexAccountServiceError.liveLoginChanged) {
            try await home.service(api).switchCodex(to: OrderHome.profileB, configuration: try home.store.load())
        }

        #expect(try json(home.live()) == json(codexDocument(orderLogin("a", iat: 2), others: [renewed, c])))
        #expect(try await home.vault.load(accountID: "b") == renewed)
    }

    /// What happens inside a repair's prepare, right before its write.
    enum AtRepair: CaseIterable { case nothing, liveMoves, liveUnreadable, prepareFails }

    @Test("a repair of the live file commits its change only when it wrote, cancels it otherwise, and writes even when prepare fails",
          arguments: AtRepair.allCases, [true, false])
    func repairsRecordTheirChange(at moment: AtRepair, duringPoll: Bool) async throws {
        let a = orderLogin("a", iat: 1), b = orderLogin("b", iat: 2), renewed = orderLogin("b", iat: 3), other = orderLogin("c", iat: 7)
        let home = try OrderHome(live: codexDocument(a, others: [b]), active: "a")
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: a)
        try await home.vault.save(accountID: "b", credential: b)
        let path = home.codexHome.appending(path: "auth.json")
        if duringPoll { try a.write(to: path) }
        // A poll's check: B goes live during it. A switch's: Codex renews A, so the switch stops at its compare.
        let moved = duringPoll ? b : codexDocument(orderLogin("a", iat: 2), others: [b])
        let changes = RecordingCredentialChanges(onPrepare: {
            switch moment {
            case .nothing: break
            case .liveMoves: try other.write(to: path)
            case .liveUnreadable:
                try? FileManager.default.removeItem(at: path)
                try? FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
            case .prepareFails: throw CocoaError(.fileWriteUnknown)
            }
        })
        let service = home.service(RenewingAPI(base: home.codexHome, renewed: renewed, moved: moved), credentialChanges: changes)

        if duringPoll {
            _ = await service.accounts(configuration: try home.store.load(), now: Date())
        } else {
            await #expect(throws: (any Error).self) {
                try await service.switchCodex(to: OrderHome.profileB, configuration: try home.store.load())
            }
        }

        let repair = switch moment {
        case .nothing: ["prepare", "commit"]
        case .liveMoves, .liveUnreadable: ["prepare", "cancel"]
        case .prepareFails: ["prepare"]
        }
        // The stopped switch prepared its own change first.
        let switched = duringPoll ? [] : moment == .prepareFails ? ["prepare"] : ["prepare", "cancel"]
        #expect(await changes.operations == switched + repair)
        switch moment {
        case .nothing, .prepareFails:
            #expect(try json(home.live()) == json(duringPoll ? renewed : codexDocument(orderLogin("a", iat: 2), others: [renewed])))
        case .liveMoves: #expect(try home.live() == other)
        case .liveUnreadable: #expect(throws: (any Error).self) { try home.live() }
        }
    }

    @Test("a teammate of the same workspace is kept and never saved over an account whose own login names no one",
          arguments: [100, 300])
    func teammateOfALoginWithoutAnEmail(expires: Int) async throws {
        let home = try OrderHome(), a = OrderHome.profileA
        defer { home.remove() }
        let teammate = orderLogin("a", iat: 3, tag: "mate", exp: expires, email: "mate@example.com")
        let mine = orderLogin("a", iat: 1, exp: 200), live = codexDocument(orderLogin("b", iat: 1), others: [teammate])
        try await home.vault.save(accountID: "a", credential: mine)

        #expect(CodexIdentity.dropped(mine, live: live, accountID: "a", enrolled: [a]).isEmpty)
        #expect(try json(CodexIdentity.liveDocument(mine, live: live, accountID: "a", enrolled: [a]))
            == json(codexDocument(mine, others: [teammate])))
        try await home.vault.adoptNewer([teammate], enrolled: [a])
        #expect(try await home.vault.load(accountID: "a") == mine)
    }

    @Test("a sign-in moves a slot it can't read aside")
    func unreadableSlotIsMovedAside() async throws {
        let home = try OrderHome()
        defer { home.remove() }
        let folder = home.root.appending(path: "vault"), slot = folder.appending(path: "a.json")
        try home.plantSlot("a", orderLogin("a", iat: 1))
        let broken = Data("not json".utf8)
        try broken.write(to: slot)

        try await home.vault.save(accountID: "a", credential: orderLogin("a", iat: 2))

        #expect(try await json(#require(home.vault.load(accountID: "a"))) == json(orderLogin("a", iat: 2)))
        let kept = try FileManager.default.subpathsOfDirectory(atPath: folder.path).map { folder.appending(path: $0) }
        #expect(kept.contains { (try? Data(contentsOf: $0)) == broken })
    }

    @Test("adopting: no slot file is skipped, a slot that can't be read throws, a corrupt or foreign slot takes the entry")
    func adoptSlotStates() async throws {
        let home = try OrderHome(profiles: ["a", "b", "c", "d"])
        defer { home.remove() }
        let vaultFolder = home.root.appending(path: "vault")
        let b = orderLogin("b", iat: 2, exp: 200), c = orderLogin("c", iat: 2, exp: 200), d = orderLogin("d", iat: 2, exp: 200)
        try home.plantSlot("a", orderLogin("a", iat: 1))
        try Data("not json".utf8).write(to: vaultFolder.appending(path: "b.json"))
        try home.plantSlot("c", orderLogin("a", iat: 1))

        try await home.vault.adoptNewer([b, c, d], enrolled: [])

        #expect(try await json(#require(home.vault.load(accountID: "b"))) == json(b))
        #expect(try await json(#require(home.vault.load(accountID: "c"))) == json(c))
        #expect(!FileManager.default.fileExists(atPath: vaultFolder.appending(path: "d.json").path))
        try FileManager.default.createSymbolicLink(at: vaultFolder.appending(path: "d.json"),
                                                   withDestinationURL: vaultFolder.appending(path: "b.json"))
        await #expect(throws: CredentialVaultError.self) { try await home.vault.adoptNewer([d], enrolled: []) }

        // A linked vault folder is refused before any entry is looked at or skipped.
        let linked = home.root.appending(path: "linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: vaultFolder)
        await #expect(throws: CredentialVaultError.self) { try await CodexCredentialVault(directory: linked).adoptNewer([d], enrolled: []) }
    }

    @Test("a newer matching entry that reaches live after the adoption is saved before the sign-in's live write")
    func liveWriteRetriesWhenLiveGainsAnEntry() async throws {
        let a1 = orderLogin("a", iat: 1)
        let home = try OrderHome(live: a1, active: "a", profiles: ["a", "b", "c"])
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: a1)
        try home.plantSlot("c", withRefresh(orderLogin("c", iat: 1, exp: 100), "r-a-1"))
        // After a workspace switch inside Codex, C shares A's refresh token: the write drops it.
        let c2 = withRefresh(orderLogin("c", iat: 2, exp: 200), "r-a-1")
        let livePath = home.codexHome.appending(path: "auth.json"), document = codexDocument(a1, others: [c2])
        let changes = RecordingCredentialChanges(onPrepare: { try document.write(to: livePath) })

        let changed = try await home.authenticator(credentialChanges: changes).reauthenticateCodex(
            OrderHome.profileA, runner: SignIn(orderLogin("a", iat: 5)), configurationStore: home.store)

        #expect(changed)
        #expect(try json(home.live()) == json(orderLogin("a", iat: 5)))
        #expect(try await json(#require(home.vault.load(accountID: "c"))) == json(c2))
    }

    @Test("an access token whose OpenAI claim has an unreadable account ID is no one's login, whatever its top level says")
    func unreadableAccountClaim() {
        let access = fakeToken(#"{"https://api.openai.com/auth":{"chatgpt_account_id":7},"chatgpt_account_id":"a","email":"a@example.com"}"#)
        let login = Data(#"{"tokens":{"access_token":"\#(access)","account_id":"a"}}"#.utf8)
        #expect(!CodexIdentity.isLogin(login, of: "a"))
        #expect(CodexIdentity.fromCredential(login) == nil)
    }

    @Test("a stopped switch renews every live entry of the target that holds the old token")
    func renewingEveryMatchingEntry() throws {
        let b = orderLogin("b", iat: 2), renewed = orderLogin("b", iat: 3), c = orderLogin("c", iat: 1)
        let live = codexDocument(orderLogin("a", iat: 1), others: [b, c, b])
        let updated = try #require(CodexIdentity.renewingEntry(in: live, accountID: "b", from: b, to: renewed))
        #expect(try json(updated) == json(codexDocument(orderLogin("a", iat: 1), others: [renewed, c, renewed])))
        #expect(CodexIdentity.renewingEntry(in: updated, accountID: "b", from: b, to: renewed) == nil)
    }

    @Test("a login of an account Burn doesn't enrol stays in live through every switch")
    func foreignEntriesSurvive() async throws {
        let x = orderLogin("x", iat: 1)
        let home = try OrderHome(live: codexDocument(orderLogin("b", iat: 4), others: [x]), active: "b")
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: orderLogin("a", iat: 1))
        let service = home.service(OrderAPI())

        for target in [OrderHome.profileA, OrderHome.profileB, OrderHome.profileA] {
            try await service.switchCodex(to: target, configuration: try home.store.load())
            #expect(try CodexIdentity.sessionLogins(home.live()).map(json) == [json(x)])
        }
    }
}
