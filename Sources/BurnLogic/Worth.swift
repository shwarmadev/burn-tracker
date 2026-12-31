/// Rule 6: what one point is worth, learned from the list price of the work done and the points it used.
public struct Worth: Equatable, Sendable {
    /// One hour's points, and the price of its work.
    public struct Tick: Equatable, Sendable {
        public let points: Double
        public let price: Double

        public init(points: Double, price: Double) {
            self.points = points
            self.price = price
        }
    }

    /// The middle stretch's, which a few with work no log here holds can't bend.
    public let price: Double

    /// Nil while Burn is still learning. `ticks` are one plan's, oldest first.
    public init?(_ ticks: [Tick]) {
        let stretches = Self.stretches(ticks).sorted()
        guard stretches.count >= Self.fewest else { return nil }
        let half = stretches.count / 2, skipped = Self.skipped(of: stretches.count)
        price = (stretches[half] + stretches[stretches.count - 1 - half]) / 2
        guard price > 0 else { return nil }
        // How far the others reach from it, the few dearest and cheapest left out, as a share of the price.
        let miss = max(price - stretches[skipped], stretches[stretches.count - 1 - skipped] - price) / price
        guard miss < 1 else { return nil }
    }

    private static let fewest = 5

    /// The price of a point in each stretch of whole hours that used five points or more, back through the last hundred.
    private static func stretches(_ ticks: [Tick]) -> [Double] {
        var stretches: [Double] = [], total = 0.0, points = 0.0, price = 0.0
        for tick in ticks.reversed() {
            points += tick.points
            price += tick.price
            guard points + 1e-6 >= 5 else { continue }
            stretches.append(price / points)
            total += points
            if total + 1e-6 >= 100 { break }
            (points, price) = (0, 0)
        }
        return stretches
    }

    /// How many stretches to leave out at each end: the most that leaves seven chances in eight that the rest span the
    /// typical price, were each as likely above it as below.
    private static func skipped(of count: Int) -> Int {
        var skipped = 0, chance = 1.0
        for _ in 0..<count { chance /= 2 }
        var outside = chance
        while true {
            chance *= Double(count - skipped) / Double(skipped + 1)
            outside += chance
            guard 2 * outside <= 1.0 / 8 else { return skipped }
            skipped += 1
        }
    }
}
