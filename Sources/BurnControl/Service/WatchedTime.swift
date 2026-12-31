import Foundation

/// When one meter was watched without a break, so nothing it measures could happen unseen.
struct WatchedTime: Sendable {
    /// Oldest first.
    private var spells: [DateInterval] = []

    /// When it was last read.
    var last: Date? { spells.last?.end }

    /// Watched to `at`, all through since the reading before, or only from now on.
    mutating func read(at: Date, isUnbroken: Bool) {
        if isUnbroken, let last = spells.popLast() {
            spells.append(DateInterval(start: last.start, end: max(last.end, at)))
        } else {
            spells.append(DateInterval(start: at, end: at))
        }
    }

    /// Whether all of this time was watched, or came before the meter was first read here.
    func covers(_ time: DateInterval) -> Bool {
        guard let first = spells.first, time.end > first.start else { return true }
        return spells.contains { $0.start <= time.start && time.end <= $0.end }
    }

    /// Drops what ended before `cut`, and what `now` says hasn't happened: the clock was put back.
    mutating func keep(from cut: Date, to now: Date) {
        spells = spells.filter { $0.end >= cut && $0.start <= now }
            .map { DateInterval(start: $0.start, end: min($0.end, now)) }
    }
}
