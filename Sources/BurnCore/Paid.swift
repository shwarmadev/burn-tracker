/// An amount paid as its provider gave it, and what one unit of its currency is worth in US$. Amounts are compared as
/// given: the rate is a setting, and a new one is no spending.
public struct Paid: Equatable, Sendable {
    public let amount: Double
    public let currency: String
    public let usdPerUnit: Double

    public var usd: Double { amount * usdPerUnit }

    public init(_ amount: Double, currency: String, usdPerUnit: Double) {
        self.amount = amount
        self.currency = currency
        self.usdPerUnit = usdPerUnit
    }

    public init(usd: Double) { self.init(usd, currency: "USD", usdPerUnit: 1) }
}
