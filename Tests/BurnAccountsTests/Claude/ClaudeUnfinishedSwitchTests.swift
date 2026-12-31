import BurnCore
import Foundation
import Testing
@testable import BurnAccounts

@Suite("A Claude switch that stopped half-way")
struct ClaudeUnfinishedSwitchTests {
    @Test(
        "a half-finished switch settles on the account whose login is live, and never writes the Keychain",
        arguments: [true, false], [true, false]
    )
    func settlesOnTheLiveLogin(targetIsLive: Bool, targetIsNamed: Bool) async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepareBoth()
        if targetIsLive { await fixture.shared.replace(SwitchFixture.targetLogin) }
        if targetIsNamed { await fixture.state.replace(fixture.stateNaming(fixture.target)) }
        try fixture.leaveUnfinished()
        let live = try await fixture.shared.read()
        let owner = targetIsLive ? fixture.target : fixture.active

        let result = try await fixture.service.switchAccount(
            to: owner,
            enrolledProfiles: [fixture.active, fixture.target],
            reason: .manual,
            now: fixture.now
        )

        #expect(result == .alreadyActive)
        #expect(try await fixture.shared.read() == live)
        #expect(await fixture.shared.writeCount == 0)
        let state = try await fixture.state.read()
        #expect(string("oauthAccount.accountUuid", in: state) == owner.accountUUID)
        #expect(string("oauthAccount.emailAddress", in: state) == owner.email)
        #expect(string("preferences.marker", in: state) == "keep-state")
        #expect(await fixture.state.writeCount == (targetIsLive == targetIsNamed ? 0 : 1))
        #expect(!fixture.isUnfinished)
        #expect(fixture.signal.signalCount == 1)
    }

    /// Older builds kept the outgoing login in the file and put it back, over whatever was live.
    @Test("nothing an unfinished switch left in its file is ever written back over a newer login", arguments: [
        "not a journal",
        #"{"schema_version":1,"shared_credentials":"\#(Data(#"{"claudeAiOauth":{"accessToken":"active-access","refreshToken":"active-refresh"}}"#.utf8).base64EncodedString())","claude_state":"\#(Data(#"{"oauthAccount":{"accountUuid":"aaaaaaaa-0000-4000-8000-000000000001"}}"#.utf8).base64EncodedString())"}"#,
    ])
    func neverRestoresFromTheFile(content: String) async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepareBoth()
        await fixture.shared.replace(SwitchFixture.rotatedActive)
        try fixture.leaveUnfinished(content)

        await #expect(throws: ClaudeSwitchError.recoveryRequired) { try await fixture.switchToTarget() }

        #expect(try await fixture.shared.read() == SwitchFixture.rotatedActive)
        #expect(await fixture.shared.writeCount == 0)
        #expect(await fixture.state.writeCount == 0)
        #expect(fixture.isUnfinished)
    }

    /// (live Keychain payload, or the failure reading it, and what a switch then reports).
    private static let unsettledLogins: [(live: Data?, readError: ClaudeSharedCredentialError?, error: ClaudeSwitchError)] = [
        // Claude Code renewed the login before Burn looked, so no saved copy matches.
        (SwitchFixture.rotatedActive, nil, .recoveryRequired),
        (Data("{}".utf8), nil, .recoveryRequired),
        (Data("not json".utf8), nil, .recoveryRequired),
        (nil, .notFound, .recoveryRequired),
        (nil, .invalidCredential, .recoveryRequired),
        // No answer at all: the next try may get one.
        (nil, .timedOut, .liveIdentityUnverified),
        (nil, .unavailable, .liveIdentityUnverified),
        (nil, .disabled, .liveIdentityUnverified),
    ]

    @Test("a half-finished switch Burn can't settle changes nothing, and settles once it can", arguments: unsettledLogins)
    func leavesAnUnknownLoginAlone(live: Data?, readError: ClaudeSharedCredentialError?, error: ClaudeSwitchError) async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepareBoth()
        if let live { await fixture.shared.replace(live) }
        await fixture.shared.failReads(readError)
        try fixture.leaveUnfinished()
        let copies = try await fixture.vaultCopies()

        await #expect(throws: error) { try await fixture.switchToTarget() }
        #expect(await fixture.shared.writeCount == 0)
        #expect(await fixture.state.writeCount == 0)
        #expect(try await fixture.vaultCopies() == copies)
        #expect(await fixture.api.refreshCount == 0)
        #expect(fixture.isUnfinished)
        #expect(fixture.signal.signalCount == 0)
        #expect(try fixture.log.entries().map(\.outcome) == [error.code])

        await fixture.shared.failReads(nil)
        await fixture.shared.replace(SwitchFixture.targetLogin)
        #expect(try await fixture.switchToTarget() == .alreadyActive)
        #expect(!fixture.isUnfinished)
    }

    @Test("two saved copies holding the live login name no owner")
    func twoMatchingCopiesNameNoOwner() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        try await fixture.saveCopy(of: fixture.active, access: "target-access", refresh: "target-refresh")
        await fixture.shared.replace(SwitchFixture.targetLogin)
        try fixture.leaveUnfinished()

        await #expect(throws: ClaudeSwitchError.recoveryRequired) { try await fixture.switchToTarget() }
        #expect(await fixture.state.writeCount == 0)
        #expect(fixture.isUnfinished)
    }

    enum BadState: Sendable { case unreadable, missing, unwritable }

    @Test("a half-finished switch waits for a .claude.json it can read and write", arguments: [BadState.unreadable, .missing, .unwritable])
    func waitsForClaudeState(bad: BadState) async throws {
        let fixture = try SwitchFixture(failStateWriteNumber: bad == .unwritable ? 1 : nil)
        defer { fixture.remove() }
        try await fixture.prepareBoth()
        await fixture.shared.replace(SwitchFixture.targetLogin)
        try fixture.leaveUnfinished()
        if bad == .unreadable { await fixture.state.failReads([1]) }
        if bad == .missing { await fixture.state.remove() }

        await #expect(throws: ClaudeSwitchError.liveIdentityUnverified) { try await fixture.switchToTarget() }
        #expect(fixture.isUnfinished)
        #expect(fixture.signal.signalCount == 0)

        if bad == .missing { await fixture.state.replace(fixture.stateNaming(fixture.active)) }
        #expect(try await fixture.switchToTarget() == .alreadyActive)
        #expect(string("oauthAccount.accountUuid", in: try await fixture.state.read()) == fixture.target.accountUUID)
        #expect(!fixture.isUnfinished)
        #expect(await fixture.shared.writeCount == 0)
    }

    @Test("a switch is reported unfinished only while the marker is there and no other process holds the lock")
    func reportsAnUnfinishedSwitch() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        #expect(!(await fixture.service.switchUnfinished()))
        try fixture.leaveUnfinished()
        #expect(await fixture.service.switchUnfinished())

        let lock = try ApplicationLock.acquire(at: fixture.lockPath)
        #expect(!(await fixture.service.switchUnfinished()), "another process is mid-switch")
        lock.release()

        try FileManager.default.removeItem(at: fixture.journal)
        #expect(!(await fixture.service.switchUnfinished()))
    }
}
