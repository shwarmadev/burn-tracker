// What ReportBuilder shows for one tool: units change, the figures on burn stay BurnLogic's.
@testable import BurnAccounts
import BurnControl
@testable import BurnCore
import BurnLogic
import Foundation
import Testing

private let now = Date(timeIntervalSince1970: 1_800_000_000)

/// Readings every quarter hour, one point in all.
private let readHour = LastHour(stride(from: -1.0, to: 0, by: 0.25).map { .init(from: $0, to: $0 + 0.25, points: 0.25) })

private func report(_ state: State, readings: [Reading] = [], tool: Tool = .claude, work: LoggedWork? = nil) -> Report.ToolReport {
    var builder = StateBuilder(tool: tool)
    builder.take(Poll(at: now, readings: readings, active: state.active), now: now)
    return ReportBuilder.tool(builder, state: state, decision: Decision(state), work: work,
                              needsSignIn: Set(readings.filter { $0.login != .ok }.map(\.account)), zone: .gmt, now: now)
}

private func fact(expires: Date) -> CreditFact {
    CreditFact(id: "g#1", account: "a", grant: "g", kind: .refill, expires: expires, needsFull: false,
               usable: true)
}

private func seen(_ id: String, _ login: Login = .ok, credits: [CreditFact]? = nil, used: Double? = nil,
                  at: Date = now) -> Reading {
    let week = used.map { [Window(name: Window.week, minutes: 10_080, used: $0, ends: now.addingTimeInterval(86_400))] }
    return Reading(account: id, email: "\(id)@example.com", at: at, windows: week ?? [], login: login, bills: false,
                   paid: nil, refusal: nil, credits: credits)
}

private func state(_ accounts: [State.Account], credits: [State.Credit] = [], payer: String? = nil,
                   lastHour: LastHour = readHour) -> State {
    State(accounts: accounts, active: "a", credits: credits, payer: payer,
          history: History(hours: Array(repeating: 1, count: 48)), lastHour: lastHour)
}

@Suite("ReportBuilder")
struct ReportBuilderTests {
    @Test func withNothingLeftItSaysWhenRoomReturns() {
        let shown = report(state([State.Account(id: "a", week: .init(used: 100, ends: 5))]))
        #expect(shown.level == nil)
        #expect(shown.roomReturns == now.addingTimeInterval(5 * 3_600))
    }

    @Test func aCreditDueNowMeansNoWaitForRoom() {
        let shown = report(state([State.Account(id: "a", week: .init(used: 100, ends: 50))],
                                 credits: [State.Credit(id: "g#1", account: "a", kind: .refill, expires: 30)]))
        #expect(shown.roomReturns == nil && shown.level != nil && shown.forecast!.dry.allSatisfy { $0.from > now })
        #expect(shown.forecast!.credits == [now])
    }

    /// The credit fills the week, and the five-hour limit still stops work for three hours.
    @Test func aCreditLeavesAnotherLimitsWait() {
        let account = State.Account(id: "a", week: .init(used: 100, ends: 50), others: [.init(used: 100, ends: 3)])
        let shown = report(state([account], credits: [State.Credit(id: "g#1", account: "a", kind: .refill, expires: 30)]))
        #expect(shown.roomReturns == now.addingTimeInterval(3 * 3_600) && shown.roomReturns == shown.forecast!.dry[0].to)
        #expect(shown.level == nil)
    }

    /// Work goes on past the switch point of a five-hour limit, and is paid for only once that limit is spent.
    @Test func paidUseStartsWhenAShortLimitIsSpentNotNearlySpent() {
        func shown(_ five: Double) -> Report.ToolReport {
            report(state([State.Account(id: "a", week: .init(used: 40, ends: 100), others: [.init(used: five, ends: 3)], bills: true)],
                         payer: "a"))
        }
        // 60 points are left at 1 an hour, so paid use starts when they run out.
        #expect(shown(99).forecast?.paid.first?.from == now.addingTimeInterval(60 * 3_600))
        #expect(shown(100).forecast?.paid.first == .init(from: now, to: now.addingTimeInterval(3 * 3_600)))
    }

    /// A block is paid until the provider's limit, then out. The paid part says what it comes to in the payer's currency.
    @Test func aBlockSplitsWhereThePaidLimitIsReached() {
        func shown(price: Double?, paid: Paid?, days: Int = 2) -> Report.Forecast? {
            let reading = Reading(account: "a", email: nil, at: now, windows: [], login: .ok, bills: true, paid: paid, refusal: nil,
                                  credits: nil)
            return report(State(accounts: [State.Account(id: "a", week: .init(used: 100, ends: 24), bills: true)], active: "a",
                                payer: "a", limit: .init(left: 10, ends: 400, monthly: 10), price: price,
                                history: History(hours: Array(repeating: 1, count: 24 * days)), lastHour: readHour),
                          readings: [reading]).forecast
        }
        func at(_ hours: Double) -> Date { now.addingTimeInterval(hours * 3_600) }
        let aud = Paid(1, currency: "AUD", usdPerUnit: 0.5)
        let split = shown(price: 25, paid: aud)
        #expect(split?.paid == [.init(from: at(0), to: at(10), cost: .init(amount: 500, currency: "AUD"))])
        #expect(split?.dry.first == .init(from: at(10), to: at(24)))
        #expect(shown(price: nil, paid: aud)?.paid == [.init(from: at(0), to: at(10))])
        #expect(shown(price: 25, paid: nil)?.paid == [.init(from: at(0), to: at(10))])
        #expect(shown(price: 25, paid: aud, days: 0)?.paid == [.init(from: at(0), to: at(24))])
    }

    @Test func thePayerSaysWhyClaudeHasPaidUsageOff() {
        func note(payer: String?, needsTopUp: Bool = false) -> String? {
            let reading = Reading(account: "a", email: nil, at: now, windows: [], login: .ok, bills: false, paid: nil,
                                  paidOffReason: "org_level_disabled", needsTopUp: needsTopUp, refusal: nil, credits: nil)
            return report(state([State.Account(id: "a", week: .init(used: 20, ends: 24))], payer: payer), readings: [reading])
                .accounts.first?.note
        }
        #expect(note(payer: "a") == "Claude has paid usage off: org level disabled")
        #expect(note(payer: "a", needsTopUp: true) == "Paid credit is empty")
        #expect(note(payer: nil) == nil)
    }

    /// Every point counts, worked for on this Mac or not, so what no log holds costs as much as the rest.
    @Test func paidUseWouldCostWhatTheLastDaysPointsAreWorth() {
        func shown(_ hours: [Double?], price: Double?) -> Report.PaidCost? {
            report(State(accounts: [State.Account(id: "a", week: .init(used: 48, ends: 24))], active: "a", price: price,
                         history: History(hours: hours), lastHour: readHour)).paidCost
        }
        // One to 24 points an hour, after a day that says nothing.
        let day = (1...24).map(Double.init), before = [Double?](repeating: 500, count: 24)
        #expect(shown(before + day, price: 2) == .init(low: 14, high: 36))
        #expect(shown(before + day, price: nil) == nil)
        // Hours with nothing used, or not read, aren't hours worked.
        #expect(shown(before + [Double?](repeating: nil, count: 10) + [Double?](repeating: 0, count: 10) + [3, 3, 3, 3], price: 2)
            == .init(low: 6, high: 6))
        #expect(shown(before + [Double?](repeating: 0, count: 21) + [3, 3, 3], price: 2) == nil)
    }

    /// With no price, the page says when use no log here holds is why. A clock put back leaves logged hours still ahead.
    @Test(arguments: [(0, nil), (10, nil), (10, 2)] as [(Int, Double?)])
    func useFromElsewhereIsWhyAPointHasNoPrice(unlogged: Int, price: Double?) {
        var builder = StateBuilder(tool: .claude)
        // One point an hour for two days, the first ones used elsewhere.
        for quarter in 0...192 {
            let at = now.addingTimeInterval(Double(quarter - 192) * 900)
            builder.take(Poll(at: at, readings: [seen("a", used: Double(quarter) / 4, at: at)], active: "a"), now: at)
        }
        let hours = (-48 + unlogged ... 4).map { back in
            WorkHour(hour: now.addingTimeInterval(Double(back) * 3_600), tool: .claude, account: "a", usd: 5)
        }
        let work = LoggedWork(hours: hours, read: [.claude: Set((-48 ... -1).map { now.addingTimeInterval(Double($0) * 3_600) })],
                              isShared: false)
        let state = State(accounts: [State.Account(id: "a", week: .init(used: 48, ends: 24))], active: "a", price: price,
                          history: History(hours: Array(repeating: 1, count: 48)), lastHour: readHour)
        let shown = ReportBuilder.tool(builder, state: state, decision: Decision(state), work: work, needsSignIn: [], zone: .gmt, now: now)
        #expect(shown.usedElsewhere == (unlogged > 0 && price == nil ? true : nil))
        #expect((shown.paidCost != nil) == (price != nil))
    }

    /// With no day to go by, the pace ahead is a guess: only paid use already under way is known.
    @Test func withNoDayNothingAheadIsForetold() {
        func shown(_ used: Double, payer: String?) -> Report.ToolReport {
            let account = State.Account(id: "a", week: .init(used: used, ends: 24), bills: payer != nil)
            return report(State(accounts: [account], active: "a", payer: payer, history: History(hours: []), lastHour: LastHour([])))
        }
        let near = shown(97, payer: "a"), idle = shown(20, payer: nil), paying = shown(100, payer: "a")
        #expect(near.forecast?.paid == [] && near.forecast?.refills.isEmpty == false)
        #expect(idle.unused == nil)
        #expect(paying.forecast?.paid == [.init(from: now, to: now.addingTimeInterval(24 * 3_600))])
    }

    /// The credit would start a's week again within the hour, but no credit ahead is shown, so neither is that.
    @Test func withNoDayTheNextResetIsTheOneReadNow() {
        let accounts = [State.Account(id: "a", week: .init(used: 97, ends: 24)), State.Account(id: "b", week: .init(used: 100, ends: 48))]
        let learning = State(accounts: accounts, active: "a", credits: [.init(id: "g#1", account: "a", kind: .newWeek, expires: 1)],
                             history: History(hours: []), lastHour: LastHour([]))
        #expect(Decision(learning).forecast.refills.first == 48)
        let shown = report(learning, tool: .codex)
        #expect(shown.nextReset == now.addingTimeInterval(24 * 3_600) && shown.forecast?.credits == [])
        #expect(shown.forecast?.refills == [24, 48].map { now.addingTimeInterval($0 * 3_600) })
    }

    @Test func anHourNotYetReadHasNoLevel() {
        let unread = state([State.Account(id: "a", week: .init(used: 20, ends: 50))], lastHour: LastHour([]))
        #expect(report(unread).level == nil && report(unread).dayLevel != nil)
    }

    @Test func theFiguresAreTheDecisionsOwn() {
        let full = state([State.Account(id: "a", week: .init(used: 20, ends: 50))])
        let shown = report(full), decision = Decision(full)
        #expect(shown.level == decision.level && shown.level != nil)
        #expect(shown.pace == decision.pace && shown.ideal == decision.ideal)
        #expect(shown.dayLevel == Level(pace: shown.day!, ideal: shown.ideal))
    }

    @Test func theBurnLineIsTheDaysAverageHourByHourForAWeek() {
        let accounts = [State.Account(id: "a", week: .init(used: 20, ends: 50))]
        let full = State(accounts: accounts, active: "a", history: History(hours: Array(repeating: 1, count: 200) + [25]),
                         lastHour: readHour)
        let shown = report(full), thisHour = hourStart(now)
        #expect(shown.burn.count == 168)
        #expect(shown.burn.last == Report.Burn(at: thisHour, pace: 2) && shown.day == 2)
        #expect(shown.burn.first == Report.Burn(at: thisHour.addingTimeInterval(-167 * 3_600), pace: 1))
    }

    @Test func theBurnLineBreaksAtAnHourWithNoReadings() {
        let asleep = State(accounts: [State.Account(id: "a", week: .init(used: 20, ends: 50))], active: "a",
                           history: History(hours: [4, nil, 1]), lastHour: readHour)
        #expect(report(asleep).burn.map(\.pace) == [4, nil, 5.0 / 3])
    }

    @Test func withNoHistoryThereIsNoBurnLineAndNoDay() {
        let shown = report(State(accounts: [State.Account(id: "a", week: .init(used: 20, ends: 50))], active: "a",
                                 history: History(hours: []), lastHour: readHour))
        #expect(shown.burn.isEmpty && shown.day == nil && shown.dayLevel == nil)
    }

    @Test func withNoIdealThereIsNoLevelForAnyPace() {
        let shown = report(state([State.Account(id: "a", week: .init(used: 100, ends: 200))]))
        #expect(shown.ideal == 0 && shown.level == nil && shown.dayLevel == nil)
    }

    @Test func emptyStretchesArePaidOnlyWithAPayer() {
        let accounts = [State.Account(id: "a", week: .init(used: 97, ends: 100), bills: true)]
        #expect(report(state(accounts)).forecast!.paid.isEmpty)
        let paid = report(state(accounts, payer: "a")).forecast!
        #expect(paid.dry.isEmpty && !paid.paid.isEmpty)
    }

    @Test func aNamedPayerThatRefusesLeavesTheEmptyTimeDry() {
        let accounts = [State.Account(id: "a", week: .init(used: 97, ends: 100), refusesFor: 2, bills: true)]
        let shown = report(state(accounts, payer: "a")).forecast!
        #expect(shown.paid.isEmpty && !shown.dry.isEmpty)
    }

    @Test func itSaysHowMuchOfTheHourThePaceCovers() {
        let half = LastHour([LastHour.Stretch(from: -0.5, to: -0.25, points: 1),
                             LastHour.Stretch(from: -0.25, to: 0, points: 1)])
        #expect(report(state([State.Account(id: "a", week: .init(used: 20, ends: 50))], lastHour: half)).covers == 0.5)
    }

    @Test func eachAccountSaysWhyItIsLeftOut() {
        let accounts = [State.Account(id: "a", week: .init(used: 10, ends: 50)),
                        State.Account(id: "b", week: .init(used: 10, ends: 50), isReadable: false),
                        State.Account(id: "c", week: .init(used: 10, ends: 50), isReadable: false, refusesFor: .infinity)]
        let shown = report(state(accounts), readings: [seen("a", .ok), seen("b", .ok), seen("c", .rejected)]).accounts
        #expect(shown.map(\.note) == [nil, "Not read lately", "Needs sign-in"])
        #expect(shown.map(\.signIn) == [.ok, .ok, .signIn])
        #expect(shown[0].left == 90 && shown[0].email == "a@example.com")
    }

    @Test func aCreditDueNowShowsItsRealExpiry() {
        let expires = now.addingTimeInterval(180)
        let shown = report(state([State.Account(id: "a", week: .init(used: 98, ends: 100))],
                                 credits: [State.Credit(id: "g#1", account: "a", kind: .refill, expires: 0)]),
                           readings: [seen("a", credits: [fact(expires: expires)])])
        #expect(shown.credits?.map(\.expires) == [expires])
    }

    @Test func leftIsPercentOfEveryPlannedAccountsWeekTogether() {
        let accounts = [State.Account(id: "a", week: .init(used: 40, ends: 50)),
                        State.Account(id: "b", week: .init(used: 10, ends: 80), size: 3),
                        State.Account(id: "c", week: .init(used: 90, ends: 80), refusesFor: .infinity)]
        let shown = report(state(accounts))
        // (60 + 90 * 3) / 400, and "c" is left out as Decision leaves it out.
        #expect(shown.left == 82.5)
    }

    @Test func unusedIsWhatTheRefillsAheadThrowAway() {
        // One point an hour for ten hours leaves 70 to die at the reset, as the line ahead shows.
        let shown = report(state([State.Account(id: "a", week: .init(used: 20, ends: 10))]))
        #expect(abs(shown.unused! - 70) < 1e-9)
    }

    /// One point an hour: 78 above the switch point and the 2 past it, ten hours, a new week that is out before the next.
    @Test func theRoomAheadFallsAtTheDaysPaceAndRisesAtARefill() throws {
        let shown = report(state([State.Account(id: "a", week: .init(used: 20, ends: 10))]))
        let room = try #require(shown.forecast?.room)
        #expect(room.map { ($0.at.timeIntervalSince(now) / 3_600).rounded() } == [0, 10, 10, 108, 110, 178, 178, 276, 278, 336])
        #expect(room.map { ($0.left ?? -1).rounded() } == [80, 70, 100, 2, 0, 0, 100, 2, 0, 0])
        #expect(room.first?.left == shown.left)
        // The refill after next is past the two weeks, so nothing says when room returns.
        #expect(shown.forecast?.dry.map { $0.to.map { ($0.timeIntervalSince(now) / 3_600).rounded() } } == [178, nil])
    }

    /// 78 points under the switch point by the reset in ten hours, then 98 over each new week.
    @Test func theRoomAheadAtTheIdealPaceIsBesideIt() throws {
        let hours = [Double](repeating: 1, count: 47) + [10]
        let shown = report(State(accounts: [State.Account(id: "a", week: .init(used: 20, ends: 10))], active: "a",
                                 history: History(hours: hours), lastHour: readHour))
        let room = try #require(shown.forecast?.idealRoom)
        #expect(abs(shown.ideal - 7.8) < 1e-9)
        #expect(room.map { ($0.at.timeIntervalSince(now) / 3_600).rounded() } == [0, 10, 10, 178, 178, 336])
        #expect(room.map { ($0.left ?? -1).rounded() } == [80, 2, 100, 2, 100, 8])
        #expect(shown.forecast?.room != room)
    }

    @Test func withNoDayThereIsNoRoomAhead() {
        let learning = State(accounts: [State.Account(id: "a", week: .init(used: 20, ends: 10))], active: "a",
                             history: History(hours: []), lastHour: LastHour([]))
        #expect(report(learning).forecast != nil && report(learning).forecast?.room == nil)
        #expect(report(learning).forecast?.idealRoom == nil)
    }

    @Test func withNoRefillAheadThereIsNoUnusedAndNoNextReset() {
        let shown = report(state([State.Account(id: "a", week: .init(used: 20, ends: 400))]))
        #expect(shown.unused == nil && shown.nextReset == nil)
        // One in the second week is shown, but throws away room this week knows nothing of.
        let later = report(state([State.Account(id: "a", week: .init(used: 20, ends: 200))]))
        #expect(later.unused == nil && later.nextReset != nil)
    }

    /// Learning or not, the resets shown are the ones in the two weeks ahead.
    @Test(arguments: [(168.5, true), (336.5, false)]) func aResetPastTheForecastIsNotShownWhileLearning(ends: Double, isShown: Bool) {
        let shown = report(State(accounts: [State.Account(id: "a", week: .init(used: 0, ends: ends))], active: "a",
                                 history: History(hours: []), lastHour: LastHour([])))
        #expect((shown.nextReset != nil) == isShown && shown.forecast?.refills.isEmpty == !isShown)
    }

    @Test func noUsageMeansNoLeftAndNoForecast() {
        let shown = report(state([State.Account(id: "a", week: nil)]))
        #expect(shown.left == nil && shown.forecast == nil)
    }

    @Test func readAtIsTheLastGoodReading() {
        let earlier = now.addingTimeInterval(-300)
        let shown = report(state([State.Account(id: "a", week: .init(used: 20, ends: 50))]),
                           readings: [seen("a", used: 20, at: earlier)])
        #expect(shown.readAt == earlier)
        #expect(report(state([State.Account(id: "a", week: .init(used: 20, ends: 50))])).readAt == nil)
    }

    @Test func antigravitySignsInInsideItsOwnApp() {
        let shown = report(state([State.Account(id: "a", week: .init(used: 10, ends: 50))]),
                           readings: [seen("a", .rejected)], tool: .antigravity)
        #expect(shown.accounts.map(\.signIn) == [.ownApp])
    }

    @Test func creditsNobodyCouldReadAreUnknownNotNone() {
        let accounts = [State.Account(id: "a", week: .init(used: 20, ends: 50))]
        #expect(report(state(accounts), readings: [seen("a")]).credits == nil)
        #expect(report(state(accounts), readings: [seen("a", credits: [])]).credits == [])
    }

    @Test func creditsBurnPlansWithoutStillShow() {
        let expires = now.addingTimeInterval(30 * 3_600)
        let shown = report(state([State.Account(id: "a", week: .init(used: 20, ends: 100))]),
                           readings: [seen("a", credits: [fact(expires: expires)])])
        #expect(shown.credits == [Report.Credit(expires: expires)])
    }

}
