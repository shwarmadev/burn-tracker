import BurnCore
import BurnLogic
import Foundation

/// One tool's use over the past 35 days, worked out from stored readings alone: the same ones give the same history, live
/// or after a restart. Readings come oldest first.
struct UsageHistory: Sendable {
    /// Longer than this between two readings of one meter is a gap, as `LastHour` counts it: a rise across it may be
    /// hours old, so it is no part of the last hour, only of the days it fell in.
    static let gap: TimeInterval = 15 * 60

    /// Use between two neighbouring readings of one meter. A first reading is a stretch of no length.
    struct Stretch: Sendable {
        let from: Date, to: Date, rise: Double
        /// What rose across a gap, some time in it. Nil when there was none.
        let unseen: Double?

        init(from: Date, to: Date, rise: Double) {
            let isGap = to.timeIntervalSince(from) > gap
            (self.from, self.to, self.rise, unseen) = (from, to, isGap ? 0 : rise, isGap ? rise : nil)
        }

        /// Whether it says what was used: a first reading and a gap don't.
        var isRead: Bool { from < to && to.timeIntervalSince(from) <= gap }

        /// Any of it falls in the two hours before now, all the last hour looks at.
        func isRecent(_ now: Date) -> Bool { to > now - 7_200 && to <= now }
    }

    /// What one account used in a gap, spread evenly over its clock hours, or over those since the meter last began
    /// afresh. It is part of a day's use, but too rough to learn a price from.
    struct Gap: Sendable {
        let account: String, from: Date, to: Date, isPaid: Bool
        var plan: String?
        let hours: [(hour: Date, rise: Double)]

        /// Nil when there was no gap, or one longer than readings are kept: a restart would find no reading before it.
        init?(_ stretch: Stretch, of account: String, plan: String? = nil, isPaid: Bool = false, since start: Date?) {
            guard let rise = stretch.unseen, stretch.to.timeIntervalSince(stretch.from) <= Store.keep else { return nil }
            (self.account, from, to, self.isPaid, self.plan) = (account, stretch.from, stretch.to, isPaid, plan)
            let to = stretch.to, from = min(max(stretch.from, start ?? stretch.from), to)
            hours = from == to ? [(hourStart(to), rise)] : stride(from: hourStart(from), to: to, by: 3_600).map { hour in
                (hour, rise * min(hour + 3_600, to).timeIntervalSince(max(hour, from)) / to.timeIntervalSince(from))
            }
        }
    }

    /// One meter's readings, each turned into the stretch since the one before by the same rule; none for a reading
    /// no newer than the last, or one its meter makes nothing of.
    struct Track: Sendable {
        private var meter: Meter
        private(set) var last: (at: Date, used: Double)?

        /// Google's servers disagree by up to a point about one week, each for minutes at a time.
        init(_ tool: Tool) { meter = Meter(spread: tool == .antigravity ? 2 : 0) }

        mutating func read(_ used: Double, ends: Date?, at: Date) -> Stretch? {
            if let last, at <= last.at { return nil }
            func hours(_ date: Date) -> Double { date.timeIntervalSince1970 / 3_600 }
            guard let rise = meter.read(used, ends: ends.map(hours), at: hours(at)) else { return nil }
            defer { last = (at, used) }
            return Stretch(from: last?.at ?? at, to: at, rise: rise)
        }
    }

    /// One account's week between two neighbouring readings, and the plan it was on.
    struct Step: Sendable {
        let account: String, plan: String?, week: Stretch, to: Read
    }

    /// Percent of a week used as last read, and when that week ends.
    struct Read: Sendable {
        let used: Double, ends: Date?

        func left(_ at: Date) -> Double { ends.map { $0 <= at } == true ? 100 : 100 - used }
    }

    /// What one account used in one clock hour: week points by plan, unsized, and paid use in US$. A plan it was read
    /// on has its place in `points` from the first reading, before that says what was used.
    struct Used: Sendable {
        var points: [String?: Double] = [:], usd = 0.0, isRead = false
        /// The hour's last reading of the week.
        var last: Read?
    }

    let tool: Tool
    /// Each account's meters.
    private var weeks: [String: Track] = [:], spent: [String: SettledSpend] = [:]
    /// Each account's plan as last named, kept as long as its history, even when the account is removed.
    private(set) var plans: [String: String] = [:]
    /// The past week's steps in reading order, for the last hour and to count an hour again when the clock is put back.
    private var steps: [Step] = []
    /// Each clock hour an account was read in, for 35 days of history and worth.
    private var hourly: [String: [Date: Used]] = [:]
    /// When each account's week and its paid use were watched, kept as long as the hours.
    private var watched: [String: WatchedTime] = [:], paidWatched: [String: WatchedTime] = [:]
    /// Paid use in US$, kept as long as the steps.
    private var paid: [(account: String, stretch: Stretch)] = []
    /// The gaps in both meters, for 35 days of history.
    private var gaps: [Gap] = []

    /// Rule 6, from one plan's hours, oldest first.
    private let price: @Sendable ([Worth.Tick]) -> Worth?

    init(tool: Tool, price: @escaping @Sendable ([Worth.Tick]) -> Worth?) { (self.tool, self.price) = (tool, price) }

    /// An account's reading: its week, and whether anything could be charged then.
    mutating func take(_ sample: Sample) {
        if sample.bills == false, let last = paidWatched[sample.account]?.last {
            // Nothing can be charged now, though something may have been since an answer long ago.
            paidWatched[sample.account]!.read(at: sample.at, isUnbroken: sample.at.timeIntervalSince(last) <= Self.gap)
        }
        guard let used = sample.weekPct else { return }
        record(sample.account, at: sample.at, week: used, ends: sample.weekResetsAt, plan: sample.plan)
    }

    /// An Antigravity quota group's week.
    mutating func take(_ quota: Quota) {
        record(quota.group, at: quota.at, week: quota.weekPct, ends: quota.weekResetsAt, plan: nil)
    }

    mutating func take(_ spend: Spend) { self.spend(spend.account, spend.paid, at: spend.at) }

    /// Drops what a restart now would not find: what is too old, and anything from after now. That was read before the clock
    /// was put back, and would hide every reading until it came round again, so such a meter starts afresh.
    mutating func keep(_ now: Date) {
        let kept = now - Store.keep, oldest = hourStart(kept), week = now - 7 * 86_400
        weeks = weeks.filter { $0.value.last.map { (kept ... now).contains($0.at) } ?? false }
        spent = spent.filter { $0.value.at.map { (kept ... now).contains($0) } ?? false }
        gaps.removeAll { $0.to > now || $0.from < kept }
        steps.removeAll { $0.week.to > now || $0.week.to < week }
        paid.removeAll { $0.stretch.to > now || $0.stretch.to < week }
        // The current hour is counted again from what is left in it.
        hourly = hourly.mapValues { $0.filter { (oldest ..< hourStart(now)).contains($0.key) } }
        for step in steps where step.week.to >= hourStart(now) { count(step) }
        for (account, stretch) in paid where stretch.to >= hourStart(now) { count(stretch, of: account) }
        hourly = hourly.filter { !$0.value.isEmpty }
        for id in watched.keys { watched[id]!.keep(from: oldest, to: now) }
        for id in paidWatched.keys { paidWatched[id]!.keep(from: oldest, to: now) }
        plans = plans.filter { hourly[$0.key] != nil }
    }

    /// Each plan's size, and the price of a point: one percent of the smallest plan, the cheapest learned. A plan still
    /// being learned counts as that size. Until one in use now is learned, a plan used before is the measure.
    func sizes(_ ids: [String], work: LoggedWork?, enrolled: [String]) -> (sizes: [String?: Double], unit: Double?, isLearned: Bool) {
        let current = Set(ids.map { plans[$0] }), past = ids.flatMap { hourly[$0] ?? [:] }.flatMap(\.value.points.keys)
        let prices = current.union(past).reduce(into: [String?: Double]()) { $0[$1] = worth(plan: $1, work: work, enrolled: enrolled)?.price }
        let learned = prices.filter { current.contains($0.key) }.values.min(), unit = learned ?? prices.values.min()
        return (prices.mapValues { $0 / (unit ?? 1) }, unit, learned != nil)
    }

    /// The price of each hour in which one account did the tool's work alone, all of it on this plan, over the points it
    /// used. Another computer works while this one sleeps, so with its work counted an hour says nothing unless every account
    /// was watched all through it. Accounts whose plan has no name count as on one plan.
    func worth(plan: String?, work: LoggedWork?, enrolled: [String]) -> Worth? {
        guard let work, !isUsedElsewhere(plan: plan, work: work) else { return nil }
        return price(work.hours.filter { $0.tool == tool }.compactMap { hour in
            guard let id = hour.account, let usd = hour.usd, let used = hourly[id]?[hour.hour]?.points, used.count == 1,
                  let points = used[plan], points > 0, !work.isShared || isWatched(hour.hour, enrolled: enrolled) else { return nil }
            return Worth.Tick(points: points, price: usd)
        })
    }

    /// Whether no account's week or paid use could move unseen in this hour. A removed account still counts until either
    /// was last read.
    private func isWatched(_ hour: Date, enrolled: [String]) -> Bool {
        let hour = DateInterval(start: hour, duration: 3_600)
        return Set(watched.keys).union(paidWatched.keys).allSatisfy { id in
            let meters = [watched[id], paidWatched[id]].compactMap { $0 }
            let isOver = !enrolled.contains(id) && meters.allSatisfy { $0.last.map { $0 <= hour.start } ?? true }
            return isOver || meters.allSatisfy { $0.covers(hour) }
        }
    }

    /// Whether over a tenth of this plan's use isn't in this Mac's logs, so they can't price it. Only hours whose logs were
    /// read count, and Antigravity keeps none.
    func isUsedElsewhere(plan: String?, work: LoggedWork?) -> Bool {
        guard let work, tool != .antigravity else { return false }
        let logged = Set(work.hours.filter { $0.tool == tool }.map(\.hour)), read = work.read[tool] ?? []
        var all = 0.0, unexplained = 0.0
        for (hour, used) in hourly.values.joined() where used.isRead && read.contains(hour) && read.contains(hour - 3_600) {
            let points = used.points[plan] ?? 0
            all += points
            // The meter may show an hour's last work in the next.
            if !logged.contains(hour), !logged.contains(hour - 3_600) { unexplained += points }
        }
        return unexplained > all / 10 + 1e-6
    }

    /// Everything used, plan points and paid use, by the hour, from the first hour read.
    func hours(_ ids: [String], sizes: [String?: Double], unit: Double?, now: Date) -> History {
        var used: [Date: Double] = [:], unpriced: Set<Date> = [], spread: Set<Date> = []
        // Nil for paid use with no price to count it by.
        func add(_ points: Double?, to hour: Date) {
            used[hour, default: 0] += points ?? 0
            if points == nil { unpriced.insert(hour) }
        }
        for (hour, read) in ids.flatMap({ hourly[$0] ?? [:] }) where read.isRead {
            add(read.points.reduce(0) { $0 + $1.value * (sizes[$1.key] ?? 1) }, to: hour)
            if read.usd > 0 { add(unit.map { read.usd / $0 }, to: hour) }
        }
        for gap in gaps where ids.contains(gap.account) {
            let size = gap.isPaid ? unit.map { 1 / $0 } : sizes[gap.plan] ?? 1
            for (hour, rise) in gap.hours {
                add(size.map { rise * $0 }, to: hour)
                if rise > 0 { spread.insert(hour) }
            }
        }
        let end = hourStart(now)
        guard let start = used.keys.min(), start < end else { return History(hours: []) }
        let hours = Array(stride(from: start, to: end, by: 3_600))
        func indices(_ some: Set<Date>) -> Set<Int> { Set(hours.indices.filter { some.contains(hours[$0]) }) }
        return History(hours: hours.map { used[$0] }, unpriced: indices(unpriced), spread: indices(spread))
    }

    /// Percent left of these accounts' weeks together at the end of each hour of the past week, from the first hour read.
    /// An account counts from its first reading, and keeps its last until the next or its week's end.
    func room(of accounts: [State.Account], now: Date) -> [Report.Room] {
        let read = accounts.map { (hours: hourly[$0.id] ?? [:], size: $0.size) }, end = hourStart(now)
        guard let start = read.flatMap(\.hours).filter({ $0.value.last != nil }).map(\.key).min(), start < end else { return [] }
        var last = [Read?](repeating: nil, count: read.count)
        return stride(from: start, to: end, by: 3_600).map { hour in
            var isRead = false, left = 0.0, pool = 0.0
            for (index, account) in read.enumerated() {
                if let reading = account.hours[hour]?.last { (last[index], isRead) = (reading, true) }
                guard let known = last[index] else { continue }
                left += known.left(hour + 3_600) * account.size
                pool += account.size
            }
            return Report.Room(at: hour + 3_600, left: isRead ? left / pool : nil)
        }.suffix(168)
    }

    /// Plan stretches and paid ones in one list, so both follow the same hour and gap rules.
    func lastHour(_ ids: [String], sizes: [String?: Double], unit: Double?, now: Date) -> LastHour {
        func stretch(_ stretch: Stretch, _ points: Double?) -> LastHour.Stretch {
            LastHour.Stretch(from: hoursFrom(now, to: stretch.from), to: hoursFrom(now, to: stretch.to), points: points)
        }
        let plan = steps.filter { ids.contains($0.account) && $0.week.isRecent(now) }
            .map { stretch($0.week, $0.week.rise * (sizes[$0.plan] ?? 1)) }
        // Nothing paid covers nothing, as a first reading: whether a plan was used is for its own meter to say.
        let money = paid.filter { ids.contains($0.account) && $0.stretch.isRecent(now) }.map(\.stretch).map { spent in
            spent.rise > 0 ? stretch(spent, unit.map { spent.rise / $0 }) : stretch(Stretch(from: spent.to, to: spent.to, rise: 0), 0)
        }
        return LastHour(plan + money)
    }

    /// The plan an account is on from this reading of its week on; a reading that doesn't name one changes nothing.
    private mutating func name(_ id: String, _ plan: String?) {
        guard let plan, plan != plans[id] else { return }
        // A percent of one plan says nothing about the next: the meter starts afresh.
        guard plans.updateValue(plan, forKey: id) == nil else { weeks[id] = nil; return }
        // What was read before any plan was named counts as the first one named.
        steps = steps.map { $0.account == id ? Step(account: id, plan: plan, week: $0.week, to: $0.to) : $0 }
        for index in gaps.indices where gaps[index].account == id && !gaps[index].isPaid { gaps[index].plan = plan }
        hourly[id] = hourly[id]?.mapValues { used in
            var used = used
            if let points = used.points.removeValue(forKey: nil) { used.points[plan] = points }
            return used
        }
    }

    private mutating func record(_ id: String, at: Date, week: Double, ends: Date?, plan: String?) {
        name(id, plan)
        let before = weeks[id]?.last?.used
        guard let stretch = weeks[id, default: Track(tool)].read(week, ends: ends, at: at) else { return }
        watched[id, default: WatchedTime()].read(at: at, isUnbroken: stretch.isRead)
        // A week nobody has used begins at each reading of it, which says nothing about the time before.
        let start = ends.map { $0 - 7 * 86_400 }, begins = before == 0 && week == 0 ? start.flatMap { $0 < at - Self.gap ? $0 : nil } : start
        if let gap = Gap(stretch, of: id, plan: plans[id], since: begins) { gaps.append(gap) }
        // Accounts' readings may arrive out of step with each other.
        let step = Step(account: id, plan: plans[id], week: stretch, to: Read(used: week, ends: ends))
        steps.insert(step, at: steps.lastIndex { $0.week.to <= at }.map { $0 + 1 } ?? 0)
        count(step)
    }

    private mutating func count(_ step: Step) {
        var used = hourly[step.account]?[hourStart(step.week.to)] ?? Used()
        used.points[step.plan, default: 0] += step.week.rise
        (used.isRead, used.last) = (used.isRead || step.week.isRead, step.to)
        hourly[step.account, default: [:]][hourStart(step.week.to)] = used
    }

    private mutating func count(_ paid: Stretch, of id: String) {
        guard paid.rise > 0 else { return }
        var used = hourly[id]?[hourStart(paid.to)] ?? Used()
        (used.usd, used.isRead) = (used.usd + paid.rise, true)
        hourly[id, default: [:]][hourStart(paid.to)] = used
    }

    /// Paid use is what each reading puts on the month's settled figure, as the month's total counts it.
    private mutating func spend(_ id: String, _ paid: Paid, at: Date) {
        var settled = spent[id] ?? SettledSpend()
        let from = settled.at ?? at
        guard at >= from else { return }
        // The month's amount only grows, so the same one after a gap says nothing was charged in it.
        let isUnbroken = settled.last.map { last in
            paid.currency == last.paid.currency && (at.timeIntervalSince(last.at) <= Self.gap
                || paid.amount == last.paid.amount && billingMonth(of: at) == billingMonth(of: last.at))
        } ?? false
        paidWatched[id, default: WatchedTime()].read(at: at, isUnbroken: isUnbroken)
        let rise = settled.take(paid, at: at)
        spent[id] = settled
        // A second amount at one time joins its stretch, so the gap rule sees it the same.
        let last = self.paid.lastIndex { $0.account == id }
        let same = last.flatMap { self.paid[$0].stretch.to == at ? self.paid.remove(at: $0).stretch : nil }
        self.paid.append((id, Stretch(from: same?.from ?? from, to: at, rise: (same?.rise ?? 0) + rise)))
        let stretch = Stretch(from: same?.from ?? from, to: at, rise: rise)
        count(stretch, of: id)
        if rise > 0, let gap = Gap(stretch, of: id, isPaid: true, since: billingMonth(of: at).start) { gaps.append(gap) }
    }
}
