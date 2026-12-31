@testable import BurnAccounts
import BurnCore
import Foundation
import Testing
@testable import BurnControl

/// The three judges, the delivery and the relay together, as the service feeds them.
@MainActor
struct ServiceAlertsTests {
    private actor Sent {
        var alerts: [RelayedAlert] = []
        func add(_ data: Data) { alerts += [RelayedAlert.parse(data)].compactMap(\.self) }
    }

    private func settings() throws -> BurnConfiguration {
        try BurnConfiguration.decode(Data(#"{"other_computers": "studio.example.com"}"#.utf8))
    }

    private func alerts(_ harness: Harness, _ sent: Sent) -> ServiceAlerts {
        ServiceAlerts(
            folder: harness.folder, accounts: harness.accounts,
            delivery: AlertDelivery(file: harness.folder.alerts, appRunning: { true }, appState: { AppAlertRecord() },
                                    script: { _ in Issue.record("posted by osascript"); return true }),
            relay: AlertRelay(send: { await sent.add($1); return true }, from: { nil }, file: harness.folder.relay))
    }

    /// A harness whose one Claude account needs a sign-in.
    private func signedOut() throws -> Harness {
        let harness = Harness()
        try harness.folder.queue.prepare()
        harness.accounts.lastRead = LastRead(claude: [
            ClaudeAccountUsage(accountUUID: "a", email: "a@example.com", isActive: true, freshness: .rejected,
                               fiveHour: nil, weekly: nil, fable: nil),
        ])
        return harness
    }

    @Test func aPassTellsEachAlertOnceThroughTheMenuAppAndASignInToTheOtherComputerToo() async throws {
        let harness = try signedOut(), sent = Sent(), settings = try settings()
        let target = Report.Target(currency: "USD", amount: 10, spent: 12, ends: after(86_400), behind: false)
        func check(_ alerts: ServiceAlerts) -> [Report.Alert] {
            alerts.check(.claude, nil, target: target, settings: settings, now: serviceStart)
        }
        let first = check(alerts(harness, sent))
        #expect(first.map(\.title) == ["Claude sign-in needed", "Paid budget reached"])
        #expect(first.map(\.signIn) == ["a", nil])
        for _ in 0..<2_000 where await sent.alerts.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await sent.alerts.map(\.id) == [first[0].id])
        // A restart repeats neither, and both still wait for the menu app.
        #expect(check(alerts(harness, sent)) == first)
    }

    /// A click on the alert opens the account it names, looked up among the ones the report says need a sign-in: one
    /// refused by Claude, and a standby whose saved login is damaged while its last reading still stands.
    @Test(arguments: [true, false])
    func theReportAsksForTheSignInTheAlertNames(refused: Bool) async throws {
        let id = "AAAAAAAA-0000-4000-8000-00000000000A"
        let harness = Harness(config: #"{"claude_profiles": [{"account_uuid": "\#(id)", "email": "a@example.com"}]}"#)
        try harness.folder.queue.prepare()
        harness.accounts.lastRead = LastRead(claude: [
            ClaudeAccountUsage(accountUUID: id, email: "a@example.com", isActive: refused, freshness: refused ? .rejected : .malformed,
                               fiveHour: nil, weekly: nil, fable: nil),
        ])
        harness.accounts.set(.claude, poll(Reading(
            account: id.lowercased(), email: "a@example.com", at: serviceStart, windows: [], login: .rejected,
            bills: nil, paid: nil, refusal: nil, credits: nil), active: nil))
        let service = await harness.service()
        let alert = alerts(harness, Sent())
            .check(.claude, nil, target: nil, settings: nil, now: serviceStart).first
        _ = await service.handle(ControlRequest(action: .refresh))
        await service.writeStatus()
        let shown = try #require(harness.shown(.claude)).accounts
        #expect(shown.map(\.id) == [id.lowercased()] && shown.map(\.signIn) == [.signIn])
        #expect(alert?.signIn == shown.first?.id)
        #expect(harness.status?.needsSignIn?.claude == shown.map(\.id))
        #expect(ControlDoctor.signInsDue(try #require(harness.status)).map(\.id) == [id])
    }

    @Test func aSignInForAnotherComputerWaitsWhileTheSettingsCantBeRead() async throws {
        let harness = try signedOut(), sent = Sent(), alerts = alerts(harness, sent)
        _ = alerts.check(.claude, nil, target: nil, settings: nil, now: serviceStart)
        #expect(await sent.alerts.isEmpty)
        _ = alerts.check(.claude, nil, target: nil, settings: try settings(), now: serviceStart)
        for _ in 0..<2_000 where await sent.alerts.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await sent.alerts.count == 1)
    }

    /// Back before the other computer was reached: it is never told.
    @Test func aSignInDoneMeanwhileIsNotToldElsewhere() async throws {
        let harness = try signedOut(), sent = Sent(), alerts = alerts(harness, sent)
        _ = alerts.check(.claude, nil, target: nil, settings: nil, now: serviceStart)
        harness.accounts.lastRead = LastRead(claude: [
            ClaudeAccountUsage(accountUUID: "a", email: "a@example.com", isActive: true, freshness: .fresh,
                               fiveHour: nil, weekly: nil, fable: nil),
        ])
        _ = alerts.check(.claude, nil, target: nil, settings: try settings(), now: serviceStart)
        #expect(try Data(contentsOf: harness.folder.relay) == Data("[]".utf8))
        #expect(await sent.alerts.isEmpty)
    }
}
