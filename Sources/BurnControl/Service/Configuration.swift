import BurnAccounts
import BurnCore
import Foundation

/// What a State and its alerts ask of the settings.
extension BurnConfiguration {
    /// The Claude account named to pay, spelled as readings name it.
    var payer: String? { claudePaidFallbackAccountUUID?.lowercased() }
    /// The other computers with Burn that this one reaches (OtherComputer).
    var hosts: [String] { otherComputers.flatMap(OtherComputer.hosts) ?? [] }

    /// This billing month's target, with `spent` in US$. The budget is for Claude's paid use, the only spend Burn reads,
    /// so every other tool has none. Nil with no budget.
    func target(for tool: Tool, spent: @autoclosure () -> Double?, now: Date) -> Report.Target? {
        guard tool == .claude, let budget = paidBudget else { return nil }
        let month = billingMonth(of: now)
        let gone = now.timeIntervalSince(month.start) / month.duration
        let spent = spent().map { $0 / budget.usdPerCurrency }
        return Report.Target(currency: budget.currency, amount: budget.amount, spent: spent, ends: month.end,
                             behind: spent.map { $0 < budget.amount * gone })
    }
}
