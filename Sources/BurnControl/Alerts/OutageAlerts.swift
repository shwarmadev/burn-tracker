import BurnCore
import BurnLogic
import Foundation

/// Whether work on one tool can go on, as the pass that just ran decided it.
enum Availability: Equatable {
    /// An account takes work within its plan.
    case usable
    /// Every plan is empty and Burn may pay.
    case paying
    /// It can't be told: accounts unread, none signed in, or only the last few percent left.
    case unknown
    /// Every account is out. `until`: when work can go on again.
    case out(until: Date)
    /// Every account is out and Burn may not pay, but the provider will charge the one in use: work goes on, paid for.
    case paidNext

    init(_ outcome: Outcome?, now: Date) {
        func reads(_ id: String) -> Bool { outcome?.state.accounts.first { $0.id == id }?.isReadable == true }
        self = switch outcome?.decision.account {
        case .use(let id): reads(id) ? .usable : .unknown
        case .pay(let id): reads(id) ? .paying : .unknown
        case .wait:
            if let hours = outcome?.decision.resumes, hours.isFinite,
               outcome?.state.accounts.allSatisfy({ $0.isReadable || $0.refusesFor == .infinity }) == true {
                outcome?.isCharged == true ? .paidNext : .out(until: now + hours * 3_600)
            } else { .unknown }
        case .lastPoints, .unknown, nil: .unknown
        }
    }
}

private extension Outcome {
    /// Whether the account in use takes work past its plan, known to be charged for.
    var isCharged: Bool {
        poll.readings.first { $0.account == state.active }?.bills == true
            && state.accounts.first { $0.id == state.active }?.refusesFor == nil
    }
}

/// "Claude is out on every account until 9:54am.", or "Claude's plan is used up. Paid usage is next." where work goes on
/// by itself, and "Claude is back." once one can be used. Never for one account running out, a switch or a credit. Watch
/// only alerts too.
struct OutageAlerts: Codable, Equatable {
    /// What a person was last told: `out`, `paidNext`, or `back`, as it is before the first alert.
    private var told: ControlAlert.Kind?
    /// What the last poll said, if not that. A second in a row saying the same tells the person.
    private var heard: ControlAlert.Kind?

    mutating func check(_ tool: Tool, _ availability: Availability, now: Date, zone: TimeZone) -> ControlAlert? {
        let next: ControlAlert.Kind, body: String
        switch availability {
        // Burn paying is no news to a person told that paid use is next: the plan is still used up.
        case .paying where told == .paidNext, .unknown:
            heard = nil
            return nil
        case .usable, .paying: (next, body) = (.back, told == .paidNext ? "\(tool.name)'s plan has room again." : "\(tool.name) is back.")
        case .out(let until): (next, body) = (.out, Self.outText(tool, until: until, now: now, timeZone: zone))
        case .paidNext: (next, body) = (.paidNext, "\(tool.name)'s plan is used up. Paid usage is next.")
        }
        guard next != told ?? .back, next == heard else {
            heard = next == told ?? .back ? nil : next
            return nil
        }
        (told, heard) = (next, nil)
        return ControlAlert(kind: next, tool: tool, title: tool.name, body: body)
    }

    /// "Claude is out on every account until 9:54am.", with the day when it is not today.
    static func outText(_ tool: Tool, until: Date, now: Date, timeZone: TimeZone) -> String {
        guard until > now else { return "\(tool.name) is out on every account." }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.amSymbol = "am"
        formatter.pmSymbol = "pm"
        formatter.dateFormat = calendar.isDate(until, inSameDayAs: now) ? "h:mma" : "EEE h:mma"
        return "\(tool.name) is out on every account until \(formatter.string(from: until))."
    }
}
