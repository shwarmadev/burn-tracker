// The same stored readings give the same figures, whether they came live or were read back after a restart.
@testable import BurnAccounts
@testable import BurnControl
@testable import BurnCore
import BurnLogic
import Foundation
import Testing

private let start = hourStart(Date(timeIntervalSince1970: 1_800_000_000))
private func at(_ minutes: Double) -> Date { start + minutes * 60 }

@Suite final class UsageHistoryTests {
    private let home = FileManager.default.temporaryDirectory.appending(path: "burn-\(UUID().uuidString)")

    init() throws { try FileManager.default.createDirectory(at: BurnPaths(home: home).data, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: home) }

    private func reading(_ id: String, _ used: Double, at time: Date, plan: String? = "max", bills: Bool? = false,
                         paid: Double? = nil, login: Login = .ok) -> Reading {
        Reading(account: id, email: "\(id)@example.com", at: time,
                windows: [Window(name: Window.week, minutes: 10_080, used: used, ends: at(4 * 1_440))], login: login,
                bills: bills, paid: paid.map { Paid($0, currency: "AUD", usdPerUnit: 0.65) }, refusal: nil, credits: nil, plan: plan)
    }

    /// What is worked out from history: the rates, the price each plan is counted by, and the room by the hour.
    private struct Figures: Equatable {
        let state: State, room: [Report.Room], readAt: Date?

        init(_ builder: StateBuilder, now: Date) throws {
            let hours = stride(from: start, to: now, by: 3_600).map {
                WorkHour(hour: $0, tool: .claude, account: $0.timeIntervalSince(start) < 20 * 3_600 ? "a" : "b", usd: 12)
            }
            let work = LoggedWork(hours: hours, read: [.claude: Set(hours.map(\.hour))], isShared: true)
            let config = try BurnConfiguration.decode(Data(#"{"usage_only": false}"#.utf8))
            state = builder.state(config: config, monthSpend: nil, work: work, unfinished: false, now: now)
            (room, readAt) = (builder.room(of: state.accounts, now: now), builder.readAt)
        }
    }

    /// Thirty hours of polls every five minutes, `story` saying what each finds. Every few hours a restart must agree.
    private func check(_ story: (Double, Date) -> [Reading], unfinished: (Double) -> Bool = { _ in false }, isPriced: Bool = true) throws {
        let store = try Store(BurnPaths(home: home))
        defer { store.close() }
        var live = quick(.claude, from: 1)
        for step in 0...360 {
            let minute = Double(step) * 5, now = at(minute)
            let poll = Poll(at: now, readings: story(minute, now), active: "a")
            var again: StateBuilder?
            if step % 25 == 24 || step == 360 {
                var restarted = quick(.claude, from: 1)
                try store.eachReading(since: now - Store.keep, spend: { restarted.take($0) }, sample: { restarted.take($0) })
                again = restarted
            }
            let rows = live.take(poll, unfinished: unfinished(minute), now: now)
            if var again {
                again.take(poll, unfinished: unfinished(minute), now: now)
                #expect(try Figures(again, now: now) == Figures(live, now: now), "after \(minute / 60) hours")
            }
            if let rows { try store.add(rows.samples, spend: rows.spend, quota: rows.quota) }
        }
        #expect(try (Figures(live, now: at(1_800)).state.price != nil) == isPriced)
    }

    @Test func steadyWork() throws {
        try check { minute, now in [reading("a", min(40, minute / 30), at: now), reading("b", max(0, minute / 30 - 40), at: now)] }
    }

    /// b leaves Burn for five hours and is used in between.
    @Test func anAccountThatComesBack() throws {
        try check { minute, now in
            [reading("a", minute / 60, at: now)]
                + ((600..<900).contains(minute) ? [] : [reading("b", 5 + (minute / 60).rounded(.down), at: now)])
        }
    }

    /// Paid use, then nothing can be charged: for hours the answer names no amount.
    @Test func paidUseThatIsTurnedOff() throws {
        try check { minute, now in
            [reading("a", minute / 60, at: now, bills: minute < 300, paid: minute < 300 ? 20 + (minute / 60).rounded(.down) : nil)]
        }
    }

    /// The same, from an answer that can't tell the week either.
    @Test func paidUseThatIsTurnedOffWithoutLimits() throws {
        try check { minute, now in
            let b = Reading(account: "b", email: nil, at: now, windows: [], login: .ok, bills: false, paid: nil, refusal: nil, credits: nil)
            return [reading("a", minute / 60, at: now), minute < 300 ? reading("b", 7, at: now, bills: true, paid: 20) : b]
        }
    }

    @Test func aPlanThatChanges() throws {
        try check { minute, now in [reading("a", minute / 60, at: now, plan: minute < 60 ? nil : minute < 900 ? "pro" : "max")] }
    }

    /// While a switch is unfinished nobody knows whose readings they are, so they are in no history.
    @Test func aSwitchThatDoesNotFinish() throws {
        try check({ minute, now in [reading("a", minute / 60, at: now)] }, unfinished: { (400..<900).contains($0) })
    }

    /// So a pace that has stood still since then never shows as read just now.
    @Test func aSwitchThatDoesNotFinishReadsNothingNew() {
        var builder = StateBuilder(tool: .claude)
        for minute in [0.0, 5, 10] {
            let now = at(minute), poll = Poll(at: now, readings: [reading("a", minute, at: now)], active: "a")
            #expect((builder.take(poll, unfinished: minute > 0, now: now) != nil) == (minute == 0))
            #expect(builder.readAt == at(0))
        }
    }

    /// An older answer again is no new reading, so an account read only now and then has gaps, which price nothing.
    @Test func answersThatComeAgain() throws {
        try check({ minute, now in
            let old = (minute / 40).rounded(.down) * 40
            return [reading("a", old / 60, at: at(old)), reading("b", minute / 60, at: now)]
        }, isPriced: false)
    }
}
