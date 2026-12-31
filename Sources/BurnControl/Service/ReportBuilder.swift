import BurnAccounts
import BurnCore
import BurnLogic
import Foundation

/// Turns one tool's State and Decision into what the menu and the page show. It only changes units: points become
/// percent of every planned account's week together, and hours become dates. Rates stay points per hour, one
/// percent of the smallest plan.
public enum ReportBuilder {
    /// `builder` made `state`, and knows what it leaves out: emails and real expiries. `needsSignIn` holds the
    /// accounts that do. `zone` is for the times a note says.
    public static func tool(_ builder: StateBuilder, state: State, decision: Decision, work: LoggedWork?,
                            needsSignIn: Set<String>, zone: TimeZone, now: Date) -> Report.ToolReport {
        func date(_ hours: Double) -> Date { now.addingTimeInterval(hours * 3_600) }
        let planned = state.planned
        let pool = planned.reduce(0) { $0 + 100 * $1.size }
        let left = planned.reduce(0) { $0 + (100 - $1.week!.used) * $1.size }
        func room(_ ahead: Forecast) -> [Report.Room] {
            ahead.left.map { Report.Room(at: date($0.at), left: $0.points * 100 / pool) }
        }
        // A first reading covers no time, so it has no pace yet.
        let read = state.lastHour.covers != 0
        let day = state.history.pace(overLast: 24)
        // With no day to go by, only what is so already is known: when the plans run out isn't.
        let forecast = decision.forecast, isKnown = day != nil
        let empty = forecast.empty.filter { isKnown || $0.from <= 0 }, charged = state.payer.flatMap { builder.seen[$0]?.reading?.paid }
        func spans(isPaid: Bool) -> [Report.Span] {
            empty.filter { ($0.paid != nil) == isPaid }.map { span in
                let usd = isKnown ? span.paid.flatMap { points in state.price.map { points * $0 } } : nil
                return Report.Span(from: date(span.from), to: span.to < .infinity ? date(span.to) : nil, cost: usd.flatMap { usd in
                    charged.map { Report.Cost(amount: usd / $0.usdPerUnit, currency: $0.currency) }
                })
            }
        }
        // Nor is what a credit still ahead would do to a week.
        let refills = isKnown ? forecast.refills : Set(planned.map(\.week!.ends).filter { $0 <= Forecast.length }).sorted()
        let burn = state.history.paces(overLast: 24).suffix(168), thisHour = hourStart(now)
        let cost = state.price.flatMap { price in HourlyCost(state.history.measured(overLast: 24).map { $0 * price }) }
        return Report.ToolReport(
            tool: builder.tool,
            readAt: builder.readAt,
            pace: decision.pace,
            day: day,
            week: state.history.pace(overLast: 168),
            ideal: decision.ideal,
            zone: Level.zone(ideal: decision.ideal).map { Report.Zone(low: $0.lowerBound, high: $0.upperBound) },
            level: read ? decision.level : nil,
            dayLevel: day.flatMap { Level(pace: $0, ideal: decision.ideal) },
            roomReturns: decision.resumes.map(date),
            left: planned.isEmpty ? nil : left * 100 / pool,
            unused: !isKnown || planned.isEmpty || forecast.refills.first.map { $0 > Room.week } ?? true ? nil : forecast.lost * 100 / pool,
            nextReset: refills.first.map(date),
            active: state.active,
            accounts: state.accounts.map { shown in
                account(shown, tool: builder.tool, email: builder.seen[shown.id]?.reading?.email,
                        paidOff: shown.id == state.payer ? builder.seen[shown.id]?.reading : nil,
                        signedIn: !needsSignIn.contains(shown.id), zone: zone, now: now)
            },
            credits: builder.tool != .antigravity && !builder.creditsRead ? nil
                : builder.held(now: now).map { Report.Credit(expires: $0.expires) },
            paidCost: cost.map { Report.PaidCost(low: $0.low, high: $0.high) },
            usedElsewhere: state.price == nil && builder.isUsedElsewhere(work: work) ? true : nil,
            needsTopUp: state.needsTopUp ? true : nil,
            burn: zip(burn.indices, burn).map { index, pace in
                Report.Burn(at: thisHour - Double(burn.endIndex - 1 - index) * 3_600, pace: pace)
            },
            room: planned.isEmpty ? nil : builder.room(of: planned, now: now),
            forecast: planned.isEmpty ? nil : Report.Forecast(
                dry: spans(isPaid: false),
                paid: spans(isPaid: true),
                refills: refills.map(date),
                credits: forecast.credits.filter { isKnown || $0.at <= 0 }.map { date($0.at) },
                room: isKnown ? room(forecast) : nil,
                idealRoom: isKnown ? room(decision.idealForecast) : nil
            ),
            covers: state.lastHour.covers
        )
    }

    private static func account(_ account: State.Account, tool: Tool, email: String?, paidOff: Reading?, signedIn: Bool,
                                zone: TimeZone, now: Date) -> Report.Account {
        let time = Date.FormatStyle(date: .numeric, time: .shortened, timeZone: zone)
        let note: String? = if !signedIn { "Needs sign-in" }
            else if let hours = account.refusesFor, hours.isFinite {
                "Refusing work until \(time.format(now.addingTimeInterval(hours * 3_600)))"
            }
            else if account.refusesFor != nil { "Refusing work" }
            else if !account.isReadable { "Not read lately" }
            else if paidOff?.needsTopUp == true { "Paid credit is empty" }
            else if let reason = paidOff?.paidOffReason { "Claude has paid usage off: \(reason.replacing("_", with: " "))" }
            else { nil }
        return Report.Account(id: account.id, email: email, left: account.week.map { 100 - $0.used },
                              resets: account.week.map { now.addingTimeInterval($0.ends * 3_600) },
                              signIn: signedIn ? .ok : tool == .antigravity ? .ownApp : .signIn, note: note)
    }
}
