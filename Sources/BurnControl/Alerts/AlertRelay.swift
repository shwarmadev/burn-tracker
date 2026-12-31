// A sign-in alert is also sent to each computer `other_computers` in config.json names, so the one being used shows it: JSON
// on the stdin of its `burn-control notify` (OtherComputer). No outage alert is sent.
import BurnCore
import Foundation

/// What `burn-control notify` takes on stdin. Fixed kinds and tools, short IDs, no free text.
struct RelayedAlert: Codable, Equatable, Sendable {
    let id: String
    let kind: String
    let tool: Tool
    /// The sending computer's name, so the alert can say where to sign in.
    var from: String? = nil

    static let maxBytes = 1024

    /// Nil unless every field is one Burn could have sent.
    static func parse(_ data: Data) -> RelayedAlert? {
        guard data.count <= maxBytes, let alert = try? JSONDecoder().decode(RelayedAlert.self, from: data) else { return nil }
        let idCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        guard (8...64).contains(alert.id.count), alert.id.unicodeScalars.allSatisfy(idCharacters.contains),
              alert.kind == "signIn", alert.tool != .antigravity else { return nil }
        if let from = alert.from, computerName(from) == nil { return nil }
        return alert
    }

    /// A computer's name as shown: letters, digits, spaces and `.-_'`, at most 63 characters. Nil otherwise.
    static func computerName(_ name: String) -> String? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " .-_'\u{2019}"))
        guard (1...63).contains(name.count), name.unicodeScalars.allSatisfy(allowed.contains),
              !name.hasPrefix(" "), !name.hasSuffix(" ") else { return nil }
        return name
    }

    /// How it shows on the receiving computer. The sign-in is needed on the sending one, so no account here:
    /// a click opens Burn with no sign-in chosen.
    var controlAlert: ControlAlert {
        ControlAlert(id: id, kind: .signIn, tool: tool, title: "\(tool.name) sign-in needed",
                     body: "An account needs signing in on \(from ?? "another of your computers").",
                     remote: true, from: from)
    }
}

/// The alerts still to reach another computer. Each goes to every computer named, and waits for one that is asleep or away
/// until it is a day old or its account needs no sign-in any more.
@MainActor
final class AlertRelay {
    /// A computer that couldn't be reached is tried again this long after.
    nonisolated static let retryAfter: TimeInterval = 30 * 60
    nonisolated static let maxAge: TimeInterval = 86_400
    nonisolated static let keep = 40

    typealias Send = @Sendable (_ host: String, _ payload: Data) async -> Bool

    struct Waiting: Codable, Equatable {
        let alert: RelayedAlert
        /// Lowercased. Kept here only, and never sent.
        let account: String
        let since: Date
        /// The computers that have it.
        var sent: Set<String> = []
    }

    private let send: Send
    /// This computer's name, read off the main actor when a batch goes out.
    private let from: @Sendable () -> String?
    /// Where the alerts are kept, so a restart loses none.
    private let file: URL
    /// Oldest first.
    private(set) var waiting: [Waiting]
    /// Tools with alerts from before a restart, whose accounts may have been signed in since: sent once `keep` said.
    private var unchecked: Set<Tool>
    /// By host: the sending under way, and when one last couldn't be reached.
    private(set) var sending: [String: Task<Void, Never>] = [:]
    private var failed: [String: Date] = [:]
    /// The computers named, as of the last poll.
    private var hosts: Set<String> = []
    /// Set by `stop`: nothing new is sent, and a send under way is cut off (its ssh is stopped).
    private var stopped = false

    /// To the other computer's Burn, which ends with 0 once it has the alert.
    nonisolated static func through(_ computer: OtherComputer) -> Send {
        { host, payload in await computer.run("notify", on: host, input: payload)?.status == 0 }
    }

    init(send: @escaping Send, from: @escaping @Sendable () -> String? = { Host.current().localizedName }, file: URL) {
        (self.send, self.from, self.file) = (send, from, file)
        waiting = Self.restore(file)
        unchecked = Set(waiting.map(\.alert.tool))
    }

    func enqueue(_ alert: RelayedAlert, account: String, now: Date) {
        change { $0 = Array(($0 + [Waiting(alert: alert, account: account.lowercased(), since: now)]).suffix(Self.keep)) }
    }

    /// Lets go of the tool's alerts for accounts that need no sign-in any more. `accounts` are those that do, lowercased.
    func keep(_ tool: Tool, only accounts: Set<String>) {
        unchecked.remove(tool)
        change { $0.removeAll { $0.alert.tool == tool && !accounts.contains($0.account) } }
    }

    /// Called once per poll with the computers named now: with none, nothing waits. Each is sent to on its own, so a slow
    /// or dead one never holds up the others, the polling or a switch.
    func poll(hosts: [String], now: Date) {
        self.hosts = Set(hosts)
        failed = failed.filter { self.hosts.contains($0.key) }
        change { $0.removeAll { abs(now.timeIntervalSince($0.since)) >= Self.maxAge } }
        letGo()
        guard !stopped else { return }
        for host in hosts where sending[host] == nil {
            let isDue = failed[host].map { abs(now.timeIntervalSince($0)) >= Self.retryAfter } ?? true
            let batch = waiting.filter { !$0.sent.contains(host) && !unchecked.contains($0.alert.tool) }.map(\.alert)
            guard isDue, !batch.isEmpty else { continue }
            sending[host] = Task { [from] in
                let name = await Self.read(from)
                failed[host] = await deliver(batch, to: host, from: name) ? nil : now
                sending[host] = nil
                letGo()
            }
        }
    }

    /// The service is stopping: send nothing more and cancel the sends under way, without waiting. What is saved stays.
    func stop() {
        stopped = true
        sending.values.forEach { $0.cancel() }
    }

    /// False at the first that didn't arrive: the rest wait with it.
    private func deliver(_ batch: [RelayedAlert], to host: String, from name: String?) async -> Bool {
        for var alert in batch where waiting.contains(where: { $0.alert.id == alert.id }) {
            alert.from = name
            guard let payload = try? JSONEncoder().encode(alert), await send(host, payload), !stopped else { return false }
            change { all in
                for index in all.indices where all[index].alert.id == alert.id { all[index].sent.insert(host) }
            }
        }
        return true
    }

    /// An alert every computer named has is done with.
    private func letGo() { change { $0.removeAll { hosts.isSubset(of: $0.sent) } } }

    /// Saved whenever it differs, before anything more is sent.
    private func change(_ edit: (inout [Waiting]) -> Void) {
        let before = waiting
        edit(&waiting)
        guard waiting != before, !stopped else { return }
        do {
            try PrivateAtomicFile.replace(file, with: JSONEncoder().encode(waiting))
        } catch {
            log("relay queue could not be written: \(error)")
        }
    }

    /// Not `StateFile`: the saved dates are numbers.
    nonisolated private static func restore(_ file: URL) -> [Waiting] {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Waiting].self, from: $0) } ?? []
    }

    /// Off the main actor: the name lookup can be slow.
    nonisolated private static func read(_ from: @Sendable () -> String?) async -> String? {
        from().flatMap(RelayedAlert.computerName)
    }
}
