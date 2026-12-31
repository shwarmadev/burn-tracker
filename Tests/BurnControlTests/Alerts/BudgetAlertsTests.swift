import BurnCore
import Foundation
import Testing
@testable import BurnControl

/// "Paid budget reached": once per billing month, nothing on unknown spend.
struct BudgetAlertsTests {
    /// Billing months end at 00:00 UTC on the 1st.
    static let december = Date(timeIntervalSince1970: 1_798_761_600), january = Date(timeIntervalSince1970: 1_801_440_000)

    private func target(_ spent: Double?, of amount: Double = 5_000, currency: String = "AUD",
                        ends: Date = december) -> Report.Target {
        Report.Target(currency: currency, amount: amount, spent: spent, ends: ends, behind: false)
    }

    private func told(_ targets: Report.Target?...) -> [Bool] {
        var alerts = BudgetAlerts()
        return targets.map { alerts.check($0) != nil }
    }

    @Test func reachingItIsToldOnceInItsWords() throws {
        var alerts = BudgetAlerts()
        #expect(alerts.check(target(4_999.99)) == nil)
        let checked = alerts.check(target(5_002.10)), alert = try #require(checked)
        #expect((alert.kind, alert.tool, alert.account) == (.budget, .claude, nil))
        #expect(alert.title == "Paid budget reached")
        #expect(alert.body
            == "You've spent 5,002.10 of your 5,000 AUD budget for this month. Your sessions keep running.")
        #expect(alerts.check(target(5_100)) == nil)
    }

    /// Compared in whole cents, as it is worded.
    @Test func exactlyTheBudgetCountsAsReached() {
        #expect(told(target(5_000)) == [true])
        #expect(told(target(4_999.996)) == [true])
        #expect(told(target(4_999.994)) == [false])
    }

    @Test func aChangedBudgetNeverWarnsTwiceInAMonth() {
        #expect(told(target(5_001), target(6_000, of: 6_000), target(6_000, currency: "USD")) == [true, false, false])
    }

    @Test func eachBillingMonthIsToldOnceEvenAfterAWrongClockIsCorrected() {
        #expect(told(target(5_001), target(10, ends: Self.january), target(5_003, ends: Self.january), target(5_001))
            == [true, false, true, false])
    }

    @Test func unknownSpendOrNoBudgetSaysNothingAndForgetsNothing() {
        #expect(told(nil, target(nil), target(5_001), nil, target(nil), target(5_001))
            == [false, false, true, false, false, false])
    }
}

struct MoneyTests {
    @Test(arguments: [(5_000.0, "5,000.00", "5,000"), (5_002.1, "5,002.10", "5,002.10"), (0, "0.00", "0"),
                      (1_234_567.891, "1,234,567.89", "1,234,567.89"), (99.999, "100.00", "100")])
    func anAmountReadsTheSameOnEveryMac(value: Double, amount: String, budget: String) {
        #expect(Money.amount(value) == amount)
        #expect(Money.budget(value) == budget)
    }
}
