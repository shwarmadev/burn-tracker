// The menu app's side of Burn's alerts: it posts each alert in the report once, asks for
// permission only when there is something to say, and records a refusal so the service falls
// back to osascript. A fake notification centre and a scratch folder; nothing is posted.
import BurnCore
import Foundation
import Testing
@testable import BurnAppSupport

@MainActor
final class AppAlertsTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "burn-app-alerts-\(UUID().uuidString)", directoryHint: .isDirectory)
    var file: URL { directory.appending(path: "app-alerts.json") }

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    actor FakeCenter {
        var permission: AppAlertPoster.Permission
        var answer: Bool
        var asks = 0
        var posted: [Report.Alert] = []

        init(permission: AppAlertPoster.Permission, answer: Bool = true) {
            self.permission = permission
            self.answer = answer
        }

        func ask() -> Bool {
            asks += 1
            permission = answer ? .allowed : .refused
            return answer
        }

        var postWorks = true
        func post(_ alert: Report.Alert) -> Bool {
            posted.append(alert)
            return postWorks
        }
        func set(permission: AppAlertPoster.Permission) { self.permission = permission }
        func set(postWorks: Bool) { self.postWorks = postWorks }

        nonisolated var center: AppAlertPoster.Center {
            .init(permission: { await self.permission }, ask: { await self.ask() }, post: { await self.post($0) })
        }
    }

    static let signIn = Report.Alert(id: "alert-0001", tool: .claude, title: "Claude sign-in needed",
                                     body: "Sign in to a@example.com again in Burn.",
                                     signIn: "00000000-0000-4000-8000-00000000000a")
    static let back = Report.Alert(id: "alert-0002", tool: .codex, title: "Codex is back", body: "Codex is back.")

    static func report(_ alerts: Report.Alert...) -> Report {
        Report(writtenAt: Date(timeIntervalSince1970: 1_798_092_000), zone: "Australia/Melbourne", tools: [],
               alerts: alerts)
    }

    @Test func nothingDueNeverAsks() async throws {
        let fake = FakeCenter(permission: .notAsked)
        let poster = AppAlertPoster(file: file, center: fake.center)
        await poster.deliver(Self.report())
        await poster.deliver(nil)
        #expect(await fake.asks == 0)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func asksOnceThenPostsEachIDOnce() async throws {
        let fake = FakeCenter(permission: .notAsked)
        let poster = AppAlertPoster(file: file, center: fake.center)
        await poster.deliver(Self.report(Self.signIn))
        await poster.deliver(Self.report(Self.signIn, Self.back))
        await poster.deliver(Self.report(Self.signIn, Self.back))
        #expect(await fake.asks == 1)
        let posted = await fake.posted
        #expect(posted.map(\.id) == ["alert-0001", "alert-0002"])
        #expect(posted.first?.signIn == "00000000-0000-4000-8000-00000000000a")
        #expect(AppAlertRecord.read(file) == AppAlertRecord(shown: ["alert-0001", "alert-0002"], refused: false))
    }

    /// A restart of the app reads what it already posted.
    @Test func restartRepeatsNothing() async throws {
        let fake = FakeCenter(permission: .allowed)
        await AppAlertPoster(file: file, center: fake.center).deliver(Self.report(Self.signIn))
        await AppAlertPoster(file: file, center: fake.center).deliver(Self.report(Self.signIn))
        #expect(await fake.posted.count == 1)
    }

    @Test func refusalIsRecordedAndNothingPosts() async throws {
        let fake = FakeCenter(permission: .notAsked, answer: false)
        let poster = AppAlertPoster(file: file, center: fake.center)
        await poster.deliver(Self.report(Self.signIn))
        await poster.deliver(Self.report(Self.signIn))
        #expect(await fake.asks == 1)
        #expect(await fake.posted.isEmpty)
        #expect(AppAlertRecord.read(file) == AppAlertRecord(shown: [], refused: true))
    }

    /// Allowed again later in System Settings: the flag clears and alerts post.
    @Test func allowedLaterClearsTheRefusal() async throws {
        try AppAlertRecord(refused: true).write(file)
        let fake = FakeCenter(permission: .allowed)
        await AppAlertPoster(file: file, center: fake.center).deliver(Self.report(Self.signIn))
        #expect(AppAlertRecord.read(file) == AppAlertRecord(shown: ["alert-0001"], refused: false))
    }

    /// Refused, then allowed in System Settings while nothing is due (the service took over
    /// those alerts): the app notices on its next look and takes alerts back. It never asks again.
    @Test func allowedAgainWithNothingDueIsPickedUp() async throws {
        let fake = FakeCenter(permission: .notAsked, answer: false)
        let poster = AppAlertPoster(file: file, center: fake.center)
        await poster.deliver(Self.report(Self.signIn))
        #expect(AppAlertRecord.read(file).refused)
        await fake.set(permission: .allowed)
        await poster.deliver(Self.report())
        #expect(AppAlertRecord.read(file).refused == false)
        await poster.deliver(Self.report(Self.back))
        #expect(await fake.posted.map(\.id) == ["alert-0002"])
        #expect(await fake.asks == 1)
    }

    /// A post macOS turns down is recorded as failed, so the service posts it once instead.
    @Test func aFailedPostIsToldToTheServiceOnce() async throws {
        let fake = FakeCenter(permission: .allowed)
        await fake.set(postWorks: false)
        let poster = AppAlertPoster(file: file, center: fake.center)
        await poster.deliver(Self.report(Self.signIn))
        await poster.deliver(Self.report(Self.signIn))
        #expect(await fake.posted.count == 1)
        #expect(AppAlertRecord.read(file) == AppAlertRecord(shown: [], refused: false, failed: ["alert-0001"]))
    }

    @Test func recordKeepsTheNewest() {
        var record = AppAlertRecord()
        for index in 0..<(AppAlertRecord.keep + 5) { record.markShown("alert-\(index)") }
        #expect(record.shown.count == AppAlertRecord.keep)
        #expect(record.shown.first == "alert-5")
    }

    /// A click that names an account signs in that one first. An account not signed out has none, and Burn opens
    /// instead: never some other account's sign-in.
    @Test func aNamedAccountIsNeverSwappedForAnother() {
        let a = SignInAccount(provider: .claude, id: "00000000-0000-4000-8000-00000000000a", email: "a@example.com")
        let c = SignInAccount(provider: .codex, id: "acct-c", email: "c@example.com")
        #expect(SignInAccount.queue([c, a], tool: "claude", id: a.id) == [a, c])
        #expect(SignInAccount.queue([c, a], tool: nil, id: nil) == [c, a])
        #expect(SignInAccount.queue([a, c], tool: "claude", id: "") == [])
        #expect(SignInAccount.queue([a, c], tool: "claude", id: "00000000-0000-4000-8000-00000000000b") == [])
        #expect(SignInAccount.queue([a, c], tool: "codex", id: a.id) == [])
        #expect(SignInAccount.queue([], tool: "claude", id: a.id) == [])
    }

    /// A click opens the sign-in the report names, so the window and the alert agree.
    @Test func theWindowUsesTheReportsSignInAnswer() throws {
        var report = try Report.read(URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../web/samples/report.json").standardized)
        report.tools[0].accounts[1].signIn = .signIn
        report.tools[2].accounts[0].signIn = .ownApp
        let accounts = SignInAccount.needed(in: report)
        #expect(accounts == [SignInAccount(provider: .claude, id: "work", email: "work@example.com")])
    }
}
