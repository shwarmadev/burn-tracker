// How a due alert reaches the person. The judges in AlertBook decide an alert is due, once; this shows it. While
// Burn's menu app runs (it holds menu-app.lock) and has not been refused notifications, the alert goes in the report's
// `alerts` and the app posts it, so a click on a sign-in alert opens the sign-in window. Otherwise osascript posts it.
// One of the two at a time, and an alert is done only once it was shown.
import BurnCore
import Foundation

struct ControlAlert: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case signIn, out, paidNext, back, budget }
    /// Stable for this one alert: the app shows each ID once.
    var id = UUID().uuidString.lowercased()
    let kind: Kind
    let tool: Tool
    /// The account ID (Claude UUID, Codex account ID) for a sign-in on this Mac; nil otherwise.
    var account: String? = nil
    let title: String
    let body: String
    /// From another computer (`burn-control notify`): the sign-in is needed there, not here.
    var remote: Bool? = nil
    /// The Mac that sent a relayed alert, when it said.
    var from: String? = nil

    /// One alert per problem: the same kind, tool and account, from the same Mac. Two budget alerts with different
    /// words are two months' warnings.
    func sameProblem(as other: ControlAlert) -> Bool {
        kind == other.kind && tool == other.tool && account == other.account
            && (remote ?? false) == (other.remote ?? false) && from == other.from
            && (kind != .budget || body == other.body)
    }
}

/// What a person has been told, and the alerts still to reach them. One file: what was told and the alert that tells it
/// are saved together, so a crash never leaves one without the other.
struct AlertBook: Codable, Equatable {
    static let keepDone = 200

    var signIn = SignInAlerts()
    /// By tool.
    var outage: [String: OutageAlerts] = [:]
    var budget = BudgetAlerts()
    private(set) var pending: [ControlAlert] = []
    /// The IDs already handled, the newest last.
    private(set) var done: [String] = []

    /// An ID seen before is ignored, so a repeated `notify` shows nothing new. A second alert for a problem already
    /// waiting (`sameProblem`) counts as handled with the first.
    mutating func add(_ alerts: [ControlAlert]) {
        for alert in alerts where !done.contains(alert.id) && !pending.contains(where: { $0.id == alert.id }) {
            if pending.contains(where: { $0.sameProblem(as: alert) }) { markDone(alert) } else { pending.append(alert) }
        }
    }

    /// Takes out the alerts `handled` says reached the person.
    mutating func settle(_ handled: (ControlAlert) -> Bool) {
        let reached = pending.filter(handled)
        pending.removeAll { alert in reached.contains { $0.id == alert.id } }
        reached.forEach { markDone($0) }
    }

    private mutating func markDone(_ alert: ControlAlert) { done = Array((done + [alert.id]).suffix(Self.keepDone)) }
}

@MainActor
final class AlertDelivery {
    typealias Notice = (title: String, body: String)

    private let file: URL
    private let appRunning: @MainActor () -> Bool
    private let appState: @MainActor () -> AppAlertRecord
    /// Posts through osascript; true once it did.
    private let script: @MainActor (Notice) async -> Bool
    private let now: @MainActor () -> ContinuousClock.Instant
    private var book: AlertBook
    /// What the file holds: the book, unless its last write failed.
    private var saved: AlertBook
    /// The alerts in the notice osascript is posting, one notice at a time, and the task that posts it.
    private var posting: [ControlAlert] = []
    private(set) var post: Task<Void, Never>?
    /// Set by a notice that did not post.
    private var retryAt: ContinuousClock.Instant?
    static let retryAfter: Duration = .seconds(60)

    /// A missing file, or one this build can't read, reads as nothing told.
    init(
        file: URL,
        appRunning: @escaping @MainActor () -> Bool,
        appState: @escaping @MainActor () -> AppAlertRecord,
        script: @escaping @MainActor (Notice) async -> Bool,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { .now }
    ) {
        (self.file, self.appRunning, self.appState) = (file, appRunning, appState)
        (self.script, self.now) = (script, now)
        saved = StateFile.read(file) ?? AlertBook()
        book = saved
    }

    /// For the menu app: the alerts not shown yet, without the ones osascript is posting now.
    var published: [ControlAlert] { book.pending.filter { alert in !posting.contains { $0.id == alert.id } } }

    /// Judges against the book, then saves what was told and the alerts due in one write, before any is shown.
    func update(_ judge: (inout AlertBook) -> [ControlAlert] = { _ in [] }) {
        var next = book
        let due = judge(&next)
        next.add(due)
        save(next)
        step()
    }

    /// Settles what the app has shown, then has osascript post the next notice when the app is not running, was refused,
    /// or could not post it. While the app runs and may post, the alert waits for it. osascript gets one notice per
    /// kind, tool and sender, so a backlog restored with the app closed does not post the same text many times.
    private func step() {
        guard !book.pending.isEmpty else { return }
        let app = appState(), shown = Set(app.shown), failed = Set(app.failed ?? [])
        settle { shown.contains($0.id) }
        guard posting.isEmpty, retryAt.map({ $0 <= now() }) ?? true else { return }
        let fallback = !appRunning() || app.refused
        let scripted = book.pending.filter { fallback || failed.contains($0.id) }
        guard let first = scripted.first else { return }
        posting = scripted.filter { Self.sameNotice(first, $0) }
        post = Task { await sendPosting() }
    }

    /// Settled only once posted, so a stop in between may show the notice twice and never loses it.
    private func sendPosting() async {
        let group = posting, posted = await script(Self.scriptNotice(group[group.count - 1]))
        (posting, post) = ([], nil)
        retryAt = posted ? nil : now() + Self.retryAfter
        guard posted else { return }
        settle { alert in group.contains { $0.id == alert.id } }
        step()
    }

    private func settle(_ reached: (ControlAlert) -> Bool) {
        var next = book
        next.settle(reached)
        save(next)
    }

    /// Alerts osascript posts as one notice, in the newest one's words: same kind and tool, from the same computer.
    static func sameNotice(_ a: ControlAlert, _ b: ControlAlert) -> Bool {
        a.kind == b.kind && a.tool == b.tool && (a.remote == true) == (b.remote == true) && a.from == b.from
    }

    /// osascript cannot open the sign-in window, so its sign-in text says where to go.
    static func scriptNotice(_ alert: ControlAlert) -> Notice {
        // A relayed sign-in keeps its own words: the sign-in is on the computer it names, not in this Burn.
        alert.kind == .signIn && alert.remote != true
            ? (alert.title, "Open Burn Tracker to sign in.")
            : (alert.title, alert.body)
    }

    /// Written whenever the file differs, so a write that failed is tried again on the next look and logged once.
    private func save(_ next: AlertBook) {
        let isRetry = next == book
        book = next
        guard book != saved else { return }
        do {
            try StateFile.write(book, to: file)
            saved = book
        } catch {
            if !isRetry { log("alert state could not be written: \(error)") }
        }
    }
}
