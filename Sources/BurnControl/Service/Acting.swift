import BurnAccounts
import BurnCore
import BurnLogic
import Foundation

/// What a decision asks the service to do now. The recheck compares these, never paces.
/// Nil when it asks for nothing.
public enum Action: Equatable, Sendable {
    case switchTo(String, Mode)
    case credit(id: String, account: String)

    public init?(_ decision: Decision, state: State) {
        if let id = decision.credit, let credit = state.credits.first(where: { $0.id == id }) {
            self = .credit(id: id, account: credit.account)
            return
        }
        let target: (account: String, mode: Mode)? = switch decision.account {
        case .use(let id), .wait(let id, _): (id, .plan)
        case .lastPoints(let id): (id, .lastPoints)
        case .pay(let id): (id, .paid)
        case .unknown: nil
        }
        guard let target, target.account != state.active else { return nil }
        self = .switchTo(target.account, target.mode)
    }

    /// The account it switches to, or whose credit it uses.
    private var target: String {
        switch self {
        case .switchTo(let account, _), .credit(_, let account): account
        }
    }

    /// The accounts it leaves or goes past: the one in use, and for paid use every plan.
    private func passed(_ poll: Poll) -> [String] {
        let all = if case .switchTo(_, .paid) = self { poll.readings.map(\.account) } else { [poll.active].compactMap { $0 } }
        return all.filter { $0 != target }
    }

    /// Whether `poll` read afresh every account this act leans on: its target and those it passes. One it passes needs no
    /// reading when its login was turned down or it refuses work: that is the answer. One in use that Burn never saved
    /// can't be left, so nothing rests on it.
    func rests(on poll: Poll) -> Bool {
        guard !poll.isLoginUnknown else { return false }
        let fresh = Set(poll.readings.filter { $0.at >= poll.at }.map(\.account))
        let useless = Set(poll.readings.filter { $0.login == .rejected || $0.refusal?.holds(at: poll.at) == true }.map(\.account))
        return fresh.contains(target) && passed(poll).allSatisfy { fresh.contains($0) || useless.contains($0) }
    }

    /// When the first of the limits it passes an account for ends: from then on that account may have room.
    func holds(on poll: Poll) -> Date? {
        let passed = passed(poll)
        return poll.readings.filter { passed.contains($0.account) && $0.refusal?.holds(at: poll.at) == true }
            .compactMap { $0.refusal?.until }.min()
    }
}

/// One tool's decision and the poll it rests on, for the report and the log.
struct Outcome {
    var state: State
    var decision: Decision
    var poll: Poll
    /// The logged work it was decided on, for the page to show the same.
    var work: LoggedWork?
    /// The other computers named then, whose work is in it.
    var otherComputers: [String]?

    var action: Action? { Action(decision, state: state) }
}
