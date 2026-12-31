import Foundation
import os
import Testing
@testable import BurnAccounts

extension SleepHold {
    static var awake: SleepHold { SleepHold { true } }
    static var asleep: SleepHold { SleepHold { false } }
}

/// How often a sleep was let go ahead.
private final class Allowed: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: 0)
    var count: Int { state.withLock { $0 } }
    var add: @Sendable () -> Void { { self.state.withLock { $0 += 1 } } }
}

@Suite("Work a sleep waits for")
struct SleepHoldTests {
    @Test("asks the Mac until it first says it sleeps or woke, then goes by that", arguments: [true, false])
    func asksUntilTold(isAwakeNow: Bool) async throws {
        let hold = SleepHold { isAwakeNow }
        if isAwakeNow {
            #expect(try await hold.whileAwake { 1 } == 1)
        } else {
            await #expect(throws: MacAsleep.self) { try await hold.whileAwake { 1 } }
        }
        hold.willSleep {}
        await #expect(throws: MacAsleep.self) { try await hold.whileAwake { 1 } }
        hold.woke()
        #expect(try await hold.whileAwake { 1 } == 1)
    }

    @Test("an idle Mac may sleep at once; a busy one once its last work ends, failed or not")
    func waitsForTheLast() async throws {
        let hold = SleepHold.awake, idle = Allowed(), busy = Allowed()
        hold.willSleep(allow: idle.add)
        #expect(idle.count == 1)
        hold.woke()

        try await hold.whileAwake {
            await #expect(throws: CancellationError.self) {
                try await hold.whileAwake {
                    hold.willSleep(allow: busy.add)
                    throw CancellationError()
                }
            }
            #expect(busy.count == 0)
        }
        #expect(busy.count == 1)
    }

    @Test("a sleep macOS stopped waiting for is not let go ahead after the Mac woke")
    func forgetsAnOldSleep() async throws {
        let hold = SleepHold.awake, old = Allowed()
        try await hold.whileAwake {
            hold.willSleep(allow: old.add)
            hold.woke()
        }
        #expect(old.count == 0)
    }
}

@Suite("Saved logins and a Mac that sleeps")
struct AsleepLoginTests {
    /// What the saved files under `folder` said when the Mac was let sleep; nil while it still waits.
    private final class SavedAtSleep: Sendable {
        private let folder: URL
        private let state = OSAllocatedUnfairLock<String?>(initialState: nil)
        var text: String? { state.withLock { $0 } }
        init(_ folder: URL) { self.folder = folder }

        func record() {
            let files = (FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? []
            let text = files.compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined()
            state.withLock { $0 = text }
        }
    }

    @Test("Claude: a standby due for renewal is left alone, keeps its place and needs no sign-in; the others are read")
    func claudePollAsleep() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let vault = MemoryClaudeCredentialVault(values: expiringStandby.merging(["third": vaultCredential(uuid: "third", token: "third-token")]) { $1 })
        let api = StubClaudeAPI(usageByToken: ["third-token": .init(fiveHour: nil, weekly: nil, fable: nil)], refreshed: renewedLogin)

        let accounts = await fixture.service(vault: vault, shared: StubSharedClaudeCredentialStore(data: liveKeychain), api: api, sleepHold: .asleep)
            .accounts(configuration: try BurnConfiguration.decode(threeAccounts), now: fixture.now)

        #expect(accounts.first { $0.accountUUID == "inactive" }?.freshness == .unavailable)
        #expect(accounts.first { $0.accountUUID == "third" }?.freshness == .fresh)
        #expect(await api.refreshedTokens.isEmpty)
        #expect(await vault.writes.isEmpty)
    }

    @Test("Claude: a sleep during a poll's renewal waits until the new login is saved")
    func claudePollHoldsSleep() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let folder = fixture.directory.appending(path: "vault"), saved = SavedAtSleep(folder), hold = SleepHold.awake
        let vault = FileClaudeCredentialVault(directory: folder), id = "bbbbbbbb-0000-4000-8000-000000000002"
        try await vault.save(Data(#"{"schema_version":1,"account_uuid":"\#(id)","claude_ai_oauth":{"accessToken":"old","refreshToken":"refresh","expiresAt":1},"oauth_account":{"accountUuid":"\#(id)"}}"#.utf8), accountUUID: id)
        let profiles = Data(#"{"claude_profiles":[{"account_uuid":"active","email":"active@example.com"},{"account_uuid":"\#(id)","email":"standby@example.com"}]}"#.utf8)
        let api = StubClaudeAPI(refreshed: renewedLogin, duringRefresh: { hold.willSleep { saved.record() } })

        _ = await fixture.service(vault: vault, shared: StubSharedClaudeCredentialStore(data: liveKeychain), api: api, sleepHold: hold)
            .accounts(configuration: try BurnConfiguration.decode(profiles), now: fixture.now)

        #expect(try #require(saved.text).contains("rotated-refresh"))
    }

    @Test("Claude: a switch to a login due for renewal stops unsent while asleep, and holds off a sleep that comes during it")
    func claudeSwitch() async throws {
        let asleep = try SwitchFixture(targetExpiresAt: 1, sleepHold: .asleep)
        defer { asleep.remove() }
        try await asleep.prepare()
        await asleep.api.setRefreshed(SwitchFixture.refreshedTarget)
        await #expect(throws: ClaudeSwitchError.macAsleep) { try await asleep.switchToTarget() }
        #expect(await asleep.api.refreshCount == 0)
        #expect(string("claudeAiOauth.accessToken", in: try await asleep.shared.read()) == "active-access")

        let hold = SleepHold.awake, fixture = try SwitchFixture(targetExpiresAt: 1, sleepHold: hold)
        defer { fixture.remove() }
        let saved = SavedAtSleep(fixture.root.appending(path: "credentials"))
        try await fixture.prepare()
        await fixture.api.setRefreshed(SwitchFixture.refreshedTarget)
        await fixture.api.setDuringRefresh { hold.willSleep { saved.record() } }
        try await fixture.switchToTarget()
        #expect(try #require(saved.text).contains("rotated-refresh"))
    }

    @Test("Codex: an asleep Mac checks every account with a copy that can't renew, or not at all near the login's end",
          arguments: [86400, 300])
    func codexPollAsleep(secondsLeft: Int) async throws {
        let exp = Int(Date().timeIntervalSince1970) + secondsLeft
        let a = orderLogin("a", iat: 1, exp: exp), b = orderLogin("b", iat: 1, exp: exp)
        let home = try OrderHome(live: a, active: "a")
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: a)
        try await home.vault.save(accountID: "b", credential: b)
        let api = RenewingAPI(base: home.codexHome, renewed: orderLogin("b", iat: 2))
        let isSpendable = secondsLeft > Int(CodexAccountService.resetTokenMargin)

        let accounts = await home.service(api, sleepHold: .asleep).accounts(configuration: try home.store.load(), now: Date())

        #expect(accounts.map(\.freshness) == (isSpendable ? [.fresh, .fresh] : [.unavailable, .unavailable]))
        #expect(accounts.map(\.issue) == (isSpendable ? [nil, nil] : [.unknown, .unknown]))
        // Both ran in a scratch home, with an empty refresh token.
        #expect(await api.standbyRefreshTokens == (isSpendable ? ["", ""] : []))
        #expect(try home.live() == a)
        #expect(try await home.vault.load(accountID: "b") == b)
    }

    @Test("Codex: an asleep Mac switches to a login it can check without renewing, and to no other", arguments: [86400, 300])
    func codexSwitchAsleep(secondsLeft: Int) async throws {
        let a = orderLogin("a", iat: 1), b = orderLogin("b", iat: 1, exp: Int(Date().timeIntervalSince1970) + secondsLeft)
        let home = try OrderHome(live: a, active: "a")
        defer { home.remove() }
        try await home.vault.save(accountID: "a", credential: a)
        try await home.vault.save(accountID: "b", credential: b)
        let api = RenewingAPI(base: home.codexHome, renewed: orderLogin("b", iat: 2)), service = home.service(api, sleepHold: .asleep)

        if secondsLeft > Int(CodexAccountService.resetTokenMargin) {
            try await service.switchCodex(to: OrderHome.profileB, configuration: try home.store.load())
            #expect(await api.standbyRefreshTokens == [""])
            #expect(try json(home.live()) == json(b))
        } else {
            await #expect(throws: MacAsleep.self) {
                try await service.switchCodex(to: OrderHome.profileB, configuration: try home.store.load())
            }
            #expect(await api.standbyRefreshTokens.isEmpty)
            #expect(try home.live() == a)
        }
    }

    /// Renews whatever login it is given, with the Mac going to sleep as it does.
    private struct RenewsAsMacSleeps: CodexAccountAPI {
        let hold: SleepHold, saved: SavedAtSleep, account: String

        func read(home: URL) async throws -> CodexReadResult {
            hold.willSleep { saved.record() }
            try orderLogin(account, iat: 2).write(to: home.appending(path: "auth.json"))
            return codexAnswer(as: account)
        }
    }

    @Test("Codex: a sleep during a check waits until a login it renewed is saved, live or standby", arguments: ["a", "b"])
    func codexPollHoldsSleep(account: String) async throws {
        let home = try OrderHome(live: account == "a" ? orderLogin("a", iat: 1) : nil, active: account == "a" ? "a" : nil, profiles: [account])
        defer { home.remove() }
        try await home.vault.save(accountID: account, credential: orderLogin(account, iat: 1))
        let hold = SleepHold.awake, saved = SavedAtSleep(home.root.appending(path: "vault"))

        _ = await home.service(RenewsAsMacSleeps(hold: hold, saved: saved, account: account), sleepHold: hold)
            .accounts(configuration: try home.store.load(), now: Date())

        #expect(try #require(saved.text).contains("r-\(account)-2"))
    }
}
