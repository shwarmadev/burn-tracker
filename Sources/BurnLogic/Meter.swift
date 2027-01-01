/// Turns one meter's readings into points used (rule 2). A dip can't look like work: only a rise above the last high
/// counts, until a refill is confirmed.
public struct Meter: Sendable {
    /// How many points one of the provider's servers may be behind another. Any fall is a dip or a refill when they agree.
    private let spread: Double
    private var high: Double?
    /// When the window ended, as the high was read. Any clock, in hours.
    private var ends: Double?
    /// One low reading with the same end: a dip, or a refill not yet confirmed.
    private var low: Double?
    /// The week the meter last left for another, and how far it had got.
    private var left: (high: Double, ends: Double)?
    /// The last reading named the week it left.
    private var isBack = false
    /// The high before a refill in place, until the meter moves again: a jump straight back means it never refilled.
    private var before: Double?

    public init(spread: Double = 0) { self.spread = spread }

    /// Percent used since the last reading. `now` is on the clock of `ends`. Nil for one reading of the week before the one
    /// last read: another computer's clock is behind, and it says nothing. Two in a row, and that week never ended.
    public mutating func read(_ used: Double, ends named: Double?, at now: Double) -> Double? {
        // Unused, a week ends a whole one from the reading, by the provider's clock. From before the last week's end, it is
        // that one refilled, and its end says nothing yet.
        let newEnds = named.flatMap { end in
            used == 0 && end - now > Room.week - 1 && ends.map { end - $0 < Room.week - 1 } ?? false ? nil : end
        }
        guard let high else {
            (self.high, ends) = (used, newEnds)
            return 0
        }
        if let newEnds, let ends, abs(newEnds - ends) > 1 {
            if let known = left, abs(newEnds - known.ends) <= 1 {
                if newEnds < ends, !isBack {
                    isBack = true
                    return nil
                }
                leave((high, ends), for: isFall(used, from: known.high) ? used : max(used, known.high), newEnds)
                return max(0, used - known.high)
            }
            // A new week, so all of it was used since. An end moved before it came, with the meter no lower, is the same one.
            if newEnds > ends, isFall(used, from: high) || now >= ends {
                leave((high, ends), for: used, newEnds)
                return used
            }
        }
        isBack = false
        if used > high {
            let base = before.flatMap { hasReturned(used, to: $0, from: high) ? $0 : nil } ?? high
            start(max(used, base), newEnds)
            return max(0, used - base)
        }
        if low.map({ hasReturned(used, to: high, from: $0) }) ?? !isFall(used, from: high) {
            (ends, low) = (newEnds ?? ends, nil)
            return 0
        }
        guard let low else {
            low = used
            return 0
        }
        start(used, newEnds)
        before = high
        return max(0, used - low)
    }

    /// Lower than a server that is behind would say. One that has seen any use never says none.
    private func isFall(_ used: Double, from high: Double) -> Bool { used < high && (used == 0 || high - used > spread) }

    /// As high as before a low reading, or on a server that is behind and nearer that than the low.
    private func hasReturned(_ used: Double, to high: Double, from low: Double) -> Bool {
        high - used <= spread && high - used < used - low
    }

    private mutating func start(_ used: Double, _ newEnds: Double?) {
        (high, ends, low, before) = (used, newEnds ?? ends, nil, nil)
    }

    private mutating func leave(_ week: (high: Double, ends: Double), for used: Double, _ newEnds: Double) {
        start(used, newEnds)
        (left, isBack) = (week, false)
    }
}
