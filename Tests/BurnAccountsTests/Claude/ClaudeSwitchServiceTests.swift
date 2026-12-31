import BurnCore
import Foundation
import Testing
@testable import BurnAccounts

@Suite("Claude switch transaction")
struct ClaudeSwitchServiceTests {
    @Test("switches atomically while preserving unrelated Claude data")
    func successfulSwitch() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()

        let result = try await fixture.switchToTarget()

        #expect(result == .switched)
        let shared = try await fixture.shared.read()
        let state = try await fixture.state.read()
        #expect(string("claudeAiOauth.accessToken", in: shared) == "target-access")
        #expect(string("mcpOAuth.marker", in: shared) == "keep-shared")
        #expect(string("oauthAccount.accountUuid", in: state) == fixture.target.accountUUID)
        #expect(string("preferences.marker", in: state) == "keep-state")
        let outgoing = try #require(try await fixture.vault.load(accountUUID: fixture.active.accountUUID))
        #expect(string("claude_ai_oauth.accessToken", in: outgoing) == "active-access")
        #expect(await fixture.api.requestedUsageTokens == ["target-access"])
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
    }

    @Test("tells running sessions and logs the swap with from, to and why")
    func signalsAndLogsSwitch() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }
        try await fixture.prepare()

        _ = try await fixture.service.switchAccount(
            to: fixture.target,
            enrolledProfiles: [fixture.active, fixture.target],
            reason: .automatic,
            now: fixture.now
        )

        #expect(fixture.signal.signalCount == 1)
        #expect(try fixture.log.entries() == [ClaudeSwitchLogEntry(
            time: fixture.now,
            host: "test-host",
            fromAccountUUID: fixture.active.accountUUID,
            fromEmail: fixture.active.email,
            toAccountUUID: fixture.target.accountUUID,
            toEmail: fixture.target.email,
            reason: ClaudeSwitchReason.automatic.rawValue,
            outcome: "switched",
            sessionsNotified: true
        )])
    }

    @Test("keeps the swap and logs it when running sessions cannot be told")
    func keepsSwitchWhenSignalFails() async throws {
        let fixture = try SwitchFixture(signalFails: true)
        defer { fixture.remove() }
        try await fixture.prepare()

        let result = try await fixture.switchToTarget()

        #expect(result == .switched)
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "target-access")
        let entry = try #require(try fixture.log.entries().first)
        #expect(entry.outcome == "switched")
        #expect(entry.reason == "manual")
        #expect(entry.sessionsNotified == false)
        #expect(await !fixture.service.switchUnfinished(), "the login and the file agree, so nothing is blocked")

        // Claude Code renews both tokens before the next poll; the notice still goes, once, and asks no recovery.
        let rotated = #"{"claudeAiOauth":{"accessToken":"target-access-2","refreshToken":"target-refresh-2"}}"#
        await fixture.shared.replace(Data(rotated.utf8))
        fixture.signal.heal()
        await fixture.service.tellSessionsIfPending()
        await fixture.service.tellSessionsIfPending()
        #expect(fixture.signal.signalCount == 2)
        #expect(await !fixture.service.switchUnfinished())
    }

    @Test("rolls a failed swap back, logs it, and tells no session")
    func rollsBackFailureWithoutSignal() async throws {
        let fixture = try SwitchFixture(failStateWriteNumber: 1)
        defer { fixture.remove() }
        try await fixture.prepare()
        let originalShared = try await fixture.shared.read()
        let originalState = try await fixture.state.read()

        await #expect(throws: ClaudeSwitchError.activationFailed(.claudeStateWrite)) { try await fixture.switchToTarget() }

        #expect(try await fixture.shared.read() == originalShared)
        #expect(try await fixture.state.read() == originalState)
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
        #expect(fixture.signal.signalCount == 0)
        let entries = try fixture.log.entries()
        #expect(entries.map(\.outcome) == ["activation_failed_claudeStateWrite"])
        #expect(entries.first?.reason == "manual")
        #expect(entries.first?.fromEmail == fixture.active.email)
        #expect(entries.first?.sessionsNotified == nil)
    }

    @Test("neither signals nor logs when the target is already active")
    func ignoresAlreadyActive() async throws {
        let fixture = try SwitchFixture()
        defer { fixture.remove() }

        let result = try await fixture.service.switchAccount(
            to: fixture.active,
            enrolledProfiles: [fixture.active, fixture.target],
            reason: .manual,
            now: fixture.now
        )

        #expect(result == .alreadyActive)
        #expect(fixture.signal.signalCount == 0)
        #expect(try fixture.log.entries().isEmpty)
    }

    @Test("a Keychain that does not show the new login gets nothing more written, and the next attempt settles it and switches")
    func stopsWhenTheNewLoginDoesNotShow() async throws {
        let fixture = try SwitchFixture(ignoreSharedWriteNumbers: [1])
        defer { fixture.remove() }
        try await fixture.prepare()
        let originalShared = try await fixture.shared.read()

        await #expect(throws: ClaudeSwitchError.recoveryRequired) { try await fixture.switchToTarget() }
        #expect(try await fixture.shared.read() == originalShared)
        #expect(await fixture.shared.writeCount == 1)
        #expect(fixture.isUnfinished)
        #expect(fixture.signal.signalCount == 0)

        // The old account's login is still live, and the switch saved its copy first.
        #expect(try await fixture.switchToTarget() == .switched)
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "target-access")
        #expect(string("oauthAccount.accountUuid", in: try await fixture.state.read()) == fixture.target.accountUUID)
        #expect(!fixture.isUnfinished)
        #expect(try fixture.log.entries().map(\.outcome) == ["recovery_required", "switched"])
    }

    @Test("reports Claude state verification failures precisely and rolls back")
    func reportsStateVerificationFailure() async throws {
        let fixture = try SwitchFixture(ignoreStateWriteNumbers: [1])
        defer { fixture.remove() }
        try await fixture.prepare()
        let originalShared = try await fixture.shared.read()
        let originalState = try await fixture.state.read()

        await #expect(throws: ClaudeSwitchError.activationFailed(.claudeStateVerification)) { try await fixture.switchToTarget() }

        #expect(try await fixture.shared.read() == originalShared)
        #expect(try await fixture.state.read() == originalState)
    }

    @Test("writing Claude state does not change its parent directory permissions")
    func stateWritePreservesParentPermissions() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        let store = FileClaudeStateStore(path: root.appending(path: ".claude.json"))

        try await store.write(Data("{}".utf8))

        let attributes = try FileManager.default.attributesOfItem(atPath: root.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o755)
    }

    @Test("a switch that can neither finish nor roll back is settled by the next attempt, without another Keychain write")
    func settlesAfterAFailedRollback() async throws {
        let fixture = try SwitchFixture(failStateWriteNumber: 1, failSharedWriteNumbers: [2])
        defer { fixture.remove() }
        try await fixture.prepare()

        await #expect(throws: ClaudeSwitchError.recoveryRequired) { try await fixture.switchToTarget() }
        #expect(fixture.isUnfinished)
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "target-access")
        #expect(string("oauthAccount.accountUuid", in: try await fixture.state.read()) == fixture.active.accountUUID)

        #expect(try await fixture.switchToTarget() == .alreadyActive)
        #expect(string("claudeAiOauth.accessToken", in: try await fixture.shared.read()) == "target-access")
        #expect(string("oauthAccount.accountUuid", in: try await fixture.state.read()) == fixture.target.accountUUID)
        #expect(await fixture.shared.writeCount == 2)
        #expect(!fixture.isUnfinished)
        #expect(fixture.signal.signalCount == 1, "running sessions still hold the old login")
    }
}
