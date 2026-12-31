/// Rule 6: what an hour's points are worth at list price, which is what paid usage would charge for them.
public struct HourlyCost: Equatable, Sendable {
    /// The middle half of the hours lies between these.
    public let low: Double, high: Double

    /// `prices` holds one per hour, in any order, and none for an hour nothing was used. Nil with too few to call any usual.
    public init?(_ prices: [Double]) {
        let prices = prices.filter { $0 > 0 }.sorted(), quarter = prices.count / 4
        guard quarter > 0 else { return nil }
        (low, high) = (prices[quarter], prices[prices.count - 1 - quarter])
    }
}
