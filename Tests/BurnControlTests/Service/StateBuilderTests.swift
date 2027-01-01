// How StateBuilder fills a State from polls, stored samples and settings: each rule at its edge.
@testable import BurnAccounts
@testable import BurnControl
@testable import BurnCore
import BurnLogic
import Foundation
import Testing

private let start = Date(timeIntervalSince1970: 1_800_000_000)

private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

private func week(_ used: Double, ends: TimeInterval = 3 * 86_400) -> Window {
    Window(name: Window.week, minutes: 10_080, used: used, ends: at(ends))
}

private func five(_ used: Double, ends: TimeInterval = 9_000) -> Window {
    Window(name: Window.fiveHour, minutes: 300, used: used, ends: at(ends))
}

private func reading(_ account: String, _ windows: [Window], at time: TimeInterval = 0, login: Login = .ok,
                     bills: Bool? = false, spend: Double? = nil, paid: Paid? = nil, refusal: Refusal? = nil,
                     credits: [CreditFact]? = nil, plan: String? = nil, limit: Double? = nil) -> Reading {
    Reading(account: account, email: "\(account)@example.com", at: at(time), windows: windows, login: login, bills: bills,
            paid: paid ?? spend.map(Paid.init(usd:)), limit: limit, refusal: refusal, credits: credits, plan: plan)
}

private func poll(_ readings: [Reading], active: String? = "a", at time: TimeInterval = 0) -> Poll {
    Poll(at: at(time), readings: readings, active: active)
}

private func sample(_ account: String = "a", at time: TimeInterval, week: Double, five: Double? = nil,
                    stale: Bool = false, plan: String? = nil) -> Sample {
    Sample(at: at(time), tool: .claude, account: account, weekPct: week,
           weekResetsAt: at(3 * 86_400), fiveHourPct: five, stale: stale, plan: plan)
}

private func state(of builder: StateBuilder, config: BurnConfiguration = configuration(), work: [WorkHour] = [],
                   now: TimeInterval) -> State {
    builder.state(config: config, monthSpend: nil, work: work, unfinished: false, now: at(now))
}

extension LoggedWork {
    /// With every log read for these hours.
    init(hours: [WorkHour], read: Range<Date>, isShared: Bool = false) {
        let read = Set(stride(from: read.lowerBound, to: read.upperBound, by: 3_600))
        self.init(hours: hours, read: [.claude: read, .codex: read], isShared: isShared)
    }
}

/// These hours of work, with every log read from the first readings to an hour after the last of them.
private func logged(_ hours: [WorkHour]) -> LoggedWork {
    LoggedWork(hours: hours, read: start..<(hours.map(\.hour).max() ?? start) + 3_600)
}

private extension StateBuilder {
    func worth(of account: String, work: LoggedWork?) -> Worth? {
        seen[account] == nil ? nil : history.worth(plan: plans[account], work: work, enrolled: Array(seen.keys))
    }
    func worth(of account: String, work: [WorkHour]) -> Worth? { worth(of: account, work: logged(work)) }
    func isUsedElsewhere(_ account: String, work: LoggedWork?) -> Bool { history.isUsedElsewhere(plan: plans[account], work: work) }

    func state(config: BurnConfiguration, monthSpend: Double?, work: [WorkHour], unfinished: Bool, now: Date) -> State {
        state(config: config, monthSpend: monthSpend, work: logged(work), unfinished: unfinished, now: now)
    }
}

/// Prices a plan at the plain average from its second hour on, or from `hours`, so a test can tell which hours count.
func quick(_ tool: Tool, from hours: Int = 2) -> StateBuilder {
    StateBuilder(tool: tool) { ticks in
        let average = ticks.reduce(0) { $0 + $1.price } / ticks.reduce(0) { $0 + $1.points }
        return ticks.count < hours ? nil : Worth(Array(repeating: .init(points: 5, price: 5 * average), count: 5))
    }
}

private func configuration(_ json: String = #"{"usage_only": false, "automatic_resets": true}"#) -> BurnConfiguration {
    try! BurnConfiguration.decode(Data(json.utf8))
}

private let paidBudget = configuration(#"{"usage_only": false, "monthly_budget": 100, "currency": "USD", "usd_per_currency": 1}"#)

private func built(_ polls: [Poll], tool: Tool = .claude, config: BurnConfiguration = configuration(), work: [WorkHour] = [],
           now: TimeInterval = 0) -> State {
    var builder = StateBuilder(tool: tool)
    for poll in polls { builder.take(poll, now: poll.at) }
    return state(of: builder, config: config, work: work, now: now)
}

@Suite("ReadableTests: unreadable stays, refusing leaves")
struct ReadableTests {
    @Test func aReadingIsFreshFor600SecondsAndNotOneMore() {
        let polls = [poll([reading("a", [week(10)])])]
        #expect(built(polls, now: 600).accounts[0].isReadable)
        #expect(!built(polls, now: 601).accounts[0].isReadable)
    }

    @Test func aReadingFromTheFutureIsNotReadable() {
        #expect(!built([poll([reading("a", [week(10)], at: 60)])], now: 0).accounts[0].isReadable)
    }

    @Test func aWindowThatWentMissingMakesItUnreadableNotEmpty() {
        let state = built([poll([reading("a", [week(10), five(40, ends: 3_600)])]),
                           poll([reading("a", [week(12)], at: 300)], at: 300)], now: 300)
        #expect(!state.accounts[0].isReadable)
        #expect(state.accounts[0].others == [State.Meter(used: 40, ends: 3_300.0 / 3_600)])
    }

    @Test func aLoginTurnedAwayIsNoRoomEvenWithAnOldWeek() {
        let account = built([poll([reading("a", [week(10)], login: .rejected)])]).accounts[0]
        #expect(!account.isReadable)
        #expect(account.refusesFor == .infinity)
    }

    @Test func aReadingOf100FromBeforeAResetIsDropped() {
        let account = built([poll([reading("a", [week(50), five(100, ends: 120)])])], now: 180).accounts[0]
        #expect(account.others == [State.Meter(used: 0, ends: (120 + 300 * 60 - 180) / 3_600)])
    }

    @Test func theWeekIsTheWindowNamedWeekAndTheRestAreOthers() {
        let month = Window(name: "month", minutes: 43_200, used: 80, ends: at(20 * 86_400))
        let account = built([poll([reading("a", [month, week(10)])])]).accounts[0]
        #expect(account.week?.used == 10)
        #expect(account.others.map(\.used) == [80])
    }

    @Test func withoutAWeekWindowThereIsNoWeek() {
        let account = built([poll([reading("a", [week(10)])]), poll([reading("a", [five(10)], at: 60)], at: 60)],
                            now: 60).accounts[0]
        #expect(account.week == nil && !account.isReadable)
    }

    @Test func anIdleAccountWhoseFiveHourLimitResetAndVanishedIsReadable() {
        let state = built([poll([reading("a", [week(10), five(30, ends: 600)])]),
                           poll([reading("a", [week(10)], at: 900)], at: 900)], now: 900)
        #expect(state.accounts[0].isReadable)
        #expect(state.accounts[0].others.isEmpty)
    }

    @Test func aStoredFiveHourReadingCountsAsSeenForFiveHoursAfterARestart() {
        var builder = StateBuilder(tool: .claude)
        builder.take(sample(at: 0, week: 10, five: 100))
        builder.take(poll([reading("a", [week(10)], at: 60)], at: 60), now: at(60))
        #expect(!state(of: builder, now: 60).accounts[0].isReadable)
        builder.take(poll([reading("a", [week(10)], at: 18_060)], at: 18_060), now: at(18_060))
        #expect(state(of: builder, now: 18_060).accounts[0].isReadable)
    }

    @Test func twoReadingsOfOneAccountAreOneAccountAndTheFirstWins() {
        let state = built([poll([reading("a", [week(10)]), reading("a", [week(50)])])])
        #expect(state.accounts.map(\.id) == ["a"])
        #expect(state.accounts[0].week?.used == 10)
    }

    @Test func theAccountInUseIsThePollsEvenUnread() {
        #expect(built([poll([reading("a", [week(10)])], active: "b")]).active == "b")
        var builder = StateBuilder(tool: .claude)
        builder.take(poll([reading("a", [week(10)]), reading("b", [week(10)])]), now: start)
        builder.moved(to: "b")
        #expect(state(of: builder, now: 0).active == "b")
        builder.take(poll([reading("a", [week(10)], at: 60), reading("b", [week(10)], at: 60)], at: 60), now: at(60))
        #expect(state(of: builder, now: 60).active == "a")
    }

    @Test func anUnknownBillIsABill() {
        #expect(built([poll([reading("a", [week(10)], bills: nil)])]).accounts[0].bills)
    }
}

@Suite("A poll's refusals are exactly what its readings say")
struct RefusalFillTests {
    let note = Refusal(source: .note, until: at(7_200))

    @Test func aNoteRefusesUntilItsWindowResets() {
        let polls = [poll([reading("a", [week(99)], refusal: note)])]
        #expect(built(polls).accounts[0].refusesFor == 2)
        #expect(built(polls, now: 7_200).accounts[0].refusesFor == nil)
    }

    /// B in use; A 10% used with five hours left and a note from -30 s. A manual switch to A at +10 s voids the note,
    /// so the poll at +60 s gives A stale, unchanged and without it, and B 20% used with 72 hours left.
    @Test func aStaleReadingWithoutANoteRefusesNothing() {
        let old = Refusal(source: .note, until: at(3_600))
        let first = poll([reading("a", [week(10, ends: 18_000)], refusal: old), reading("b", [week(20, ends: 259_200)])],
                         active: "b")
        let stale = Reading(account: "a", email: nil, at: .distantPast, windows: [week(10, ends: 18_000)], login: .ok,
                            bills: false, paid: nil, refusal: nil, credits: nil)
        let state = built([first, poll([stale, reading("b", [week(20, ends: 259_200)], at: 60)], at: 60)], now: 60)
        #expect(state.accounts[0].refusesFor == nil)
        #expect(Decision(state).account == .use("a"))
    }

    @Test func anExcludedCandidateRefusesUntilTheNextPoll() {
        var builder = StateBuilder(tool: .codex)
        builder.take(poll([reading("a", [week(10)])]), now: start)
        builder.exclude(.switchTo("a", .plan))
        #expect(state(of: builder, now: 0).accounts[0].refusesFor == .infinity)
        builder.take(poll([reading("a", [week(100)], at: 60)], at: 60), now: at(60))
        #expect(state(of: builder, now: 60).accounts[0].refusesFor == nil)
    }
}

@Suite("PayerTests: paid only when allowed and by an enrolled payer")
struct PayerTests {
    let polls = [poll([reading("a", [week(10)]), reading("b", [week(10)], bills: true)])]

    func payer(_ allowed: String, payer: String = "b", watchOnly: Bool = false) -> String? {
        let json = #"{"usage_only": \#(watchOnly), "claude_paid_fallback_account_uuid": "\#(payer)"\#(allowed)}"#
        return built(polls, config: configuration(json)).payer
    }

    @Test func paidUsageMustBeAllowed() {
        #expect(payer("") == nil)
        #expect(payer(#", "paid_usage_allowed": true"#) == "b")
        #expect(payer(#", "paid_usage_allowed": true"#, payer: "B") == "b")   // a Claude ID in either case
    }

    @Test func aPayerNoLongerEnrolledOrWatchOnlyPaysNothing() {
        #expect(payer(#", "paid_usage_allowed": true"#, payer: "gone") == nil)
        #expect(payer(#", "paid_usage_allowed": true"#, watchOnly: true) == nil)
    }
}

@Suite("Credits")
struct CreditFillTests {
    func fact(_ id: String, account: String = "a", usable: Bool = true,
              expires: TimeInterval = 86_400) -> CreditFact {
        CreditFact(id: id, account: account, grant: String(id.prefix { $0 != "#" }), kind: .refill,
                   expires: at(expires), needsFull: false, usable: usable)
    }

    @Test func creditsOfASettlingAccountAndUnusableOnesAreLeftOut() {
        let settling = Poll(at: start, readings: [reading("a", [week(10)], credits: [fact("g#1"), fact("h#1", usable: false)])],
                            active: nil, settling: ["a"])
        #expect(built([settling]).credits.isEmpty)
        // Settled since, by an answer that lists no credits: they are held as they were.
        let later = poll([reading("a", [week(10)], at: 60)], at: 60)
        #expect(built([settling, later], now: 60).credits.map(\.id) == ["g#1"])
    }

    @Test func aUsedCreditIsGoneWhenNoAnswerListsItAgain() {
        var builder = StateBuilder(tool: .claude)
        builder.take(poll([reading("a", [week(100)], credits: [fact("g#1"), fact("g#2")])]), now: start)
        builder.used(credit: "g#1")
        builder.take(poll([reading("a", [week(0)], at: 60)], at: 60), now: at(60))
        #expect(state(of: builder, now: 60).credits.map(\.id) == ["g#2"])
    }

    @Test func aReadingWithoutCreditsKeepsWhatThatAccountLastSaid() {
        var builder = StateBuilder(tool: .claude)
        builder.take(poll([reading("a", [week(10)], credits: [fact("g#1")])]), now: start)
        builder.take(poll([reading("a", [week(20)], at: 60)], at: 60), now: at(60))
        let filled = state(of: builder, now: 60)
        #expect(filled.credits.map(\.id) == ["g#1"])
        #expect(filled.accounts[0].week?.used == 20)
        builder.take(poll([reading("a", [week(20)], at: 120, credits: [])], at: 120), now: at(120))
        #expect(state(of: builder, now: 120).credits.isEmpty)
    }

    @Test func anAccountThatLeavesTakesItsCredits() {
        let both = poll([reading("a", [week(10)]), reading("b", [week(10)], credits: [fact("g#1", account: "b")])])
        let state = built([both, poll([reading("a", [week(10)], at: 60)], at: 60)], now: 60)
        #expect(state.credits.isEmpty)
    }

    @Test func aCreditTheServiceTriedIsLeftOutUntilTheNextPoll() {
        var builder = StateBuilder(tool: .codex)
        builder.take(poll([reading("a", [week(100)], credits: [fact("g#1"), fact("g#2"), fact("h#1")])]), now: start)
        builder.exclude(.credit(id: "g#1", account: "a"))
        #expect(state(of: builder, now: 0).credits.map(\.id) == ["h#1"])
        builder.take(poll([reading("a", [week(100)], at: 60)], at: 60), now: at(60))
        #expect(state(of: builder, now: 60).credits.map(\.id) == ["g#1", "g#2", "h#1"])
    }

    /// Both accounts empty and one credit held: Burn plans it only where it may use it, so while it watches both are out.
    @Test func creditsArePlannedOnlyWhenBurnMayUseThem() {
        let full = poll([reading("a", [week(100)], credits: [fact("g#1")]), reading("b", [week(100)])])
        func decision(_ json: String) -> Decision { Decision(built([full], tool: .codex, config: configuration(json))) }
        for json in [#"{"usage_only": false, "automatic_resets": false}"#, #"{"usage_only": true}"#, #"{"usage_only": true, "automatic_resets": true}"#] {
            let denied = decision(json)
            #expect(denied.credit == nil && denied.forecast.credits.isEmpty && denied.resumes != nil)
        }
        #expect(decision(#"{"usage_only": false, "automatic_resets": true}"#).credit == "g#1")
    }

    /// Minute by minute through the rules: the full account takes the credit, and in its last five minutes it stays,
    /// due now, until it expires.
    @Test func aCreditInItsLastFiveMinutesIsDueNowUntilItReallyExpires() {
        var builder = StateBuilder(tool: .codex)
        for minute in 0...12 {
            let time = TimeInterval(minute * 60)
            let credits = minute == 0 ? [fact("g#1", expires: 600)] : nil
            builder.take(poll([reading("a", [week(99)], at: time, credits: credits)], at: time), now: at(time))
            let filled = state(of: builder, now: time)
            let due = max(0, Double(5 - minute) / 60)
            #expect(filled.credits.count == (minute < 10 ? 1 : 0))
            #expect(abs((filled.credits.first?.expires ?? 0) - due) < 1e-9)
            let taken = Decision(filled).credit == "g#1", there = minute < 10
            #expect(taken == there, "minute \(minute)")
        }
    }
}

@Suite("Pace and history")
struct PaceFillTests {
    func walk(_ steps: [(TimeInterval, Double)]) -> [Poll] {
        steps.map { poll([reading("a", [week($0.1)], at: $0.0)], at: $0.0) }
    }

    @Test func theLastHourCountsRisesBetweenNeighbouringReadings() {
        let state = built(walk([(0, 10), (900, 12), (1_800, 15)]), tool: .codex, now: 1_800)
        #expect(state.lastHour.points == 5)
        #expect(state.lastHour.covers == 0.5)
    }

    @Test func aRiseAcrossAGapOver15MinutesIsNotCounted() {
        let state = built(walk([(0, 10), (300, 11), (1_260, 20)]), tool: .codex, now: 1_260)
        #expect(state.lastHour.points == 0)
    }

    @Test func storedSamplesCarryHistoryAcrossARestartAndSpreadARiseAcrossAGapOverIt() {
        var builder = StateBuilder(tool: .claude)
        for (time, used) in [(0.0, 10.0), (600, 11), (3 * 3_600, 20), (3 * 3_600 + 600, 21)] {
            builder.take(sample(at: time, week: used))
        }
        builder.take(poll([reading("a", [week(21)], at: 4 * 3_600)], at: 4 * 3_600), now: at(4 * 3_600))
        // 9 points in the 170 minutes from 00:10.
        let parts: [Double] = state(of: builder, now: 4 * 3_600).history.hours.map { hour in ((hour ?? 0) * 170).rounded() }
        #expect(parts == [620, 540, 540, 170])
        #expect(state(of: builder, now: 4 * 3_600).history.measured(overLast: 24) == [1])
    }

    /// The Mac sleeps from 04:00 to 14:00 while another one works: the day holds all of it, the last hour none.
    @Test(arguments: [false, true]) func workDoneWhileThisMacSleptIsPartOfTheDay(paid isPaid: Bool) {
        var (builder, work) = turns(plans: ("small", "big"))
        for (hour, points) in [(4.0, 0.0), (14, 20), (14.1, 20), (14.2, 20)] {
            let read = reading("a", [week(isPaid ? 22 : 22 + points)], at: hour * 3_600, paid: Paid(usd: isPaid ? points * 2 : 0))
            builder.take(poll([read], at: hour * 3_600), now: at(hour * 3_600))
        }
        let state = state(of: builder, work: work, now: 15 * 3_600)
        #expect(state.lastHour.points == 0)
        #expect(state.history.hours.count == 15 && state.history.hours[14] == 0)
        #expect(state.history.hours[4..<14].allSatisfy { abs(($0 ?? 0) - 2) < 1e-9 })
        // How much went in any one of those hours isn't known.
        #expect(state.history.measured(overLast: 24) == Array(state.history.hours[..<4]).compactMap { $0 } + [0])
    }

    /// A week that began at 06:00 in the gap: what it holds was used since, and the hours before stay unknown.
    @Test func aRiseSinceAResetInAGapFellAfterIt() {
        var builder = StateBuilder(tool: .codex)
        let reset = 6 * 3_600.0
        let readings: [(TimeInterval, Double, TimeInterval)] = [(0, 50, reset), (300, 50, reset), (36_000, 8, reset + 7 * 86_400)]
        for (time, used, ends) in readings {
            builder.take(poll([reading("a", [week(used, ends: ends)], at: time)], at: time), now: at(time))
        }
        #expect(state(of: builder, now: 10 * 3_600).history.hours == [0, nil, nil, nil, nil, nil, 2, 2, 2, 2])
    }

    /// Every poll counts its own hour again, and must not add the gap that ended in it a second time.
    @Test func laterPollsCountAGapOnce() {
        var builder = StateBuilder(tool: .codex)
        for (time, used) in [(0.0, 10.0), (7_200, 14), (7_500, 14), (7_800, 14), (10_500, 14)] {
            builder.take(poll([reading("a", [week(used)], at: time)], at: time), now: at(time))
        }
        #expect(state(of: builder, now: 10_800).history.hours == [2, 2, 0])
    }

    /// Read at 00:00 and 03:00, then the clock goes back to 01:30: all the reading at 03:00 said goes with it.
    @Test func aClockPutBackIntoAGapForgetsAllOfIt() {
        var builder = StateBuilder(tool: .codex)
        for (time, used, usd) in [(0.0, 10.0, 0.0), (10_800, 19, 9), (5_400, 10, 0)] {
            let read = reading("a", [week(used)], at: time, paid: Paid(usd: usd))
            builder.take(poll([read], at: time), now: at(time))
        }
        let history = state(of: builder, now: 7_200).history
        #expect(history.hours.compactMap { $0 }.isEmpty && history.unpriced.isEmpty)
    }

    /// Removed at 00:05 and back at 00:10 at six points more: they were used in between, as a restart would find.
    @Test func anAccountThatComesBackCarriesOn() {
        var builder = StateBuilder(tool: .claude)
        builder.take(poll([reading("a", [week(10)])]), now: at(0))
        builder.take(poll([reading("b", [week(0)], at: 300)], at: 300), now: at(300))
        builder.take(poll([reading("a", [week(16)], at: 600)], at: 600), now: at(600))
        #expect(state(of: builder, now: 600).lastHour.points == 6)
    }

    /// The reading before the gap is kept 35 days, and the gap no longer: a restart would not find it.
    @Test(arguments: [(34.0, true), (36, false)]) func aGapIsKeptAsLongAsTheReadingBeforeIt(days: Double, isKept: Bool) {
        var builder = StateBuilder(tool: .claude)
        for (time, used) in [(0.0, 10.0), (10_800, 28), (days * 86_400, 28)] {
            builder.take(poll([reading("a", [week(used)], at: time)], at: time), now: at(time))
        }
        #expect(state(of: builder, now: days * 86_400 + 3_600).history.hours.contains(6) == isKept)
    }

    @Test func aSleepLongerThanReadingsAreKeptSaysNothing() {
        var builder = StateBuilder(tool: .claude)
        let back = 36.0 * 86_400
        for (time, used) in [(0.0, 90.0), (back, 12)] {
            builder.take(poll([reading("a", [week(used, ends: back + 6 * 86_400)], at: time)], at: time), now: at(time))
        }
        #expect(state(of: builder, now: back + 3_600).history.hours.isEmpty)
    }

    /// An account nobody uses has no week yet, so its end is always a week from the reading.
    @Test func anUnusedAccountsGapIsAllZeros() {
        var builder = StateBuilder(tool: .claude)
        for time in [0.0, 10_800] {
            builder.take(poll([reading("a", [week(0, ends: time + 7 * 86_400)], at: time)], at: time), now: at(time))
        }
        #expect(state(of: builder, now: 10_800).history.hours == [0, 0, 0])
    }

    /// Unused before and after, but a week that is known to have begun at 06:00 still tells the hours since apart.
    @Test func anUnusedWeekThatBeganInAGapIsZerosFromThenOn() {
        var builder = StateBuilder(tool: .codex)
        let reset = 6 * 3_600.0
        for (time, ends) in [(0.0, reset), (36_000, reset + 7 * 86_400)] {
            builder.take(poll([reading("a", [week(0, ends: ends)], at: time)], at: time), now: at(time))
        }
        #expect(state(of: builder, now: 10 * 3_600).history.hours == [0, 0, 0, 0])
    }

    @Test func aClockPutBackHidesNoReadingAfterIt() {
        var builder = StateBuilder(tool: .codex)
        for (time, used) in [(7_200.0, 40.0), (0, 40), (600, 45)] {
            builder.take(poll([reading("a", [week(used)], at: time)], at: time), now: at(time))
        }
        let state = state(of: builder, now: 600)
        #expect(state.accounts[0].isReadable && state.accounts[0].week?.used == 45)
        #expect(state.lastHour.points == 5)
    }

    /// The clock goes from 02:00 back to 00:30: the hour it lands in keeps what was read by then, once.
    @Test func aClockPutBackCountsItsHourAgain() {
        var builder = StateBuilder(tool: .codex)
        for (time, used) in [(0.0, 10.0), (900, 12), (2_700, 20), (7_200, 40), (1_800, 13)] {
            builder.take(poll([reading("a", [week(used)], at: time)], at: time), now: at(time))
        }
        #expect(state(of: builder, now: 3_600).history.hours == [2])
    }

    /// The same for paid use: US$4 by 20:15 at US$2 a point, then a clock put back to 20:30 from soon after or days on.
    @Test(arguments: [22.0, 23, 72]) func aClockPutBackCountsItsPaidUseAgain(from ahead: Double) {
        var (builder, work) = turns(plans: ("small", "big"))
        for (time, usd) in [(20.0, 100.0), (20.25, 104), (20.75, 110), (ahead, 130), (20.5, 104)] {
            builder.take(poll([reading("a", [week(16)], at: time * 3_600, spend: usd)], at: time * 3_600), now: at(time * 3_600))
        }
        #expect(state(of: builder, work: work, now: 21 * 3_600).history.hours.last == 2)
    }

    @Test func whatRoseWhileNobodyReadIsSpreadOverThatTime() {
        let state = built([(0.0, 10.0), (900, 12), (1_800, 14), (7_200, 20), (8_100, 21)].map { time, used in
            poll([reading("a", [week(used)], at: time)], at: time)
        }, now: 8_100)
        // 6 points in the 90 minutes from 00:30.
        #expect(state.history.hours == [4 + 2, 4])
        #expect(state.lastHour.points == 1)
    }

    @Test func aStaleSampleIsSkippedWhole() {
        var builder = StateBuilder(tool: .claude)
        builder.take(sample(at: 0, week: 10))
        builder.take(sample(at: 300, week: 50, stale: true))
        builder.take(sample(at: 600, week: 12))
        builder.take(poll([reading("a", [week(12)], at: 600)], at: 600), now: at(600))
        #expect(state(of: builder, now: 600).lastHour.points == 2)
    }

    /// What another computer read counts, but this one's limits are the ones it saw.
    @Test func aReadingAnotherComputerMadeIsHistoryAlone() {
        var builder = StateBuilder(tool: .claude)
        for (time, used, isHeard) in [(0.0, 10.0, false), (300, 13, true)] {
            builder.take(Sample(at: at(time), tool: .claude, account: "a", weekPct: used,
                                weekResetsAt: at(3 * 86_400), fiveHourPct: isHeard ? 100 : 5, isHeard: isHeard))
        }
        builder.take(Sample(at: at(300), tool: .claude, account: "c", weekPct: 5, weekResetsAt: nil, isHeard: true))
        builder.take(poll([reading("a", [week(14)], at: 600)], at: 600), now: at(600))
        let state = state(of: builder, now: 600)
        #expect(state.lastHour.points == 4)
        #expect(state.accounts.map(\.id) == ["a"])
        #expect(state.accounts[0].others.map(\.used) == [5])
    }

    @Test func antigravityHistoryComesFromStoredQuotaRows() {
        var builder = StateBuilder(tool: .antigravity)
        for (time, used) in [(2_400.0, 10.0), (3_000, 14), (3_600, 15)] {
            builder.take(Quota(at: at(time), group: "pro", weekPct: used, weekResetsAt: at(3 * 86_400)))
        }
        builder.take(poll([reading("pro", [week(15)], at: 7_300)], active: nil, at: 7_300), now: at(7_300))
        #expect(state(of: builder, now: 7_300).history.hours == [4, 1])
    }

    /// Two computers on one account, each reading whichever of Google's servers answers, are no work. Then 0.5 is used.
    @Test func antigravitysServersDisagreeingIsNoWorkLiveOrAfterARestart() {
        let high = 42.97466516494751, low = 42.00758576393127
        let mine = [high, low, low, high, low, low, high, low, low, high, high + 0.5]
        let theirs = [42.007586, 42.974665, 42.007586, 42.007586, 42.974665, 42.007586, 42.007586, 42.007586, 42.974665, 42.974665]
        func quota(_ used: Double, at time: TimeInterval, isHeard: Bool) -> Quota {
            Quota(at: at(time), group: "pro", weekPct: used, weekResetsAt: at(3 * 86_400), isHeard: isHeard)
        }
        func lastHour(own: ArraySlice<Double>, stored: Int) -> LastHour {
            var builder = StateBuilder(tool: .antigravity)
            for (index, used) in mine.enumerated() {
                let time = Double(index) * 300
                if index < stored {
                    builder.take(quota(used, at: time, isHeard: false))
                } else if own.indices.contains(index) {
                    builder.take(poll([reading("pro", [week(used)], at: time)], active: nil, at: time), now: at(time))
                }
                if index < theirs.count, index < own.endIndex { builder.take(quota(theirs[index], at: time + 150, isHeard: true)) }
            }
            return state(of: builder, now: Double(own.endIndex - 1) * 300).lastHour
        }
        #expect(lastHour(own: mine[..<10], stored: 0).points < 1e-5)
        let live = lastHour(own: mine[...], stored: 0)
        #expect(abs(live.points - 0.5) < 1e-5)
        #expect(lastHour(own: mine[...], stored: 10) == live)
    }

    /// Claude names its week to a tenth of a percent, so an hour of a tenth or two a reading adds up, the same after a
    /// restart, and a reading a tenth low is no work.
    @Test func claudesLastHourAddsUpTenthsOfAPointAcrossARestart() {
        let steps = [59.1, 59.3, 59.2, 59.4, 59.4, 59.7, 60.1].enumerated().map { (Double($0.offset) * 600, $0.element) }
        let polled = built(walk(steps), now: 3_600).lastHour
        #expect(abs(polled.points - 1) < 1e-9)
        var restarted = StateBuilder(tool: .claude)
        for (time, used) in steps.dropLast() { restarted.take(sample(at: time, week: used, five: 40)) }
        restarted.take(walk(steps).last!, now: at(3_600))
        #expect(state(of: restarted, now: 3_600).lastHour == polled)
    }

    @Test func thePaidTargetIsClaudesAlone() {
        let budget = configuration(#"{"monthly_budget": 100, "currency": "USD", "usd_per_currency": 1}"#)
        let targets = Tool.allCases.map { tool in
            var builder = quick(tool)
            for quarter in 0..<8 {
                let time = Double(quarter) * 900
                builder.take(poll([reading("a", [week(10 + 2 * Double(quarter))], at: time)], at: time), now: at(time))
            }
            let work = [0, 3_600].map { WorkHour(hour: at($0), tool: tool, account: "a", usd: 12) }
            let state = builder.state(config: budget, monthSpend: 40, work: work, unfinished: false, now: at(6_300))
            return builder.worth(of: "a", work: work) != nil && state.target != nil
        }
        #expect(targets == Tool.allCases.map { $0 == .claude })
    }

    /// Four hours of a's work, a point in each, the fourth at three times the price: US$4 a point without it, US$6 with.
    private func fourHours(from first: Date = start, isShared: Bool = true) -> LoggedWork {
        let hours = [4.0, 4, 4, 12].enumerated().map {
            WorkHour(hour: first + Double($0.offset) * 3_600, tool: .claude, account: "a", usd: $0.element)
        }
        return LoggedWork(hours: hours, read: first..<first + 14_400, isShared: isShared)
    }

    /// a's week each quarter of those hours: one point an hour, seen at a quarter past.
    private func worked(_ quarter: Int) -> Double { 10 + Double((quarter + 3) / 4) }

    /// Asleep from 3:30 to 4:15 while the other Mac worked. Whatever the meters say on waking, and even if they say
    /// nothing, the fourth hour's work may have points this Mac never saw.
    @Test(arguments: [(1.0, 10.0, 3.0, 0.0), (0, 12, 3, 0), (0, 10, 3, 8), (0, 0, 10, 0), (0, 10, 3, 0)], [false, true])
    func theOtherMacsWorkWhileThisOneSleptHasNoPrice(woke: (a: Double, b: Double, bEnds: Double, paid: Double), restarted: Bool) {
        var builder = quick(.claude)
        for quarter in 0...17 where ![15, 16].contains(quarter) {
            let time = Double(quarter) * 900, isAwake = quarter == 17
            let a = isAwake ? 13 + woke.a : worked(quarter), b = isAwake ? woke.b : 10
            let ends = (isAwake ? woke.bEnds : 3) * 86_400, paid = isAwake ? woke.paid : 0
            if restarted {
                builder.take(sample("a", at: time, week: a))
                builder.take(Sample(at: at(time), tool: .claude, account: "b", weekPct: b, weekResetsAt: at(ends),
                                    fiveHourPct: nil, stale: false, plan: nil))
                builder.take(Spend(account: "b", at: at(time), paid: Paid(usd: paid)))
            } else {
                builder.take(poll([reading("a", [week(a)], at: time), reading("b", [week(b, ends: ends)], at: time, spend: paid)],
                                  at: time), now: at(time))
            }
        }
        #expect(builder.worth(of: "a", work: fourHours())?.price == 4)
    }

    /// From 3:30 these accounts' sign-ins are refused, one or both. The hour has no price until then or after, however
    /// they read again. Alone, this Mac's logs hold all its work, so its price stays.
    @Test(arguments: [["b"], ["a", "b"]])
    func theOtherMacsWorkWhileAnAccountWasRefusedHasNoPrice(refused: Set<String>) {
        var builder = quick(.claude)
        for quarter in 0...20 {
            let time = Double(quarter) * 900
            let readings = [("a", worked(min(quarter, 14))), ("b", 10)].map { id, used in
                (15...17).contains(quarter) && refused.contains(id) ? reading(id, [], at: time, login: .rejected)
                    : reading(id, [week(used)], at: time)
            }
            builder.take(poll(readings, at: time), now: at(time))
            guard quarter > 14 else { continue }
            #expect(builder.worth(of: "a", work: fourHours())?.price == 4)
            #expect(builder.worth(of: "a", work: fourHours(isShared: false))?.price == 6)
        }
    }

    /// b may be charged, and from 3:15 to 4:15 Claude's answer leaves the amount out. Only the same amount after says it
    /// wasn't, whatever its currency's rate is by then: a higher one or billing turned off doesn't, nor does removing b.
    @Test(arguments: [([(5, true)], 6), ([(8, true)], 4), ([(nil, false)], 4), ([(nil, false), (8, true)], 4), ([(nil, true)], 4)]
              as [([(paid: Double?, bills: Bool)], Double)])
    func anHourWithPaidUseUnknownHasNoPrice(after: [(paid: Double?, bills: Bool)], price: Double) {
        var builder = quick(.claude)
        let answers = (0...17).map { (paid: $0 < 13 ? 5 : nil, bills: true) } + after
        for (quarter, b) in answers.enumerated() {
            let time = Double(quarter) * 900
            let paid = b.paid.map { Paid($0, currency: "AUD", usdPerUnit: quarter < 13 ? 0.6 : 0.5) }
            builder.take(poll([reading("a", [week(worked(min(quarter, 14)))], at: time),
                               reading("b", [week(10)], at: time, bills: b.bills, paid: paid)], at: time), now: at(time))
            if quarter == 17 { #expect(builder.worth(of: "a", work: fourHours())?.price == 4) }
        }
        #expect(builder.worth(of: "a", work: fourHours())?.price == price)
        let time = Double(answers.count) * 900
        builder.take(poll([reading("a", [week(14)], at: time)], at: time), now: at(time))
        #expect(builder.worth(of: "a", work: fourHours())?.price == price)
    }

    /// Nothing paid before a gap and nothing after it says nothing was, unless a billing month ended between them.
    @Test(arguments: [(0.0, 6.0), (15, 4)]) func anEqualPaidAmountSpeaksForItsMonthOnly(monthEnds quarterOf: Double, price: Double) {
        // `start` is mid-month, so the four hours are moved to end just before or after 1 February at 00:00 UTC.
        let month = billingMonth(of: start).end, first = hourStart(month) - (quarterOf == 0 ? 5 : 4) * 3_600
        var builder = quick(.claude)
        for quarter in 0...17 {
            let now = first + Double(quarter) * 900, isPaidKnown = ![15, 16].contains(quarter)
            func read(_ id: String, _ used: Double, _ paid: Double?) -> Reading {
                Reading(account: id, email: nil, at: now, windows: [Window(name: Window.week, minutes: 10_080, used: used, ends: month + 86_400)],
                        login: .ok, bills: id == "b", paid: paid.map(Paid.init(usd:)), refusal: nil, credits: nil)
            }
            builder.take(Poll(at: now, readings: [read("a", worked(min(quarter, 14)), nil), read("b", 10, isPaidKnown ? 0 : nil)],
                              active: "a"), now: now)
        }
        #expect(builder.worth(of: "a", work: fourHours(from: first))?.price == price)
    }

    /// b was refused from 3:30 to 4:15, then removed. Its gap still leaves the fourth hour out.
    @Test(arguments: [false, true]) func aRemovedAccountsGapStaysAGap(restarted: Bool) {
        var builder = quick(.claude)
        for quarter in 0...21 {
            let time = Double(quarter) * 900, used = worked(quarter), bIsRead = quarter < 18 && ![15, 16].contains(quarter)
            if restarted, quarter < 21 {
                builder.take(sample("a", at: time, week: used))
                if bIsRead { builder.take(sample("b", at: time, week: quarter == 17 ? 12 : 10)) }
            } else {
                let b = bIsRead ? reading("b", [week(quarter == 17 ? 12 : 10)], at: time) : reading("b", [], at: time, login: .rejected)
                builder.take(poll([reading("a", [week(used)], at: time)] + (quarter < 18 ? [b] : []), at: time), now: at(time))
            }
        }
        #expect(builder.worth(of: "a", work: fourHours())?.price == 4)
    }

    /// Removed at 3:00, b is no reason to leave out the hour after.
    @Test func aRemovedAccountIsNotWaitedFor() {
        var builder = quick(.claude)
        for quarter in 0...16 {
            let time = Double(quarter) * 900
            builder.take(poll([reading("a", [week(worked(min(quarter, 14)))], at: time)]
                              + (quarter > 12 ? [] : [reading("b", [week(10)], at: time)]), at: time), now: at(time))
        }
        #expect(builder.worth(of: "a", work: fourHours())?.price == 6)
    }

    /// An account added here says nothing against the hours before it was, only the one it was added in.
    @Test(arguments: [(14, 4.0), (16, 6)]) func anAccountAddedKeepsWhatWasLearned(added: Int, price: Double) {
        var builder = quick(.claude)
        for quarter in 0...17 {
            let time = Double(quarter) * 900
            builder.take(poll([reading("a", [week(worked(min(quarter, 14)))], at: time)]
                              + (quarter < added ? [] : [reading("b", [week(10)], at: time)]), at: time), now: at(time))
        }
        #expect(builder.worth(of: "a", work: fourHours())?.price == price)
    }

    /// The clock is put back from 3:30 to 2:30. What was read since is void, so the third hour wasn't watched all through.
    @Test func aClockPutBackIsWatchedFromThere() {
        var builder = quick(.claude)
        for quarter in 0...14 {
            builder.take(poll([reading("a", [week(worked(quarter))], at: Double(quarter) * 900)], at: Double(quarter) * 900),
                         now: at(Double(quarter) * 900))
        }
        #expect(builder.worth(of: "a", work: fourHours())?.price == 4)
        for quarter in 10...16 {
            builder.take(poll([reading("a", [week(14 + Double((quarter - 9) / 4))], at: Double(quarter) * 900)], at: Double(quarter) * 900),
                         now: at(Double(quarter) * 900))
        }
        #expect(builder.worth(of: "a", work: fourHours())?.price == 20.0 / 3)
    }

    @Test func anUnfinishedSwitchLeavesNoAccountInUse() {
        var builder = StateBuilder(tool: .claude)
        builder.take(poll([reading("a", [week(10)])]), now: start)
        let state = builder.state(config: configuration(), monthSpend: nil, work: [], unfinished: true, now: start)
        #expect(state.active == nil)
    }
}

/// Two accounts, read every 15 minutes, that take turns to work alone for an hour each: six points for "a", three for
/// "b", and US$12 of work every hour.
private func turns(_ hours: Int = 4, plans: (a: String?, b: String?), spend: [(TimeInterval, Double)] = [], stored: Bool = false,
                   into builder: StateBuilder = quick(.claude)) -> (builder: StateBuilder, work: [WorkHour]) {
    var builder = builder, a = 10.0, b = 20.0
    for quarter in 0...4 * hours {
        let time = TimeInterval(quarter * 900)
        if quarter % 4 != 0 { if quarter / 4 % 2 == 0 { a += 2 } else { b += 1 } }
        if stored {
            for (id, used, plan) in [("a", a, plans.a), ("b", b, plans.b)] {
                builder.take(sample(id, at: time, week: used, plan: plan))
            }
            continue
        }
        builder.take(poll([reading("a", [week(a)], at: time, plan: plans.a), reading("b", [week(b)], at: time, plan: plans.b)],
                          at: time), now: at(time))
    }
    for (time, usd) in spend { builder.take(Spend(account: "b", at: at(time), paid: Paid(usd: usd))) }
    return (builder, (0..<hours).map {
        WorkHour(hour: at(Double($0) * 3_600), tool: .claude, account: $0 % 2 == 0 ? "a" : "b", usd: 12)
    })
}

@Suite("Worth and one unit")
struct WorthFillTests {
    /// Five hours each: thirty points teach the small plan's price, fifteen not yet the big one's.
    @Test func aPlanIsLearnedFromFiveStretchesOfWork() {
        let (builder, work) = turns(10, plans: ("small", "big"), into: StateBuilder(tool: .claude))
        #expect(builder.worth(of: "a", work: work)?.price == 2 && builder.worth(of: "b", work: work) == nil)
        let state = builder.state(config: paidBudget, monthSpend: 40, work: work, unfinished: false, now: at(36_000))
        #expect(state.accounts.map(\.size) == [1, 1] && state.target?.monthly == 50)
    }

    @Test func onlyHoursOneAccountWorkedAloneCount() {
        let (builder, work) = turns(plans: ("small", "big"))
        let shared = work + [WorkHour(hour: at(3_600), tool: .claude, account: nil, usd: 900)]
        #expect(builder.worth(of: "a", work: shared)?.price == 2)
        #expect(builder.worth(of: "b", work: shared)?.price == 4)
    }

    @Test func aPointIsOnePercentOfTheSmallestPlanEverywhere() {
        let (builder, work) = turns(plans: ("small", "big"), spend: [(13_500, 10), (14_400, 14)])
        let state = builder.state(config: paidBudget, monthSpend: 40, work: work, unfinished: false, now: at(14_400))
        #expect(state.accounts.map(\.size) == [1, 2])
        #expect(state.history.hours == [6, 6, 6, 6])
        // b's three points at size 2, and US$4 of paid use at US$2 a point.
        #expect(state.lastHour.points == 8)
        #expect(state.target?.monthly == 50)
        #expect(state.target?.left == 30)
    }

    /// The payer's own limit at Claude, not the target: US$60 left of US$100 at US$2 a point, to the end of the billing month.
    @Test func thePayersLimitIsCountedInPoints() {
        let settings = #"{"usage_only": false, "paid_usage_allowed": true, "claude_paid_fallback_account_uuid": "b"}"#
        func limit(_ limit: Double?, spent: Double = 80, login: Login = .ok, isPriced: Bool = true, config: String = settings) -> Room.Month? {
            var (builder, work) = turns(plans: ("small", "big"))
            let payer = reading("b", [week(26)], at: 14_400, login: login, bills: true,
                                paid: Paid(spent, currency: "AUD", usdPerUnit: 0.5), plan: "big", limit: limit)
            builder.take(poll([reading("a", [week(22)], at: 14_400, plan: "small"), payer], at: 14_400), now: at(14_400))
            return builder.state(config: configuration(config), monthSpend: nil, work: isPriced ? work : [], unfinished: false,
                                 now: at(14_400)).limit
        }
        let ends = billingMonth(of: at(14_400)).end.timeIntervalSince(at(14_400)) / 3_600
        #expect(limit(200) == .init(left: 30, ends: ends, monthly: 50))
        #expect(limit(80) == .init(left: 0, ends: ends, monthly: 20))
        #expect(limit(nil) == nil && limit(200, login: .rejected) == nil)
        #expect(limit(200, config: #"{"usage_only": false, "claude_paid_fallback_account_uuid": "b"}"#) == nil)
        // The month has turned since the reading: none of its spend is this month's.
        let turned = billingMonth(of: at(14_400)).end, read = turned.timeIntervalSince(at(0)) - 60
        var (builder, work) = turns(plans: ("small", "big"))
        builder.take(poll([reading("a", [week(22)], at: 14_400, plan: "small"),
                           reading("b", [week(26)], at: read, bills: true, paid: Paid(200, currency: "AUD", usdPerUnit: 0.5),
                                   plan: "big", limit: 200)], at: read), now: at(read))
        let state = builder.state(config: configuration(settings), monthSpend: nil, work: work, unfinished: false, now: turned)
        #expect(state.limit.map { $0.left == $0.monthly && $0.left > 0 } == true)
        // With no price, only whether the limit is reached is known.
        #expect(limit(200, isPriced: false) == .init(left: .infinity, ends: ends, monthly: .infinity))
        #expect(limit(80, isPriced: false) == .init(left: 0, ends: ends, monthly: .infinity))
    }

    @Test func onlyThePayerNeedsATopUp() {
        let paying = #"{"usage_only": false, "paid_usage_allowed": true, "claude_paid_fallback_account_uuid": "a"}"#
        func needsTopUp(_ needsTopUp: Bool, config: String = paying) -> Bool {
            var builder = StateBuilder(tool: .claude)
            builder.take(Poll(at: at(0), readings: [
                Reading(account: "a", email: nil, at: at(0), windows: [week(26)], login: .ok, bills: false, paid: nil,
                        needsTopUp: needsTopUp, refusal: nil, credits: nil),
            ], active: "a"), now: at(0))
            return builder.state(config: configuration(config), monthSpend: nil, work: [], unfinished: false, now: at(0)).needsTopUp
        }
        #expect(needsTopUp(true) && !needsTopUp(false))
        #expect(!needsTopUp(true, config: #"{"usage_only": false, "claude_paid_fallback_account_uuid": "a"}"#))
    }

    /// Points that rise while this Mac logs nothing are another device's work, so the price is only part of the story. The
    /// hour after some work may still show its last points.
    @Test(arguments: [(0..<12, true), (0..<11, true), (0..<9, false), (0..<4, false), (3..<12, false), (0..<0, false)])
    func workOnAnotherDeviceLeavesNoPriceAndNoTarget(here: Range<Int>, isKnown: Bool) {
        let (builder, all) = turns(12, plans: ("max", "max"))
        let work = LoggedWork(hours: Array(all[here]), read: at(0)..<at(43_200))
        let state = builder.state(config: paidBudget, monthSpend: 40, work: work, unfinished: false, now: at(43_200))
        #expect((builder.worth(of: "a", work: work) != nil) == isKnown && (state.target != nil) == isKnown)
        #expect(builder.isUsedElsewhere("a", work: work) == !isKnown)
    }

    /// The meter is read before the logs are, so its newest hours say nothing yet, nor do any before the first full read.
    @Test func pointsWhoseLogsWereNotReadAreNotAnotherDevices() {
        let (builder, all) = turns(12, plans: ("max", "max"))
        let behind = LoggedWork(hours: Array(all.prefix(9)), read: at(0)..<at(9 * 3_600))
        #expect(!builder.isUsedElsewhere("a", work: behind) && builder.worth(of: "a", work: behind) != nil)
        #expect(!builder.isUsedElsewhere("a", work: nil) && builder.worth(of: "a", work: nil) == nil)
    }

    /// What it used is part of what its plan's price was learned from.
    @Test func aRemovedAccountsUseElsewhereStillCounts() {
        var builder = StateBuilder(tool: .claude)
        for quarter in 0...32 {
            let time = Double(quarter) * 900, a = Double(min(quarter, 8)), b = Double(max(0, quarter - 16))
            builder.take(poll([reading("a", [week(a)], at: time), reading("b", [week(b)], at: time)], at: time), now: at(time))
        }
        builder.take(poll([reading("a", [week(8)], at: 29_100)], at: 29_100), now: at(29_100))
        let work = [0, 1].map { WorkHour(hour: at(Double($0) * 3_600), tool: .claude, account: "a", usd: 12) }
        #expect(builder.isUsedElsewhere("a", work: LoggedWork(hours: work, read: at(-3_600)..<at(32_400))))
    }

    /// Of 3 points 0.3 rose with nothing logged, which in binary is a hair more than a tenth.
    @Test(arguments: [(13.0, false), (13.1, true)]) func exactlyATenthIsStillThisMacs(last: Double, isUsedElsewhere: Bool) {
        var builder = StateBuilder(tool: .claude)
        // Five minutes apart within an hour, an hour apart from one to the next.
        for (hour, used) in [10, 11.4, 12.7, 12.7, last].enumerated() {
            for minute in stride(from: 0.0, to: 3_600, by: 300) {
                let time = Double(hour) * 3_600 + minute
                builder.take(poll([reading("a", [week(used)], at: time)], at: time), now: at(time))
            }
        }
        let work = (0..<3).map { WorkHour(hour: at(Double($0) * 3_600), tool: .claude, account: "a", usd: 12) }
        #expect(builder.isUsedElsewhere("a", work: LoggedWork(hours: work, read: at(0)..<at(18_000))) == isUsedElsewhere)
    }

    /// The payer moved to a plan another device uses: what the old plan's points cost says nothing about the new one's.
    @Test func anOlderPlansPriceBuysNoTargetForAPlanUsedElsewhere() {
        var (builder, work) = turns(plans: ("small", "small"))
        for step in 0...36 {
            let time = 25_200 + Double(step) * 300
            builder.take(poll([reading("a", [week(22 + Double(step) / 12)], at: time, plan: "big")], at: time), now: at(time))
        }
        let covered = LoggedWork(hours: work, read: at(0)..<at(36_000))
        let state = builder.state(config: paidBudget, monthSpend: 40, work: covered, unfinished: false, now: at(36_000))
        #expect(builder.isUsedElsewhere("a", work: covered) && state.target == nil)
        // Not flagged, only not learned yet: the plan before is the measure.
        #expect(builder.state(config: paidBudget, monthSpend: 40, work: work, unfinished: false, now: at(36_000)).target != nil)
    }

    @Test func anHourWithNoPriceTeachesNothing() {
        let (builder, work) = turns(plans: ("max", "max"))
        let unpriced = Array(work.dropLast()) + [WorkHour(hour: work.last!.hour, tool: .claude, account: "b", usd: nil)]
        // US$36 over the fifteen points before it.
        #expect(builder.worth(of: "a", work: unpriced)?.price == 36.0 / 15)
        #expect(!builder.isUsedElsewhere("a", work: logged(unpriced)))
    }

    /// Another Mac's work moves the meter and is not in this one's logs, so one account's percent can look cheap.
    @Test(arguments: [("max", "max"), (nil, nil)] as [(String?, String?)])
    func accountsOnOnePlanAreOneSizeWhateverTheirWorkCost(_ a: String?, _ b: String?) {
        let (builder, work) = turns(plans: (a, b))
        #expect(state(of: builder, work: work, now: 14_400).accounts.map(\.size) == [1, 1])
        // US$48 over 18 points, the same for both.
        #expect(["a", "b"].map { builder.worth(of: $0, work: work)?.price } == [48.0 / 18, 48.0 / 18])
    }

    @Test func aPlanStillBeingLearnedChangesNoSizeAndNoTarget() {
        let (builder, work) = turns(2, plans: ("small", "big"))
        let state = builder.state(config: paidBudget, monthSpend: 40, work: work, unfinished: false, now: at(7_200))
        #expect(builder.worth(of: "a", work: work) == nil)
        #expect(state.accounts.map(\.size) == [1, 1] && state.target == nil)
    }

    @Test(arguments: [false, true]) func aPlanIsKeptWhenAPollCannotNameIt(stored: Bool) {
        var (builder, work) = turns(plans: ("small", "big"), stored: stored)
        builder.take(poll([reading("a", [week(22)], at: 14_700), reading("b", [week(26)], at: 14_700)], at: 14_700),
                     now: at(14_700))
        #expect(state(of: builder, work: work, now: 14_700).accounts.map(\.size) == [1, 2])
    }

    /// "a" moves up to the plan "b" is on: its old points stay the old plan's, so nothing about "b" changes.
    @Test(arguments: [false, true]) func aPlanChangeLeavesTheHoursBeforeItAlone(stored: Bool) {
        var (builder, work) = turns(plans: ("small", "big"), stored: stored)
        builder.take(poll([reading("a", [week(22)], at: 14_700, plan: "big"), reading("b", [week(26)], at: 14_700, plan: "big")],
                          at: 14_700), now: at(14_700))
        #expect(["a", "b"].map { builder.worth(of: $0, work: work)?.price } == [4, 4])
        let state = state(of: builder, work: work, now: 14_700)
        // Six of the small plan's points are three of the big one's.
        #expect(state.accounts.map(\.size) == [1, 1] && state.history.hours == [3, 3, 3, 3])
    }

    @Test func anHourOnTwoPlansTeachesNothingAndTheChangeItselfIsNoUse() {
        var (builder, work) = turns(plans: ("small", "big"))
        for (time, used, plan) in [(15_300.0, 24.0, "small"), (16_200, 80, "big"), (17_100, 82, "big")] {
            builder.take(poll([reading("a", [week(used)], at: time, plan: plan), reading("b", [week(26)], at: time)], at: time),
                         now: at(time))
        }
        work.append(WorkHour(hour: at(14_400), tool: .claude, account: "a", usd: 900))
        #expect(builder.worth(of: "a", work: work)?.price == 4)
        // Two points of each plan, the small one's half the size.
        #expect(state(of: builder, work: work, now: 18_000).history.hours.last == 3)
    }

    /// The new plan's first reading says nothing was used on it, and still the hour was not all the old plan's.
    @Test(arguments: [false, true]) func aPlanNamedAtTheEndOfAnHourLeavesThatHourOut(stored: Bool) {
        var (builder, work) = turns(plans: ("small", "big"), stored: stored)
        for (time, used, plan) in [(15_300.0, 28.0, "small"), (17_100, 80, "big")] {
            if stored {
                builder.take(sample("a", at: time, week: used, plan: plan))
            } else {
                builder.take(poll([reading("a", [week(used)], at: time, plan: plan), reading("b", [week(26)], at: time)], at: time),
                             now: at(time))
            }
        }
        builder.take(poll([reading("a", [week(80)], at: 18_000), reading("b", [week(26)], at: 18_000)], at: 18_000), now: at(18_000))
        work.append(WorkHour(hour: at(14_400), tool: .claude, account: "a", usd: 24))
        // The small plan still costs US$2 a point, so its six points are three of the big one's.
        #expect(state(of: builder, work: work, now: 18_000).history.hours.prefix(4) == [3, 3, 3, 3])
    }

    /// A plan named with no reading of the week is not stored, so a restart could not know of it.
    @Test func aPlanNamedWithoutAWeekChangesNothing() {
        var (builder, work) = turns(plans: ("small", "big"))
        builder.take(poll([reading("a", [], at: 14_700, plan: "big"), reading("b", [week(26)], at: 14_700)], at: 14_700), now: at(14_700))
        builder.take(poll([reading("a", [week(22)], at: 15_000), reading("b", [week(26)], at: 15_000)], at: 15_000), now: at(15_000))
        #expect(state(of: builder, work: work, now: 15_000).accounts.map(\.size) == [1, 2])
    }

    @Test(arguments: ["big", nil]) func anAccountThatComesBackKeepsWhatItUsedBefore(on plan: String?) {
        var (builder, work) = turns(plans: ("small", "big"))
        builder.take(poll([reading("b", [week(26)], at: 14_700)], at: 14_700), now: at(14_700))
        builder.take(poll([reading("a", [week(22)], at: 15_000, plan: plan), reading("b", [week(26)], at: 15_000)], at: 15_000),
                     now: at(15_000))
        let state = state(of: builder, work: work, now: 15_000)
        // One point is the big plan's percent once nobody is on the small one.
        #expect(state.history.hours == (plan == nil ? [6, 6, 6, 6] : [3, 3, 3, 3]))
        #expect(state.accounts.map(\.size) == (plan == nil ? [1, 2] : [1, 1]))
    }

    /// "b" alone teaches the big plan's price days after "a" was removed from it, then "a" comes back with no plan named.
    @Test(arguments: [(34, true), (36, false)]) func aRemovedAccountsPlanIsKeptAsLongAsItsHistory(days: Int, isKept: Bool) {
        var builder = quick(.claude)
        builder.take(poll([reading("a", [week(10)], at: 0, plan: "big")], at: 0), now: at(0))
        let back = TimeInterval(days * 86_400)
        for (passed, used) in [(0.0, 10.0), (300, 13), (3_600, 13), (3_900, 16)] {
            builder.take(poll([reading("b", [week(used)], at: back + passed, plan: "big")], at: back + passed), now: at(back + passed))
        }
        builder.take(poll([reading("a", [week(10)], at: back + 4_200)], at: back + 4_200), now: at(back + 4_200))
        let work = [back, back + 3_600].map { WorkHour(hour: at($0), tool: .claude, account: "b", usd: 12) }
        #expect(builder.worth(of: "a", work: work)?.price == (isKept ? 4 : nil))
    }

    /// The Mac slept through the end of a's history, so the poll that finds "a" again is the one that forgets its plan.
    @Test func aPlanIsForgottenBeforeItsAccountComesBack() {
        var builder = quick(.claude)
        builder.take(poll([reading("a", [week(10)], at: 0, plan: "big")], at: 0), now: at(0))
        let back = 36.0 * 86_400
        for (passed, used) in [(0.0, 10.0), (300, 13), (3_600, 13), (3_900, 16)] {
            builder.take(poll([reading("a", [week(10)], at: back + passed), reading("b", [week(used)], at: back + passed, plan: "big")],
                              at: back + passed), now: at(back + passed))
        }
        let work = [back, back + 3_600].map { WorkHour(hour: at($0), tool: .claude, account: "b", usd: 12) }
        #expect(builder.worth(of: "a", work: work) == nil && builder.worth(of: "b", work: work)?.price == 4)
    }

    @Test func hoursReadBeforeAPlanWasNamedCountAsTheFirstOneNamed() {
        var (builder, work) = turns(plans: (nil, nil))
        builder.take(poll([reading("a", [week(22)], at: 14_700, plan: "small"), reading("b", [week(26)], at: 14_700, plan: "big")],
                          at: 14_700), now: at(14_700))
        #expect(["a", "b"].map { builder.worth(of: $0, work: work)?.price } == [2, 4])
    }

    @Test func anAccountRemovedTeachesNoOtherPlan() {
        var (builder, work) = turns(plans: ("small", nil))
        builder.take(poll([reading("b", [week(26)], at: 14_700)], at: 14_700), now: at(14_700))
        #expect(builder.worth(of: "a", work: work) == nil && builder.worth(of: "b", work: work)?.price == 4)
    }
}

@Suite("Replays")
struct ReplayTests {
    @Test func aStoredFiveHourLimitWithoutAWeekCountsAfterARestart() {
        var builder = StateBuilder(tool: .claude)
        builder.take(Sample(at: at(0), tool: .claude, account: "a", weekPct: nil,
                            weekResetsAt: nil, fiveHourPct: 100))
        builder.take(poll([reading("a", [week(21)], at: 300), reading("b", [week(100)], at: 300)], active: "b", at: 300),
                     now: at(300))
        let state = state(of: builder, now: 300)
        #expect(!state.accounts[0].isReadable)
        #expect(Decision(state).account != .use("a"))
    }

    /// "a" priced at US$2 a point (ten points in each of two hours for US$20), then flat readings every five minutes up to
    /// `now`, and spend readings this many seconds before it.
    func paidPace(now: Date, spend: [(TimeInterval, Double)]) -> Double {
        var builder = quick(.claude)
        let hour = now.addingTimeInterval(-4 * 3_600 - now.timeIntervalSince1970.truncatingRemainder(dividingBy: 3_600))
        let rising = stride(from: 0.0, to: 7_200, by: 900).map { ($0, 10 + ($0 / 3_600).rounded(.down) * 10
                                                                 + min(10, $0.truncatingRemainder(dividingBy: 3_600) / 270)) }
        let flat = stride(from: 7_200.0, through: now.timeIntervalSince(hour), by: 300).map { ($0, 30.0) }
        for (offset, used) in rising + flat {
            let time = hour.addingTimeInterval(offset)
            let read = Reading(account: "a", email: nil, at: time, windows: [Window(name: Window.week, minutes: 10_080,
                               used: used, ends: now.addingTimeInterval(86_400))], login: .ok, bills: false, paid: nil,
                               refusal: nil, credits: nil)
            builder.take(Poll(at: time, readings: [read], active: "a"), now: time)
        }
        for (before, usd) in spend { builder.take(Spend(account: "a", at: now.addingTimeInterval(-before), paid: Paid(usd: usd))) }
        let work = [hour, hour + 3_600].map { WorkHour(hour: $0, tool: .claude, account: "a", usd: 20) }
        return builder.state(config: configuration(), monthSpend: nil, work: work, unfinished: false, now: now)
            .lastHour.points
    }

    @Test func paidUseAcrossItsOwnGapCountsNothingWhilePlanReadingsGoOn() {
        #expect(paidPace(now: at(36_000), spend: [(3_600, 0), (3_300, 6), (3_000, 6), (300, 16), (0, 16)]) == 3)
    }

    /// The plan is empty for 24 hours and US$4 of work an hour is paid for in A$, from polls and from the store. The first
    /// reading is at an earlier, higher rate.
    private func paidDay(stored: Bool) -> (builder: StateBuilder, work: [WorkHour]) {
        var (builder, work) = turns(plans: ("small", "big"), stored: stored)
        let readings = (0...289).map { step -> (TimeInterval, Paid) in
            let passed = Double(step) * 300
            return (17_700 + passed, Paid(200 + passed / 450, currency: "AUD", usdPerUnit: step == 0 ? 0.75 : 0.5))
        }
        for (time, paid) in readings {
            if stored {
                builder.take(sample("a", at: time, week: 100, plan: "small"))
            } else {
                builder.take(poll([reading("a", [week(100)], at: time, paid: paid)], at: time), now: at(time))
            }
        }
        if stored {
            for (time, paid) in readings { builder.take(Spend(account: "a", at: at(time), paid: paid)) }
            builder.take(poll([reading("a", [week(100)], at: 29 * 3_600)], at: 29 * 3_600), now: at(29 * 3_600))
        }
        return (builder, work)
    }

    /// At US$2 a point, two points an hour.
    @Test(arguments: [false, true]) func aDayOfPaidUseIsBurnToo(stored: Bool) {
        let (builder, work) = paidDay(stored: stored)
        let state = state(of: builder, work: work, now: 29 * 3_600)
        #expect(state.history.hours.count == 29)
        #expect(abs(state.history.pace(overLast: 24)! - 2) < 1e-9)
        #expect(abs(state.history.paces(overLast: 24).last!! - 2) < 1e-9)
        #expect(abs(state.lastHour.points - 2) < 1e-9)
    }

    /// With the week unreadable, a paid figure that stays put can't say the plan was idle.
    @Test func nothingPaidIsNotNothingUsed() {
        var builder = StateBuilder(tool: .claude)
        for time in stride(from: 3_000.0, through: 3_900, by: 300) {
            let read = time < 3_900 ? [] : [week(20)]
            builder.take(poll([reading("a", read, at: time, spend: 10)], at: time), now: at(time))
        }
        let state = state(of: builder, now: 3_900)
        #expect(state.lastHour.covers == 0 && state.history.hours == [])
    }

    /// Two charges 20 minutes apart with a reading every five: nothing paid in between is no gap.
    @Test func aPaidFigureThatStaysPutIsStillRead() {
        var (builder, work) = turns(plans: ("small", "big"))
        for (passed, usd) in [(0.0, 10.0), (300, 12), (600, 12), (900, 12), (1_200, 12), (1_500, 12), (1_800, 16)] {
            builder.take(poll([reading("a", [], at: 25_200 + passed, spend: usd)], at: 25_200 + passed), now: at(25_200 + passed))
        }
        let lastHour = state(of: builder, work: work, now: 27_000).lastHour
        #expect(lastHour.points == 3 && lastHour.covers == 0.5)
    }

    /// Paid use nobody can price isn't nothing used, and counts once it can be.
    @Test(arguments: [false, true]) func paidUseWithNoPriceLeavesThePaceUnknown(stored: Bool) {
        let builder = paidDay(stored: stored).builder, state = state(of: builder, now: 29 * 3_600)
        #expect(state.history.pace(overLast: 24) == nil && state.history.pace(overLast: 168) == nil)
        #expect(state.history.paces(overLast: 24).map { $0 == nil } == Array(repeating: false, count: 5) + Array(repeating: true, count: 24))
        #expect(state.lastHour.covers == 0)
    }

    @Test func theFirstAmountOfABillingMonthCountsWhole() {
        let february = Date(timeIntervalSince1970: 1_801_440_000)
        #expect(paidPace(now: february.addingTimeInterval(300), spend: [(600, 100), (300, 6), (0, 10)]) == 5)
    }

    @Test func aCorrectionDownAndBackUpCountsNothing() {
        #expect(paidPace(now: at(36_000), spend: [(600, 20), (300, 10), (0, 20)]) == 0)
        #expect(paidPace(now: at(36_000), spend: [(1_200, 20), (900, 10), (600, 10), (300, 15), (0, 20)]) == 0)
    }

    @Test func lastMonthsLateFigureCountsNothing() {
        let february = Date(timeIntervalSince1970: 1_801_440_000)
        #expect(paidPace(now: february.addingTimeInterval(600), spend: [(900, 100), (600, 106), (300, 6), (0, 10)]) == 5)
    }

    @Test func amountsAtOneTimeCountOnceAtTheHighest() {
        #expect(paidPace(now: at(36_000), spend: [(300, 0), (0, 6), (0, 16)]) == 8)
        #expect(paidPace(now: at(36_000), spend: [(300, 0), (0, 16), (0, 6)]) == 8)
    }

    /// A live five-hour limit spent until +9,000 s, then an older stored row of 0 and a poll without that limit.
    @Test func anOlderStoredRowChangesNoLimit() {
        var builder = StateBuilder(tool: .claude)
        builder.take(poll([reading("a", [week(10), five(100)]), reading("b", [week(100)])], active: "b"), now: start)
        builder.take(Sample(at: at(-18_000), tool: .claude, account: "a", weekPct: nil,
                            weekResetsAt: nil, fiveHourPct: 0))
        builder.take(poll([reading("a", [week(11)], at: 300), reading("b", [week(100)], at: 300)], active: "b", at: 300),
                     now: at(300))
        let state = state(of: builder, now: 300)
        #expect(!state.accounts[0].isReadable)
        #expect(Decision(state).account != .use("a"))
    }

    /// One reading says what is left, not how fast it goes, even once the clock passes the hour.
    @Test func aFirstReadingAloneIsNoHistory() {
        let state = built([poll([reading("a", [week(10)], at: 3_540)], at: 3_540)], now: 3_600)
        #expect(state.history.hours.isEmpty && state.lastHour.covers == 0)
    }

    @Test func historyStartsWithTheFirstReadingOnceThereIsASecond() {
        let state = built([poll([reading("a", [week(10)])]), poll([reading("a", [week(70)], at: 3_600)], at: 3_600),
                           poll([reading("a", [week(71)], at: 3_900)], at: 3_900)], tool: .codex, now: 7_500)
        #expect(state.history.hours == [60, 1])
    }

    @Test func antigravityRanksTheWeeksTheStateShows() {
        var builder = StateBuilder(tool: .antigravity)
        for (time, pro, flash) in [(0.0, 85.0, 70.0), (300, 85, 90), (600, 95, 90)] {
            builder.take(poll([reading("pro", [week(pro, ends: 720)], at: time),
                               reading("flash", [week(flash)], at: time)], active: nil, at: time), now: at(time))
        }
        #expect(state(of: builder, now: 600).accounts.map(\.id) == ["pro"])
        #expect(state(of: builder, now: 780).accounts.map(\.id) == ["flash"])
    }

    @Test func aPricedPayerKeepsItsTargetWhileASiblingIsLearned() {
        let (builder, work) = turns(plans: ("small", "big"), spend: [(13_800, 10), (14_100, 16), (14_400, 16)])
        let state = builder.state(config: paidBudget, monthSpend: 40, work: [work[1], work[3]], unfinished: false, now: at(14_400))
        #expect(state.accounts.map(\.size) == [1, 1])
        #expect(state.target?.monthly == 25)
        #expect(state.lastHour.points == 3 + 6.0 / 4)
    }

    private func room(_ builder: StateBuilder, sizes: [String: Double] = ["a": 1], now: TimeInterval) -> [Double?] {
        let accounts = sizes.map { State.Account(id: $0.key, week: .init(used: 0, ends: 1), size: $0.value) }
        return builder.room(of: accounts, now: at(now)).map(\.left)
    }

    /// Each hour shows its last reading, and none for an hour nothing was read in or the one still going.
    @Test func theRoomIsWhatWasLeftAtTheEndOfEachHour() {
        var builder = StateBuilder(tool: .claude)
        for (time, used) in [(0.0, 10.0), (1_800, 15), (3_600, 20), (10_800, 30), (14_400, 40)] {
            builder.take(sample(at: time, week: used))
        }
        #expect(room(builder, now: 14_500) == [85, 80, nil, 70])
        #expect(builder.room(of: [State.Account(id: "a", week: nil)], now: at(14_500)).first?.at == at(3_600))
    }

    /// An account counts from its first reading, by its size, and keeps its last while another is read.
    @Test func theRoomIsSharedBySize() {
        var builder = StateBuilder(tool: .claude)
        builder.take(sample("a", at: 0, week: 20))
        builder.take(sample("b", at: 3_600, week: 60))
        #expect(room(builder, sizes: ["a": 3, "b": 1], now: 7_200) == [80, 70])
    }

    /// Read before its week ended and not since: the new week is whole.
    @Test func aWeekThatEndedLeavesItsAccountWhole() {
        var builder = StateBuilder(tool: .claude)
        let end = 3.0 * 86_400
        builder.take(sample("a", at: end - 7_200, week: 90))
        builder.take(poll([reading("b", [week(50, ends: end + 86_400)], at: end)], active: "b", at: end), now: at(end))
        #expect(room(builder, sizes: ["a": 1, "b": 1], now: end + 3_600) == [10, nil, 75])
    }

    @Test func theRoomGoesBackAWeek() {
        var builder = StateBuilder(tool: .claude)
        for hour in 0..<200 { builder.take(sample(at: Double(hour) * 3_600, week: 10)) }
        #expect(room(builder, now: 200 * 3_600).count == 168)
    }

    /// A saved answer whose time is unknown reads as the year 1, and one whose time is ahead as after now. Neither is
    /// history, whose hours would fill all the time between.
    @Test("a reading from no known time is not history", arguments: [Date.distantPast, start - Store.keep - 60, start + 86_400])
    func aReadingFromNoKnownTime(_ time: Date) {
        var builder = StateBuilder(tool: .claude)
        let old = Reading(account: "a", email: nil, at: time, windows: [week(40)], login: .ok, bills: true,
                          paid: Paid(usd: 5), refusal: nil, credits: nil)
        builder.take(poll([old]), now: start)
        #expect(builder.readAt == nil)
        #expect(room(builder, now: 0).isEmpty)
        #expect(state(of: builder, now: 7_200).accounts.first?.week?.used == 40)

        builder.take(poll([reading("a", [week(50)], at: 3_600, bills: true, spend: 6)], at: 3_600), now: at(3_600))
        #expect(room(builder, now: 7_200) == [50])
        #expect(state(of: builder, now: 7_200).lastHour.points == 0)
    }

    /// Four accounts with 35 days of five-minute rows, both meters read.
    @Test func aBuildStaysQuick() {
        var builder = StateBuilder(tool: .claude)
        let rows = 35 * 288, now = TimeInterval(rows) * 300
        for row in 0..<rows {
            for account in ["a", "b", "c", "d"] {
                let five = Double(row % 60), used = Double(row % 2_016) / 30
                builder.take(Sample(at: at(TimeInterval(row) * 300), tool: .claude, account: account,
                                    weekPct: used, weekResetsAt: at(now + 86_400),
                                    fiveHourPct: five))
            }
        }
        builder.take(poll(["a", "b", "c", "d"].map { reading($0, [week(10, ends: now + 86_400)], at: now) }, at: now),
                     now: at(now))
        let clock = ContinuousClock()
        var filled: State?
        let build = clock.measure { filled = state(of: builder, now: now) }
        #expect(filled?.accounts.count == 4)
        #expect(build < .seconds(1))
    }
}
