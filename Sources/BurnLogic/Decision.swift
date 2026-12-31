/// The whole of Burn's thinking on one tool, worked out again on every check from what is true now.
/// Nothing else in Burn decides anything, and the chart draws only this.
public struct Decision: Equatable, Sendable {
    /// Use this credit now, before anything else (rule 5).
    public let credit: String?
    /// The account to work on (rules 1 and 7).
    public let account: AccountChoice
    /// Points per hour.
    public let pace: Double
    public let ideal: Double
    /// How pace compares with ideal. Nil when there is nothing to burn.
    public let level: Level?
    /// Hours until work can go on, when nothing takes it now and no credit changes that at once.
    public let resumes: Double?
    /// The two weeks ahead at the last day's pace.
    public let forecast: Forecast
    /// The same if the ideal is kept to from now on.
    public let idealForecast: Forecast

    public init(_ state: State) {
        // In the order `room.accounts` holds them.
        let known = state.planned
        let place = Dictionary(uniqueKeysWithValues: known.enumerated().map { ($1.id, $0) })
        let credits = state.credits.filter { credit in
            place[credit.account].map { state.canUse(credit, on: known[$0]) } ?? false
        }
        let room = Room(
            accounts: known.map { account in
                Room.Account(left: (state.switchPoint - account.week!.used) * account.size, ends: account.week!.ends,
                             full: state.switchPoint * account.size,
                             opens: account.blocked(under: state.switchPoint, switchPoint: state.switchPoint),
                             lastOpens: account.blocked(under: 100, switchPoint: state.switchPoint),
                             tail: (100 - max(account.week!.used, state.switchPoint)) * account.size,
                             fullTail: (100 - state.switchPoint) * account.size, tailOpens: state.tailOpens(account))
            },
            credits: credits.map {
                Room.Credit(account: place[$0.account]!, kind: $0.kind, expires: $0.expires, needsEmpty: $0.needsFull)
            },
            // Only while its payer can pay: turned off or used up, the target can't be spent.
            target: known.contains { $0.id == state.payer && $0.bills } ? state.target : nil
        )
        let ids = credits.map(\.id)

        pace = state.lastHour.points
        func best(_ room: Room) -> Double {
            IdealPace.ideal(room, fastestHour: state.history.fastestHour, fastestDay: state.history.fastestDay)
        }
        ideal = best(room)
        let usual = state.history.lastDay ?? ideal
        // After an idle day with nothing to burn now both are zero, and a credit still needs a pace to be judged at.
        let planned = [usual, ideal].first { $0 > 0 } ?? room.refillPace
        let plan = CreditPlan(room, pace: planned)
        let now = Walk(room, planned: plan.planned)
        let due = plan.now.map { credits[$0] }
        if let due, due.needsFull, known[place[due.account]!].week!.used < 100 {
            (credit, account) = (nil, .lastPoints(due.account))   // it works only at 100%, so finish the account first
        } else {
            (credit, account) = (due?.id, .choose(state, ends: ends))
        }
        func ends(_ account: State.Account) -> Double { place[account.id].map(now.dies) ?? .infinity }
        // Paid use from now on; nil when it doesn't carry work on.
        let paid: Room.Month?, payer = known.first { $0.id == state.payer && $0.isReadable }
        let pays = if case .wait = account { false } else { state.openPayer != nil }
        if let payer, let limit = state.limit, limit.left <= Room.dust {
            // Reached now, so it charges again from next month, or once the payer stops refusing work.
            paid = Room.Month(left: 0, ends: max(limit.ends, payer.refusesFor ?? 0), monthly: limit.monthly)
        } else if payer != nil, account != .unknown, pays || state.needsTopUp {
            // With no day to go by, nobody knows when the limit is reached.
            paid = state.history.lastDay == nil ? .endless : state.limit ?? .endless
        } else {
            paid = nil
        }
        forecast = Forecast(room, pace: usual, paid: paid, needsTopUp: state.needsTopUp, plan: plan, ids: ids)
        idealForecast = Forecast(room, ids: ids, usual: planned, ideal: best)
        if case .wait(_, let hours) = account {
            // A credit refills only the week: another limit may still stop its account.
            let refills = plan.steps.filter(\.uses).map { max($0.at, room.accounts[room.credits[$0.credit].account].takesFullWeek) }
            // A new month brings back paid use that reached its limit, never an empty credit balance.
            let charges = paid.map { $0.monthly > Room.dust && !state.needsTopUp ? $0.ends : .infinity } ?? .infinity
            let soonest = refills.reduce(min(hours, charges), min)
            resumes = soonest > Room.dust ? soonest : nil
        } else {
            resumes = nil
        }
        level = account != .unknown && resumes == nil ? Level(pace: pace, ideal: ideal) : nil
    }
}
