import BurnCore
import Foundation
import Testing
@testable import BurnAccounts

@Suite("Signing in to a Claude account again")
struct ClaudeSignInTests {
    // MARK: Reauth of the active account

    @Test("the live login is usable only when it reads, has both tokens and has not expired, using a check read")
    func liveLoginUsable() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        let active = fixture.active.accountUUID
        let future = Int64(fixture.now.timeIntervalSince1970 * 1_000) + 60_000
        let past = Int64(fixture.now.timeIntervalSince1970 * 1_000) - 1

        #expect(await fixture.service.liveLoginUsable(of: active, now: fixture.now), "no expiry is not expired")
        await fixture.shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"a","refreshToken":"r","expiresAt":\#(future)}}"#.utf8))
        #expect(await fixture.service.liveLoginUsable(of: active, now: fixture.now))
        await fixture.shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"a","refreshToken":"r","expiresAt":\#(past)}}"#.utf8))
        #expect(!(await fixture.service.liveLoginUsable(of: active, now: fixture.now)), "expired")
        await fixture.shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"a"}}"#.utf8))
        #expect(!(await fixture.service.liveLoginUsable(of: active, now: fixture.now)), "no refresh token")
        await fixture.shared.replace(Data("not json".utf8))
        #expect(!(await fixture.service.liveLoginUsable(of: active, now: fixture.now)), "not JSON")
        await fixture.shared.failReads(StubFailure.expected)
        #expect(!(await fixture.service.liveLoginUsable(of: active, now: fixture.now)), "unreadable")
        #expect(await fixture.shared.readCount == 0, "a check must not latch the real store off")
        #expect(await fixture.shared.checkReadCount == 6)
    }

    @Test("a dead live login is judged only for the account .claude.json names; any other reads as usable")
    func liveLoginUsableOnlyForNamedAccount() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        await fixture.shared.failReads(StubFailure.expected)
        #expect(!(await fixture.service.liveLoginUsable(of: fixture.active.accountUUID.uppercased(), now: fixture.now)), "case does not matter")
        // A poll switched to the target while the reauth waited: its login was never judged.
        #expect(await fixture.service.liveLoginUsable(of: fixture.target.accountUUID, now: fixture.now))
        await fixture.state.failReads([3])
        #expect(await fixture.service.liveLoginUsable(of: fixture.active.accountUUID, now: fixture.now), "unreadable .claude.json proves nothing")
        await fixture.state.replace(Data(#"{"preferences":{}}"#.utf8))
        #expect(await fixture.service.liveLoginUsable(of: fixture.active.accountUUID, now: fixture.now), "no account named")
    }

    @Test("while a switch is unfinished the named account's login is not usable, so its sign-in is offered")
    func liveLoginIsNotUsableWhileUnfinished() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try fixture.leaveUnfinished()

        #expect(!(await fixture.service.liveLoginUsable(of: fixture.active.accountUUID, now: fixture.now)))
        #expect(await fixture.service.liveLoginUsable(of: fixture.target.accountUUID, now: fixture.now))
    }

    // MARK: A sign-in made in a scratch folder is saved, and goes live only for the live account

    @Test("a standby sign-in saves its vault copy and leaves the live login byte-identical, unsignalled and unlogged")
    func standbySignInLeavesLiveLogin() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let liveShared = try await fixture.shared.read()
        let liveState = try await fixture.state.read()

        #expect(try await !fixture.signIn(to: fixture.target, access: "new-access"))
        #expect(try await fixture.shared.read() == liveShared)
        #expect(try await fixture.state.read() == liveState)
        #expect(await fixture.shared.writeCount == 0)
        let saved = try #require(try await fixture.vault.load(accountUUID: fixture.target.accountUUID))
        #expect(string("claude_ai_oauth.accessToken", in: saved) == "new-access")
        #expect(fixture.signal.signalCount == 0)
        #expect(try fixture.log.entries().isEmpty)
    }

    /// Without its own copy, the live login's owner can't be proved once another account's copy is unreadable, and every
    /// switch is refused.
    @Test("a standby sign-in saves the live login of an account in use that has no saved copy")
    func standbySignInSavesAMissingActiveCopy() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let enrolled = [fixture.active, fixture.target, SwitchFixture.third]

        _ = try await fixture.service.saveSignIn(try SwitchFixture.scratchSignIn(of: fixture.target, access: "new-access"),
                                                 of: fixture.target, enrolledProfiles: enrolled, now: fixture.now)
        #expect(string("claude_ai_oauth.accessToken", in: try await fixture.vault.load(accountUUID: fixture.active.accountUUID)) == "active-access")

        try Data("not json".utf8).write(to: fixture.root.appending(path: "credentials/\(SwitchFixture.third.accountUUID).json"))
        _ = try await fixture.service.switchAccount(to: fixture.target, enrolledProfiles: enrolled, reason: .manual, now: fixture.now)
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "new-access")
    }

    @Test("a standby sign-in saves the live login under no name it can't prove, and never over a saved copy",
          arguments: ["copy", "unreadable", "another's", "replaced", "unenrolled"])
    func standbySignInCapturesOnlyAProvenLogin(_ state: String) async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        switch state {
        case "copy": try await fixture.saveCopy(of: fixture.active, access: "older-access", refresh: "older-refresh")
        case "unreadable": try Data("not json".utf8).write(to: fixture.root.appending(path: "credentials/\(SwitchFixture.third.accountUUID).json"))
        // The sign-in replaces the only sign that the live login may be the target's.
        case "replaced": try await fixture.saveCopy(of: fixture.target, access: "active-access", refresh: "active-refresh")
        case "another's": try await fixture.saveCopy(of: SwitchFixture.third, access: "active-access", refresh: "active-refresh")
        default: break
        }
        let enrolled = state == "unenrolled" ? [fixture.target, SwitchFixture.third] : [fixture.active, fixture.target, SwitchFixture.third]

        _ = try await fixture.service.saveSignIn(try SwitchFixture.scratchSignIn(of: fixture.target, access: "new-access"),
                                                 of: fixture.target, enrolledProfiles: enrolled, now: fixture.now)

        let saved = try await fixture.vault.load(accountUUID: fixture.active.accountUUID)
        #expect(string("claude_ai_oauth.accessToken", in: saved) == (state == "copy" ? "older-access" : nil))
    }

    @Test("an active sign-in goes live, keeps other data, tells sessions and logs it")
    func activeSignInGoesLive() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }

        #expect(try await fixture.signIn(to: fixture.active))
        let shared = try await fixture.shared.read()
        let state = try await fixture.state.read()
        #expect(string("claudeAiOauth.accessToken", in: shared) == "fresh-access")
        #expect(string("mcpOAuth.marker", in: shared) == "keep-shared")
        #expect(string("oauthAccount.accountUuid", in: state) == fixture.active.accountUUID)
        #expect(string("preferences.marker", in: state) == "keep-state")
        let saved = try #require(try await fixture.vault.load(accountUUID: fixture.active.accountUUID))
        #expect(string("claude_ai_oauth.accessToken", in: saved) == "fresh-access")
        #expect(fixture.signal.signalCount == 1)
        #expect(try fixture.log.entries().map(\.outcome) == ["signed_in"])
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
    }

    @Test("sessions an active sign-in could not tell are told on a later poll, once")
    func untoldSignInIsRepeated() async throws {
        let fixture = try SwitchFixture(signalFails: true)
        defer { fixture.remove() }

        #expect(try await fixture.signIn(to: fixture.active))
        #expect(try fixture.log.entries().map(\.sessionsNotified) == [false])

        fixture.signal.heal()
        await fixture.service.tellSessionsIfPending()
        await fixture.service.tellSessionsIfPending()
        #expect(fixture.signal.signalCount == 2)
    }

    /// Written first, so a crash right after the live write still leaves the notice for the next poll.
    @Test("an active sign-in that can't leave its notice for running sessions writes nothing live")
    func signInLeavesItsNoticeFirst() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(
            at: fixture.root.appending(path: "switch-journal.json-notice"), withIntermediateDirectories: true)

        await #expect(throws: ClaudeSwitchError.signInNotLive) { try await fixture.signIn(to: fixture.active) }
        #expect(await fixture.shared.writeCount == 0)
        #expect(await fixture.state.writeCount == 0)
        #expect(string("claude_ai_oauth.accessToken", in: try await fixture.vault.load(accountUUID: fixture.active.accountUUID)) == "fresh-access")
    }

    /// Putting the login this sign-in replaces back could restore the dead one it is for.
    @Test(
        "an active sign-in that can't go live is still saved, writes nothing older back, and the next one works",
        arguments: [LiveWrite.state, .keychain], [true, false]
    )
    func activeSignInThatCannotGoLive(failing: LiveWrite, itemExists: Bool) async throws {
        let fixture = try SwitchFixture(
            failStateWriteNumber: failing == .state ? 1 : nil,
            failSharedWriteNumbers: failing == .keychain ? [1] : []
        )
        defer { fixture.remove() }
        if !itemExists {
            await fixture.shared.failReads(ClaudeSharedCredentialError.notFound)
            await fixture.shared.setWriteCreates()
        }

        await #expect(throws: ClaudeSwitchError.signInNotLive) { try await fixture.signIn(to: fixture.active) }
        #expect(string("claude_ai_oauth.accessToken", in: try await fixture.vault.load(accountUUID: fixture.active.accountUUID)) == "fresh-access")
        #expect(await fixture.shared.writeCount == (failing == .state ? 0 : 1))
        if itemExists {
            #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "active-access")
        }
        #expect(!fixture.isUnfinished)
        #expect(fixture.signal.signalCount == 1)
        #expect(try fixture.log.entries().map(\.outcome) == ["sign_in_not_live"])

        #expect(try await fixture.signIn(to: fixture.active, access: "fresher-access"))
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "fresher-access")
    }

    enum LiveWrite: Sendable { case state, keychain }

    @Test("a check that fails right after an active sign-in leaves it live and saved, and switching still works", arguments: [
        FakeKeychainRunner.Fault.timesOut, .missing, .empty,
    ])
    func activeSignInWhoseCheckFails(fault: FakeKeychainRunner.Fault) async throws {
        let clock = KeychainClock()
        let runner = FakeKeychainRunner(item: Data(#"{"claudeAiOauth":{"accessToken":"active-access","refreshToken":"active-refresh"}}"#.utf8))
        let fixture = try SwitchFixture(sharedStore: SecurityCLIClaudeCredentialStore(
            account: "tester", service: "test-item", runner: runner, now: { clock.now }
        ))
        defer { fixture.remove() }
        try await fixture.prepare()
        await runner.failReadAfterNextWrite(fault)

        await #expect(throws: ClaudeSwitchError.signInNotLive) { try await fixture.signIn(to: fixture.active) }
        #expect(await runner.writeCount == 1)
        #expect(string("claudeAiOauth.accessToken", in: await runner.item) == "fresh-access")
        #expect(string("claude_ai_oauth.accessToken", in: try await fixture.vault.load(accountUUID: fixture.active.accountUUID)) == "fresh-access")
        #expect(!fixture.isUnfinished)

        clock.advance(300)
        #expect(try await fixture.switchToTarget() == .switched)
    }

    @Test("a sign-in to the active account settles a half-finished switch nothing else can")
    func activeSignInSettlesAnUnknownLogin() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepareBoth()
        await fixture.shared.replace(SwitchFixture.rotatedActive)
        try fixture.leaveUnfinished()
        await #expect(throws: ClaudeSwitchError.recoveryRequired) { try await fixture.switchToTarget() }

        #expect(try await fixture.signIn(to: fixture.active))
        #expect(!fixture.isUnfinished)
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "fresh-access")
        #expect(try await fixture.switchToTarget() == .switched)
    }

    /// Otherwise the save would replace the one copy that shows whose login is live.
    @Test("a sign-in settles a half-finished switch first, so it never replaces another account's live login")
    func signInSettlesTheSwitchFirst() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepareBoth()
        await fixture.shared.replace(SwitchFixture.targetLogin)
        try fixture.leaveUnfinished()

        #expect(!(try await fixture.signIn(to: fixture.active)), "the target is the account in use")
        #expect(try await fixture.shared.read() == SwitchFixture.targetLogin)
        #expect(string("oauthAccount.accountUuid", in: try await fixture.state.read()) == fixture.target.accountUUID)
        #expect(string("claude_ai_oauth.accessToken", in: try await fixture.vault.load(accountUUID: fixture.active.accountUUID)) == "fresh-access")
        #expect(!fixture.isUnfinished)
    }

    // MARK: The first sign-in on a Mac where nobody is signed in

    /// (`.claude.json`, live Keychain item); nil is a file or an item that is not there.
    private static let signedOutMacs: [(state: String?, item: String?)] = [
        (nil, nil),
        (#"{"preferences":{"marker":"keep-state"}}"#, nil),
        (#"{"preferences":{"marker":"keep-state"}}"#, ""),
        (#"{"preferences":{"marker":"keep-state"}}"#, #"{"mcpOAuth":{"marker":"keep-shared"}}"#),
    ]

    @Test("the first sign-in on a Mac where nobody is signed in goes live and keeps other data", arguments: signedOutMacs)
    func firstSignInGoesLive(state: String?, item: String?) async throws {
        let runner = FakeKeychainRunner(item: item.map { Data($0.utf8) })
        let fixture = try SwitchFixture(sharedStore: SecurityCLIClaudeCredentialStore(
            account: "tester", service: "test-item", runner: runner
        ))
        defer { fixture.remove() }
        if let state { await fixture.state.replace(Data(state.utf8)) } else { await fixture.state.remove() }

        #expect(try await fixture.signIn(to: fixture.active))
        #expect(string("claudeAiOauth.accessToken", in: await runner.item) == "fresh-access")
        #expect(string("oauthAccount.accountUuid", in: try await fixture.state.read()) == fixture.active.accountUUID)
        if state != nil { #expect(string("preferences.marker", in: try await fixture.state.read()) == "keep-state") }
        if item?.isEmpty == false { #expect(string("mcpOAuth.marker", in: await runner.item) == "keep-shared") }
        #expect(!fixture.isUnfinished)
        #expect(try fixture.log.entries().map(\.outcome) == ["signed_in"])
    }

    @Test("a first sign-in that stops before its login is live leaves a Mac the next sign-in fixes")
    func firstSignInThatStopsHalfWay() async throws {
        let fixture = try SwitchFixture(failSharedWriteNumbers: [1])
        defer { fixture.remove() }
        await fixture.state.remove()
        await fixture.shared.failReads(ClaudeSharedCredentialError.notFound)
        await fixture.shared.setWriteCreates()

        await #expect(throws: ClaudeSwitchError.signInNotLive) { try await fixture.signIn(to: fixture.active) }
        #expect(string("oauthAccount.accountUuid", in: try await fixture.state.read()) == fixture.active.accountUUID)
        #expect(!fixture.isUnfinished)
        #expect(!(await fixture.service.liveLoginUsable(of: fixture.active.accountUUID, now: fixture.now)), "so its sign-in is offered")

        #expect(try await fixture.signIn(to: fixture.active))
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "fresh-access")
    }

    @Test("a sign-in never replaces a live login whose account .claude.json does not name", arguments: [true, false])
    func unnamedLiveLoginIsLeftAlone(stateExists: Bool) async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        if stateExists { await fixture.state.replace(Data(#"{"preferences":{}}"#.utf8)) } else { await fixture.state.remove() }
        let live = try await fixture.shared.read()

        #expect(!(try await fixture.signIn(to: fixture.active)))
        #expect(try await fixture.shared.read() == live)
        #expect(await fixture.shared.writeCount == 0)
        #expect(await fixture.state.writeCount == 0)
        #expect(string("claude_ai_oauth.accessToken", in: try await fixture.vault.load(accountUUID: fixture.active.accountUUID)) == "fresh-access")
    }

    @Test("a sign-in over a .claude.json that can't be read or parsed is saved, and writes nothing live", arguments: [true, false])
    func signInOverABrokenClaudeState(parses: Bool) async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        if parses { await fixture.state.failReads([1]) } else { await fixture.state.replace(Data("not json".utf8)) }

        await #expect(throws: ClaudeSwitchError.signInNotLive) { try await fixture.signIn(to: fixture.active) }
        #expect(await fixture.shared.writeCount == 0)
        #expect(await fixture.state.writeCount == 0)
        #expect(string("claude_ai_oauth.accessToken", in: try await fixture.vault.load(accountUUID: fixture.active.accountUUID)) == "fresh-access")
    }
}
