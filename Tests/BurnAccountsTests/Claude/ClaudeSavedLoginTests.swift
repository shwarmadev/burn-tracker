import BurnCore
import Foundation
import Testing
@testable import BurnAccounts

@Suite("Claude saved logins that are missing, broken or refused")
struct ClaudeSavedLoginTests {
    @Test("a vault copy that is missing or cannot be read is malformed, not stale, even with cached numbers", arguments: [
        nil,
        #"{"claude_ai_oauth":{"accessToken":"live"}}"#,
        "not json",
    ])
    func brokenVaultCopyIsMalformed(broken: String?) async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = StubSharedClaudeCredentialStore(data: Data())
        _ = await fixture.service(
            vault: MemoryClaudeCredentialVault(values: [
                "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"live","refreshToken":"refresh"}}"#.utf8),
            ]),
            shared: shared,
            api: StubClaudeAPI(usageByToken: [
                "live": .init(fiveHour: .init(utilization: 42, resetsAt: nil), weekly: nil, fable: nil),
            ])
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        let accounts = await fixture.service(
            vault: MemoryClaudeCredentialVault(values: broken.map { ["inactive": Data($0.utf8)] } ?? [:]),
            shared: shared,
            api: StubClaudeAPI()
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        let inactive = accounts.first { $0.accountUUID == "inactive" }
        #expect(inactive?.freshness == .malformed)
        #expect(inactive?.fiveHour?.utilization == 42)
    }

    /// The file store throws its own errors, which must read the same.
    @Test("a copy the file store rejects, or a folder in its place, is malformed, not stale, even with cached numbers", arguments: [false, true])
    func fileStoreRejectedCopyIsMalformed(isFolder: Bool) async throws {
        let active = "11111111-1111-4111-8111-111111111111", broken = "22222222-2222-4222-8222-222222222222"
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        try fixture.signIn(active)
        let configuration = try BurnConfiguration.decode(Data(
            #"{"claude_profiles":[{"account_uuid":"\#(active)","email":"active@example.com"},{"account_uuid":"\#(broken)","email":"broken@example.com"}]}"#.utf8
        ))
        let directory = fixture.directory.appending(path: "credentials/claude", directoryHint: .isDirectory)
        let vault = FileClaudeCredentialVault(directory: directory)
        try await vault.save(vaultCredential(uuid: broken, token: "broken"), accountUUID: broken)
        func poll(_ usage: [String: ClaudeUsageSnapshot] = [:]) async throws -> ClaudeAccountUsage {
            let service = fixture.service(vault: vault, shared: StubSharedClaudeCredentialStore(data: liveKeychain), api: StubClaudeAPI(usageByToken: usage))
            return try #require(await service.accounts(configuration: configuration, now: fixture.now).first { $0.accountUUID == broken })
        }
        let usage = ClaudeUsageSnapshot(fiveHour: .init(utilization: 42, resetsAt: nil), weekly: nil, fable: nil)
        #expect(try await poll(["broken": usage]).freshness == .fresh)

        let copy = directory.appending(path: "\(broken).json")
        if isFolder {
            // The read itself fails, before any validation.
            try FileManager.default.removeItem(at: copy)
            try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: false)
        } else {
            try Data("not json".utf8).write(to: copy)
        }

        let row = try await poll()
        #expect(row.freshness == .malformed)
        #expect(row.fiveHour?.utilization == 42)
    }

    /// The next poll may read it, so it asks for no sign-in; until then it can't be switched to.
    @Test("a saved login the disk fails to read is unavailable, neither broken nor usable on its old numbers")
    func aFailedReadIsNoBrokenLogin() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let usage = ClaudeUsageSnapshot(fiveHour: .init(utilization: 20, resetsAt: nil), weekly: nil, fable: nil)
        func poll(_ vault: MemoryClaudeCredentialVault) async throws -> ClaudeAccountUsage {
            let service = fixture.service(vault: vault, shared: StubSharedClaudeCredentialStore(data: liveKeychain),
                                          api: StubClaudeAPI(usageByToken: ["saved": usage]))
            return try #require(await service.accounts(configuration: fixture.configuration, now: fixture.now)
                .first { $0.accountUUID == "inactive" })
        }
        #expect(try await poll(.init(values: ["inactive": vaultCredential(uuid: "inactive", token: "saved")])).freshness == .fresh)

        let inactive = try await poll(.init(values: [:], unreadable: ["inactive"], error: POSIXError(.EIO)))

        #expect(inactive.freshness == .unavailable && !inactive.needsSignIn)
        #expect(inactive.fiveHour == usage.fiveHour)
    }

    @Test("a renewal never replaces a sign-in saved while the server was answering")
    func renewalKeepsANewerSignIn() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"old-token","refreshToken":"old-refresh","expiresAt":1}}"#.utf8),
        ])
        let signIn = vaultCredential(uuid: "inactive", token: "signed-in-token")
        let usage = ClaudeUsageSnapshot(fiveHour: .init(utilization: 20, resetsAt: nil), weekly: nil, fable: nil)
        let api = StubClaudeAPI(
            usageByToken: ["active-token": usage, "renewed-token": usage],
            refreshed: .init(accessToken: "renewed-token", refreshToken: "renewed", expiresAtMilliseconds: 1_900_000_000_000),
            duringRefresh: { await vault.save(signIn, accountUUID: "inactive") }
        )
        let service = fixture.service(
            vault: vault,
            shared: StubSharedClaudeCredentialStore(data: liveKeychain),
            api: api
        )

        let accounts = await service.accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(await api.refreshedTokens == ["old-token"])
        #expect(try await vault.load(accountUUID: "inactive") == signIn)
        #expect(await vault.writes == ["inactive"], "only the sign-in was saved")
        #expect(accounts.last?.freshness == .fresh, "this poll still reads usage")
    }

    @Test("a refresh token the server rejects asks for a new sign-in and keeps the last numbers on screen")
    func rejectedRefreshKeepsCachedUsage() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = StubSharedClaudeCredentialStore(data: liveKeychain)
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"live","refreshToken":"refresh"}}"#.utf8),
        ])
        _ = await fixture.service(
            vault: vault,
            shared: shared,
            api: StubClaudeAPI(usageByToken: [
                "live": .init(fiveHour: .init(utilization: 42, resetsAt: nil), weekly: nil, fable: nil),
            ])
        ).accounts(configuration: fixture.configuration, now: fixture.now)
        await vault.save(
            Data(#"{"claude_ai_oauth":{"accessToken":"live","refreshToken":"superseded","expiresAt":1}}"#.utf8),
            accountUUID: "inactive"
        )

        let accounts = await fixture.service(
            vault: vault,
            shared: shared,
            api: StubClaudeAPI(refreshError: .invalidGrant)
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        let inactive = accounts.first { $0.accountUUID == "inactive" }
        #expect(inactive?.freshness == .rejected)
        #expect(await vault.writes == ["inactive"], "only the test's own save")
        #expect(inactive?.fiveHour?.utilization == 42)
    }

    @Test("a refresh outage, a bad request or an answer with no login is not treated as a dead sign-in", arguments: [
        ProviderAPIError.httpStatus(400), .httpStatus(401), .httpStatus(429), .httpStatus(500), .httpStatus(503), .invalidCredential,
    ])
    func transientRefreshFailureIsNotRejected(error: ProviderAPIError) async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        let shared = StubSharedClaudeCredentialStore(data: liveKeychain)
        let vault = MemoryClaudeCredentialVault(values: expiringStandby)

        let accounts = await fixture.service(
            vault: vault,
            shared: shared,
            api: StubClaudeAPI(refreshError: error)
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.first { $0.accountUUID == "inactive" }?.freshness == .unavailable)
    }

    @Test("nothing is marked rejected while the active account is unknown", arguments: [
        "{}",
        #"{"oauthAccount":{"accountUuid":"","emailAddress":""}}"#,
    ])
    func unknownActiveIdentityIsNotRejected(state: String) async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        try Data(state.utf8).write(to: fixture.state)
        let shared = StubSharedClaudeCredentialStore(data: liveKeychain)
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"old","refreshToken":"superseded","expiresAt":1}}"#.utf8),
        ])

        let api = StubClaudeAPI(refreshError: .invalidGrant)
        let accounts = await fixture.service(
            vault: vault,
            shared: shared,
            api: api
        ).accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.first { $0.accountUUID == "inactive" }?.freshness == .unavailable)
        // Any vault copy could be the live login's superseded twin, so none is refreshed.
        #expect(await api.refreshedTokens.isEmpty)
    }

    @Test("an unknown freshness decodes as stale so older viewers keep working")
    func unknownFreshnessDecodesAsStale() throws {
        let decoded = try JSONDecoder().decode([UsageFreshness].self, from: Data(#"["fresh","rejected","future-state"]"#.utf8))
        #expect(decoded == [.fresh, .rejected, .stale])
    }
}
