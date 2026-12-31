import Foundation

/// One account's paid use in its billing month. Early in a month the provider may still report last month's figure: a
/// reading is settled once it is a day into the month, or once this month has shown a figure below the last one before
/// it, or nothing paid, which is true of this month even when left over. A figure from over 40 days before the month says
/// nothing of last month, so the month counts in full. Figures in two currencies say nothing of each other, so another
/// currency starts afresh.
public struct SettledSpend: Sendable {
    /// The last reading, as the provider gave it.
    public private(set) var last: (at: Date, paid: Paid)?
    private var month: Date?, baseline: Double?, high: Double?, isReset = false

    public init() {}

    /// When the last reading was taken.
    public var at: Date? { last?.at }

    /// Whether this reading belonged before the last one taken: only a fresh count can take it.
    public func isLate(_ paid: Paid, at: Date) -> Bool { last.map { (at, -paid.amount) < ($0.at, -$0.paid.amount) } ?? false }

    /// Takes the next reading, oldest first and at one time highest first, and gives what it puts on the month's settled
    /// figure in US$: what it is above the highest settled so far, or for the month's first, above last month's figure, all of
    /// it after a reset. Amounts at one time count once, at the highest.
    @discardableResult
    public mutating func take(_ paid: Paid, at: Date) -> Double {
        if let last, last.paid.currency != paid.currency { self = Self() }
        let amount = paid.amount
        if let last, at == last.at, amount <= last.paid.amount { return 0 }
        let month = billingMonth(of: at).start
        if month != self.month {
            baseline = last.map { month.timeIntervalSince($0.at) > 40 * 86_400 ? 0 : $0.paid.amount }
            (self.month, high, isReset) = (month, nil, false)
        }
        last = (at, paid)
        if amount == 0 || baseline.map({ amount < $0 || $0 == 0 }) == true { isReset = true }
        guard isReset || at.timeIntervalSince(month) >= 86_400 else { return 0 }
        defer { high = max(high ?? 0, amount) }
        if let high { return max(0, amount - high) * paid.usdPerUnit }
        return (baseline.map { amount < $0 ? amount : amount - $0 } ?? 0) * paid.usdPerUnit
    }

    /// The figure for `month` in US$, at the rate the settings give its currency now, else the last reading's: nil while it
    /// may still be last month's, 0 for an account not read in it.
    public func usd(in month: Date, rate: (String) -> Double?) -> Double? {
        guard self.month == month, let last else { return 0 }
        return high.map { $0 * (rate(last.paid.currency) ?? last.paid.usdPerUnit) }
    }
}
