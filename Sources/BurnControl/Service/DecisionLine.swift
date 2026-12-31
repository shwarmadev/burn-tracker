import BurnAccounts
import BurnCore
import BurnLogic
import Foundation

/// One plain `service.log` line for a change of decision: time, tool, old and new action, and the readings behind it.
struct DecisionLine {
    let words: String
    let readings: String
    /// The words without a wait's hours, which shrink every pass: only a new action or account is a change.
    private let action: String

    init(_ decision: Decision, poll: Poll) {
        words = Self.words(decision, hours: true)
        action = Self.words(decision, hours: false)
        readings = poll.readings.map(Self.reading).joined(separator: ", ")
    }

    /// Nil when the decision is the same as last time.
    func text(after old: DecisionLine?, tool: Tool, now: Date) -> String? {
        guard action != old?.action else { return nil }
        let time = now.formatted(.iso8601)
        return "\(time) \(tool.rawValue) \(old?.words ?? "start") -> \(words); \(readings)"
    }

    private static func words(_ decision: Decision, hours: Bool) -> String {
        if let credit = decision.credit { return "credit \(credit)" }
        return switch decision.account {
        case .use(let id): "use \(id)"
        case .lastPoints(let id): "last points \(id)"
        case .pay(let id): "pay \(id)"
        case .wait(let id, let left):
            hours ? "wait \(id) \(left.formatted(.number.precision(.fractionLength(1))))h" : "wait \(id)"
        case .unknown: "unknown"
        }
    }

    private static func reading(_ reading: Reading) -> String {
        let windows = reading.windows.map { "\($0.name) \($0.used.formatted(.number.precision(.fractionLength(1))))%" }
        let login = reading.login == .ok ? [] : ["\(reading.login)"]
        let refusal = reading.refusal.map { ["refusing (\($0.source))"] } ?? []
        return ([reading.account] + windows + login + refusal).joined(separator: " ")
    }
}
