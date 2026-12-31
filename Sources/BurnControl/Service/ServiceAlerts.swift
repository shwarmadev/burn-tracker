import BurnAccounts
import BurnCore
import Foundation

/// Judges each pass that polled for the alerts a person gets, and hands the due ones to the delivery.
@MainActor
final class ServiceAlerts {
    private let accounts: any Accounts, inbox: URL
    private let delivery: AlertDelivery, relay: AlertRelay

    init(folder: ControlFolder, accounts: any Accounts, delivery: AlertDelivery, relay: AlertRelay) {
        (self.accounts, inbox) = (accounts, folder.inbox)
        (self.delivery, self.relay) = (delivery, relay)
    }

    /// The tool's alerts still waiting for the menu app, after a pass that took a poll. `outcome` is what the pass
    /// decided, and `settings` what the service last read: both nil when the settings couldn't be.
    func check(_ tool: Tool, _ outcome: Outcome?, target: Report.Target?, settings: BurnConfiguration?, now: Date) -> [Report.Alert] {
        if tool != .antigravity {
            delivery.update { book in
                let signIns = book.signIn.check(tool, polled(tool))
                // Each also shows on the computers `other_computers` names. Queued before the book is saved: a crash
                // between the two sends it twice, never not at all.
                for alert in signIns {
                    guard let account = alert.account else { continue }
                    relay.enqueue(RelayedAlert(id: alert.id, kind: "signIn", tool: tool), account: account, now: now)
                }
                relay.keep(tool, only: book.signIn.waiting(tool))
                let outage = book.outage[tool.rawValue, default: OutageAlerts()]
                    .check(tool, Availability(outcome, now: now), now: now, zone: settings?.timeZone ?? .current)
                let budget = tool == .claude ? book.budget.check(target) : nil
                return signIns + [outage, budget].compactMap(\.self)
            }
        }
        // Unreadable settings name no host, which is not the same as none: the relay's queue waits for them.
        if let settings { relay.poll(hosts: settings.hosts, now: now) }
        return waiting.filter { $0.tool == tool }
    }

    /// Takes the alerts other computers sent, and shows by itself what the menu app isn't there to.
    func deliver() -> [Report.Alert] {
        delivery.update { _ in ControlNotify.take(inbox: inbox, limit: AlertRelay.keep).map(\.controlAlert) }
        return waiting
    }

    func stop() { relay.stop() }

    /// By the IDs the report has, which a click on the alert looks up.
    private func polled(_ tool: Tool) -> [SignInAlerts.Polled] {
        let read = accounts.lastRead
        return switch tool {
        case .claude: (read.claude ?? []).map {
            ($0.accountUUID.lowercased(), $0.email, SignInAlerts.login($0))
        }
        case .codex: (read.codex ?? []).map { ($0.accountID, $0.email, SignInAlerts.login($0)) }
        case .antigravity: []
        }
    }

    private var waiting: [Report.Alert] {
        delivery.published.map {
            Report.Alert(id: $0.id, tool: $0.tool, title: $0.title, body: $0.body,
                         signIn: $0.remote == true ? nil : $0.account)
        }
    }
}
