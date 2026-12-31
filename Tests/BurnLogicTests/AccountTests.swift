import Testing
@testable import BurnLogic

private func account(_ id: String, _ used: Double?, ends: Double = 100, others: [State.Meter] = [], readable: Bool = true,
                     refuses: Double? = nil, bills: Bool = false) -> State.Account {
    .init(id: id, week: used.map { .init(used: $0, ends: ends) }, others: others, isReadable: readable, refusesFor: refuses,
          bills: bills)
}

private func choice(_ accounts: [State.Account], active: String = "a", credits: [State.Credit] = [], at point: Double = 98,
                    payer: String? = nil, pace: Double = 1) -> AccountChoice {
    Decision(State(accounts: accounts, active: active, credits: credits, switchPoint: point, payer: payer,
                   history: History(hours: Array(repeating: pace, count: 48)), lastHour: LastHour([]))).account
}

@Suite("Rules 1 and 7: which account")
struct AccountTests {
    @Test func theWeekThatEndsSoonestGoesFirst() {
        #expect(choice([account("a", 10, ends: 90), account("b", 80, ends: 20), account("c", 0, ends: 160)]) == .use("b"))
    }

    @Test func aTieStaysWhereItIs() {
        #expect(choice([account("a", 10), account("b", 10)], active: "b") == .use("b"))
    }

    @Test(arguments: [(97.9, 98.0, "a"), (98, 98, "b"), (98.9, 99, "a"), (95, 95, "b")])
    func anAccountCountsAsEmptyAtTheSwitchPoint(used: Double, point: Double, expected: String) {
        #expect(choice([account("a", used, ends: 10), account("b", 0)], at: point) == .use(expected))
    }

    @Test func itNeedsRoomInEveryLimit() {
        let full = account("a", 10, ends: 10, others: [.init(used: 98, ends: 2)])
        #expect(choice([full, account("b", 50)]) == .use("b"))
    }

    @Test func itNeverMovesToAnAccountItCannotRead() {
        #expect(choice([account("a", 98), account("b", 0, ends: 5, readable: false), account("c", 0)]) == .use("c"))
        #expect(choice([account("a", 98), account("b", nil, ends: 5), account("c", 0)]) == .use("c"))
    }

    @Test func itStaysOnOneItCannotReadUntilThatRefusesWork() {
        #expect(choice([account("a", 100, readable: false), account("b", 0)]) == .use("a"))
        #expect(choice([account("a", nil), account("b", 0)]) == .use("a"))
        #expect(choice([account("a", 50, readable: false, refuses: 3), account("b", 0)]) == .use("b"))
    }

    @Test func oneThatRefusesWorkIsSkipped() {
        #expect(choice([account("a", 10, ends: 5, refuses: 2), account("b", 50)]) == .use("b"))
    }

    /// Even one with the most room: until it takes work again it can't stand in for a credit about to expire.
    @Test func oneThatRefusesWorkIsNoReasonToPay() {
        let pool = [account("a", 20, refuses: 3), account("b", 100, ends: 120, bills: true), account("c", 100, ends: 120)]
        let decision = Decision(State(accounts: pool, active: "c",
                                      credits: [.init(id: "credit", account: "c", kind: .refill, expires: 2)], payer: "b",
                                      history: History(hours: Array(repeating: 1, count: 48)), lastHour: LastHour([])))
        #expect(decision.credit == "credit")
    }

    @Test func theWaitEndsWhenLastPointsReturn() {
        #expect(choice([account("a", 98, ends: 120, refuses: 3)]) == .wait("a", hours: 3))
        #expect(choice([account("a", 98, ends: 120, refuses: 3, bills: true)]) == .wait("a", hours: 120))
    }

    @Test func thenLastPointsThenPayThenWait() {
        let nearlyOut = [account("a", 98.5, ends: 60), account("b", 99, ends: 30)]
        let out = [account("a", 100, ends: 60, bills: true), account("b", 100, ends: 30)]
        #expect(choice(nearlyOut) == .lastPoints("b"))
        #expect(choice(out, active: "b", payer: "a") == .pay("a"))
        #expect(choice(out) == .wait("b", hours: 30))
    }

    /// Two points past the switch point, at one point an hour: the chart burns them before it says empty, unless
    /// work there would be charged for.
    @Test func theChartBurnsLastPointsBeforeItIsEmpty() {
        func empty(bills: Bool) -> Double? {
            let state = State(accounts: [account("a", 98, ends: 50, bills: bills)], active: "a", credits: [], switchPoint: 98,
                              payer: nil, history: History(hours: Array(repeating: 1, count: 48)), lastHour: LastHour([]))
            return Decision(state).forecast.empty.first?.from
        }
        #expect(empty(bills: false) == 2)
        #expect(empty(bills: true) == 0)
    }

    @Test func workPastThePlanIsNeverChargedWithoutLeave() {
        let bills = account("a", 98.5, ends: 5, bills: true), out = account("b", 100, ends: 30)
        #expect(choice([bills, out]) == .wait("b", hours: 5))
        #expect(choice([bills, account("b", 100, ends: 30, bills: true)], payer: "b") == .pay("b"))
        // A payer that can't be charged is a place to wait: staying on "a" would be charged for.
        #expect(choice([bills, out], payer: "b") == .wait("b", hours: 5))
        #expect(choice([bills, out], payer: "a") == .lastPoints("a"))
        // Nowhere else to wait.
        #expect(choice([bills]) == .wait("a", hours: 5))
    }

    @Test func aPayerThatRefusesOrCannotBeReadIsNotPaidOn() {
        let out = account("b", 100, ends: 30)
        #expect(choice([out, account("a", 100, ends: 5, refuses: 5, bills: true)], active: "b", payer: "a") == .wait("b", hours: 5))
        #expect(choice([out, account("a", 100, ends: 5, readable: false, bills: true)], active: "b", payer: "a")
            == .wait("b", hours: 30))
    }

    @Test func aPayerThatCannotBeChargedIsNotPaidOn() {
        let out = account("b", 100, ends: 30)
        for active in ["a", "b"] {
            #expect(choice([out, account("a", 100, ends: 5)], active: active, payer: "a") == .wait("a", hours: 5))
        }
    }

    @Test func emptyTimeIsPaidOnlyWhileThePayerTakesWork() {
        func pays(_ payer: State.Account, _ other: State.Account = account("a", 50)) -> Bool {
            Decision(State(accounts: [other, payer], active: "a", payer: "b", history: History(hours: []),
                           lastHour: LastHour([]))).forecast.empty.allSatisfy { $0.paid != nil }
        }
        #expect(pays(account("b", 100, bills: true)))
        #expect(!pays(account("b", 100, refuses: 1, bills: true)))
        #expect(!pays(account("b", 100)))
        #expect(!pays(account("b", 100, bills: true), account("a", 20, readable: false, refuses: 0)))
    }

    @Test func paidUseNeverStartsWhileAnUnreadAccountMayHaveRoom() {
        let out = account("c", 100, ends: 30), payer = account("b", 100, ends: 90, bills: true)
        func pays(_ unread: State.Account, active: String = "c") -> AccountChoice {
            choice([unread, payer, out], active: active, payer: "b")
        }
        #expect(pays(account("a", 20, readable: false)) == .wait("c", hours: 30))
        #expect(pays(account("a", nil, readable: false)) == .wait("c", hours: 30))
        // Known to be out, or turned away for good: neither holds paid use back.
        #expect(pays(account("a", 100, readable: false)) == .pay("b"))
        #expect(pays(account("a", 20, readable: false, refuses: .infinity)) == .pay("b"))
        // Its last points are room too, unless they would be charged for.
        #expect(pays(account("a", 98.5, readable: false)) == .wait("c", hours: 30))
        #expect(pays(account("a", 98.5, readable: false, bills: true)) == .pay("b"))
        // Already there: Burn has nowhere it can read to move to.
        #expect(pays(account("a", 20, readable: false), active: "b") == .pay("b"))
    }

    @Test func itWaitsWhereNothingIsCharged() {
        let a = account("a", 100, ends: 5, bills: true), b = account("b", 100, ends: 30, bills: true)
        #expect(choice([a, b], active: "b") == .wait("b", hours: 5))
        #expect(choice([a, b, account("c", 100, ends: 60)], active: "b") == .wait("c", hours: 5))
        #expect(choice([account("a", 100, refuses: .infinity)]) == .unknown)
        // Waiting on the payer would be paying: paid use is held back here for the unread account.
        let unread = account("u", 20, readable: false), payer = account("p", 100, ends: 5, bills: true)
        #expect(choice([unread, payer, account("c", 100, ends: 30)], active: "c", payer: "p") == .wait("c", hours: 5))
        // Turned away where it is, and the only other one would be charged for: it stays.
        #expect(choice([a, account("b", 20, refuses: .infinity)], active: "b") == .wait("b", hours: 5))
    }

    @Test func roomReturnsWhenEveryLimitInTheWayHasReset() {
        let short = State.Meter(used: 100, ends: 3)
        #expect(choice([account("a", 100, ends: 50, others: [short]), account("b", 40, ends: 90, others: [short])])
            == .wait("b", hours: 3))
        #expect(choice([account("a", 40, refuses: 7)]) == .wait("a", hours: 7))
    }

    @Test func nothingReadIsUnknown() {
        #expect(choice([]) == .unknown)
        #expect(choice([account("a", nil)], active: "b") == .unknown)
    }

    /// "No other order can do more": every order of three accounts, changed every 12 hours for two and a half days.
    @Test func noOtherOrderDoesMoreWork() {
        var random = Seeded(1)
        for _ in 0..<5 {
            let start = Play(Room(accounts: (0..<3).map { _ in
                .init(left: random.hours(0...40), ends: (random.hours(1...72) * 2).rounded() / 2, full: 98)
            }))
            let pace = random.hours(0.5...4)
            var mine = start
            for _ in 0..<120 { mine.burn(pace, order: burns(mine)) }
            #expect(mine.work >= most(start, pace, blocks: 5) - 1e-6)
        }
    }

    /// The order `Decision` works through the accounts within one step: its choice, then its choice without that one.
    private func burns(_ play: Play) -> [Int] {
        var left = play.accounts.enumerated().map {
            account("\($0)", 98 - $1.left, ends: $1.ends - play.now)
        }
        var order: [Int] = []
        while !left.isEmpty, case .use(let id) = choice(left, active: "") {
            order.append(Int(id)!)
            left.removeAll { $0.id == id }
        }
        return order
    }

    private func most(_ play: Play, _ pace: Double, blocks: Int) -> Double {
        guard blocks > 0 else { return play.work }
        return [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]].map { order in
            var next = play
            for _ in 0..<24 { next.burn(pace, order: order) }
            return most(next, pace, blocks: blocks - 1)
        }.max()!
    }
}

@Suite("Rule 5 changes rule 1")
struct PlannedCreditTests {
    private let accounts = [account("a", 40, ends: 100), account("b", 40, ends: 50)]

    @Test func anAccountEndsWithItsPlannedCredit() {
        let credit = State.Credit(id: "c", account: "a", kind: .refill, expires: 40)
        #expect(choice(accounts, active: "b", credits: [credit], pace: 3) == .use("a"))
    }

    @Test func oneBurnWillNotUseChangesNothing() {
        // Too slow to empty anything: at its expiry the account is as full as the credit would make it.
        let credit = State.Credit(id: "c", account: "a", kind: .refill, expires: 40)
        let full = [account("a", 0, ends: 100), account("b", 40, ends: 50)]
        #expect(choice(full, active: "b", credits: [credit], pace: 0.01) == .use("b"))
    }

    @Test func aCreditForAFullAccountWaitsForItsLastPoints() {
        func decide(_ used: Double, bills: Bool = false) -> Decision {
            Decision(State(accounts: [account("a", used, bills: bills)], active: "a",
                           credits: [.init(id: "c", account: "a", kind: .refill, expires: 200, needsFull: true)],
                           history: History(hours: Array(repeating: 1, count: 48)), lastHour: LastHour([])))
        }
        #expect(decide(98.5).credit == nil)
        #expect(decide(98.5).account == .lastPoints("a"))
        #expect(decide(100).credit == "c")
        #expect(decide(98.5, bills: true).account == .wait("a", hours: 100))
    }

    private func decide(_ accounts: [State.Account], active: String, full: [(String, Double)], refill: [(String, Double)] = [],
                        payer: String? = nil) -> Decision {
        Decision(State(accounts: accounts, active: active, credits: full.map {
            .init(id: "full-\($0)", account: $0, kind: .refill, expires: $1, needsFull: true)
        } + refill.map { .init(id: "any-\($0)", account: $0, kind: .refill, expires: $1) }, payer: payer,
        history: History(hours: Array(repeating: 1, count: 48)), lastHour: LastHour([])))
    }

    @Test func aCreditItCannotReachYetIsLeftOut() {
        // Its five-hour limit is full, or it refuses work: there are no last points to finish.
        let b = account("b", 90, ends: 160)
        for a in [account("a", 98, ends: 120, others: [.init(used: 100, ends: 2)], bills: true),
                  account("a", 98, ends: 120, refuses: 3, bills: true), account("a", 98, ends: 120, readable: false, bills: true)] {
            let decision = decide([a, b], active: "b", full: [("a", 24)], payer: "a")
            #expect(decision.credit == nil)
            #expect(decision.account == .use("b"))
            #expect(decision.forecast.credits.isEmpty)
        }
    }

    @Test func theForecastLeavesLastPointsItCannotReach() {
        func emptyFrom(_ a: State.Account) -> Double? {
            decide([a, account("b", 100, ends: 30)], active: "b", full: []).forecast.empty.first?.from
        }
        #expect(emptyFrom(account("a", 98, ends: 50))! > 1)
        #expect(emptyFrom(account("a", 98, ends: 50, readable: false)) == 0)
        // One that refuses for four hours has them from then on; one that refuses until its week ends never does.
        let empty = decide([account("a", 98, ends: 50, refuses: 4), account("b", 100, ends: 30)], active: "b", full: [])
            .forecast.empty.map { [$0.from, $0.to] }
        #expect(empty == [[0, 4], [6, 30]])
        #expect(decide([account("a", 98, ends: 50, refuses: 50), account("b", 100, ends: 60)], active: "b", full: [])
            .forecast.empty.first == .init(from: 0, to: 50))
    }

    /// One account out until hour 100, then 100 points at 1 an hour: empty again from 200 to 268.
    @Test func paidUseStopsAtTheProvidersLimitAndStartsAgainWithTheMonth() {
        func empty(limit: Room.Month?, bills: Bool = true, needsTopUp: Bool = false, used: Double = 100,
                   days: Int = 2) -> [Forecast.Span] {
            Decision(State(accounts: [account("a", used, bills: bills)], active: "a", switchPoint: 100, payer: "a", limit: limit,
                           needsTopUp: needsTopUp,
                           history: History(hours: Array(repeating: 1, count: 24 * days)), lastHour: LastHour([]))).forecast.empty
        }
        func span(_ from: Double, _ to: Double, paid: Bool = false) -> Forecast.Span {
            .init(from: from, to: to, paid: paid ? to - from : nil)
        }
        func isClose(_ shown: [Forecast.Span], _ expected: [Forecast.Span]) -> Bool {
            shown.count == expected.count && zip(shown, expected).allSatisfy {
                abs($0.from - $1.from) < 0.001 && abs($0.to - $1.to) < 0.001 && ($0.paid == nil) == ($1.paid == nil)
                    && abs(($0.paid ?? 0) - ($1.paid ?? 0)) < 0.001
            }
        }
        let paid = [span(0, 100, paid: true), span(200, 268, paid: true)]
        #expect(isClose(empty(limit: nil), paid))
        #expect(isClose(empty(limit: .init(left: 500, ends: 400, monthly: 500)), paid))
        // Part of a block is paid, then out; the next is out until the month turns inside it.
        #expect(isClose(empty(limit: .init(left: 40, ends: 230, monthly: 500)),
                        [span(0, 40, paid: true), span(40, 100), span(200, 230), span(230, 268, paid: true)]))
        // The month turns while a plan works, and once inside a paid block.
        #expect(isClose(empty(limit: .init(left: 40, ends: 150, monthly: 20)),
                        [span(0, 40, paid: true), span(40, 100), span(200, 220, paid: true), span(220, 268)]))
        #expect(isClose(empty(limit: .init(left: 80, ends: 60, monthly: 500)), paid))
        // Reached now, the account no longer bills until the month turns.
        #expect(isClose(empty(limit: .init(left: 0, ends: 70, monthly: 500), bills: false),
                        [span(0, 70), span(70, 100, paid: true), span(200, 268, paid: true)]))
        #expect(isClose(empty(limit: .init(left: 0, ends: 70, monthly: 0), bills: false), [span(0, 100), span(200, 268)]))
        // Off at the provider: nothing is paid.
        #expect(isClose(empty(limit: nil, bills: false), [span(0, 100), span(200, 268)]))
        // Out of prepaid credit, a block under way is out until a plan refills. A top-up can come before the next, which
        // is paid up to the limit.
        #expect(isClose(empty(limit: .init(left: 500, ends: 400, monthly: 500), bills: false, needsTopUp: true),
                        [span(0, 100), span(200, 268, paid: true)]))
        #expect(isClose(empty(limit: .init(left: 500, ends: 70, monthly: 500), bills: false, needsTopUp: true),
                        [span(0, 100), span(200, 268, paid: true)]))
        #expect(isClose(empty(limit: .init(left: 40, ends: 400, monthly: 500), bills: false, needsTopUp: true, used: 50),
                        [span(50, 90, paid: true), span(90, 100), span(200, 268)]))
        #expect(isClose(empty(limit: nil, bills: false, needsTopUp: true, used: 50),
                        [span(50, 100, paid: true), span(200, 268, paid: true)]))
        // With no day to go by, when the limit is reached is a guess.
        #expect(empty(limit: .init(left: 1, ends: 400, monthly: 1), days: 0).allSatisfy { $0.paid != nil })
    }

    /// The month turns at hour 70, before any plan refills at 100: work goes on then, unless the payer still refuses it.
    @Test(arguments: [(nil, 500.0, 70.0), (20, 500, 70), (90, 500, 90), (.infinity, 500, 100), (nil, 0, 100)])
    func workGoesOnWhenThePaidLimitStartsAgain(refuses: Double?, monthly: Double, back: Double) {
        let decision = Decision(State(accounts: [account("a", 100), account("b", 100, ends: 160, refuses: refuses)], active: "a",
                                      switchPoint: 100, payer: "b", limit: .init(left: 0, ends: 70, monthly: monthly),
                                      history: History(hours: Array(repeating: 1, count: 48)), lastHour: LastHour([])))
        #expect(decision.resumes == back)
        #expect(abs(decision.forecast.empty[0].to - back) < 0.001 && decision.forecast.empty[0].paid == nil)
        #expect((decision.forecast.empty.first { $0.paid != nil }?.from ?? 100) >= back - 0.001)
    }

    /// Out of credit, nothing but a refill brings work back by itself, not even a new month.
    @Test(arguments: [nil, Room.Month(left: 500, ends: 70, monthly: 500), .init(left: 0, ends: 70, monthly: 500)])
    func aTopUpIsNeverCountedOnForWorkThatWaits(limit: Room.Month?) {
        let decision = Decision(State(accounts: [account("a", 100)], active: "a", switchPoint: 100, payer: "a", limit: limit,
                                      needsTopUp: true, history: History(hours: Array(repeating: 1, count: 48)),
                                      lastHour: LastHour([])))
        #expect(decision.account == .wait("a", hours: 100) && decision.resumes == 100)
        #expect(decision.forecast.empty.first == .init(from: 0, to: 100))
    }

    /// The two weeks looked ahead at close at hour 336: room that is back by then is, and later room isn't.
    @Test(arguments: [(168.0, nil, 336.0), (169, nil, .infinity), (150, 336, 336), (150, 337, .infinity)])
    func roomThatReturnsAsTheForecastClosesIsBack(ends: Double, other: Double?, back: Double) {
        let others = other.map { [State.Meter(used: 100, ends: $0)] } ?? []
        #expect(decide([account("a", others.isEmpty ? 0 : 100, ends: ends, others: others)], active: "a", full: []).forecast.empty.last?.to == back)
    }

    @Test func aCreditNeverPullsWorkOffAnAccountItCannotRead() {
        let decision = decide([account("a", 98, ends: 120), account("b", 90, ends: 160, readable: false)], active: "b",
                              full: [("a", 24)])
        #expect(decision.account == .use("b"))
        #expect(decision.forecast.credits.isEmpty)
    }

    @Test func aCreditOnAnAccountItCannotReadIsNeverUsed() {
        for readable in [true, false] {
            let decision = Decision(State(accounts: [account("a", 100), account("b", 100, readable: readable)], active: "a",
                                          credits: [.init(id: "credit", account: "b", kind: .refill, expires: 2)],
                                          history: History(hours: Array(repeating: 1, count: 48)), lastHour: LastHour([])))
            #expect(decision.credit == (readable ? "credit" : nil))
        }
    }

    @Test func aCreditItMayNeverReachDoesNotHideOneItCanUse() {
        let accounts = [account("a", 98, ends: 120, bills: true), account("b", 100, ends: 160, bills: true)]
        #expect(decide(accounts, active: "b", full: [("a", 24)], refill: [("b", 48)], payer: "b").credit == "any-b")
    }

    @Test func aCreditForAFullAccountIsNeverPlannedWhileItHasRoom() {
        #expect(decide([account("a", 50)], active: "a", full: [("a", 0)]).forecast.credits.isEmpty)
        #expect(decide([account("a", 50)], active: "a", full: [("a", 0)]).account == .use("a"))
    }

    @Test func afterADayOffItStillUsesACreditBeforePaying() {
        let decision = Decision(State(
            accounts: [account("a", 100, ends: 120), account("b", 100, ends: 160, bills: true)], active: "b",
            credits: [.init(id: "c", account: "a", kind: .refill, expires: 24)], payer: "b",
            history: History(hours: Array(repeating: 3, count: 24) + Array(repeating: 0, count: 24)), lastHour: LastHour([])
        ))
        #expect(decision.credit == "c")
        #expect(decision.forecast.credits == [.init(credit: "c", at: 0)])
    }
}
