import Testing
@testable import BurnLogic

@Suite("Rule 5: reset credits")
struct CreditTests {
    private func plan(_ left: Double, ends: Double, _ kind: Room.Credit.Kind, expires: Double, pace: Double = 1) -> CreditPlan {
        CreditPlan(Room(accounts: [.init(left: left, ends: ends, full: 98)],
                        credits: [.init(account: 0, kind: kind, expires: expires)]), pace: pace)
    }

    @Test func anEmptyAccountWithTimeLeftUsesIt() {
        #expect(plan(0, ends: 120, .refill, expires: 300).now == 0)
        #expect(plan(0, ends: 120, .newWeek, expires: 300).now == 0)
    }

    @Test func anAccountWithRoomHoldsIt() {
        #expect(plan(50, ends: 120, .refill, expires: 300).now == nil)
    }

    @Test func aWeekAboutToEndIsLeftToRefillItself() {
        #expect(plan(0, ends: 3, .refill, expires: 300).now == nil)
        #expect(plan(0, ends: 3, .newWeek, expires: 300).now == nil)
    }

    @Test func theLastChanceIsTakenWhenItAddsRoom() {
        #expect(plan(40, ends: 160, .refill, expires: 0).now == 0)
        #expect(plan(97.5, ends: 160, .refill, expires: 0).now == nil)
        // Even when the week would outlast the work: more may come.
        #expect(plan(49, ends: 160, .refill, expires: 0, pace: 0.1).now == 0)
    }

    /// A credit that goes unused while its account still has room leaves the next one to be used when that is empty.
    @Test func oneCreditExpiringLeavesTheNextOneOnItsAccount() {
        let room = Room(accounts: [.init(left: 98, ends: 168, full: 98, tail: 2)],
                        credits: [.init(account: 0, kind: .refill, expires: 5, needsEmpty: true), .init(account: 0, kind: .refill, expires: 300)])
        let used = CreditPlan(room, pace: 2).steps.filter(\.uses)
        #expect(used.first?.credit == 1 && used.first.map { abs($0.at - 49) < 1e-6 } == true)
    }

    /// A day off, then both limits spent within the hour: nothing can be burned now and there is no pace to go by.
    @Test(arguments: [Room.Credit.Kind.refill, .newWeek]) func aLastChanceIsTakenAfterAnIdleDay(kind: Room.Credit.Kind) {
        let account = State.Account(id: "a", week: .init(used: 100, ends: 96), others: [.init(used: 100, ends: 4)])
        let history = History(hours: Array(repeating: 2, count: 24) + Array(repeating: 0, count: 24))
        let decision = Decision(State(accounts: [account], active: "a", credits: [.init(id: "c", account: "a", kind: kind, expires: 0)],
                                      history: history, lastHour: LastHour([])))
        #expect(decision.ideal == 0 && decision.credit == "c")
    }

    @Test func aTieHoldsUnlessWorkWouldStop() {
        // One of two accounts is empty and the other lasts: using it later is just as good.
        let accounts = [Room.Account(left: 0, ends: 150, full: 98), .init(left: 98, ends: 160, full: 98)]
        let credit = Room.Credit(account: 0, kind: .refill, expires: 400)
        #expect(CreditPlan(Room(accounts: accounts, credits: [credit]), pace: 0.3).now == nil)
        #expect(plan(0, ends: 150, .refill, expires: 400, pace: 0.3).now == 0)
    }

    @Test func withoutCreditsOrPaceThereIsNoPlan() {
        #expect(CreditPlan(Room(accounts: [.init(left: 0, ends: 9, full: 98)]), pace: 1).steps.isEmpty)
        #expect(plan(0, ends: 120, .refill, expires: 300, pace: 0).now == nil)
    }

    /// Every pair of moments, 12 hours apart, for up to two credits: the plan does as much work as the best of them.
    /// It asks only when an account is empty or a credit is about to go, which costs a little in the odd pool.
    @Test func noOtherMomentsDoMoreWork() {
        var random = Seeded(5), total = 0.0
        for seed in 0..<10 {
            let room = Room.seeded(&random, accounts: 1...2, credits: 1...2), pace = random.hours(0.4...3)
            let plan = CreditPlan(room, pace: pace)
            func moments(_ credit: Int) -> [Double?] {
                [nil] + stride(from: 0, to: room.credits[credit].expires, by: 12).map { $0 }
            }
            var chosen: [Double?] = room.credits.map { _ in nil }
            for step in plan.steps where step.uses { chosen[step.credit] = step.at }
            let mine = work(room, pace, chosen)
            let others = moments(0).flatMap { first in
                room.credits.count == 1 ? [[first]] : moments(1).map { [first, $0] }
            }
            let share = mine / others.map { work(room, pace, $0) }.max()!
            total += share
            #expect(share > 0.97, "pool \(seed)")
        }
        #expect(total / 10 > 0.998)
    }

    /// Work done when each credit is used at its moment, over the time the plan looks ahead.
    private func work(_ room: Room, _ pace: Double, _ moments: [Double?]) -> Double {
        var play = Play(room), waiting = Array(room.credits.indices)
        let end = room.credits.map(\.expires).max()! + 2 * Room.week
        var total = 0.0
        while play.now < end {
            for credit in waiting {
                guard let moment = moments[credit], moment <= play.now + 1e-9 else { continue }
                play.accounts[room.credits[credit].account].left = 98
                if room.credits[credit].kind == .newWeek { play.accounts[room.credits[credit].account].ends = play.now + Room.week }
                waiting.removeAll { $0 == credit }
            }
            let planned = Set(play.credits.indices.filter { index in
                room.credits.indices.contains { moments[$0] != nil && waiting.contains($0) && room.credits[$0] == play.credits[index] }
            })
            let before = play.work
            play.burn(pace, order: play.order(planned))
            total += (play.work - before) * min(1, (end - play.now) / Room.week)
        }
        return total
    }

    @Test func aBusyPoolIsPlannedInTime() {
        var random = Seeded(6)
        let clock = ContinuousClock()
        for _ in 0..<20 {
            let room = Room.seeded(&random, accounts: 5...5, credits: 10...10)
            #expect(clock.measure { _ = CreditPlan(room, pace: 3) } < .milliseconds(200))
        }
    }
}

@Suite("One decision")
struct DecisionTests {
    @Test func theLevelIsPaceAgainstIdeal() {
        let account = State.Account(id: "a", week: .init(used: 49, ends: 98))
        let decision = Decision(State(accounts: [account], active: "a", history: History(hours: [3]),
                                      lastHour: LastHour.steady(1)))
        #expect(abs(decision.ideal - 0.5) < 1e-9)
        #expect(decision.level == .wayOver)
    }

    /// Past the week's end the credit is planned for the next one, so there is no ideal yet: Burn still uses it now.
    @Test(arguments: [90.0, 240]) func theIdealWeekAheadUsesACreditDueNow(expires: Double) {
        let out = State.Account(id: "a", week: .init(used: 100, ends: 120))
        let decision = Decision(State(accounts: [out], active: "a", credits: [.init(id: "c", account: "a", kind: .refill, expires: expires)],
                                      history: History(hours: Array(repeating: 2, count: 48)), lastHour: LastHour.steady(2)))
        #expect(decision.credit == "c")
        #expect(decision.idealForecast.credits == [.init(credit: "c", at: 0)])
    }

    @Test func withNothingLeftThereIsNoLevel() {
        let out = State.Account(id: "a", week: .init(used: 100, ends: 5))
        let decision = Decision(State(accounts: [out], active: "a", history: History(hours: [3]), lastHour: LastHour([])))
        #expect(decision.level == nil)
        #expect(decision.account == .wait("a", hours: 5))
        #expect(decision.forecast.empty.first == .init(from: 0, to: 5))
        #expect(decision.forecast.refills == [5, 173])
    }

    /// Six weeks of doing what it says, in half hours, against using each credit the moment its account runs out.
    @Test func itGetsMoreFromCreditsThanUsingThemAtOnce() {
        var random = Seeded(8), mine = 0.0, atOnce = 0.0, longest = 0.0
        for _ in 0..<6 {
            let room = Room.seeded(&random, accounts: 1...3, credits: 1...3)
            let planned = follow(room) { room, pace in CreditPlan(room, pace: pace).now }
            let hasty = follow(room) { room, _ in room.credits.firstIndex { room.accounts[$0.account].left <= 0.01 } }
            mine += planned.work
            atOnce += hasty.work
            longest = max(longest, planned.dry)
        }
        #expect(mine > atOnce)
        #expect(longest < 24)
    }

    private func follow(_ room: Room, use: (Room, Double) -> Int?) -> Play {
        var play = Play(room), days: [Double] = []
        while play.now < 1_008 {
            let day = days.suffix(48), now = play.room
            let ideal = IdealPace.ideal(now, fastestHour: 12, fastestDay: 2)
            if let credit = use(now, day.isEmpty ? ideal : max(0.05, day.reduce(0, +) / Double(day.count))) {
                play.use(credit)
                continue
            }
            let before = play.work
            play.burn(ideal, order: play.order(CreditPlan(now, pace: max(ideal, 0.05)).planned))
            days.append((play.work - before) / Play.step)
        }
        return play
    }
}
