/// Rule 5: when to use each reset credit. Tries every mix of "use" and "hold", plays each forward at one pace, and
/// keeps the one that gets the most work done.
struct CreditPlan: Equatable {
    struct Step: Equatable {
        let at: Double
        /// Index into `room.credits`.
        let credit: Int
        let uses: Bool
        /// The credit's account had run empty: this isn't only its last chance.
        let wasEmpty: Bool
    }

    private(set) var steps: [Step] = []
    /// Credits whose expiry counts as their account's end (rule 1): those used before the week ends anyway.
    private(set) var planned: Set<Int> = []

    init(_ room: Room, pace: Double) {
        guard !room.credits.isEmpty, pace > 0 else { return }
        var search = Search(room, pace: pace)
        // Judge as if every early expiry counted, then keep only those the best mix really uses.
        planned = Set(room.credits.indices.filter {
            room.credits[$0].expires < room.accounts[room.credits[$0].account].ends
        })
        steps = search.run(planned)
        let used = planned.intersection(steps.lazy.filter(\.uses).map(\.credit))
        guard used != planned else { return }
        planned = used
        steps = search.run(planned)
    }

    /// The credit to use this moment, if the best mix starts that way.
    var now: Int? { steps.first { $0.at <= Room.dust && $0.uses }?.credit }
}

private struct Search {
    /// Two mixes this close are a tie. The first one tried wins it.
    static let tie = 0.05
    /// Enough for every mix of ten credits on five accounts in practice. Past it, the best mix found so far stands.
    static let most = 4_000

    private let room: Room
    private let pace: Double
    private let end: Double
    private var best: (work: Double, steps: [CreditPlan.Step]) = (-1, [])
    private var tried = 0

    init(_ room: Room, pace: Double) {
        self.room = room
        self.pace = pace
        end = room.credits.reduce(0) { max($0, $1.expires) } + 2 * Room.week
    }

    mutating func run(_ planned: Set<Int>) -> [CreditPlan.Step] {
        best = (-1, [])
        tried = 0
        explore(Walk(room, planned: planned), 0, [])
        return best.steps
    }

    private mutating func explore(_ start: Walk, _ done: Double, _ steps: [CreditPlan.Step]) {
        tried += 1
        var walk = start, work = done
        while let stretch = walk.step(at: pace, until: end) {
            if stretch.account != nil { work += value(stretch.from, stretch.to) }
        }
        guard let question = walk.question, walk.now < end - Room.dust else {
            if work > best.work + Self.tie { best = (work, steps) }
            return
        }
        guard tried < Self.most, work + value(walk.now, end) > best.work + Self.tie else { return }
        let empty = walk.accounts[room.credits[question.credit].account].isEmpty
        // A tie holds the credit, unless no account takes work, so it would stop, or it is the last chance.
        for use in walk.isIdle || question.isLast ? [true, false] : [false, true]
        where !use || walk.gain(question.credit) > 1 {
            var next = walk
            next.answer(question, use: use)
            explore(next, work, steps + [.init(at: walk.now, credit: question.credit, uses: use, wasEmpty: empty)])
        }
    }

    /// Work done from `from` to `to`. It fades to nothing over the last week, so a plan that merely ends with an
    /// account full or empty isn't judged on that.
    private func value(_ from: Double, _ to: Double) -> Double {
        let fade = end - Room.week
        let whole = max(0, min(to, fade) - from)
        let start = max(from, fade)
        guard to > start else { return pace * whole }
        return pace * (whole + (to - start) * (end - (start + to) / 2) / Room.week)
    }
}
