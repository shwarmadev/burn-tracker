import BurnCore
import Foundation
import Testing
@testable import BurnAccounts

@Suite("Checking the login a Claude switch moves to")
struct ClaudeSwitchTargetTests {
    @Test("refreshes an expiring target before activation")
    func refreshesTarget() async throws {
        let fixture = try SwitchFixture(targetExpiresAt: 1)
        defer { fixture.remove() }
        try await fixture.prepare()
        await fixture.api.setRefreshed(SwitchFixture.refreshedTarget)

        try await fixture.switchToTarget()

        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "refreshed-access")
        #expect(string("claude_ai_oauth.refreshToken", in: try await fixture.vault.load(accountUUID: fixture.target.accountUUID)) == "rotated-refresh")
        // Exactly one refresh, and its result is what got saved and activated.
        #expect(await fixture.api.refreshCount == 1)
    }

    @Test("a target whose renewed login could not be saved is not renewed")
    func noRenewalWithoutRoomToSave() async throws {
        let fixture = try SwitchFixture(targetExpiresAt: 1)
        defer { fixture.remove() }
        try await fixture.prepare()
        await fixture.api.setRefreshed(SwitchFixture.refreshedTarget)
        // Loads still work, but a save's chmod of the folder fails.
        let folder = fixture.root.appending(path: "credentials").path
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: folder) }

        await #expect(throws: ClaudeSwitchError.targetCheckFailed) { try await fixture.switchToTarget() }

        #expect(await fixture.api.refreshCount == 0)
    }

    @Test("a sign-in saved while the target renews is kept, and nothing goes live")
    func signInSavedDuringTheRenewal() async throws {
        let fixture = try SwitchFixture(targetExpiresAt: 1)
        defer { fixture.remove() }
        try await fixture.prepare()
        await fixture.api.setRefreshed(SwitchFixture.refreshedTarget)
        await fixture.api.setDuringRefresh {
            try? await fixture.saveCopy(of: fixture.target, access: "fresh-access", refresh: "fresh-refresh")
        }

        await #expect(throws: ClaudeSwitchError.targetCheckFailed) { try await fixture.switchToTarget() }

        let saved = try await fixture.vault.load(accountUUID: fixture.target.accountUUID)
        #expect(string("claude_ai_oauth.refreshToken", in: saved) == "fresh-refresh")
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "active-access")
    }

    @Test("a failed activation check stops the switch before anything goes live")
    func failedActivationCheckStopsSwitch() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()

        await #expect(throws: ClaudeSwitchError.targetCheckFailed) {
            _ = try await fixture.service.switchAccount(
                to: fixture.target,
                enrolledProfiles: [fixture.active, fixture.target],
                reason: .manual,
                now: fixture.now,
                activationCheck: { _ in false }
            )
        }
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "active-access")
        #expect(try fixture.log.entries().last?.outcome == ClaudeSwitchError.targetCheckFailed.code)
    }

    @Test("an automatic switch from another account than the live one stops before anything is written")
    func expectedActiveMismatchStopsSwitch() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            _ = try await fixture.service.switchAccount(
                to: fixture.target,
                enrolledProfiles: [fixture.active, fixture.target],
                reason: .manual,
                now: fixture.now,
                activationCheck: { _ in true },
                expectedActive: "someone-else"
            )
        }
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "active-access")
        // The live account itself: the switch goes ahead.
        let result = try await fixture.service.switchAccount(
            to: fixture.target,
            enrolledProfiles: [fixture.active, fixture.target],
            reason: .manual,
            now: fixture.now,
            activationCheck: { _ in true },
            expectedActive: fixture.active.accountUUID.uppercased()
        )
        #expect(result == .switched)
    }

    @Test("a no given while the switch runs is read right before the first live write")
    func activationCheckRunsAgainBeforeTheLiveWrite() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let seen = SeenSpend()

        await #expect(throws: ClaudeSwitchError.targetCheckFailed) {
            _ = try await fixture.service.switchAccount(
                to: fixture.target,
                enrolledProfiles: [fixture.active, fixture.target],
                reason: .manual,
                now: fixture.now,
                activationCheck: { spend in
                    seen.record(spend)
                    // Yes on the target check, then `budget clear` lands: no at the last step.
                    return seen.calls.count == 1
                }
            )
        }
        #expect(seen.calls.count == 2)
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "active-access")
    }

    @Test("a rate-limited answer hands the activation check no spend, and a passing check switches")
    func rateLimitedActivationCheckSeesNoSpend() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        await fixture.api.setUsageError(.httpStatus(429))
        let seen = SeenSpend()

        let result = try await fixture.service.switchAccount(
            to: fixture.target,
            enrolledProfiles: [fixture.active, fixture.target],
            reason: .manual,
            now: fixture.now,
            activationCheck: { spend in
                seen.record(spend)
                return true
            }
        )

        #expect(result == .switched)
        // Called again right before the first live write.
        #expect(seen.calls == [nil, nil])
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "target-access")
    }

    private static let targetCheckCases: [(ProviderAPIError?, ProviderAPIError?, ClaudeSwitchError)] = [
        (.httpStatus(401), nil, .targetUnavailable),
        (nil, .invalidGrant, .targetUnavailable),
        (.httpStatus(500), nil, .targetCheckFailed),
        (.invalidResponse, nil, .targetCheckFailed),
        (nil, .httpStatus(429), .targetCheckFailed),
    ]

    @Test("only a refused sign-in asks for a new one; anything else is a failed check", arguments: targetCheckCases)
    func classifiesTargetCheckFailures(
        usageError: ProviderAPIError?,
        refreshError: ProviderAPIError?,
        expected: ClaudeSwitchError
    ) async throws {
        let fixture = try SwitchFixture(targetExpiresAt: refreshError == nil ? nil : 1)
        defer { fixture.remove() }
        try await fixture.prepare()
        if let usageError { await fixture.api.setUsageError(usageError) }
        if let refreshError { await fixture.api.setRefreshError(refreshError) }

        await #expect(throws: expected) { try await fixture.switchToTarget() }
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "active-access")
        #expect(try fixture.log.entries().last?.outcome == expected.code)
    }

    /// (target copy's tokens and expiry, live Keychain payload, expected refusal). The fixture's
    /// live login holds `active-access` and `active-refresh`.
    private static let liveLoginCopyCases: [(copy: String, live: String?, error: ClaudeSwitchError)] = [
        // A mislabelled target copy holding the live login, expiring: refreshing it
        // rotates the refresh token Claude Code holds and signs it out.
        (#""accessToken":"active-access","refreshToken":"active-refresh","expiresAt":1"#, nil, .targetMayBeLiveLogin),
        // One live token is enough: each is compared on its own.
        (#""accessToken":"stale-access","refreshToken":"active-refresh","expiresAt":1"#, nil, .targetMayBeLiveLogin),
        (#""accessToken":"active-access","refreshToken":"stale-refresh","expiresAt":1"#, nil, .targetMayBeLiveLogin),
        // Not expiring: switching it in would leave the live tokens under the target's name.
        (#""accessToken":"active-access","refreshToken":"active-refresh","expiresAt":1900000000000"#, nil, .targetMayBeLiveLogin),
        // A live login holding no token proves nothing about its owner: refused before any refresh.
        (#""accessToken":"target-access","refreshToken":"target-refresh","expiresAt":1"#, #"{"claudeAiOauth":{}}"#, .invalidCredential),
        // A partial live login sharing a token with the copy: refused, but a reauth of the
        // target could not capture that login first, so it gets this error, not Reauth.
        (#""accessToken":"stale-access","refreshToken":"active-refresh","expiresAt":1"#, #"{"claudeAiOauth":{"refreshToken":"active-refresh"}}"#, .invalidCredential),
        (#""accessToken":"active-access","refreshToken":"stale-refresh","expiresAt":1"#, #"{"claudeAiOauth":{"accessToken":"active-access"}}"#, .invalidCredential),
    ]

    @Test(
        "a target copy Burn cannot prove differs from the live login is never refreshed or switched in",
        arguments: liveLoginCopyCases
    )
    func refusesTargetThatMayBeLiveLogin(copy: String, live: String?, error: ClaudeSwitchError) async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        let target = fixture.target
        let rawTarget = Data("""
            {"schema_version":1,"account_uuid":"\(target.accountUUID)","email":"\(target.email)","claude_ai_oauth":{\(copy)},"oauth_account":{"accountUuid":"\(target.accountUUID)","emailAddress":"\(target.email)"}}
            """.utf8)
        try await fixture.vault.save(rawTarget, accountUUID: target.accountUUID)
        if let live { await fixture.shared.replace(Data(live.utf8)) }
        let liveBefore = try await fixture.shared.read()
        let stateBefore = try await fixture.state.read()

        await #expect(throws: error) { try await fixture.switchToTarget() }
        #expect(await fixture.api.refreshCount == 0)
        #expect(await fixture.api.requestedUsageTokens.isEmpty)
        #expect(try await fixture.shared.read() == liveBefore)
        #expect(try await fixture.state.read() == stateBefore)
        #expect(try await fixture.vaultCopies() == [nil, rawTarget])
        #expect(try fixture.log.entries().last?.outcome == error.code)
        #expect(error.needsTargetSignIn == (error == .targetMayBeLiveLogin))
    }

    @Test("a switch stops before saving anything when .claude.json names another account at capture")
    func switchRefusesMismatchedIdentity() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let before = try await fixture.vaultCopies()
        await fixture.signInLandsAfterKeychainRead()
        let sharedAfterSignIn = Data(#"{"claudeAiOauth":{"accessToken":"signed-in-access","refreshToken":"signed-in-refresh"}}"#.utf8)

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) { try await fixture.switchToTarget() }
        #expect(try await fixture.vaultCopies() == before)
        // The sign-in that landed stays live: nothing replaced it.
        #expect(try await fixture.shared.read() == sharedAfterSignIn)
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
    }

    @Test("a bad .claude.json read refuses as unverified, so the next attempt switches")
    func switchRetriesAfterABadRead() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        // Read 1 is the switch's first `.claude.json` read; read 2 is its ownership check.
        await fixture.state.failReads([2])

        // The next poll retries `liveIdentityUnverified`.
        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) { try await fixture.switchToTarget() }
        let result = try await fixture.switchToTarget()
        #expect(result == .switched)
    }

    @Test("a sign-in to a third account that lands while the target refresh waits is refused and stays live")
    func signInDuringTargetRefreshStaysLive() async throws {
        let fixture = try SwitchFixture(targetExpiresAt: 1)
        defer { fixture.remove() }
        try await fixture.prepare()
        await fixture.api.setRefreshed(SwitchFixture.refreshedTarget)
        let third = SwitchFixture.third
        let thirdState = fixture.stateNaming(third)
        let activeBefore = try await fixture.vault.load(accountUUID: fixture.active.accountUUID)
        let shared = fixture.shared
        let state = fixture.state
        await fixture.api.setDuringRefresh {
            await shared.replace(SwitchFixture.thirdLogin)
            await state.replace(thirdState)
        }

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            try await fixture.service.switchAccount(
                to: fixture.target,
                enrolledProfiles: [fixture.active, fixture.target, third],
                reason: .manual,
                now: fixture.now
            )
        }
        // The new sign-in stays live, byte for byte, and nothing was saved under its name or the old one.
        #expect(try await fixture.shared.read() == SwitchFixture.thirdLogin)
        #expect(try await fixture.state.read() == thirdState)
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
        #expect(try await fixture.vault.load(accountUUID: fixture.active.accountUUID) == activeBefore)
        #expect(try await fixture.vault.load(accountUUID: third.accountUUID) == nil)
        // By design: the target's rotated tokens are its only valid copy, so they are kept.
        #expect(await fixture.api.refreshCount == 1)
        #expect(string("claude_ai_oauth.refreshToken", in: try await fixture.vault.load(accountUUID: fixture.target.accountUUID)) == "rotated-refresh")
    }
}
