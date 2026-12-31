/// Rule 3: the steadiest pace that uses everything the plans give and never runs out.
///
/// Two lines over time: the most that could have been burned by then, and the least that must be, so no plan room is
/// lost. The ideal is the first slope of the string pulled tight between them (Yao, Demers and Shenker, 1995).
enum IdealPace {
    /// Room that can be burned from `opens` until `closes`.
    private struct Block {
        let opens: Double
        let closes: Double
        let points: Double
    }

    private struct Planned {
        let credit: Room.Credit
        let use: Double
        let over: Double
    }

    /// `fastestHour` and `fastestDay` are the owner's own records, in points per hour; nil until Burn has seen one.
    static func ideal(_ room: Room, fastestHour: Double?, fastestDay: Double?) -> Double {
        guard let fastestHour, !room.accounts.isEmpty else { return room.refillPace }
        let string = slope(room, limit: fastestHour)
        guard let fastestDay else { return min(fastestHour, string) }
        let pace = min(fastestDay, untilOpen(room))
        guard pace > string, wantsNewWeek(room, pace: pace) else { return min(fastestHour, string) }
        return min(fastestHour, pace)
    }

    /// The fastest pace that never runs dry before the last blocked account opens.
    private static func untilOpen(_ room: Room) -> Double {
        let last = room.accounts.reduce(0) { max($0, $1.opens) }
        let moments = room.accounts.flatMap { [$0.opens, $0.ends] }.filter { $0 > Room.dust && $0 <= last }
        return moments.map { moment in
            let open = room.accounts.indices.filter { room.accounts[$0].opens < moment - Room.dust }
            let refills = open.filter { room.accounts[$0].ends < moment - Room.dust }
                + room.credits.map(\.account).filter(open.contains)
            return (open.reduce(0) { $0 + room.accounts[$1].left } + refills.reduce(0) { $0 + room.accounts[$1].full }) / moment
        }.min() ?? .infinity
    }

    /// Would emptying an account this fast lead rule 5 to use a credit that starts a new week? Then speed itself adds
    /// room, because what is left of the old week is gained.
    private static func wantsNewWeek(_ room: Room, pace: Double) -> Bool {
        guard room.credits.contains(where: { $0.kind == .newWeek }) else { return false }
        return CreditPlan(room, pace: pace).steps.contains {
            let credit = room.credits[$0.credit]
            return $0.uses && $0.wasEmpty && credit.kind == .newWeek && $0.at < room.accounts[credit.account].ends
        }
    }

    private static func slope(_ room: Room, limit: Double) -> Double {
        let credits = room.credits.map { planned($0, room.accounts[$0.account], limit) }
        let ends = room.accounts.map(\.ends) + credits.map(\.over) + [room.target?.ends ?? 0]
        let last = ends.max()!
        let plan = room.accounts.indices.flatMap { index in
            blocks(room.accounts[index], credits.filter { $0.credit.account == index }, until: last + Room.week, limit)
        }

        // Where the string ends: the most that can be burned by `last` and still live on refills alone after it.
        var goal = (plan.map(\.opens).filter { $0 > last + Room.dust && $0 < last + Room.week } + [last + Room.week])
            .map { moment in
                plan.reduce(0) { $1.opens < moment - Room.dust ? $0 + $1.points : $0 } - room.refillPace * (moment - last)
            }.min()!
        let mine = plan.filter { $0.opens <= last }
        var paid: [Block] = []
        if let target = room.target {
            paid.append(Block(opens: 0, closes: target.ends, points: min(target.left, limit * target.ends)))
            for start in stride(from: target.ends, to: last - Room.dust, by: Room.Month.length) {
                paid.append(Block(opens: start, closes: start + Room.Month.length, points: target.monthly))
            }
            goal += paid.reduce(0) { $0 + $1.points * min(1, (last - $1.opens) / ($1.closes - $1.opens)) }
        }

        var low = 0.0, high = Double.infinity
        let moments = Set((mine + paid).flatMap { [$0.opens, $0.closes] }.filter { $0 > Room.dust && $0 < last } + [last])
        for moment in moments.sorted() {
            // Only plan room can be lost. An unspent target costs nothing.
            var must = mine.reduce(0) { $1.closes <= moment + Room.dust ? $0 + $1.points : $0 } / moment
            var may = (mine + paid).reduce(0) { $1.opens < moment - Room.dust ? $0 + $1.points : $0 } / moment
            if moment == last {
                may = min(may, max(must, goal / last))
                must = may
            }
            if must > high { return high }
            if may < low { return low }
            low = max(low, must)
            high = min(high, may)
        }
        return low
    }

    /// A credit's last moment to do the most good, and when the room it adds is gone.
    private static func planned(_ credit: Room.Credit, _ account: Room.Account, _ limit: Double) -> Planned {
        guard credit.kind == .refill else { return Planned(credit: credit, use: credit.expires, over: credit.expires) }
        let weeks = max(0, ((credit.expires - account.ends) / Room.week).rounded(.up))
        let over = account.ends + weeks * Room.week
        let opened = over - Room.week
        // Too little of that week left to burn it all again: it does more at the end of the week before.
        let whole = account.full + (credit.needsEmpty ? account.fullTail : 0)
        guard weeks > 0, limit * (credit.expires - opened) < whole else {
            return Planned(credit: credit, use: credit.expires, over: over)
        }
        return Planned(credit: credit, use: opened, over: opened)
    }

    /// One account's weeks, each cut in two by a credit used in it.
    private static func blocks(_ account: Room.Account, _ credits: [Planned], until end: Double,
                               _ limit: Double) -> [Block] {
        var blocks: [Block] = [], waiting = credits.sorted { $0.use < $1.use }[...]
        // `filled`: the soonest its room could last have been put back.
        var opens = account.opens, closes = account.ends, filled = account.opens
        var (left, tail) = (account.left, account.tail)
        while opens <= end {
            while let next = waiting.first, next.use <= closes + Room.dust {
                waiting.removeFirst()
                if next.credit.needsEmpty, left + tail > limit * (next.use - filled) + Room.dust { continue }
                blocks.append(Block(opens: opens, closes: next.use,
                                    points: min(left, limit * max(0, next.use - opens))))
                filled = min(next.use, filled + left / limit)
                (left, tail) = (account.full, account.fullTail)
                if next.credit.kind == .newWeek { closes = next.use + Room.week }
            }
            blocks.append(Block(opens: opens, closes: closes, points: min(left, limit * max(0, closes - opens))))
            opens = max(closes, account.opens)
            filled = opens
            (left, tail) = (account.full, account.fullTail)
            closes += Room.week
        }
        return blocks
    }
}
