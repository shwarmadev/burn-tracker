import BurnCore
import Foundation
import Testing
@testable import BurnAccounts

@Suite("Claude account service")
struct ClaudeAccountServiceTests {
    @Test("polls every profile and refreshes only expiring credentials")
    func pollsAndRefreshesProfiles() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = StubSharedClaudeCredentialStore(data: Data(
            #"{"claudeAiOauth":{"accessToken":"active-token","refreshToken":"active-refresh","expiresAt":1900000000000,"rateLimitTier":"tier-5x"}}"#.utf8
        ))
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(
                #"{"schema_version":1,"account_uuid":"inactive","email":"inactive@example.com","claude_ai_oauth":{"accessToken":"old-token","refreshToken":"inactive-refresh","expiresAt":1,"rateLimitTier":"tier-20x"},"oauth_account":{"accountUuid":"inactive","emailAddress":"inactive@example.com"}}"#.utf8
            ),
        ])
        let api = StubClaudeAPI(
            usageByToken: [
                "active-token": .init(
                    fiveHour: .init(utilization: 20, resetsAt: nil),
                    weekly: .init(utilization: 80, resetsAt: nil),
                    fable: nil
                ),
                "new-token": .init(
                    fiveHour: .init(utilization: 10, resetsAt: nil),
                    weekly: .init(utilization: 30, resetsAt: nil),
                    fable: nil
                ),
            ],
            refreshed: renewedLogin
        )

        let accounts = await fixture.service(vault: vault, shared: shared, api: api).accounts(
            configuration: fixture.configuration,
            now: fixture.now
        )

        #expect(accounts.map(\.freshness) == [.fresh, .fresh])
        #expect(accounts.first?.isActive == true)
        #expect(accounts.last?.weekly?.utilization == 30)
        #expect(accounts.map(\.plan) == ["tier-5x", "tier-20x"])
        #expect(await shared.data == Data(
            #"{"claudeAiOauth":{"accessToken":"active-token","refreshToken":"active-refresh","expiresAt":1900000000000,"rateLimitTier":"tier-5x"}}"#.utf8
        ))
        // The active profile's own read, and the guard's check before the standby refresh.
        #expect(await shared.readCount == 1)
        #expect(await shared.checkReadCount == 1)
        #expect(await shared.writeCount == 0)
        #expect(await vault.writes == ["inactive"])
        #expect(await api.refreshedTokens == ["old-token"])
    }

    @Test("makes one usage call per account per poll, asking for reset credits only when tracked", arguments: [false, true])
    func oneUsageCallPerAccount(track: Bool) async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = StubSharedClaudeCredentialStore(data: liveKeychain)
        let vault = MemoryClaudeCredentialVault(values: ["inactive": vaultCredential(uuid: "inactive", token: "inactive-token")])
        let grant = ClaudeResetGrant(id: "g1", expiresAt: fixture.now.addingTimeInterval(86_400), resetsLeft: 2, usableNow: true, useRequiresLimit: true)
        let snapshot = ClaudeUsageSnapshot(
            fiveHour: nil, weekly: .init(utilization: 50, resetsAt: nil), fable: nil,
            extraUsage: .init(enabled: true, usedMinor: 500, limitMinor: nil, currency: "USD", decimals: 2),
            resetGrants: track ? [grant] : nil
        )
        let api = StubClaudeAPI(usageByToken: ["active-token": snapshot, "inactive-token": snapshot])
        let configuration = try BurnConfiguration.decode(Data(
            #"{"track_reset_credits":\#(track),"claude_profiles":[{"account_uuid":"active","email":"active@example.com"},{"account_uuid":"inactive","email":"inactive@example.com"}]}"#.utf8
        ))
        #expect(configuration.trackResetCredits == track)

        let service = fixture.service(vault: vault, shared: shared, api: api)
        _ = await service.accounts(configuration: configuration, now: fixture.now)

        let calls = await api.usageCalls
        #expect(calls.map(\.token).sorted() == ["active-token", "inactive-token"])
        #expect(calls.allSatisfy { $0.resetCredits == track })
        #expect(await api.refreshedTokens.isEmpty)
        // The poll's cache is the engine's and the reset executor's only source: spend always, grants only when tracked.
        let cache = try JSONSerialization.jsonObject(with: Data(contentsOf: fixture.cache)) as! [String: Any]
        let usage = ((cache["accounts"] as! [String: Any])["inactive"] as! [String: Any])["usage"] as! [String: Any]
        #expect((usage["extraUsage"] as? [String: Any])?["usedMinor"] as? Double == 500)
        #expect(((usage["resetGrants"] as? [[String: Any]])?.map { $0["id"] as? String }) == (track ? ["g1"] : nil))
    }

    /// What a build from before `extraUsageEnabled` requires of each cached account's usage: one account it cannot read
    /// loses it every account.
    private struct OlderCache: Decodable {
        struct Entry: Decodable { let usage: Usage }
        struct Usage: Decodable { let weekly: UsageWindow?; let extraUsage: Extra? }
        struct Extra: Decodable { let enabled: Bool; let usedMinor: Double; let currency: String; let decimals: Int }
        let accounts: [String: Entry]
    }

    @Test("keeps the cache readable by an older build when an answer names no paid amount")
    func unknownSpendStaysReadable() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let usage = ClaudeUsageSnapshot(fiveHour: nil, weekly: .init(utilization: 50, resetsAt: nil), fable: nil, extraUsageEnabled: true)
        let configuration = try BurnConfiguration.decode(Data(
            #"{"claude_profiles":[{"account_uuid":"active","email":"active@example.com"}]}"#.utf8
        ))

        let service = fixture.service(vault: MemoryClaudeCredentialVault(values: [:]), shared: StubSharedClaudeCredentialStore(data: liveKeychain),
                                      api: StubClaudeAPI(usageByToken: ["active-token": usage]))
        _ = await service.accounts(configuration: configuration, now: fixture.now)

        let data = try Data(contentsOf: fixture.cache)
        let older = try JSONDecoder().decode(OlderCache.self, from: data)
        #expect(older.accounts["active"]?.usage.weekly?.utilization == 50)
        #expect(older.accounts["active"]?.usage.extraUsage == nil)
        let cache = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let kept = ((cache["accounts"] as! [String: Any])["active"] as! [String: Any])["usage"] as! [String: Any]
        #expect(kept["extraUsageEnabled"] as? Bool == true)
    }

    @Test("two accounts with one email: only the one the live login's UUID names is active", arguments: [false, true])
    func sameEmailAccounts(switchRunning: Bool) async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        try Data(#"{"oauthAccount":{"accountUuid":"ACTIVE","emailAddress":"active@example.com"}}"#.utf8)
            .write(to: fixture.state)
        let configuration = try BurnConfiguration.decode(Data(
            #"{"claude_profiles":[{"account_uuid":"twin","email":"active@example.com"},{"account_uuid":"active","email":"active@example.com"}]}"#.utf8
        ))
        let service = fixture.service(
            vault: MemoryClaudeCredentialVault(values: [:]),
            shared: StubSharedClaudeCredentialStore(data: liveKeychain),
            api: StubClaudeAPI()
        )
        // While a switch holds the lock, the cached rows follow the same rule.
        let lock = switchRunning ? try ApplicationLock.acquire(at: fixture.directory.appending(path: "switch.lock")) : nil
        defer { lock?.release() }

        let accounts = await service.accounts(configuration: configuration, now: fixture.now)

        #expect(accounts.filter(\.isActive).map(\.accountUUID) == ["active"])
    }

    @Test("a live login is only ever counted as one account: its UUID decides, and an email only when one account has it",
          arguments: [
              (#"{"accountUuid":"stranger","emailAddress":"shared@example.com"}"#, [String]()),
              (#"{"emailAddress":"shared@example.com"}"#, []),
              (#"{"emailAddress":"ALONE@example.com"}"#, ["alone"]),
          ])
    func liveLoginIsOneAccount(live: String, active: [String]) async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        try Data(#"{"oauthAccount":\#(live)}"#.utf8).write(to: fixture.state)
        let configuration = try BurnConfiguration.decode(Data(#"""
        {"claude_profiles":[{"account_uuid":"one","email":"shared@example.com"},
         {"account_uuid":"two","email":"shared@example.com"},
         {"account_uuid":"alone","email":"alone@example.com"}]}
        """#.utf8))
        let service = fixture.service(
            vault: MemoryClaudeCredentialVault(values: [:]),
            shared: StubSharedClaudeCredentialStore(data: liveKeychain),
            api: StubClaudeAPI()
        )
        #expect(await service.accounts(configuration: configuration, now: fixture.now).filter(\.isActive).map(\.accountUUID) == active)
    }

    @Test("matches the live login whatever the UUID case and never refreshes it or its vault twin, which could revoke it in Claude Code")
    func matchesLiveLoginAcrossUUIDCase() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        // The state names the live login in upper case and with an email no profile has, so only
        // a case-insensitive UUID match can tell it apart from its vault copy.
        try Data(#"{"oauthAccount":{"accountUuid":"ACTIVE","emailAddress":"renamed@example.com"}}"#.utf8)
            .write(to: fixture.state)
        let expiring = #"{"claudeAiOauth":{"accessToken":"active-token","refreshToken":"active-refresh","expiresAt":1}}"#
        let shared = StubSharedClaudeCredentialStore(data: Data(expiring.utf8))
        let api = StubClaudeAPI(refreshed: renewedLogin)

        let accounts = await fixture.service(
            vault: MemoryClaudeCredentialVault(values: [
                "active": Data(expiring.replacingOccurrences(of: "claudeAiOauth", with: "claude_ai_oauth").utf8),
            ]),
            shared: shared,
            api: api
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        let active = accounts.first { $0.accountUUID == "active" }
        #expect(active?.isActive == true)
        #expect(active?.freshness == .unavailable)
        #expect(await api.refreshedTokens.isEmpty)
        #expect(await shared.writeCount == 0)
    }

    @Test("a token refused outright marks the sign-in rejected, live or not; a rate limit or an outage does not", arguments: [
        (401, UsageFreshness.rejected), (429, .unavailable), (500, .unavailable), (503, .unavailable),
    ])
    func refusedUsageRead(status: Int, freshness: UsageFreshness) async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"inactive-token","refreshToken":"r2","expiresAt":1900000000000}}"#.utf8),
        ])

        let accounts = await fixture.service(
            vault: vault,
            shared: StubSharedClaudeCredentialStore(data: liveKeychain),
            api: StubClaudeAPI(usageError: .httpStatus(status))
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.map(\.freshness) == [freshness, freshness])
    }

    @Test("uses the last successful snapshot when a later poll fails")
    func fallsBackToStaleSnapshot() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = StubSharedClaudeCredentialStore(data: Data(
            #"{"claudeAiOauth":{"accessToken":"active-token","refreshToken":"refresh"}}"#.utf8
        ))
        let vault = MemoryClaudeCredentialVault(values: [:])
        let successfulAPI = StubClaudeAPI(usageByToken: [
            "active-token": .init(
                fiveHour: .init(utilization: 42, resetsAt: nil),
                weekly: nil,
                fable: nil
            ),
        ])
        _ = await fixture.service(vault: vault, shared: shared, api: successfulAPI).accounts(
            configuration: fixture.configuration,
            now: fixture.now
        )

        let accounts = await fixture.service(
            vault: vault,
            shared: shared,
            api: StubClaudeAPI()
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.first?.freshness == .stale)
        #expect(accounts.first?.fiveHour?.utilization == 42)
    }
}
