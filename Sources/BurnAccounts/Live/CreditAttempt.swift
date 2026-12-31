import BurnCore
import Foundation

/// What one answer shows of an account: its week, and the uses each credit has left.
struct CreditListing: Sendable {
    let at: Date
    let week: UsageWindow?
    /// The credits it says enough of to use.
    let credits: [ResetCredit]
    /// Every credit's ID, when it named them all: one that isn't there left the list.
    let ids: Set<String>?
    /// What leaves the list was used. Not Claude's grants: a paused one leaves it with uses left.
    let goneIsUsed: Bool
    /// Uses left in all: a Codex answer may say only this. Claude's always names its grants.
    let count: Int?

    /// One listed with no more than its ID has a use: what is used up isn't listed.
    func left(_ id: String) -> Int { credits.first { $0.id == id }?.left ?? (lists(id) ? 1 : 0) }

    func lists(_ id: String) -> Bool { ids?.contains(id) ?? credits.contains { $0.id == id } }

    /// Its list itself shows `entry`'s use: fewer left than right before it, or gone where that means used.
    func shows(_ entry: ResetJournal.Entry) -> Bool {
        guard let id = entry.creditID else { return (count ?? .max) < (entry.creditLeft ?? 0) }
        return lists(id) ? left(id) < (entry.creditLeft ?? 1) : ids != nil && goneIsUsed
    }

    /// The week `entry` was decided on shows clearly less used than then: more than the meter's own rounding.
    func refilled(since entry: ResetJournal.Entry) -> Bool {
        guard let week, let used = entry.weekUsed else { return false }
        return entry.decided(onWeekEnding: week.resetsAt) && week.utilization < used - 1
    }
}

extension CreditListing {
    /// Nil when the answer left the grants out: omitted is not empty.
    init?(_ usage: ClaudeAccountUsage, at: Date) {
        guard usage.freshness == .fresh, let grants = usage.resetGrants else { return nil }
        self.init(at: at, week: usage.weekly, credits: grants.map(ResetCredit.init(listed:)), ids: Set(grants.map(\.id)),
                  goneIsUsed: false, count: nil)
    }

    /// A poll's answer: how many credits, and their IDs when it named them all.
    init?(_ usage: CodexAccountUsage, at: Date) {
        guard usage.freshness == .fresh, let count = usage.availableResetCredits else { return nil }
        self.init(at: at, week: usage.weekly, credits: [], ids: usage.creditIDs.map(Set.init), goneIsUsed: true, count: count)
    }

    /// The answer read in the session that sends.
    init(_ usage: CodexUsageSnapshot, _ data: Data, at: Date) throws {
        self.init(at: at, week: usage.weekly, credits: try CodexUsageSnapshot.credits(data),
                  ids: usage.creditIDs.map(Set.init), goneIsUsed: true, count: usage.availableResetCredits)
    }
}

extension ResetJournal.Entry {
    /// Its last order was decided on the week ending then. False for an entry that names none.
    func decided(onWeekEnding ends: Date?) -> Bool {
        guard let weekEnds, let ends else { return false }
        return abs(ends.timeIntervalSince(weekEnds)) < 300
    }
}

/// One use of one credit. Every request follows an order, and nothing here goes again by itself. It keeps its request
/// ID from the first request until it is confirmed or dropped, so however often it is ordered it can spend one use.
/// `stays` decides whether an order goes, `end` what became of it:
///
///     new       ordered                                                              -> open
///     open      ten minutes since its last request                                   -> closed
///     either    its credit ordered again                                             -> open, under the same request ID
///     either    an answer shows its use                                              -> complete
///     closed    it can't name its credit, it expired, or Codex still lists it unused -> dropped
struct CreditAttempt: Sendable {
    /// Why an order doesn't go. `yield` waits too, but for another credit's use to show, so the loop may look elsewhere.
    enum Stay: Equatable, Sendable { case used, wait, yield }
    enum End: Equatable, Sendable { case used, dropped }

    let tool: Tool
    let account: String
    /// Nil when only Codex knows which credit it is.
    let expires: Date?
    /// False until its first request.
    let sent: Bool
    var key: String
    var entry: ResetJournal.Entry
    /// The credit as ordered only works on a full week.
    private var needsFull = false
    /// The order starts its count of requests anew: a first one, a person's, or one on another week.
    private(set) var starts = false

    /// A first use of the credit ordered. Its key and the credit's count come from the answer it is sent on (`take`).
    init(_ order: CreditSender.Order, now: Date) {
        tool = order.tool
        account = order.account
        expires = order.credit?.expires
        sent = false
        key = ""
        entry = ResetJournal.Entry(requestID: UUID().uuidString.replacingOccurrences(of: "-", with: ""), started: now,
                                   lastAttempt: now, state: "pending", creditID: order.credit?.grant)
        entry.creditExpires = expires
    }

    /// One the journal holds, under `<tool>:<account>:<expiry>:<count>`. Nil for an account's hold.
    init?(key: String, entry: ResetJournal.Entry) {
        let parts = key.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 4, let tool = Tool(rawValue: parts[0].lowercased()) else { return nil }
        self.tool = tool
        account = String(parts[1])
        expires = entry.creditExpires
            ?? TimeInterval(parts[2]).flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
        sent = true
        self.key = key
        self.entry = entry
        // An older build saved the figure as it read it, and readings now stop at 100.
        self.entry.weekUsed = entry.weekUsed.map { min($0, 100) }
    }

    /// One account's attempts with no known end, or all the tool's.
    static func unresolved(in journal: [String: ResetJournal.Entry], _ tool: Tool, _ account: String? = nil) -> [Self] {
        all(in: journal, tool, account).filter { $0.entry.state != "complete" }
    }

    static func all(in journal: [String: ResetJournal.Entry], _ tool: Tool, _ account: String? = nil) -> [Self] {
        journal.sorted { $0.key < $1.key }.compactMap { Self(key: $0.key, entry: $0.value) }.filter { attempt in
            attempt.tool == tool && account.map { $0.caseInsensitiveCompare(attempt.account) == .orderedSame } ?? true
        }
    }

    /// Its last request may still show. Until it can't, no other credit goes on its account, Claude's paid use waits,
    /// and the account stays enrolled. Its credit expiring since says nothing of a request sent before.
    func open(_ now: Date) -> Bool {
        entry.state != "complete" && now.timeIntervalSince(entry.lastAttempt) < ResetJournal.answerWindow
    }

    private func expired(_ now: Date) -> Bool { expires.map { $0 <= now } ?? false }

    /// The use as it was ordered. An entry an older build wrote names only its credit.
    var fact: CreditFact? {
        guard let expires else { return nil }
        let grant = tool == .claude ? entry.creditID : nil
        let id = entry.factID ?? CreditFact.id(account, grant: grant, expires: expires, use: entry.creditLeft ?? 1)
        return CreditFact(id: id, account: account, grant: grant, kind: tool == .claude ? .refill : .newWeek,
                          expires: expires, needsFull: false, usable: false)
    }

    /// Codex tells credits apart by expiry until one is sent, so those that share one are the same to an order.
    func spends(_ credit: CreditFact) -> Bool {
        if let grant = credit.grant { return entry.creditID == grant }
        return expires.map(Self.second) == Self.second(credit.expires)
    }

    /// The order's week and credit. The first order's name for the use stands.
    mutating func order(_ order: CreditSender.Order) {
        needsFull = order.credit?.needsFull ?? false
        starts = order.allowed == .person || !entry.decided(onWeekEnding: order.week?.ends)
        entry.factID = entry.factID ?? order.credit?.id
        entry.weekUsed = order.week?.used
        entry.weekEnds = order.week?.ends
    }

    /// Before a first request: which credit it is and how many are left, as this answer lists them.
    mutating func take(from listing: CreditListing) {
        let same = listing.credits.filter { credit in
            expires.map { abs($0.timeIntervalSince(credit.expires)) < 1 } ?? false
        }
        entry.creditID = same.first { entry.creditID == nil || $0.id == entry.creditID }?.id
        entry.creditLeft = entry.creditID.map(listing.left) ?? listing.count
        key = "\(tool.rawValue):\(account):\(expires.map(Self.second) ?? 0):\(max(1, same.map(\.left).reduce(0, +)))"
    }

    /// Confirmed used, and this answer is the first to show it. Later ones may not: a count climbs back with a new credit.
    func firstShows(in listing: CreditListing?) -> Bool {
        guard entry.state == "complete", entry.listShowed != true, let listing else { return false }
        return listing.at > entry.lastAttempt && listing.shows(entry)
    }

    /// Confirmed used, and no answer has shown it yet. Past `spentWindow` the list is right, whatever it shows.
    private func hidden(from listing: CreditListing, now: Date) -> Bool {
        let age = now.timeIntervalSince(entry.lastAttempt)
        guard entry.state == "complete", entry.listShowed != true, age <= ResetJournal.spentWindow,
              !listing.shows(entry) else { return false }
        // Codex picked it, so only a lower count can show it.
        guard let id = entry.creditID else { return true }
        // Still listed, or not every credit is named.
        guard listing.ids != nil, !listing.lists(id) else { return true }
        // Gone from the list, so only the meter can be late, and use climbs back.
        return age < ResetJournal.answerWindow && !listing.refilled(since: entry)
    }

    /// What became of its requests, as far as the newest answer shows; nil while that isn't known. An answer from before
    /// the last request proves nothing. One refill is one use, so of the account's attempts, all in `among`, it is the
    /// last request's: an earlier one needs the list to show its own.
    func end(_ listing: CreditListing?, among: [CreditAttempt], now: Date) -> End? {
        let newest = listing.flatMap { $0.at > entry.lastAttempt ? $0 : nil }
        let last = !among.contains {
            $0.entry.lastAttempt > entry.lastAttempt && $0.account.caseInsensitiveCompare(account) == .orderedSame
        }
        // A list can lag behind a refill, and a credit that expired leaves it used or not.
        if entry.creditID != nil, let newest,
           last && newest.refilled(since: entry) || !expired(newest.at) && newest.shows(entry) { return .used }
        guard !open(now) else { return nil }
        if entry.creditID == nil || expired(now) { return .dropped }
        // A Codex ID is good for one reset, so letting go of it can't spend two. A Claude grant can have more uses, so
        // its attempt keeps its request ID.
        let shows = entry.lastAttempt.addingTimeInterval(ResetJournal.answerWindow)
        guard tool == .codex, let newest, newest.at >= shows else { return nil }
        return entry.creditID.map(newest.lists) == true ? .dropped : nil
    }

    /// What keeps the order for it from going on this answer; nil when it goes.
    func stays(_ listing: CreditListing?, among: [CreditAttempt], mayGo: Bool, now: Date) -> Stay? {
        if sent, end(listing, among: among, now: now) == .used { return .used }
        guard !expired(now), let listing, !sent || listing.at > entry.lastAttempt, let week = listing.week,
              stands(week, now: now) else { return .wait }
        if among.contains(where: { $0.hidden(from: listing, now: now) }) { return .yield }
        // A request never rests on a reading older than the decision would take.
        guard mayGo, (0...Report.ToolReport.freshFor).contains(now.timeIntervalSince(listing.at)) else { return .wait }
        // Codex may list only a count, and then it picks, or only some credits. A paused Claude grant leaves the list.
        guard let credit = listing.credits.first(where: { $0.id == entry.creditID }) else {
            return expires == nil || sent && listing.ids == nil ? nil : .wait
        }
        return credit.usableNow && (!needsFull || week.utilization >= 100) ? nil : .wait
    }

    /// Still the week it was ordered on, and not about to refill itself.
    private func stands(_ week: UsageWindow, now: Date) -> Bool {
        guard let ends = week.resetsAt, ends.timeIntervalSince(now) > ResetJournal.rolloverMargin else { return false }
        guard entry.weekEnds != nil else { return true }
        return entry.decided(onWeekEnding: ends) && week.utilization >= (entry.weekUsed ?? 0)
    }

    private static func second(_ date: Date) -> Int { Int(date.timeIntervalSince1970) }
}
