import Foundation

/// Claude refills the reset journal records, and what they make untrue. A refill is an attempt saved complete, or one
/// the newest answer shows landed (`CreditAttempt.end`), which is saved complete soon after.
struct ClaudeRefills: Sendable {
    /// Each account's latest refill, by lowercased ID.
    private(set) var answered: [String: Date] = [:]
    /// Accounts with no cached reading newer than that, so their old reading is unknown, not out.
    private(set) var unread: Set<String> = []

    init() {}

    init(directory: URL, now: Date, listing: (_ account: String) -> CreditListing?) {
        let journal = (try? ResetJournal.load(directory.appending(path: ResetJournal.file))) ?? [:]
        let all = CreditAttempt.all(in: journal, .claude)
        for attempt in all {
            let landed = attempt.entry.state != "complete"
                && attempt.end(listing(attempt.account), among: all, now: now) == .used
            guard let at = landed ? attempt.entry.lastAttempt : attempt.entry.completed else { continue }
            let account = attempt.account.lowercased()
            answered[account] = max(answered[account] ?? at, at)
        }
        let cache = ClaudeUsageCache.load(directory)
        unread = Set(answered.filter { id, at in (cache?.newest(id)?.updatedAt ?? .distantPast) <= at }.keys)
    }

    /// A limit seen up to the account's last refill says nothing true any more.
    func void(_ block: ClaudeAccountBlock) -> Bool {
        answered[block.accountUUID.lowercased()].map { block.observedAt <= $0 } ?? false
    }

    /// A refilled account with no reading since: its old reading is unknown, never out. A refused or broken login
    /// stays as it is; any newer reading ends this.
    func unknownUntilRead(_ accounts: [ClaudeAccountUsage]) -> [ClaudeAccountUsage] {
        accounts.map { account in
            guard unread.contains(account.accountUUID.lowercased()),
                  account.freshness == .fresh || account.freshness == .stale else { return account }
            var unknown = account
            unknown.freshness = .unavailable
            return unknown
        }
    }
}
