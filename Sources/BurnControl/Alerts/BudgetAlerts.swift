import BurnCore
import Foundation

/// An amount of money as Burn words it, the same on every Mac: comma thousands and a point.
enum Money {
    /// "5,002.10".
    static func amount(_ value: Double) -> String { format(value, decimals: 2) }

    /// "5,000" for a whole budget, "5,000.50" otherwise.
    static func budget(_ value: Double) -> String {
        format(value, decimals: (value * 100).rounded().truncatingRemainder(dividingBy: 100) == 0 ? 0 : 2)
    }

    private static func format(_ value: Double, decimals: Int) -> String {
        value.formatted(.number.precision(.fractionLength(decimals)).grouping(.automatic)
            .locale(Locale(identifier: "en_US")))
    }
}

/// "Paid budget reached", told once per billing month whatever the budget is changed to.
/// A warning only: it never stops a session, switches an account or changes paid use.
struct BudgetAlerts: Codable, Equatable {
    /// The end of each billing month told. All are kept, so a clock set wrong and then corrected repeats nothing.
    private var told: Set<Date> = []

    /// No budget, or no known spend, says nothing.
    mutating func check(_ target: Report.Target?) -> ControlAlert? {
        // Compared in whole cents, as it is worded.
        guard let target, let spent = target.spent, (spent * 100).rounded() >= (target.amount * 100).rounded(),
              told.insert(target.ends).inserted else { return nil }
        return ControlAlert(kind: .budget, tool: .claude, title: "Paid budget reached", body:
            "You've spent \(Money.amount(spent)) of your \(Money.budget(target.amount)) "
                + "\(target.currency) budget for this month. Your sessions keep running.")
    }
}
