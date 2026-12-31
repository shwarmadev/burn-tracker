/// What was burned before now, in points.
public struct History: Equatable, Sendable {
    /// Points in each clock hour, oldest first, up to the last full hour. Nil for an hour nothing is known of.
    public let hours: [Double?]
    /// The hours that also held paid use Burn can't price yet, so no pace over one of them is known.
    public let unpriced: Set<Int>
    /// The hours that hold part of what rose across a gap in the readings, spread evenly: right for a day, a guess for each.
    public let spread: Set<Int>

    public init(hours: [Double?], unpriced: Set<Int> = [], spread: Set<Int> = []) {
        (self.hours, self.unpriced, self.spread) = (hours, unpriced, spread)
    }

    /// The points of each of the last hours that is known on its own.
    public func measured(overLast count: Int) -> [Double] {
        hours.indices.suffix(count).filter { !spread.contains($0) }.compactMap { hours[$0] }
    }

    var fastestHour: Double? { hours.lazy.compactMap { $0 }.max().flatMap { $0 > 0 ? $0 : nil } }

    /// Points per hour over the busiest 24 hours in a row.
    var fastestDay: Double? {
        guard hours.count >= 24 else { return nil }
        var sum = Self.points(hours.prefix(24)), most = sum
        for index in 24..<hours.count {
            sum += (hours[index] ?? 0) - (hours[index - 24] ?? 0)
            most = max(most, sum)
        }
        return most > 0 ? most / 24 : nil
    }

    var lastDay: Double? { pace(overLast: 24) }

    /// Points per hour over this many full hours, or over what there is. Nil when none of them was read, or one is
    /// unpriced.
    public func pace(overLast count: Int) -> Double? { mean(hours[...], last: count) }

    /// The same figure as it stood at the end of each hour in `hours`, nil at an hour nothing is known of.
    public func paces(overLast count: Int) -> [Double?] {
        hours.indices.map { hours[$0] == nil ? nil : mean(hours[...$0], last: count) }
    }

    private func mean(_ hours: ArraySlice<Double?>, last count: Int) -> Double? {
        let recent = hours.suffix(count)
        guard recent.contains(where: { $0 != nil }), !recent.indices.contains(where: unpriced.contains) else { return nil }
        return Self.points(recent) / Double(recent.count)
    }

    private static func points(_ hours: ArraySlice<Double?>) -> Double { hours.reduce(0) { $0 + ($1 ?? 0) } }
}

/// Rule 2: points used in the last 60 minutes.
public struct LastHour: Equatable, Sendable {
    /// Points used between two readings of the same meter, a plan's or the paid one. Hours from now, so both are negative.
    public struct Stretch: Equatable, Sendable {
        public let from: Double
        public let to: Double
        /// Nil for paid use Burn can't price yet.
        public let points: Double?

        public init(from: Double, to: Double, points: Double?) {
            self.from = from
            self.to = to
            self.points = points
        }
    }

    public let points: Double
    /// Hours covered, when readings were missing for part of the hour, such as after sleep. None when some of the use
    /// has no price yet: its pace isn't known, which is not the same as nothing used.
    public let covers: Double?

    /// Longer than this with no reading of any account is a gap: the Mac slept, or Burn wasn't running.
    static let gap = 0.25

    /// Only stretches wholly inside the hour and after its last gap count: a rise across a gap may be hours old.
    public init(_ stretches: [Stretch]) {
        let readings = Set(stretches.flatMap { [$0.from, $0.to] }).sorted()
        let back = zip(readings, readings.dropFirst()).reversed().first { $1 - $0 > Self.gap }?.1 ?? -1
        let inside = stretches.filter { $0.from >= max(back, -1) }
        let known = inside.compactMap(\.points)
        guard known.count == inside.count else { (points, covers) = (0, 0); return }
        points = known.reduce(0, +)
        // A meter's first reading is a stretch of no length: it covers nothing.
        let start = inside.filter { $0.to > $0.from }.map(\.from).min() ?? 0
        covers = start > -0.75 ? -start : nil
    }
}
