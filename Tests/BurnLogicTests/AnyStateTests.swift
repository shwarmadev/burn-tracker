import Testing
@testable import BurnLogic

/// What must hold whatever is true: 5,000 made-up moments, most of them near a limit, each decided once.
/// Every test here waits for the same 5,000 decisions. One at a time, so they hold one thread between them, not all.
@Suite("Any state at all", .serialized)
struct AnyStateTests {
    private static let decided: [(state: State, decision: Decision)] = {
        var random = Seeded(7)
        return (0..<5_000).map { _ in State.seeded(&random) }.map { ($0, Decision($0)) }
    }()

    @Test func itOnlyPaysWhenNothingElseIsLeft() {
        for (state, decision) in Self.decided {
            guard case .pay(let id) = decision.account else { continue }
            #expect(id == state.payer && state.accounts.contains { $0.id == id && $0.bills }, "\(state)")
            for other in state.accounts {
                let limit = state.isSafe(other) ? 100 : state.switchPoint
                #expect(!other.takesWork(under: limit), "\(state)")
                if !other.isReadable, other.refusesFor == nil, id != state.active {
                    #expect(other.week.map { $0.used >= limit } ?? false || other.others.contains { $0.used >= limit }, "\(state)")
                }
            }
        }
    }

    @Test func itOnlyMovesToAnAccountItCanReadThatIsNotChargedFor() {
        for (state, decision) in Self.decided {
            let choice = decision.account
            guard let id = choice.account, id != state.active else { continue }
            let account = state.accounts.first { $0.id == id }!
            #expect(account.isReadable && !account.isGone, "\(state)")
            if case .wait = choice { #expect(!account.bills, "\(state)") }
            if case .lastPoints = choice { #expect(state.isSafe(account), "\(state)") }
        }
    }

    @Test func movingWhereItSaysChangesNothing() {
        for (state, decision) in Self.decided {
            let choice = decision.account
            var moved = state
            moved.active = choice.account ?? state.active
            let next = Decision(moved).account
            // Leaving an account it can't read can change how long the wait is, never where.
            if case .wait = choice, case .wait = next, next.account == choice.account { continue }
            #expect(next == choice, "\(state)")
        }
    }

    @Test func anAccountThatIsTurnedAwayChangesNothing() {
        var random = Seeded(9)
        for (state, decision) in Self.decided {
            var more = state
            more.accounts.append(.init(id: "gone", week: .init(used: random.hours(0...100), ends: random.hours(1...167)),
                                       isReadable: Bool.random(using: &random), refusesFor: .infinity))
            more.credits.append(.init(id: "gone", account: "gone", kind: .refill, expires: random.hours(1...300)))
            #expect(Decision(more) == decision, "\(state)")
        }
    }

    @Test func theChartUsesACreditNowOnlyWhenBurnDoes() {
        for (state, decision) in Self.decided {
            let charted = decision.forecast.credits.first { $0.at <= Room.dust }?.credit
            guard charted != decision.credit else { continue }
            // The one gap: a credit that works only at 100% waits for its account's last points.
            let credit = state.credits.first { $0.id == charted }
            #expect(credit?.needsFull == true && decision.account == .lastPoints(credit!.account), "\(state)")
        }
    }

    /// The times without a plan are in order. Two that touch are one paid for and one not, else they are one.
    @Test func theEmptyTimesFollowEachOther() {
        for (state, decision) in Self.decided {
            let empty = decision.forecast.empty
            #expect(empty.allSatisfy { 0 <= $0.from && $0.from < $0.to && ($0.to <= Forecast.length + 0.01 || $0.to == .infinity) },
                    "\(state)")
            #expect(zip(empty, empty.dropFirst()).allSatisfy { a, b in
                a.to < b.from || (a.to == b.from && (a.paid == nil) != (b.paid == nil))
            }, "\(state)")
        }
    }

    /// The chart is empty now exactly when no plan takes work now, so it never says paid while a plan still works.
    @Test func theChartIsEmptyNowOnlyWhenNoPlanTakesWork() {
        var checked = 0
        for (state, decision) in Self.decided where state.accounts.allSatisfy({ $0.isReadable && $0.week != nil }) {
            // A credit refills only the week, so another limit of its account can still stop work.
            let refilled = Set(decision.forecast.credits.filter { $0.at <= Room.dust }.map(\.credit))
            let owners = Set(state.credits.filter { refilled.contains($0.id) }.map(\.account))
            let works = switch decision.account {
            case .use, .lastPoints: true
            default: state.accounts.contains { account in
                owners.contains(account.id) && account.others.allSatisfy { $0.used < state.limit(account) }
            }
            }
            checked += 1
            #expect((decision.forecast.empty.first?.from == 0) != works, "\(state)")
        }
        #expect(checked > 1_000)
    }

    /// The room ahead starts at what is left now, never goes back in time or below nothing, and rises only at a
    /// refill or a credit.
    @Test func theRoomAheadIsTheTwoWeeksAhead() {
        for (state, decision) in Self.decided {
            let left = decision.forecast.left
            let rises = Set(decision.forecast.refills + decision.forecast.credits.map(\.at))
            #expect(left.first?.at == 0 && left.last?.at == Forecast.length, "\(state)")
            for (from, to) in zip(left, left.dropFirst()) {
                #expect(to.at >= from.at && to.points >= -Room.dust, "\(state)")
                #expect(to.points <= from.points + Room.dust || (to.at == from.at && rises.contains(to.at)), "\(state)")
            }
        }
    }

    /// The ideal is only the first slope of the taut string, so one steady pace wastes nothing only where the string
    /// stays straight: one account that can work now, no credit and no paid target, and the owner's fastest hour
    /// fast enough to finish its week in time. Another account ending later, a credit, a block, a target or that cap
    /// bends the string, and the forecast at its first slope can't reach 0.
    @Test func atTheIdealPaceNothingUnderTheSwitchPointIsThrownAway() {
        var checked = 0
        for (state, decision) in Self.decided {
            let planned = state.accounts.filter { $0.week != nil && !$0.isGone }
            guard planned.count == 1, let account = planned.first, let week = account.week, state.credits.isEmpty,
                  state.payer == nil, account.refusesFor == nil, account.others.allSatisfy({ $0.used < state.switchPoint }),
                  week.used < state.switchPoint,
                  let fastest = state.history.fastestHour, fastest >= (state.switchPoint - week.used) / week.ends
            else { continue }
            checked += 1
            // A last day at the ideal, so the forecast is at that pace. It is slower than the fastest hour, which stays.
            var steady = state
            steady.history = History(hours: state.history.hours + Array(repeating: decision.ideal, count: 24))
            // The pace aims at the switch point, so all that can go is what is past it, at each refill.
            let forecast = Decision(steady).forecast, spared = (100 - state.switchPoint) * account.size
            #expect(forecast.lost < spared * Double(forecast.refills.filter { $0 <= Room.week }.count) + 0.01, "\(state)")
        }
        #expect(checked > 40)
    }

    /// Kept to as it changes, the ideal lasts: with room to burn now, work never stops. A credit's room is only a plan.
    @Test func keepingToTheIdealNeverRunsDry() {
        var checked = 0
        for (state, decision) in Self.decided where state.payer == nil && state.credits.isEmpty {
            guard case .use = decision.account, decision.ideal > 0 else { continue }
            checked += 1
            #expect(decision.idealForecast.empty.allSatisfy { $0.to - $0.from < 0.01 }, "\(state)")
        }
        #expect(checked > 100)
    }
}

private extension State {
    static func seeded(_ random: inout Seeded) -> State {
        func used() -> Double { [0, 20, 60, 97.9, 98, 98.5, 100, 100, 100].randomElement(using: &random)! }
        func chance(_ share: Double) -> Bool { random.hours(0...1) < share }
        let ids = Array(["a", "b", "c", "d"].prefix(Int.random(in: 1...4, using: &random)))
        return State(
            accounts: ids.map { id in
                Account(id: id, week: chance(0.95) ? .init(used: used(), ends: random.hours(1...167)) : nil,
                        others: chance(0.2) ? [.init(used: used(), ends: random.hours(0.1...5))] : [], isReadable: chance(0.8),
                        refusesFor: chance(0.1) ? .infinity : chance(0.1) ? random.hours(0.1...100) : nil, bills: chance(0.4))
            },
            active: chance(0.95) ? ids.randomElement(using: &random) : nil,
            credits: (0..<Int.random(in: 0...3, using: &random)).map {
                Credit(id: "credit\($0)", account: ids.randomElement(using: &random)!, kind: chance(0.5) ? .refill : .newWeek,
                       expires: random.hours(0...300), needsFull: chance(0.4))
            },
            payer: chance(0.5) ? ids.randomElement(using: &random) : nil,
            history: History(hours: (0..<48).map { _ in random.hours(0...3) }), lastHour: .steady(random.hours(0...5))
        )
    }
}
