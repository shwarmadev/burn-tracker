@testable import BurnAccounts
import BurnCore
import BurnLogic
import Foundation
import Testing
@testable import BurnControl

/// "Claude is out on every account": told after two such polls in a row, and "Claude is back." once.
struct OutageAlertsTests {
    let zone = TimeZone(identifier: "Australia/Melbourne")!
    /// 09:00 in Melbourne on a Tuesday.
    let now = ISO8601DateFormatter().date(from: "2026-12-29T09:00:00+11:00")!
    var until: Date { now + 54 * 60 }

    /// What each poll told, as the alerts' kinds.
    private func told(_ states: [Availability]) -> [ControlAlert.Kind?] {
        var alerts = OutageAlerts()
        return states.map { alerts.check(.claude, $0, now: now, zone: zone)?.kind }
    }

    @Test func eachIsToldOnceAfterTwoPollsInARow() throws {
        var alerts = OutageAlerts()
        #expect(alerts.check(.claude, .out(until: until), now: now, zone: zone) == nil)
        let checked = alerts.check(.claude, .out(until: until), now: now, zone: zone), out = try #require(checked)
        #expect((out.kind, out.tool, out.title) == (.out, .claude, "Claude"))
        #expect(out.body == "Claude is out on every account until 9:54am.")
        #expect(alerts.check(.claude, .out(until: until), now: now, zone: zone) == nil)
        #expect(alerts.check(.claude, .usable, now: now, zone: zone) == nil)
        #expect(alerts.check(.claude, .usable, now: now, zone: zone)?.body == "Claude is back.")
        #expect(alerts.check(.claude, .usable, now: now, zone: zone) == nil)
    }

    @Test func anyOtherPollStartsTheCountAgain() {
        let out = Availability.out(until: until)
        #expect(told([out, .usable, out, .unknown, out, .usable, .usable]) == Array(repeating: nil, count: 7))
        #expect(told([out, out, .usable, out, .usable, .unknown, .usable, .usable])
            == [nil, .out, nil, nil, nil, nil, nil, .back])
        #expect(told([.unknown, .unknown, .usable, .usable]) == [nil, nil, nil, nil])
    }

    /// Paid use going on by itself is no outage, but the person hears of it, and of the outage once that is spent too.
    @Test func paidUsageNextIsToldInPlaceOfAnOutage() {
        var alerts = OutageAlerts()
        let polls: [Availability] = [.paidNext, .paidNext, .paidNext, .usable, .usable, .paidNext, .paidNext,
                                     .out(until: until), .out(until: until), .usable, .usable]
        let told = polls.map { alerts.check(.claude, $0, now: now, zone: zone)?.body }
        let next = "Claude's plan is used up. Paid usage is next."
        #expect(told == [nil, next, nil, nil, "Claude's plan has room again.", nil, next,
                         nil, "Claude is out on every account until 9:54am.", nil, "Claude is back."])
    }

    /// Two polls must agree on the news, not only that the old news is over.
    @Test func twoPollsThatDisagreeTellNothing() {
        let out = Availability.out(until: until)
        #expect(told([out, .paidNext, out, .paidNext, .paidNext, out, .usable, .usable]) == [nil, nil, nil, nil, .paidNext, nil, nil, .back])
    }

    /// Once Burn may pay, the plan is still used up: nothing to say until it has room or that is spent too.
    @Test func burnPayingIsNoRoomInThePlan() {
        #expect(told([.paidNext, .paidNext, .paying, .paying, .usable, .usable]) == [nil, .paidNext, nil, nil, nil, .back])
        #expect(told([.paidNext, .paidNext, .paying, .paying, .out(until: until), .out(until: until), .paying, .paying])
            == [nil, .paidNext, nil, nil, nil, .out, nil, .back])
        #expect(told([.paying, .paying, .paidNext, .paidNext]) == [nil, nil, nil, .paidNext])
    }

    /// Saved by the version before, which kept one flag.
    @Test func anOlderFileStillReads() throws {
        let old = try JSONDecoder().decode(OutageAlerts.self, from: Data(#"{"out": false, "against": 1}"#.utf8))
        var alerts = old
        #expect([1, 2].map { _ in alerts.check(.claude, .out(until: until), now: now, zone: zone)?.kind } == [nil, .out])
    }

    @Test func untilNamesTheDayWhenNotTodayAndIsDroppedOncePast() {
        func text(_ until: Date) -> String { OutageAlerts.outText(.codex, until: until, now: now, timeZone: zone) }
        #expect(text(now + 3 * 86_400 + 4 * 3_600 + 5 * 60) == "Codex is out on every account until Fri 1:05pm.")
        #expect(text(now - 1) == "Codex is out on every account.")
    }
}

struct AvailabilityTests {
    private func outcome(_ readings: Reading..., active: String = "a", config: String = "") throws -> Outcome {
        var builder = StateBuilder(tool: .claude)
        let poll = Poll(at: serviceStart, readings: readings, active: active)
        builder.take(poll, now: serviceStart)
        let state = builder.state(config: try BurnConfiguration.decode(Data(#"{"usage_only": false\#(config)}"#.utf8)), monthSpend: 12,
                                  work: nil, unfinished: false, now: serviceStart)
        return Outcome(state: state, decision: Decision(state), poll: poll)
    }

    @Test func anAccountWithRoomIsUsableAndNoDecisionTellsNothing() throws {
        #expect(Availability(try outcome(reading("a", 20)), now: serviceStart) == .usable)
        #expect(Availability(nil, now: serviceStart) == .unknown)
    }

    @Test func everyAccountOutNamesTheFirstToComeBack() throws {
        let out = try outcome(reading("a", 100, days: 2), reading("b", 100, days: 1))
        guard case .out(let until) = Availability(out, now: serviceStart) else { Issue.record("not out"); return }
        #expect(abs(until.timeIntervalSince(after(86_400))) < 1)
    }

    /// The payer's plan is used up and its target is unset or passed: work goes on, so nothing is out.
    @Test(arguments: ["", #", "monthly_budget": 10, "currency": "USD", "usd_per_currency": 1"#])
    func paidUseKeepsAToolUsable(_ target: String) throws {
        let paying = #", "paid_usage_allowed": true, "claude_paid_fallback_account_uuid": "a""# + target
        let out = try outcome(reading("a", 100, bills: true, spend: 12), reading("b", 100), config: paying)
        #expect(Availability(out, now: serviceStart) == .paying)
    }

    /// Paid use is allowed, but Claude can't charge the payer. One Burn can't tell about may still pay.
    @Test func aPayerThatCannotBeChargedIsOut() throws {
        let paying = #", "paid_usage_allowed": true, "claude_paid_fallback_account_uuid": "a""#
        let out = try outcome(reading("a", 100, days: 1, bills: false), reading("b", 100, days: 2), config: paying)
        guard case .out(let until) = Availability(out, now: serviceStart) else { Issue.record("not out"); return }
        #expect(abs(until.timeIntervalSince(after(86_400))) < 1)
        let unknown = try outcome(reading("a", 100, bills: nil), reading("b", 100), config: paying)
        #expect(Availability(unknown, now: serviceStart) == .paying)
    }

    /// Burn may not pay, but the provider will charge the account in use once its last points go. Not one that refuses
    /// work, one that isn't in use, or one Burn can't tell about.
    @Test(arguments: [98.5, 100]) func paidUsageIsNextWhereWorkGoesOnByItself(_ used: Double) throws {
        let next = try outcome(reading("a", used, bills: true, spend: 12), reading("b", 100))
        #expect(Availability(next, now: serviceStart) == .paidNext)
        for other in [
            try outcome(reading("a", 100, bills: nil), reading("b", 100)),
            try outcome(reading("a", 100, bills: false), reading("b", 100, bills: true)),
            try outcome(reading("a", 100, bills: true, refusal: Refusal(source: .provider, until: after(3_600))), reading("b", 100)),
        ] {
            guard case .out = Availability(other, now: serviceStart) else { Issue.record("not out"); continue }
        }
    }

    @Test func anAccountThatCannotBeReadLeavesItUntold() throws {
        let out = try outcome(reading("a", 100, days: 2), reading("b", 50, fresh: false))
        #expect(Availability(out, now: serviceStart) == .unknown)
    }
}
