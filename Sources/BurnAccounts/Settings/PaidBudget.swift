/// `monthly_budget` in `currency`, and `usd_per_currency` (US$ per unit; 1 for USD).
public struct PaidBudget: Equatable, Sendable {
    public let amount: Double
    public let currency: String
    public let usdPerCurrency: Double

    /// Nil for a missing, zero or negative amount or one whose US cents are not finite, and for a currency other than USD with no valid rate:
    /// Burn doesn't guess one. A currency that is not three capital letters reads as USD.
    public init?(amount: Double?, currency: String?, usdPerCurrency: Double?) {
        guard let amount, amount > 0 else { return nil }
        let code = currency.flatMap { c in c.count == 3 && c.allSatisfy { $0.isASCII && $0.isUppercase } ? c : nil } ?? "USD"
        let rate = code == "USD" ? 1 : usdPerCurrency.flatMap { $0 > 0 ? $0 : nil }
        guard let rate, (amount * rate * 100).isFinite else { return nil }
        self.amount = amount
        self.currency = code
        self.usdPerCurrency = rate
    }

    /// US$ per unit of `currency`, as far as the settings say. Nil for one they don't name.
    public static func usd(per currency: String, _ budget: Self?) -> Double? {
        currency == "USD" ? 1 : currency == budget?.currency ? budget?.usdPerCurrency : nil
    }
}
