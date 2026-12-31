// How a due alert reaches the person: through the menu app when it runs, else osascript, and never lost.
// Fakes for the app and the notifier; a scratch folder only, and nothing is posted for real.
import BurnCore
import Foundation
import Testing
@testable import BurnControl

@MainActor
struct AlertDeliveryTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "burn-delivery-\(UUID().uuidString)", directoryHint: .isDirectory)
    var file: URL { directory.appending(path: "alerts.json") }

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    struct Notice: Equatable { let title, body: String }

    final class Fake {
        var running = true
        var app = AppAlertRecord()
        var scripted: [Notice] = []
        /// What osascript answers, once `gate` lets it.
        var posts = true, gate: Gate?
        var now = ContinuousClock.now
    }

    func make(_ fake: Fake) -> AlertDelivery {
        AlertDelivery(file: file, appRunning: { fake.running }, appState: { fake.app }, script: {
            fake.scripted.append(Notice(title: $0.title, body: $0.body))
            await fake.gate?.wait()
            return fake.posts
        }, now: { fake.now })
    }

    static func alert(_ id: String = "alert-0001", kind: ControlAlert.Kind = .signIn) -> ControlAlert {
        ControlAlert(id: id, kind: kind, tool: .claude, account: "00000000-0000-4000-8000-00000000000a",
                     title: "Claude sign-in needed", body: "Sign in to a@example.com again in Burn.")
    }

    @Test func aSecondBudgetWarningWaitsBesideTheFirst() async {
        let fake = Fake()
        let delivery = make(fake)
        func budget(_ id: String, _ body: String) -> ControlAlert {
            ControlAlert(id: id, kind: .budget, tool: .claude, title: "Paid budget reached", body: body)
        }
        await delivery.add(budget("budget-0001", "You've spent 100.00 of your 100 USD budget."))
        // The next month's budget is reached while the first still waits: a different warning, so both reach the person.
        await delivery.add(budget("budget-0002", "You've spent 100.00 of your 90 USD budget."))
        // The same words again are the same warning.
        await delivery.add(budget("budget-0003", "You've spent 100.00 of your 90 USD budget."))
        #expect(delivery.published.map(\.id) == ["budget-0001", "budget-0002"])
    }

    @Test func appRunningGetsItThroughStatusAndOsascriptStaysQuiet() async throws {
        let fake = Fake()
        let delivery = make(fake)
        await delivery.add(Self.alert())
        #expect(delivery.published == [Self.alert()])
        #expect(fake.scripted.isEmpty)
        // The app posts it and says so: it leaves the report and is never posted again.
        fake.app = AppAlertRecord(shown: ["alert-0001"])
        await delivery.look()
        #expect(delivery.published.isEmpty)
        fake.running = false
        await delivery.look()
        #expect(fake.scripted.isEmpty)
        try FileManager.default.removeItem(at: directory)
    }

    @Test func appNotRunningFallsBackToOsascriptOnce() async throws {
        let fake = Fake()
        fake.running = false
        let delivery = make(fake)
        await delivery.add(Self.alert())
        #expect(fake.scripted == [Notice(title: "Claude sign-in needed", body: "Open Burn Tracker to sign in.")])
        #expect(delivery.published.isEmpty)
        await delivery.look()
        await delivery.add(Self.alert())
        #expect(fake.scripted.count == 1)
        try FileManager.default.removeItem(at: directory)
    }

    @Test func refusedNotificationsFallBack() async throws {
        let fake = Fake()
        let delivery = make(fake)
        await delivery.add(Self.alert())
        #expect(fake.scripted.isEmpty)
        fake.app = AppAlertRecord(refused: true)
        await delivery.look()
        #expect(fake.scripted.count == 1)
        #expect(delivery.published.isEmpty)
        try FileManager.default.removeItem(at: directory)
    }

    /// macOS would not post it: osascript posts it once, and only that one.
    @Test func aFailedAppPostFallsBackOnce() async throws {
        let fake = Fake()
        let delivery = make(fake)
        await delivery.add(Self.alert())
        await delivery.add(Self.alert("alert-0002"))
        fake.app = AppAlertRecord(shown: ["alert-0002"], failed: ["alert-0001"])
        await delivery.look()
        await delivery.look()
        #expect(fake.scripted.count == 1)
        #expect(delivery.published.isEmpty)
        try FileManager.default.removeItem(at: directory)
    }

    /// With the app closed, a restored backlog posts one notice per sender and tool, not one each.
    @Test func aReplayedInboxWithTheAppClosedPostsOneNotice() async throws {
        let fake = Fake()
        fake.running = false
        let delivery = make(fake)
        let inbox = directory.appending(path: "inbox", directoryHint: .isDirectory)
        let relayed = (0..<20).map { index -> RelayedAlert in
            var alert = RelayedAlert(id: "alert-5\(String(format: "%03d", index))", kind: "signIn", tool: .claude)
            alert.from = "Studio"
            return alert
        }
        for alert in relayed { #expect(ControlNotify.save(alert, inbox: inbox)) }
        // The service's own collection, as each second's deliverAlerts runs it.
        delivery.update { _ in ControlNotify.take(inbox: inbox, limit: AlertRelay.keep).map(\.controlAlert) }
        await delivery.posted()
        delivery.update { _ in ControlNotify.take(inbox: inbox, limit: AlertRelay.keep).map(\.controlAlert) }
        await delivery.posted()
        #expect(fake.scripted == [Notice(title: "Claude sign-in needed", body: "An account needs signing in on Studio.")])
        #expect(delivery.published.isEmpty)
        // The other computer sends them all again: every grouped ID was remembered, so nothing new.
        for alert in relayed { #expect(ControlNotify.save(alert, inbox: inbox)) }
        delivery.update { _ in ControlNotify.take(inbox: inbox, limit: AlertRelay.keep).map(\.controlAlert) }
        await delivery.posted()
        #expect(fake.scripted.count == 1)
        try FileManager.default.removeItem(at: directory)
    }

    @Test func aBacklogFallsBackAsOneNoticePerSenderAndTool() async throws {
        let fake = Fake()
        let delivery = make(fake)
        for index in 0..<6 {
            var studio = RelayedAlert(id: "alert-10\(index)0", kind: "signIn", tool: .claude)
            studio.from = "Studio"
            await delivery.add(studio.controlAlert)
            // Each a different account here, so none is a repeat of a waiting problem.
            await delivery.add(ControlAlert(id: "alert-20\(index)0", kind: .signIn, tool: .claude, account: "acct-\(index)",
                                      title: "Claude sign-in needed", body: "Sign in to a@example.com again in Burn."))
        }
        await delivery.add(ControlAlert(id: "alert-3000", kind: .signIn, tool: .codex, account: "acct-x",
                                  title: "Codex sign-in needed", body: "Sign in to x@example.com again in Burn."))
        fake.running = false
        await delivery.look()
        #expect(fake.scripted.map(\.body).sorted() == [
            "An account needs signing in on Studio.", "Open Burn Tracker to sign in.", "Open Burn Tracker to sign in.",
        ])
        #expect(Set(fake.scripted.map(\.title)) == ["Claude sign-in needed", "Codex sign-in needed"])
        #expect(delivery.published.isEmpty)
        try FileManager.default.removeItem(at: directory)
    }

    @Test func outageTextKeepsItsBodyUnderOsascript() async throws {
        let fake = Fake()
        fake.running = false
        let delivery = make(fake)
        let out = ControlAlert(id: "alert-0002", kind: .out, tool: .claude,
                               title: "Claude is out", body: "Claude is out on every account until 9:54am.")
        await delivery.add(out)
        #expect(fake.scripted == [Notice(title: "Claude is out", body: "Claude is out on every account until 9:54am.")])
        try FileManager.default.removeItem(at: directory)
    }

    @Test func restartKeepsPendingAndDoneWithoutRepeating() async throws {
        let fake = Fake()
        await make(fake).add(Self.alert())
        // A new service process: the waiting alert is still published, and a re-sent ID is ignored.
        let again = make(fake)
        #expect(again.published == [Self.alert()])
        fake.app = AppAlertRecord(shown: ["alert-0001"])
        await again.look()
        let third = make(fake)
        fake.running = false
        await third.add(Self.alert())
        await third.look()
        #expect(third.published.isEmpty)
        #expect(fake.scripted.isEmpty)
        try FileManager.default.removeItem(at: directory)
    }

    /// Two computers needing the same sign-in are two alerts; with the app closed, each keeps the
    /// words that name its Mac.
    @Test func eachSendingMacKeepsItsAlertAndName() async throws {
        let fake = Fake()
        let delivery = make(fake)
        var studio = RelayedAlert(id: "alert-0001", kind: "signIn", tool: .claude)
        studio.from = "Studio"
        var laptop = RelayedAlert(id: "alert-0002", kind: "signIn", tool: .claude)
        laptop.from = "Laptop"
        await delivery.add(studio.controlAlert)
        await delivery.add(laptop.controlAlert)
        #expect(delivery.published.map(\.id) == ["alert-0001", "alert-0002"])
        fake.running = false
        await delivery.look()
        #expect(fake.scripted.map(\.body) == ["An account needs signing in on Studio.", "An account needs signing in on Laptop."])
        try FileManager.default.removeItem(at: directory)
    }

    /// One alert per account problem, even when several IDs arrive for it.
    @Test func oneAlertPerProblem() async throws {
        let fake = Fake()
        let delivery = make(fake)
        let remote = RelayedAlert(id: "alert-0001", kind: "signIn", tool: .claude).controlAlert
        await delivery.add(remote)
        await delivery.add(RelayedAlert(id: "alert-0002", kind: "signIn", tool: .claude).controlAlert)
        await delivery.add(Self.alert("alert-0003"))
        await delivery.add(Self.alert("alert-0004"))
        #expect(delivery.published.map(\.id) == ["alert-0001", "alert-0003"])
        try FileManager.default.removeItem(at: directory)
    }

    @Test func brokenStateFileStartsClean() async throws {
        try Data("not json".utf8).write(to: file)
        let fake = Fake()
        let delivery = make(fake)
        #expect(delivery.published.isEmpty)
        await delivery.add(Self.alert())
        #expect(delivery.published.count == 1)
        try FileManager.default.removeItem(at: directory)
    }

    /// What was told and the alert that tells it are one write: cut short, neither is on disk, and the next start tells it.
    @Test func aWriteThatFailedNeitherRepeatsNorLosesTheAlert() async throws {
        let blocker = directory.appending(path: "blocker")
        try Data().write(to: blocker)   // a file where the folder should be, so every write fails
        let state = blocker.appending(path: "alerts.json")
        let fake = Fake(), december = Date(timeIntervalSince1970: 1_798_761_600)
        let target = Report.Target(currency: "USD", amount: 10, spent: 11, ends: december, behind: false)
        func judge(_ book: inout AlertBook) -> [ControlAlert] { [book.budget.check(target)].compactMap(\.self) }
        func start() -> AlertDelivery {
            AlertDelivery(file: state, appRunning: { fake.running }, appState: { fake.app }, script: { _ in Issue.record("posted"); return true })
        }
        let first = start()
        first.update(judge)
        first.update(judge)
        #expect(first.published.count == 1)
        // It stops before a write went through: the next start tells it, as nothing on disk says it was told.
        let second = start()
        second.update(judge)
        #expect(second.published.count == 1)
        // The folder can be written again: the next look saves both, so a restart repeats nothing and still has the alert.
        try FileManager.default.removeItem(at: blocker)
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        await second.look()
        let third = start()
        third.update(judge)
        #expect(third.published == second.published)
        try FileManager.default.removeItem(at: directory)
    }

    @Test func aNoticeThatDidNotPostStaysAndIsTriedAgainAMinuteLater() async throws {
        let fake = Fake()
        (fake.running, fake.posts) = (false, false)
        let delivery = make(fake)
        await delivery.add(Self.alert())
        #expect(fake.scripted.count == 1 && delivery.published == [Self.alert()])
        fake.now += .seconds(59)
        await delivery.look()
        #expect(fake.scripted.count == 1)
        (fake.now, fake.posts) = (fake.now + .seconds(1), true)
        await delivery.look()
        await delivery.look()
        #expect(fake.scripted.count == 2 && delivery.published.isEmpty)
        try FileManager.default.removeItem(at: directory)
    }

    /// The menu app, opened meanwhile, is not given the alert osascript is posting.
    @Test func oneNoticeIsPostedAtATimeAndAStopInBetweenPostsItAgain() async throws {
        let fake = Fake(), gate = Gate()
        (fake.running, fake.gate) = (false, gate)
        let delivery = make(fake), out = Self.alert("alert-0002", kind: .out)
        delivery.update { _ in [Self.alert(), out] }
        for _ in 0..<2_000 where !gate.isHolding { try await Task.sleep(for: .milliseconds(2)) }
        delivery.update()
        #expect(fake.scripted.count == 1 && delivery.published == [out])
        // Another start finds both still waiting.
        #expect(make(fake).published == [Self.alert(), out])
        gate.open()
        await delivery.posted()
        #expect(fake.scripted.count == 2 && delivery.published.isEmpty)
        #expect(make(fake).published.isEmpty)
        try FileManager.default.removeItem(at: directory)
    }
}

extension AlertDelivery {
    fileprivate func add(_ alert: ControlAlert) async { update { _ in [alert] }; await posted() }
    fileprivate func look() async { update(); await posted() }
    /// Once osascript has nothing left to post.
    fileprivate func posted() async { while let post { await post.value } }
}
