import BurnCore
import Foundation
import Testing
@testable import BurnAccounts

@Suite("When a poll may renew a saved Claude login")
struct ClaudeStandbyRenewalTests {
    @Test("a renewal that names no end date keeps the saved one, and every field Burn doesn't own")
    func renewalWithoutAnEndDate() throws {
        let saved = Data(#"{"claude_ai_oauth":{"accessToken":"a","refreshToken":"r","expiresAt":5,"rateLimitTier":"max"}}"#.utf8)
        let renewed = try ClaudeCredentialDocuments.replacingProfileOAuth(
            in: saved, with: ClaudeOAuthCredential(accessToken: "a2", refreshToken: "r2", expiresAtMilliseconds: nil))
        #expect(try json(renewed) == json(Data(
            #"{"claude_ai_oauth":{"accessToken":"a2","refreshToken":"r2","expiresAt":5,"rateLimitTier":"max"}}"#.utf8)))
    }

    @Test(
        "never refreshes a vault copy holding a live Keychain token, whatever its label",
        arguments: [
            // Split login, no journal: `.claude.json` names active, the Keychain holds inactive's
            // login, and inactive's vault copy is that same login.
            (#"{"accessToken":"standby-token","refreshToken":"standby-refresh","expiresAt":1}"#,
             #"{"accessToken":"standby-token","refreshToken":"standby-refresh","expiresAt":1}"#),
            // Mislabeled copy: the live login (active's) filed under inactive's name.
            (#"{"accessToken":"active-token","refreshToken":"active-refresh","expiresAt":1900000000000}"#,
             #"{"accessToken":"active-token","refreshToken":"active-refresh","expiresAt":1}"#),
            // Only the access token matches.
            (#"{"accessToken":"shared-token","refreshToken":"live-refresh","expiresAt":1900000000000}"#,
             #"{"accessToken":"shared-token","refreshToken":"copy-refresh","expiresAt":1}"#),
            // Only the refresh token matches.
            (#"{"accessToken":"live-token","refreshToken":"shared-refresh","expiresAt":1900000000000}"#,
             #"{"accessToken":"copy-token","refreshToken":"shared-refresh","expiresAt":1}"#),
            // A partial Keychain document holding only the refresh token.
            (#"{"refreshToken":"shared-refresh"}"#,
             #"{"accessToken":"copy-token","refreshToken":"shared-refresh","expiresAt":1}"#),
        ]
    )
    func neverRefreshesCopyHoldingLiveToken(live: String, copy: String) async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let keychain = Data(#"{"claudeAiOauth":\#(live)}"#.utf8)
        let shared = StubSharedClaudeCredentialStore(data: keychain)
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":\#(copy)}"#.utf8),
        ])
        let api = StubClaudeAPI(refreshed: renewedLogin)

        let accounts = await fixture.service(vault: vault, shared: shared, api: api)
            .accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.first { $0.accountUUID == "inactive" }?.freshness == .unavailable)
        #expect(await api.refreshedTokens.isEmpty)
        #expect(await vault.writes.isEmpty)
        #expect(await shared.writeCount == 0)
        #expect(await shared.data == keychain)
    }

    @Test("no standby refresh while the Keychain cannot be read or names no token", arguments: [
        nil,
        "",
        "not json",
        "{}",
        #"{"claudeAiOauth":{}}"#,
        #"{"claudeAiOauth":{"accessToken":"","refreshToken":""}}"#,
    ])
    func unreadableKeychainBlocksStandbyRefresh(keychain: String?) async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = StubSharedClaudeCredentialStore(
            data: Data((keychain ?? "").utf8),
            readError: keychain == nil ? CommandRunnerError.timedOut : nil
        )
        let vault = MemoryClaudeCredentialVault(values: expiringStandby)
        let api = StubClaudeAPI(refreshed: renewedLogin)

        let accounts = await fixture.service(vault: vault, shared: shared, api: api)
            .accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.first { $0.accountUUID == "inactive" }?.freshness == .unavailable)
        #expect(await api.refreshedTokens.isEmpty)
        #expect(await vault.writes.isEmpty)
    }

    /// The server voids the old login as it answers, so a new one that can't be saved is a lost sign-in.
    @Test("no standby refresh while its answer could not be saved")
    func fullDiskBlocksStandbyRefresh() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let vault = MemoryClaudeCredentialVault(values: expiringStandby, isFull: true)
        let api = StubClaudeAPI(refreshed: renewedLogin)

        let accounts = await fixture.service(vault: vault, shared: StubSharedClaudeCredentialStore(data: liveKeychain), api: api)
            .accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.first { $0.accountUUID == "inactive" }?.freshness == .unavailable)
        #expect(await api.refreshedTokens.isEmpty)
    }

    @Test("no standby refresh when the live login changes during the poll")
    func liveLoginChangedDuringPollBlocksRefresh() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let configuration = try BurnConfiguration.decode(threeAccounts)
        // Reads: the active profile, the first guard check, then (renewed by Claude Code) the second.
        let shared = StubSharedClaudeCredentialStore(data: liveKeychain)
        await shared.setAfterCheckRead {
            await shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"renewed-token","refreshToken":"renewed-refresh","expiresAt":1900000000000}}"#.utf8))
        }
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"old","refreshToken":"refresh","expiresAt":1}}"#.utf8),
            "third": Data(#"{"claude_ai_oauth":{"accessToken":"third-old","refreshToken":"third-refresh","expiresAt":1}}"#.utf8),
        ])
        let api = StubClaudeAPI(refreshed: renewedLogin)

        let accounts = await fixture.service(vault: vault, shared: shared, api: api)
            .accounts(configuration: configuration, now: fixture.now)

        #expect(await shared.readCount == 1)
        #expect(await shared.checkReadCount == 2)
        #expect(await api.refreshedTokens == ["old"])
        #expect(await vault.writes == ["inactive"])
        #expect(accounts.first { $0.accountUUID == "third" }?.freshness == .unavailable)
    }

    @Test("no standby refresh when `.claude.json` changes during the poll")
    func identityChangedDuringPollBlocksRefresh() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let state = fixture.state
        // A peer switch rewrites `.claude.json` while the poll is between reads.
        let shared = StubSharedClaudeCredentialStore(data: liveKeychain)
        await shared.setAfterCheckRead {
            try? Data(#"{"oauthAccount":{"accountUuid":"inactive","emailAddress":"inactive@example.com"}}"#.utf8)
                .write(to: state)
        }
        let vault = MemoryClaudeCredentialVault(values: expiringStandby)
        let api = StubClaudeAPI(refreshed: renewedLogin)

        _ = await fixture.service(vault: vault, shared: shared, api: api)
            .accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(await api.refreshedTokens.isEmpty)
        #expect(await vault.writes.isEmpty)
    }

    @Test("a copy the guard refuses keeps its numbers but is never a switch target")
    func guardRefusedCopyIsNotSwitchTarget() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = StubSharedClaudeCredentialStore(data: liveKeychain)
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"inactive-token","refreshToken":"inactive-refresh","expiresAt":1900000000000}}"#.utf8),
        ])
        let api = StubClaudeAPI(usageByToken: [
            "active-token": .init(fiveHour: .init(utilization: 99, resetsAt: nil), weekly: .init(utilization: 10, resetsAt: nil), fable: nil),
            "inactive-token": .init(fiveHour: .init(utilization: 5, resetsAt: nil), weekly: .init(utilization: 5, resetsAt: nil), fable: nil),
        ])
        _ = await fixture.service(vault: vault, shared: shared, api: api)
            .accounts(configuration: fixture.configuration, now: fixture.now)
        // The copy now shares the live access token, with a refresh token that may be revoked.
        // Refreshing it could see it rejected, and the account never picked.
        await vault.save(
            Data(#"{"claude_ai_oauth":{"accessToken":"active-token","refreshToken":"dead-refresh","expiresAt":1}}"#.utf8),
            accountUUID: "inactive"
        )

        let accounts = await fixture.service(vault: vault, shared: shared, api: api)
            .accounts(configuration: fixture.configuration, now: fixture.now)

        let inactive = accounts.first { $0.accountUUID == "inactive" }
        #expect(inactive?.freshness == .unavailable)
        #expect(inactive?.fiveHour?.utilization == 5)
        #expect(await api.refreshedTokens.isEmpty)
    }

    @Test("after a Keychain read that failed, the next poll that may ask again reads and refreshes every account", arguments: [
        // The guard's check timed out, which never pauses the store: the active read worked, and no time passes.
        (1, 0, UsageFreshness.fresh),
        // The active read timed out, which pauses the store for 5 minutes.
        (0, 300, .unavailable),
    ])
    func pollsRecoverAfterAFailedRead(readsBefore: Int, wait: TimeInterval, active: UsageFreshness) async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let clock = KeychainClock(), runner = FakeKeychainRunner(item: liveKeychain)
        await runner.failNextRead(.timesOut, after: readsBefore)
        let usage = ClaudeUsageSnapshot(fiveHour: .init(utilization: 20, resetsAt: nil), weekly: nil, fable: nil)
        let api = StubClaudeAPI(usageByToken: ["active-token": usage, "new-token": usage], refreshed: renewedLogin)
        let service = fixture.service(
            vault: MemoryClaudeCredentialVault(values: expiringStandby),
            shared: SecurityCLIClaudeCredentialStore(account: "tester", runner: runner, now: { clock.now }),
            api: api
        )

        let failed = await service.accounts(configuration: fixture.configuration, now: fixture.now)
        #expect(failed.map(\.freshness) == [active, .unavailable])
        #expect(await api.refreshedTokens.isEmpty)

        clock.advance(wait)
        let recovered = await service.accounts(configuration: fixture.configuration, now: fixture.now)
        #expect(recovered.map(\.freshness) == [.fresh, .fresh])
        #expect(await api.refreshedTokens == ["old"])
    }

    /// `.claude.json` names either account: a switch can stop before or after writing it.
    @Test(
        "the next poll settles a half-finished switch by itself, then refreshes standby logins again",
        arguments: [FakeKeychainRunner.Fault.timesOut, .missing, .empty], [true, false]
    )
    func pollSettlesHalfFinishedSwitch(_ fault: FakeKeychainRunner.Fault, namesNewAccount: Bool) async throws {
        let half = try await HalfFinishedSwitch(fault)
        defer { half.fixture.remove() }
        if !namesNewAccount { try half.fixture.signIn("active") }

        let accounts = await half.poll()

        #expect(!half.isUnfinished)
        #expect(accounts.map(\.isActive) == [false, true, false], "the account whose login is live")
        #expect(accounts.map(\.freshness) == [.fresh, .fresh, .fresh])
        #expect(await half.api.refreshedTokens == ["active-token", "third-token"])
        #expect(half.signal.signalCount == 1, "running sessions still hold the old login")
        #expect(await half.runner.writeCount == 1, "only the switch wrote the Keychain")
    }

    /// Once Claude Code has renewed the live login no saved copy matches it, and any of them may be
    /// an old one of it: refreshing a spent copy can revoke the login Claude Code holds.
    @Test("while a half-finished switch can't be settled no standby login is refreshed")
    func unsettledSwitchRefreshesNoStandbyCopy() async throws {
        let half = try await HalfFinishedSwitch(.timesOut)
        defer { half.fixture.remove() }
        let renewed = Data(#"{"claudeAiOauth":{"accessToken":"renewed-token","refreshToken":"renewed-refresh","expiresAt":1900000000000}}"#.utf8)
        await half.runner.replace(renewed)

        for _ in 1...2 {
            let accounts = await half.poll()
            #expect(accounts.map(\.freshness) == [.unavailable, .unavailable, .unavailable], "nor is the live login's usage read as anyone's")
        }
        #expect(await half.api.refreshedTokens.isEmpty)
        #expect(await half.runner.item == renewed)
        #expect(half.isUnfinished)
        #expect(half.signal.signalCount == 0)
    }

    @Test("a sign-in to an active account with no live login shows it working on the next poll")
    func signInWithNoLiveLoginShowsOnTheNextPoll() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = StubSharedClaudeCredentialStore(data: Data(), readError: ClaudeSharedCredentialError.notFound)
        await shared.setWriteCreates()
        let vault = MemoryClaudeCredentialVault(values: [:])
        let service = fixture.service(vault: vault, shared: shared, api: StubClaudeAPI(usageByToken: [
            "fresh-access": .init(fiveHour: nil, weekly: .init(utilization: 10, resetsAt: nil), fable: nil),
        ]))
        func activeFreshness() async -> UsageFreshness? {
            await service.accounts(configuration: fixture.configuration, now: fixture.now).first { $0.isActive }?.freshness
        }
        #expect(await activeFreshness() == .unavailable)

        // `burn reauth` for the active account, through the real sign-in path.
        let signIn = try #require(ClaudeSignIn(
            state: Data(#"{"oauthAccount":{"accountUuid":"active","emailAddress":"active@example.com"}}"#.utf8),
            shared: Data(#"{"claudeAiOauth":{"accessToken":"fresh-access","refreshToken":"fresh-refresh","expiresAt":1900000000000}}"#.utf8)
        ))
        #expect(try await fixture.switcher(vault: vault, shared: shared).saveSignIn(
            signIn,
            of: fixture.configuration.claudeProfiles[0],
            enrolledProfiles: fixture.configuration.claudeProfiles,
            now: fixture.now
        ))

        #expect(await activeFreshness() == .fresh)
    }

    @Test("the active profile reads the Keychain fresh, not the guard's earlier snapshot")
    func activeReadIsFresh() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        // The expiring standby comes first, so the guard reads the Keychain before the active
        // profile does. Claude Code renews the live login in between; the old token is refused.
        let configuration = try BurnConfiguration.decode(Data(
            #"{"claude_profiles":[{"account_uuid":"inactive","email":"inactive@example.com"},{"account_uuid":"active","email":"active@example.com"}]}"#.utf8
        ))
        let shared = StubSharedClaudeCredentialStore(
            data: Data(#"{"claudeAiOauth":{"accessToken":"expired-token","refreshToken":"old-refresh","expiresAt":1900000000000}}"#.utf8)
        )
        await shared.setAfterCheckRead { await shared.replace(liveKeychain) }
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"inactive-token","refreshToken":"inactive-refresh","expiresAt":1}}"#.utf8),
        ])
        let usage = ClaudeUsageSnapshot(fiveHour: .init(utilization: 20, resetsAt: nil), weekly: nil, fable: nil)
        let api = StubClaudeAPI(
            usageByToken: ["active-token": usage, "inactive-token": usage],
            rejectedTokens: ["expired-token"]
        )

        let accounts = await fixture.service(vault: vault, shared: shared, api: api)
            .accounts(configuration: configuration, now: fixture.now)

        #expect(await shared.checkReadCount == 1)
        // A 401 on the stale snapshot would read as rejected and switch away from a healthy login.
        #expect(accounts.first { $0.accountUUID == "active" }?.freshness == .fresh)
    }

    @Test("no guard Keychain read when no standby copy needs a refresh")
    func noGuardReadWithoutExpiringStandby() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = StubSharedClaudeCredentialStore(data: liveKeychain)
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"inactive-token","refreshToken":"inactive-refresh","expiresAt":1900000000000}}"#.utf8),
        ])

        _ = await fixture.service(vault: vault, shared: shared, api: StubClaudeAPI())
            .accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(await shared.checkReadCount == 0)
        #expect(await shared.readCount == 1)
    }

    @Test("reads the live identity under the switch lock, so a peer swap just before it cannot fool the poll")
    func readsActiveIdentityUnderLock() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = StubSharedClaudeCredentialStore(data: liveKeychain)
        // Inactive's vault copy is expiring, so the poll would refresh it if it took it for a standby.
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"old-token","refreshToken":"inactive-refresh","expiresAt":1}}"#.utf8),
        ])
        let usage = ClaudeUsageSnapshot(
            fiveHour: .init(utilization: 10, resetsAt: nil),
            weekly: .init(utilization: 30, resetsAt: nil),
            fable: nil
        )
        let api = StubClaudeAPI(
            usageByToken: ["inactive-live-token": usage, "new-token": usage],
            refreshed: renewedLogin
        )
        let statePath = fixture.state
        // A peer switch to inactive lands after the poll starts and before it takes the lock.
        let service = fixture.service(vault: vault, shared: shared, api: api, beforeLock: {
            try? Data(#"{"oauthAccount":{"accountUuid":"inactive","emailAddress":"inactive@example.com"}}"#.utf8)
                .write(to: statePath)
            await shared.replace(Data(
                #"{"claudeAiOauth":{"accessToken":"inactive-live-token","refreshToken":"inactive-live-refresh","expiresAt":1900000000000}}"#.utf8
            ))
        })

        let accounts = await service.accounts(configuration: fixture.configuration, now: fixture.now)
        let inactive = accounts.first { $0.accountUUID == "inactive" }
        let active = accounts.first { $0.accountUUID == "active" }

        // Refreshing the live login's vault twin would rotate the token Claude Code holds.
        #expect(await api.refreshedTokens.isEmpty)
        #expect(await vault.writes.isEmpty)
        // The live login's usage lands on the account that is live, not on the one before the swap.
        #expect(inactive?.isActive == true)
        #expect(inactive?.freshness == .fresh)
        #expect(inactive?.fiveHour?.utilization == 10)
        #expect(active?.isActive == false)
        #expect(active?.fiveHour == nil)
    }

    @Test("does not read credentials while a switch owns the shared lock")
    func skipsCredentialReadsDuringSwitch() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let lock = try ApplicationLock.acquire(at: fixture.directory.appending(path: "switch.lock"))
        defer { lock.release() }
        // The switch's own marker, there while it writes: not a half-finished one to settle.
        let journal = fixture.directory.appending(path: "switch-journal.json")
        try Data().write(to: journal)
        let shared = StubSharedClaudeCredentialStore(data: Data())
        let vault = MemoryClaudeCredentialVault(values: [:])

        let accounts = await fixture.service(
            vault: vault,
            shared: shared,
            api: StubClaudeAPI()
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.allSatisfy { $0.freshness == .unavailable })
        #expect(await shared.readCount == 0)
        #expect(await shared.checkReadCount == 0)
        #expect(FileManager.default.fileExists(atPath: journal.path))
    }

    static func plain(_ used: Double) -> ClaudeUsageSnapshot {
        ClaudeUsageSnapshot(fiveHour: nil, weekly: .init(utilization: used, resetsAt: nil), fable: nil)
    }

    @Test("another account's login under the live name is never read as that account's usage")
    func splitLoginIsNotCredited() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let api = StubClaudeAPI(usageByToken: ["inactive-token": Self.plain(40)])
        let vault = MemoryClaudeCredentialVault(values: ["inactive": Data(
            #"{"claude_ai_oauth":{"accessToken":"inactive-token","refreshToken":"r2","expiresAt":1900000000000}}"#.utf8)])
        let shared = StubSharedClaudeCredentialStore(data: Data(
            #"{"claudeAiOauth":{"accessToken":"inactive-token","refreshToken":"r2","expiresAt":1900000000000}}"#.utf8))

        let accounts = await fixture.service(vault: vault, shared: shared, api: api)
            .accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.map(\.freshness) == [.unavailable, .fresh])
        #expect(accounts.first?.weekly == nil)
        #expect(await api.usageCalls.count == 1)
    }

    @Test("the live account is read with another's copy unreadable, but never while a switch is unfinished", arguments: [false, true])
    func unreadableCopyDuringASwitch(unfinished: Bool) async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let api = StubClaudeAPI(usageByToken: ["active-token": Self.plain(40)])
        let vault = MemoryClaudeCredentialVault(values: [:], unreadable: ["inactive"])
        if unfinished { try Data().write(to: fixture.directory.appending(path: "switch-journal.json")) }

        let accounts = await fixture.service(vault: vault, shared: StubSharedClaudeCredentialStore(data: liveKeychain), api: api)
            .accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.map(\.freshness) == [unfinished ? .unavailable : .fresh, .malformed])
    }
}
