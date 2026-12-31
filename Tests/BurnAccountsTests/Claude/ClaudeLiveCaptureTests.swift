import BurnCore
import Foundation
import Testing
@testable import BurnAccounts

@Suite("Saving the live Claude login before it is replaced")
struct ClaudeLiveCaptureTests {
    // MARK: The identity-checked live capture (ClaudeCredentialDocuments.liveCapture)

    private func liveCapture(_ fixture: SwitchFixture, profiles: [ClaudeProfile]) async throws -> (accountUUID: String, data: Data) {
        try await ClaudeCredentialDocuments.liveCapture(shared: fixture.shared, state: fixture.state, profiles: profiles)
    }

    @Test("live capture returns the enrolled active account's login")
    func liveCaptureReturnsActiveLogin() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }

        let captured = try await liveCapture(fixture, profiles: [fixture.active, fixture.target])

        #expect(captured.accountUUID == fixture.active.accountUUID)
        #expect(string("claude_ai_oauth.accessToken", in: captured.data) == "active-access")
        #expect(string("oauth_account.emailAddress", in: captured.data) == fixture.active.email)
    }

    @Test("live capture of an account not enrolled, or with no accountUuid, is nothing to capture", arguments: [
        nil,
        #"{"oauthAccount":{"emailAddress":"someone@example.com"}}"#,
        #"{"preferences":{"marker":"keep-state"}}"#,
    ])
    func liveCaptureSkipsUnenrolled(state: String?) async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        if let state { await fixture.state.replace(Data(state.utf8)) }

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            _ = try await liveCapture(fixture, profiles: state == nil ? [fixture.target] : [fixture.active, fixture.target])
        }
    }

    @Test("live capture refuses when .claude.json cannot be read again after the Keychain")
    func liveCaptureRefusesUnreadableIdentity() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        await fixture.state.failReads([2])

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            _ = try await liveCapture(fixture, profiles: [fixture.active, fixture.target])
        }
    }

    @Test("live capture refuses when a sign-in lands while the Keychain is read")
    func liveCaptureRefusesIdentityChangedMidCapture() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        // The tokens read are the old account's; saved under the target they would replace its copy.
        await fixture.signInLandsAfterKeychainRead()

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            _ = try await liveCapture(fixture, profiles: [fixture.active, fixture.target])
        }
    }

    @Test("live capture refuses, not skips, when .claude.json names no one before the Keychain read and an enrolled account after it")
    func liveCaptureRefusesIdentityAppearingMidCapture() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        let state = fixture.state
        let active = fixture.active
        await state.replace(Data(#"{"preferences":{"marker":"keep-state"}}"#.utf8))
        await fixture.shared.setAfterRead {
            await state.replace(Data("""
            {"oauthAccount":{"accountUuid":"\(active.accountUUID)","emailAddress":"\(active.email)"}}
            """.utf8))
        }

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            _ = try await liveCapture(fixture, profiles: [fixture.active, fixture.target])
        }
    }

    @Test("live capture refuses when .claude.json is malformed on either read", arguments: [
        (#"{"oauthAccount":{"accountUuid":"#, #"{"preferences":{"marker":"keep-state"}}"#),
        ("", #"{"preferences":{"marker":"keep-state"}}"#),
        (#"{"preferences":{"marker":"keep-state"}}"#, #"{"oauthAccount":{"accountUu"#),
    ])
    func liveCaptureRefusesMalformedState(first: String, second: String) async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        let state = fixture.state
        await state.replace(Data(first.utf8))
        await fixture.shared.setAfterRead { await state.replace(Data(second.utf8)) }

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            _ = try await liveCapture(fixture, profiles: [fixture.active, fixture.target])
        }
    }

    @Test("live capture refuses a Keychain payload that is not JSON, even when .claude.json names no one")
    func liveCaptureRefusesMalformedKeychainPayload() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        await fixture.state.replace(Data(#"{"oauthAccount":{"emailAddress":"someone@example.com"}}"#.utf8))
        await fixture.shared.replace(Data("not json".utf8))

        let refusal = await #expect(throws: (any Error).self) {
            _ = try await liveCapture(fixture, profiles: [fixture.active, fixture.target])
        }
        // The payload's own parse error, never "not enrolled", which means there is nothing to capture.
        #expect((refusal as? CocoaError)?.code == .propertyListReadCorrupt)
    }

    @Test("a same-account token rotation while the target refresh waits is left live, and the next attempt saves it and switches")
    func sameAccountRotationIsKeptThenSwitches() async throws {
        let fixture = try SwitchFixture(targetExpiresAt: 1)
        defer { fixture.remove() }
        try await fixture.prepare()
        await fixture.api.setRefreshed(SwitchFixture.refreshedTarget)
        let shared = fixture.shared
        await fixture.api.setDuringRefresh { await shared.replace(SwitchFixture.rotatedActive) }

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) { try await fixture.switchToTarget() }
        // Installing the target over the rotated login would lose it.
        #expect(try await fixture.shared.read() == SwitchFixture.rotatedActive)
        #expect(await fixture.shared.writeCount == 0)
        #expect(await fixture.state.writeCount == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
        // By design: the target's rotated tokens are its only valid copy, so they are kept.
        #expect(string("claude_ai_oauth.refreshToken", in: try await fixture.vault.load(accountUUID: fixture.target.accountUUID)) == "rotated-refresh")

        let result = try await fixture.switchToTarget()
        #expect(result == .switched)
        let saved = try await fixture.vault.load(accountUUID: fixture.active.accountUUID)
        #expect(string("claude_ai_oauth.accessToken", in: saved) == "active-access-2")
        #expect(string("claude_ai_oauth.refreshToken", in: saved) == "active-refresh-2")
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "refreshed-access")
        #expect(await fixture.api.refreshCount == 1)
    }

    /// Keychain changes after the first read: both tokens, the refresh token alone, or only
    /// another key. Any byte that differs stops the switch.
    private static let changedLogins: [Data] = [
        SwitchFixture.rotatedActive,
        Data(#"{"claudeAiOauth":{"accessToken":"active-access","refreshToken":"active-refresh-2"},"mcpOAuth":{"marker":"keep-shared"}}"#.utf8),
        Data(#"{"claudeAiOauth":{"accessToken":"active-access","refreshToken":"active-refresh"},"mcpOAuth":{"marker":"changed"}}"#.utf8),
        // Another account's sign-in, landed before `.claude.json` names it: the target's own saved tokens.
        Data(#"{"claudeAiOauth":{"accessToken":"target-access","refreshToken":"target-refresh"}}"#.utf8),
    ]

    @Test("a Keychain change right after the switch's first read is left live, not overwritten", arguments: changedLogins)
    func leavesLoginRotatedAfterFirstRead(changed: Data) async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let shared = fixture.shared
        await shared.setAfterRead { await shared.replace(changed) }

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) { try await fixture.switchToTarget() }
        #expect(try await fixture.shared.read() == changed)
        #expect(await fixture.shared.writeCount == 0)
        #expect(await fixture.state.writeCount == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
        // Only what the proof covers is saved: the first read, under the account `.claude.json`
        // named before and after it.
        let saved = try await fixture.vault.load(accountUUID: fixture.active.accountUUID)
        #expect(string("claude_ai_oauth.accessToken", in: saved) == "active-access")
        // The failed attempt is logged with the retryable code.
        #expect(try fixture.log.entries().map(\.outcome) == ["live_identity_unverified"])
    }

    @Test("a token rotation while the outgoing copy is saved is left live, not overwritten")
    func leavesLoginRotatedDuringOutgoingSave() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let shared = fixture.shared
        let vault = HookedClaudeVault(base: fixture.vault) { accountUUID in
            if accountUUID == fixture.active.accountUUID { await shared.replace(SwitchFixture.rotatedActive) }
        }
        let service = ClaudeSwitchService(
            vault: vault,
            sharedCredentials: fixture.shared,
            state: fixture.state,
            api: fixture.api,
            lockPath: fixture.lockPath,
            journalPath: fixture.journal,
            sessionSignal: fixture.signal,
            log: fixture.log,
            sleepHold: .awake,
            host: "test-host"
        )

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            try await service.switchAccount(
                to: fixture.target,
                enrolledProfiles: [fixture.active, fixture.target],
                reason: .manual,
                now: fixture.now
            )
        }
        #expect(await vault.savedAccounts == [fixture.active.accountUUID], "the rotation landed after the outgoing save")
        #expect(try await fixture.shared.read() == SwitchFixture.rotatedActive)
        #expect(await fixture.shared.writeCount == 0)
        #expect(await fixture.state.writeCount == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
    }

    /// The re-read uses `checkRead`, which never turns the real store off, and a failure is
    /// unverified (retried, not latched), so one Keychain hiccup cannot stop automatic switching.
    @Test("a Keychain re-read that fails stops the switch before anything live is written, as a retried refusal")
    func refusesWhenReReadFails() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let originalShared = try await fixture.shared.read()
        let shared = fixture.shared
        let checkReadsBefore = await shared.checkReadCount
        await shared.setAfterRead { await shared.failReads(StubFailure.expected) }

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) { try await fixture.switchToTarget() }
        #expect(await shared.checkReadCount == checkReadsBefore + 1, "the re-read is a checkRead")
        await shared.failReads(nil)
        #expect(try await fixture.shared.read() == originalShared)
        #expect(await fixture.shared.writeCount == 0)
        #expect(await fixture.state.writeCount == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
    }

    // MARK: Burn owns the identity it writes, nothing else in the live files

    @Test("a live login saved as another account's stops the switch before anything is saved, refreshed or written")
    func splitLoginAlreadyThereIsNotCaptured() async throws {
        let fixture = try SwitchFixture(targetExpiresAt: 1)
        defer { fixture.remove() }
        try await fixture.prepareBoth()
        try await fixture.saveCopy(of: SwitchFixture.third, access: "third-access", refresh: "third-refresh")
        await fixture.shared.replace(SwitchFixture.thirdLogin)
        let copies = try await fixture.vaultCopies()

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) {
            try await fixture.service.switchAccount(
                to: fixture.target, enrolledProfiles: [fixture.active, fixture.target, SwitchFixture.third], reason: .manual, now: fixture.now)
        }
        #expect(try await fixture.vaultCopies() == copies)
        #expect(await fixture.api.refreshCount == 0)
        #expect(try await fixture.shared.read() == SwitchFixture.thirdLogin)
        #expect(await fixture.state.writeCount == 0)
        #expect(!fixture.isUnfinished)
    }

    @Test("a sign-in that lands before a switch is verified stays live, and the switch reads as unfinished")
    func rollbackLeavesANewerSignInLive() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let (shared, state) = (fixture.shared, fixture.state)
        let thirdState = fixture.stateNaming(SwitchFixture.third)
        // After the switch's second read, the one that shows the target's login is live.
        await shared.setAfterRead {
            await shared.setAfterRead {
                await shared.replace(SwitchFixture.thirdLogin)
                await state.replace(thirdState)
            }
        }

        await #expect(throws: ClaudeSwitchError.recoveryRequired) { try await fixture.switchToTarget() }
        #expect(try await shared.read() == SwitchFixture.thirdLogin)
        #expect(try await state.read() == thirdState)
        #expect(fixture.isUnfinished)
        #expect(try fixture.log.entries().map(\.outcome) == ["recovery_required"])
    }

    @Test("a newer sign-in of the account just switched to stays live when the switch can't be verified")
    func rollbackLeavesTheSameAccountsNewerSignIn() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let (shared, state) = (fixture.shared, fixture.state)
        let newer = Data(#"{"claudeAiOauth":{"accessToken":"newer-access","refreshToken":"newer-refresh"}}"#.utf8)
        // `.claude.json` names the target before and after, so only the login shows it.
        await shared.setAfterRead {
            await shared.setAfterRead {
                await shared.replace(newer)
                await state.failNextRead()
            }
        }

        await #expect(throws: ClaudeSwitchError.recoveryRequired) { try await fixture.switchToTarget() }
        #expect(try await shared.read() == newer)
        #expect(fixture.isUnfinished)
    }

    @Test("a sign-in that lands while a half-finished switch is settled is never renamed")
    func recoveryLeavesANewerSignIn() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepareBoth()
        let (shared, state) = (fixture.shared, fixture.state)
        let thirdState = fixture.stateNaming(SwitchFixture.third)
        await shared.replace(SwitchFixture.targetLogin)
        try fixture.leaveUnfinished()
        await shared.setAfterCheckRead {
            await shared.replace(SwitchFixture.thirdLogin)
            await state.replace(thirdState)
        }

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) { try await fixture.switchToTarget() }
        #expect(try await shared.read() == SwitchFixture.thirdLogin)
        #expect(try await state.read() == thirdState)
        #expect(fixture.isUnfinished)
    }

    /// The live login may be the unreadable account's, unless the named account's own copy holds it.
    @Test("another account's unreadable copy stops a switch, unless the live login is provably the named account's",
          arguments: [false, true])
    func unreadableCopyStopsASwitch(proven: Bool) async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepareBoth()
        if !proven { try await fixture.saveCopy(of: fixture.active, access: "old-access", refresh: "old-refresh") }
        try Data("not json".utf8).write(to: fixture.root.appending(path: "credentials/\(SwitchFixture.third.accountUUID).json"))
        let live = try await fixture.shared.read()
        func move() async throws {
            _ = try await fixture.service.switchAccount(
                to: fixture.target, enrolledProfiles: [fixture.active, fixture.target, SwitchFixture.third], reason: .manual, now: fixture.now)
        }

        if proven {
            try await move()
            #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "target-access")
        } else {
            await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) { try await move() }
            #expect(try await fixture.shared.read() == live)
            #expect(string("claude_ai_oauth.accessToken", in: try await fixture.vault.load(accountUUID: fixture.active.accountUUID))
                == "old-access")
        }
    }

    /// `.claude.json` naming `profile`, with a preference Claude Code saved since the switch began.
    private static func newerState(naming profile: ClaudeProfile) -> Data {
        Data(#"{"oauthAccount":{"accountUuid":"\#(profile.accountUUID)","emailAddress":"\#(profile.email)"},"preferences":{"marker":"newer"}}"#.utf8)
    }

    @Test("a preference saved while the target is checked survives the switch")
    func switchKeepsAConcurrentPreference() async throws {
        let fixture = try SwitchFixture(targetExpiresAt: 1)
        defer { fixture.remove() }
        try await fixture.prepare()
        await fixture.api.setRefreshed(SwitchFixture.refreshedTarget)
        let state = fixture.state
        let newer = Self.newerState(naming: fixture.active)
        await fixture.api.setDuringRefresh { await state.replace(newer) }

        try await fixture.switchToTarget()
        #expect(try await state.read() == Self.newerState(naming: fixture.target))
    }

    @Test("a preference saved while the switch is verified survives the rollback")
    func rollbackKeepsAConcurrentPreference() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let (shared, state) = (fixture.shared, fixture.state)
        let original = try await shared.read()
        let newer = Self.newerState(naming: fixture.target)
        await shared.setAfterRead {
            await shared.setAfterRead {
                await state.replace(newer)
                await state.failNextRead()
            }
        }

        await #expect(throws: ClaudeSwitchError.activationFailed(.claudeStateVerification)) { try await fixture.switchToTarget() }
        #expect(try await state.read() == Self.newerState(naming: fixture.active))
        #expect(try await shared.read() == original)
        #expect(!fixture.isUnfinished)
    }

    @Test("a switch is logged at the moment the new login took over, not when it was asked for")
    func logsTheTakeover() async throws {
        let uptime = StubUptime()
        let fixture = try SwitchFixture(targetExpiresAt: 1, uptime: uptime)
        defer { fixture.remove() }
        try await fixture.prepare()
        await fixture.api.setRefreshed(SwitchFixture.refreshedTarget)
        await fixture.api.setDuringRefresh { uptime.advance(by: .seconds(18)) }

        try await fixture.switchToTarget()
        #expect(fixture.log.lastTakeover() == fixture.now + 18)
    }
}
