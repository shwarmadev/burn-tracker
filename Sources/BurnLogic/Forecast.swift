/// What the next two weeks bring: the rules played forward.
public struct Forecast: Equatable, Sendable {
    /// How far it looks, in hours.
    public static let length = 2 * Room.week

    public struct Span: Equatable, Sendable {
        public let from: Double
        /// Infinite when it lasts past the end.
        public internal(set) var to: Double
        /// Points of paid use made in it; nil while work waits.
        public internal(set) var paid: Double?
    }

    public struct Use: Equatable, Sendable {
        public let credit: String
        public let at: Double
    }

    public struct Point: Equatable, Sendable {
        public let at: Double
        /// In every account together.
        public let points: Double
    }

    /// The points left, straight from each moment to the next. A refill or a credit is two at one time.
    public private(set) var left: [Point] = []
    /// When every plan is empty: on paid use until its limit, else waiting. Each starts a new span.
    public private(set) var empty: [Span] = []
    public private(set) var refills: [Double] = []
    public private(set) var credits: [Use] = []
    /// Points the refills of the first week throw away, the last ones past the switch point too.
    public private(set) var lost = 0.0

    /// At one pace, with the credits used as `plan` foresaw at it. `paid` is what paid use may take once every plan is
    /// empty; nil for none. With `needsTopUp` none is made until a plan has refilled: work that is out now waits.
    init(_ room: Room, pace: Double, paid: Room.Month?, needsTopUp: Bool, plan: CreditPlan, ids: [String]) {
        var steps = plan.steps[...]
        self.init(Walk(room, planned: plan.planned), ids: ids, paid: paid, needsTopUp: needsTopUp,
                  pace: { _ in pace }) { walk, question in
            // The plan answers the moments it foresaw. At another pace than its own, later ones hold.
            guard let step = steps.first, step.credit == question.credit, abs(step.at - walk.now) <= Room.dust else { return false }
            steps.removeFirst()
            return step.uses
        }
    }

    /// At the ideal pace, worked out again whenever anything changes, as Burn does. Burn plans its credits at the usual
    /// pace, so that decides one due now, and whenever nothing can be burned.
    init(_ room: Room, ids: [String], usual: Double, ideal: (Room) -> Double) {
        self.init(Walk(room, planned: CreditPlan(room, pace: usual).planned), ids: ids, paid: nil, needsTopUp: false,
                  pace: { ideal($0.ahead) }) { walk, question in
            let best = walk.now > Room.dust ? ideal(walk.ahead) : 0
            return walk.isBest(question, at: best > 0 ? best : usual)
        }
    }

    private init(_ start: Walk, ids: [String], paid: Room.Month?, needsTopUp: Bool, pace: (Walk) -> Double,
                 uses: (Walk, Walk.Question) -> Bool) {
        var walk = start, paid = paid, isStopped = needsTopUp
        left.append(Point(at: 0, points: walk.left))
        while walk.now < Self.length - Room.dust {
            if let question = walk.question {
                let use = uses(walk, question)
                walk.answer(question, use: use)
                guard use else { continue }
                credits.append(Use(credit: ids[question.credit], at: walk.now))
                left.append(Point(at: walk.now, points: walk.left))
            } else {
                let pace = max(pace(walk), Room.dust)
                paid?.renew(at: walk.now)
                if walk.hasRoom { isStopped = false }
                let unspent = paid.map(\.left) ?? 0, pays = unspent > Room.dust && !isStopped
                var end = Self.length
                // Paid use stops at its limit and starts again with the month.
                if !walk.hasRoom, let paid { end = min(end, max(walk.now + 2 * Room.dust, min(paid.ends, pays ? walk.now + unspent / pace : .infinity))) }
                guard let stretch = walk.step(at: pace, until: end) else { break }
                if stretch.account != nil {
                    resume(stretch.from)
                } else {
                    let burned = pays ? pace * (stretch.to - stretch.from) : nil
                    if let burned { paid?.left = max(0, unspent - burned) }
                    stop(stretch.from, paid: burned)
                }
                left.append(Point(at: walk.now, points: stretch.left))
                guard stretch.refilled else { continue }
                refills.append(walk.now)
                left.append(Point(at: walk.now, points: walk.left))
                if walk.now <= Room.week + Room.dust, stretch.lost > Room.dust { lost += stretch.lost }
            }
        }
        // Room that returns just as it ends.
        if walk.hasRoom { resume(walk.now) }
    }

    /// Every plan is empty from this time on.
    private mutating func stop(_ at: Double, paid: Double?) {
        if let last = empty.last, last.to == .infinity, (last.paid == nil) == (paid == nil) {
            empty[empty.count - 1].paid = paid.map { $0 + last.paid! }
        } else {
            resume(at)
            empty.append(Span(from: at, to: .infinity, paid: paid))
        }
    }

    /// The last stretch ended at this time.
    private mutating func resume(_ at: Double) {
        if empty.last?.to == .infinity { empty[empty.count - 1].to = at }
    }
}
