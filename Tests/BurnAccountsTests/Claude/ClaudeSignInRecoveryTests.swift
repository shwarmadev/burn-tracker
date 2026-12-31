import BurnCore
import Foundation
import Testing
@testable import BurnAccounts

@Suite("A Claude sign-in when the live login is gone")
struct ClaudeSignInRecoveryTests {
    /// The real store over a fake `security`: a pause from an earlier failure, or the empty
    /// read itself, must not refuse the reauth's write.
    @Test("an active sign-in through the real store goes live over a missing or empty item, even after a pause", arguments: [nil, Data()])
    func activeSignInThroughRealStore(item: Data?) async throws {
        let runner = FakeKeychainRunner(item: item)
        let store = SecurityCLIClaudeCredentialStore(account: "tester", service: "test-item", runner: runner)
        // An earlier poll's failure pauses the store.
        await runner.failNextRead(.timesOut)
        await #expect(throws: ClaudeSharedCredentialError.timedOut) { _ = try await store.read() }
        await #expect(throws: ClaudeSharedCredentialError.disabled) { _ = try await store.read() }
        let fixture = try SwitchFixture(sharedStore: store)
        defer { fixture.remove() }

        #expect(try await fixture.signIn(to: fixture.active))
        let written = try #require(await runner.item)
        #expect(string("claudeAiOauth.accessToken", in: written) == "fresh-access")
        #expect(string("oauthAccount.accountUuid", in: try await fixture.state.read()) == fixture.active.accountUUID)
        #expect(try fixture.log.entries().map(\.outcome) == ["signed_in"])
    }

    @Test("an active sign-in goes live when the live Keychain item reads but holds no token", arguments: [
        #"{}"#,
        #"{"claudeAiOauth":{}}"#,
        #"{"claudeAiOauth":{"accessToken":"","refreshToken":""},"mcpOAuth":{"marker":"keep-shared"}}"#,
    ])
    func activeSignInWithTokenlessItem(document: String) async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        await fixture.shared.replace(Data(document.utf8))

        #expect(try await fixture.signIn(to: fixture.active))
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "fresh-access")
        #expect(string("oauthAccount.accountUuid", in: try await fixture.state.read()) == fixture.active.accountUUID)
        let saved = try #require(try await fixture.vault.load(accountUUID: fixture.active.accountUUID))
        #expect(string("claude_ai_oauth.accessToken", in: saved) == "fresh-access")
        #expect(fixture.signal.signalCount == 1)
        #expect(try fixture.log.entries().map(\.outcome) == ["signed_in"])
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
    }

    /// nil is an item that reads but is not JSON: it may hold more than a login, so it is left alone.
    @Test("an active sign-in over a live Keychain item it can't read or parse is saved, and writes nothing live", arguments: [
        ClaudeSharedCredentialError.unavailable, .timedOut, .disabled, nil,
    ])
    func activeSignInOverAnUnreadableItem(error: ClaudeSharedCredentialError?) async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        let liveState = try await fixture.state.read()
        if let error { await fixture.shared.failReads(error) } else { await fixture.shared.replace(Data("not json".utf8)) }

        await #expect(throws: ClaudeSwitchError.signInNotLive) { try await fixture.signIn(to: fixture.active) }
        #expect(await fixture.shared.writeCount == 0)
        #expect(await fixture.state.writeCount == 0)
        #expect(try await fixture.state.read() == liveState)
        #expect(string("claude_ai_oauth.accessToken", in: try await fixture.vault.load(accountUUID: fixture.active.accountUUID)) == "fresh-access")
        #expect(!fixture.isUnfinished)
    }

    @Test("a sign-in to another account than asked saves nothing and touches nothing live")
    func wrongAccountSignInSavesNothing() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        let liveShared = try await fixture.shared.read()

        await #expect(throws: ProviderAuthenticatorError.identityMismatch) {
            _ = try await fixture.service.saveSignIn(
                try SwitchFixture.scratchSignIn(of: fixture.active, access: "wrong-access"),
                of: fixture.target,
                enrolledProfiles: [fixture.active, fixture.target],
                now: fixture.now
            )
        }

        #expect(try await fixture.vaultCopies() == [nil, nil])
        #expect(try await fixture.shared.read() == liveShared)
    }

    @Test("a finished sign-in waits for the poll or switch that holds the lock")
    func signInWaitsForTheLock() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        let lock = try ApplicationLock.acquire(at: fixture.lockPath)
        let holder = Task {
            try await Task.sleep(for: .milliseconds(250))
            lock.release()
        }

        #expect(try await fixture.signIn(to: fixture.active))
        try await holder.value
    }

    /// Saving without the lock is safe: a poll that overwrites the save renewed a working copy.
    @Test("a sign-in that never gets the lock is saved but never goes live")
    func heldLockSavesWithoutGoingLive() async throws {
        let fixture = try SwitchFixture(signInLockWait: .milliseconds(300))
        defer { fixture.remove() }
        let lock = try ApplicationLock.acquire(at: fixture.lockPath)
        defer { lock.release() }
        let liveShared = try await fixture.shared.read()
        let liveState = try await fixture.state.read()

        await #expect(throws: ClaudeSwitchError.signInNotLive) { try await fixture.signIn(to: fixture.active) }
        #expect(string("claude_ai_oauth.accessToken", in: try await fixture.vault.load(accountUUID: fixture.active.accountUUID)) == "fresh-access")
        #expect(try await fixture.shared.read() == liveShared)
        #expect(try await fixture.state.read() == liveState)
        #expect(await fixture.shared.writeCount == 0)
        #expect(await fixture.state.writeCount == 0)
        #expect(fixture.signal.signalCount == 0)
        #expect(try fixture.log.entries().map(\.outcome) == [ClaudeSwitchError.signInNotLive.code])
    }

    @Test("a sign-in whose lock file can't be opened is saved but never goes live")
    func brokenLockFileSavesWithoutGoingLive() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        // A folder where the lock file goes can't be opened for writing.
        try FileManager.default.createDirectory(at: fixture.lockPath, withIntermediateDirectories: true)

        await #expect(throws: ClaudeSwitchError.signInNotLive) { try await fixture.signIn(to: fixture.active) }
        #expect(string("claude_ai_oauth.accessToken", in: try await fixture.vault.load(accountUUID: fixture.active.accountUUID)) == "fresh-access")
        #expect(await fixture.shared.writeCount == 0)
        #expect(await fixture.state.writeCount == 0)
    }

    /// `.claude.json` names the active account while the target's login is live, and the
    /// Keychain read that would settle it fails: going live would replace the target's login.
    @Test("a sign-in that can't check a half-finished switch is saved, writes nothing live and keeps the marker")
    func uncheckedSwitchKeepsSignInOffline() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepareBoth()
        await fixture.shared.replace(SwitchFixture.targetLogin)
        try fixture.leaveUnfinished()
        await fixture.shared.failCheckReads(1)

        await #expect(throws: ClaudeSwitchError.signInNotLive) { try await fixture.signIn(to: fixture.active) }
        #expect(try await fixture.shared.read() == SwitchFixture.targetLogin)
        #expect(await fixture.shared.writeCount == 0)
        #expect(await fixture.state.writeCount == 0)
        #expect(fixture.isUnfinished)
        #expect(string("claude_ai_oauth.accessToken", in: try await fixture.vault.load(accountUUID: fixture.active.accountUUID)) == "fresh-access")
        #expect(try fixture.log.entries().map(\.outcome) == [ClaudeSwitchError.signInNotLive.code])

        // The next poll's switch settles it: the target's login is live.
        #expect(try await fixture.switchToTarget() == .alreadyActive)
        #expect(!fixture.isUnfinished)
    }

    @Test("a saved copy that can't be read leaves a half-finished switch unsettled, even when another copy matches")
    func unreadableCopyNamesNoOwner() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        try Data("not json".utf8).write(to: fixture.root.appending(path: "credentials/\(fixture.active.accountUUID).json"))
        await fixture.shared.replace(SwitchFixture.targetLogin)
        try fixture.leaveUnfinished()

        // Not `recoveryRequired`, which would let a waiting sign-in go live.
        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) { try await fixture.switchToTarget() }
        #expect(await fixture.state.writeCount == 0)
        #expect(fixture.isUnfinished)
    }

    /// A's name in `.claude.json`, B's login live, C's copy unreadable.
    @Test("an unreadable copy keeps a sign-in to another account offline, and a sign-in to its own account settles it")
    func unreadableCopyKeepsSignInOffline() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        let profiles = [fixture.active, fixture.target, SwitchFixture.third]
        try await fixture.prepareBoth()
        try Data("not json".utf8).write(to: fixture.root.appending(path: "credentials/\(SwitchFixture.third.accountUUID).json"))
        await fixture.shared.replace(SwitchFixture.targetLogin)
        try fixture.leaveUnfinished()

        await #expect(throws: ClaudeSwitchError.signInNotLive) {
            try await fixture.service.saveSignIn(SwitchFixture.scratchSignIn(of: fixture.active, access: "fresh-access"),
                                                 of: fixture.active, enrolledProfiles: profiles, now: fixture.now)
        }
        #expect(try await fixture.shared.read() == SwitchFixture.targetLogin)
        #expect(await fixture.shared.writeCount == 0)
        #expect(await fixture.state.writeCount == 0)
        #expect(fixture.isUnfinished)
        #expect(string("claude_ai_oauth.accessToken", in: try await fixture.vault.load(accountUUID: fixture.active.accountUUID)) == "fresh-access")

        // A sign-in to C replaces its broken copy, still offline; the next resolve names B.
        await #expect(throws: ClaudeSwitchError.signInNotLive) {
            try await fixture.service.saveSignIn(SwitchFixture.scratchSignIn(of: SwitchFixture.third, access: "third-access"),
                                                 of: SwitchFixture.third, enrolledProfiles: profiles, now: fixture.now)
        }
        #expect(try await fixture.shared.read() == SwitchFixture.targetLogin)
        #expect(fixture.isUnfinished)
        #expect(try await fixture.service.switchAccount(to: fixture.target, enrolledProfiles: profiles, reason: .manual, now: fixture.now)
            == .alreadyActive)
        #expect(!fixture.isUnfinished)
        #expect(string("oauthAccount.accountUuid", in: try await fixture.state.read()) == fixture.target.accountUUID)
    }
}
