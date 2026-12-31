/// Burns the room at a steady pace, always from the account whose room dies soonest, and the last points once no
/// account has room under the switch point (rule 7). It stops at every moment a credit could be used: when its account runs empty, and when
/// the credit is about to expire.
struct Walk {
    /// Burning from one moment to the next that changes anything.
    struct Stretch {
        let from: Double
        let to: Double
        /// Nil when there was nothing left to burn.
        let account: Int?
        /// A new week began at the end of it.
        let refilled: Bool
        /// Points that died unburned when it did.
        let lost: Double
        /// Points in all accounts together at the end of it, before that week began.
        let left: Double
    }

    struct Question {
        /// Index into `room.credits`.
        let credit: Int
        /// The credit is about to expire.
        let isLast: Bool
    }

    let room: Room
    /// Credits Burn plans to use: their account then counts as ending when the credit does (rule 1).
    let planned: Set<Int>
    private(set) var now = 0.0
    private(set) var accounts: [Room.Account]
    /// The month's paid use still to come, by the time it ends. It takes every point burned past the plans.
    private var target: Room.Month?
    private var held: [Int]
    /// Accounts whose credit question was answered "hold": not asked again until they refill.
    private var passed: [Bool]

    init(_ room: Room, planned: Set<Int>) {
        self.room = room
        self.planned = planned
        accounts = room.accounts
        target = room.target
        held = Array(room.credits.indices)
        passed = Array(repeating: false, count: room.accounts.count)
    }

    /// Some account has room to burn now, the last points past the switch point too.
    var hasRoom: Bool { burning != nil }

    /// No account has room under the switch point now.
    var isIdle: Bool { accounts.indices.allSatisfy { !takesWork($0) } }

    /// Points in all accounts together now.
    var left: Double { accounts.reduce(0) { $0 + $1.left + $1.tail } }

    /// Everything still to burn from this moment on. Its credits are the ones held, in their order.
    var ahead: Room {
        Room(accounts: accounts.map { account in
            Room.Account(left: account.left, ends: account.ends - now, full: account.full, opens: max(0, account.opens - now),
                         lastOpens: max(0, account.lastOpens - now), tail: account.tail, fullTail: account.fullTail,
                         tailOpens: max(0, account.tailOpens - now))
        }, credits: held.map { index in
            let credit = room.credits[index]
            return Room.Credit(account: credit.account, kind: credit.kind, expires: credit.expires - now, needsEmpty: credit.needsEmpty)
        }, target: target.map { Room.Month(left: $0.left, ends: $0.ends - now, monthly: $0.monthly) })
    }

    /// Would the best mix from here use the credit asked about?
    func isBest(_ question: Question, at pace: Double) -> Bool {
        CreditPlan(ahead, pace: pace).now.map { held[$0] } == question.credit
    }

    /// The credit to decide on before going any further.
    var question: Question? {
        var soonest: Int?
        for credit in held where isLast(credit) || (accounts[account(credit)].isEmpty && !passed[account(credit)]) {
            if soonest.map({ room.credits[credit].expires < room.credits[$0].expires }) ?? true { soonest = credit }
        }
        return soonest.map { Question(credit: $0, isLast: isLast($0)) }
    }

    /// Burns until something changes. Nil at `end`, or while a question waits for its answer.
    mutating func step(at pace: Double, until end: Double) -> Stretch? {
        guard now < end - Room.dust, question == nil else { return nil }
        let from = now
        var next = end
        for index in accounts.indices {
            next = min(next, accounts[index].ends)
            for opens in [accounts[index].opens, accounts[index].lastOpens, accounts[index].tailOpens] where opens > now + Room.dust {
                next = min(next, opens)
            }
        }
        for credit in held { next = min(next, room.credits[credit].expires) }
        if let target { next = min(next, target.ends) }
        let burning = burning
        // A shorter limit past the switch point can stop an account that still has most of its week: that goes first.
        let meter = burning.map { accounts[$0].isEmpty } ?? true ? \Room.Account.tail : \.left
        if let burning { next = min(next, now + accounts[burning][keyPath: meter] / pace) }
        now = max(next, now + Room.dust)
        let burned = pace * (now - from)
        if let burning { accounts[burning][keyPath: meter] = max(0, accounts[burning][keyPath: meter] - burned) }
        if burning == nil { target?.left -= burned }
        target?.renew(at: now)
        let left = left
        var refilled = false, lost = 0.0
        for index in accounts.indices {
            let unburned = accounts[index].left + accounts[index].tail
            guard accounts[index].refill(at: now) else { continue }
            passed[index] = false
            refilled = true
            lost += unburned
        }
        return Stretch(from: from, to: now, account: burning, refilled: refilled, lost: lost, left: left)
    }

    mutating func answer(_ question: Question, use: Bool) {
        let credit = room.credits[question.credit]
        if use {
            accounts[credit.account].fill()
            if credit.kind == .newWeek { accounts[credit.account].ends = now + Room.week }
            passed[credit.account] = false
        } else if accounts[credit.account].isEmpty {
            passed[credit.account] = true
        }
        if use || question.isLast { held.removeAll { $0 == question.credit } }
    }

    /// What using this credit now would add. Nothing while it wouldn't work.
    func gain(_ credit: Int) -> Double {
        let owner = accounts[account(credit)]
        return room.credits[credit].needsEmpty && !owner.isEmpty ? 0 : owner.full - owner.left
    }

    /// When an account's room is gone: its week's end, or a planned credit's expiry if that is sooner.
    func dies(_ index: Int) -> Double {
        var end = accounts[index].ends
        for credit in held where planned.contains(credit) && account(credit) == index {
            end = min(end, room.credits[credit].expires)
        }
        return end
    }

    private var burning: Int? { soonest(takesWork) ?? soonest(finishes) }
    private func soonest(_ burns: (Int) -> Bool) -> Int? {
        accounts.indices.filter(burns).min { dies($0) < dies($1) }
    }

    private func takesWork(_ index: Int) -> Bool { !accounts[index].isEmpty && accounts[index].opens <= now + Room.dust }
    private func finishes(_ index: Int) -> Bool {
        let account = accounts[index]
        return max(account.tailOpens, account.lastOpens) <= now + Room.dust && account.left + account.tail > Room.dust
    }
    private func account(_ credit: Int) -> Int { room.credits[credit].account }
    private func isLast(_ credit: Int) -> Bool { room.credits[credit].expires <= now + Room.dust }
}
