import BurnCore
import Foundation
import Testing
@testable import BurnAccounts

@Suite("Which of two Claude logins is the newer sign-in")
struct ClaudeNewerSignInTests {
    /// When a login's sign-in and access token end, as Claude Code writes them (either may be missing).
    struct Ends: Sendable {
        var signIn: Int64?
        var access: Int64?

        var fields: String {
            (signIn.map { #","refreshTokenExpiresAt":\#($0)"# } ?? "") + (access.map { #","expiresAt":\#($0)"# } ?? "")
        }
    }

    /// A login document as a saved copy, with the ends given.
    private static func copy(access: String, _ ends: Ends, of profile: ClaudeProfile? = nil) -> Data {
        let account = profile.map {
            #""schema_version":1,"account_uuid":"\#($0.accountUUID)","email":"\#($0.email)","oauth_account":{"accountUuid":"\#($0.accountUUID)"},"#
        } ?? ""
        return Data(#"{\#(account)"claude_ai_oauth":{"accessToken":"\#(access)","refreshToken":"\#(access)-refresh"\#(ends.fields)}}"#.utf8)
    }

    static let day: Int64 = 86_400_000
    static let signInEnd: Int64 = 1_900_000_000_000
    static let accessEnd: Int64 = 1_800_000_000_000

    /// A saved copy, the live login it is compared with, and whether the copy is the newer sign-in.
    static let newerSignInCases: [(saved: Ends, live: Ends, newer: Bool)] = [
        // Both ends known: the sign-in that ends over a minute later, whichever was renewed last.
        (Ends(signIn: signInEnd + day), Ends(signIn: signInEnd), true),
        (Ends(signIn: signInEnd + 60_000), Ends(signIn: signInEnd), false),
        (Ends(signIn: signInEnd), Ends(signIn: signInEnd), false),
        (Ends(signIn: signInEnd + day, access: accessEnd), Ends(signIn: signInEnd, access: accessEnd + day), true),
        (Ends(signIn: signInEnd, access: accessEnd + day), Ends(signIn: signInEnd + day, access: accessEnd), false),
        // The same sign-in: the copy renewed last.
        (Ends(signIn: signInEnd, access: accessEnd + day), Ends(signIn: signInEnd, access: accessEnd), true),
        (Ends(signIn: signInEnd, access: accessEnd), Ends(signIn: signInEnd, access: accessEnd + day), false),
        (Ends(signIn: signInEnd, access: accessEnd), Ends(signIn: signInEnd), false),
        // One has no such date: the login given out last, so a renewed live login beats its own old copy.
        (Ends(access: accessEnd + day), Ends(access: accessEnd), true),
        (Ends(signIn: signInEnd, access: accessEnd + day), Ends(access: accessEnd), true),
        (Ends(access: accessEnd), Ends(access: accessEnd + day), false),
        (Ends(signIn: signInEnd, access: accessEnd), Ends(access: accessEnd + day), false),
        (Ends(access: accessEnd + 60_000), Ends(access: accessEnd), false),
        // The live login has no date at all, which no sign-in or renewal leaves: any dated copy is newer.
        (Ends(signIn: signInEnd, access: accessEnd), Ends(), true),
        (Ends(signIn: signInEnd), Ends(), true),
        (Ends(access: accessEnd), Ends(), true),
        // Nothing to compare.
        (Ends(), Ends(), false),
        (Ends(), Ends(signIn: signInEnd), false),
        (Ends(signIn: signInEnd), Ends(access: accessEnd), false),
    ]

    @Test("a switch keeps a saved copy that is a newer sign-in, and saves the live login over any other", arguments: newerSignInCases)
    func switchKeepsANewerSignIn(saved copy: Ends, live: Ends, kept: Bool) async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        await fixture.shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"active-access","refreshToken":"active-refresh"\#(live.fields)}}"#.utf8))
        try await fixture.vault.save(Self.copy(access: "saved", copy, of: fixture.active), accountUUID: fixture.active.accountUUID)

        try await fixture.switchToTarget()
        let saved = try await fixture.vault.load(accountUUID: fixture.active.accountUUID)
        #expect(string("claude_ai_oauth.accessToken", in: saved) == (kept ? "saved" : "active-access"))
    }

    @Test("a switch saves the live login over a copy that can't be read")
    func switchSavesOverAnUnreadableCopy() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        await fixture.shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"active-access","refreshToken":"active-refresh","refreshTokenExpiresAt":1900000000000}}"#.utf8))
        try Data("not json".utf8).write(to: fixture.root.appending(path: "credentials/\(fixture.active.accountUUID).json"))

        try await fixture.switchToTarget()
        #expect(string("claude_ai_oauth.accessToken", in: try await fixture.vault.load(accountUUID: fixture.active.accountUUID)) == "active-access")
    }

    /// The live login's dates, and those of the sign-in meant to replace it.
    static let notLiveCases: [(old: Ends, new: Ends)] = [
        (Ends(signIn: signInEnd, access: accessEnd), Ends(signIn: signInEnd + day, access: signInEnd)),
        (Ends(access: accessEnd), Ends(access: signInEnd)),
        (Ends(), Ends(signIn: signInEnd + day, access: signInEnd)),
    ]

    @Test("end to end: a sign-in that could not go live survives a switch away, and switching back puts it live, whatever dates the old login has",
          arguments: notLiveCases)
    func notLiveSignInSurvivesASwitch(old: Ends, new: Ends) async throws {
        let fixture = try SwitchFixture(failSharedWriteNumbers: [1])
        defer { fixture.remove() }
        try await fixture.prepare()
        await fixture.shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"active-access","refreshToken":"active-refresh"\#(old.fields)}}"#.utf8))
        let newLogin = try #require(ClaudeSignIn(
            state: Data(#"{"oauthAccount":{"accountUuid":"\#(fixture.active.accountUUID)","emailAddress":"\#(fixture.active.email)"}}"#.utf8),
            shared: Data(#"{"claudeAiOauth":{"accessToken":"fresh-access","refreshToken":"fresh-refresh"\#(new.fields)}}"#.utf8)
        ))

        await #expect(throws: ClaudeSwitchError.signInNotLive) {
            try await fixture.service.saveSignIn(newLogin, of: fixture.active, enrolledProfiles: [fixture.active, fixture.target], now: fixture.now)
        }
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "active-access")

        try await fixture.switchToTarget()
        #expect(string("claude_ai_oauth.accessToken", in: try await fixture.vault.load(accountUUID: fixture.active.accountUUID)) == "fresh-access")

        _ = try await fixture.service.switchAccount(to: fixture.active, enrolledProfiles: [fixture.active, fixture.target], reason: .manual, now: fixture.now)
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "fresh-access")
    }

    @Test("a sign-in that settles an unfinished switch is saved before it goes live, so a failed go-live can't lose it")
    func settlingSignInIsSavedBeforeItGoesLive() async throws {
        let fixture = try SwitchFixture(failSharedWriteNumbers: [1])
        defer { fixture.remove() }
        try await fixture.prepareBoth()
        // With a marker there, nothing is saved before the lock, so the save under it is the only one.
        try fixture.leaveUnfinished()

        await #expect(throws: ClaudeSwitchError.signInNotLive) { try await fixture.signIn(to: fixture.active) }
        #expect(string("claude_ai_oauth.accessToken", in: try await fixture.vault.load(accountUUID: fixture.active.accountUUID)) == "fresh-access")
        #expect(!fixture.isUnfinished)
    }

    @Test("a finished sign-in is saved before it waits for the lock, but not while a switch is unfinished", arguments: [false, true])
    func signInSavedBeforeTheLock(unfinished: Bool) async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepareBoth()
        if unfinished { try fixture.leaveUnfinished() }
        let lock = try ApplicationLock.acquire(at: fixture.lockPath)

        let signIn = Task { try? await fixture.signIn(to: fixture.target, access: "fresh-access") }
        // The save shows soon, given time on a busy Mac. An unfinished switch's never comes, and only waiting can tell.
        let deadline = ContinuousClock.now + (unfinished ? .milliseconds(400) : .seconds(10))
        var access: String?
        repeat {
            try await Task.sleep(for: .milliseconds(20))
            access = string("claude_ai_oauth.accessToken", in: try await fixture.vault.load(accountUUID: fixture.target.accountUUID))
        } while access != "fresh-access" && ContinuousClock.now < deadline
        #expect(access == (unfinished ? "target-access" : "fresh-access"))
        lock.release()
        _ = await signIn.value
    }

    @Test("a saved copy that is missing is no match, so the one copy that matches settles a half-finished switch")
    func missingCopyIsNoMatch() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        await fixture.shared.replace(SwitchFixture.targetLogin)
        try fixture.leaveUnfinished()

        #expect(try await fixture.switchToTarget() == .alreadyActive)
        #expect(!fixture.isUnfinished)
    }
}
