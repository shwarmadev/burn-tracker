import BurnCore
import BurnLogic
import Foundation
import os

/// Preparing a credit failed, so nothing was sent.
public struct ResetNotSent: Error {
    public let reason: any Error
    public init(reason: any Error) { self.reason = reason }
}

/// Spends one credit someone else chose, under the reset journal and its lock. It may refuse, never choose: no other
/// account, no other credit, no policy.
public actor CreditSender {
    struct Order: Sendable {
        enum Allowed: Equatable, Sendable { case automatic(Basis), person }
        let tool: Tool
        let account: String
        /// Nil only for a Codex count with no expiries: then Codex picks.
        let credit: CreditFact?
        /// The week the order was decided on.
        let week: Window?
        let allowed: Allowed
    }

    /// Sees the limits read in the sending session; names the credit (nil lets Codex pick) or throws to send nothing.
    typealias Pick = @Sendable (CodexUsageSnapshot, Data) throws -> String?
    /// Asked last before anything is saved or sent: config.json read again, the hold, and who allowed it.
    typealias MayGo = @Sendable (_ tool: Tool, _ account: String, _ allowed: Order.Allowed) -> Bool

    private enum Answer { case reset, alreadyUsed, notReady(CreditAnswer.Reason) }

    /// The order was decided without a request.
    private struct Unsent: Error { let why: CreditAttempt.Stay }

    let directory: URL
    private let claudeLogin: @Sendable (_ account: String) async throws -> Data
    private let claudeReset: @Sendable (_ login: Data, _ account: String, _ grant: String, _ requestID: String) async throws
        -> ClaudeResetOutcome
    private let codex: @Sendable (_ account: String, _ requestID: String, _ pick: @escaping Pick) async throws
        -> CodexResetCreditOutcome
    private let clock: @Sendable () -> Date
    private var path: URL { directory.appending(path: ResetJournal.file) }

    init(directory: URL, claudeLogin: @escaping @Sendable (String) async throws -> Data,
         claudeReset: @escaping @Sendable (Data, String, String, String) async throws -> ClaudeResetOutcome,
         codex: @escaping @Sendable (String, String, @escaping Pick) async throws -> CodexResetCreditOutcome,
         clock: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.claudeLogin = claudeLogin
        self.claudeReset = claudeReset
        self.codex = codex
        self.clock = clock
    }

    /// The real transports: the login Claude's poll reads and the reset client; Codex's vaulted login in a scratch home.
    public static func live(directory: URL, claude: ClaudeAccountService, codex: any CodexAccountServicing,
                            store: ConfigurationStore) -> CreditSender {
        let client = ClaudeResetClient()
        return CreditSender(directory: directory, claudeLogin: { account in
            try await claude.creditLogin(account, enrolled: store.load().claudeProfiles)
        }, claudeReset: { try await client.reset(profileData: $0, account: $1, grantID: $2, requestID: $3) },
        codex: { account, requestID, pick in
            guard let profile = try store.load().codexProfiles.first(where: { $0.accountID == account }) else {
                throw ResetNotSent(reason: CodexAccountServiceError.credentialUnavailable)
            }
            return try await codex.consumeCredit(profile: profile, requestID: requestID, choose: pick)
        })
    }

    /// Exactly this account and this credit, or nothing. A credit asked for before and still unresolved goes again under
    /// its own request ID; while another's request may still show, none goes. `listing` is the poll the order rests on:
    /// Claude's goes on it, Codex's on what its own session reads.
    func send(_ order: Order, listing: CreditListing?, mayGo: @escaping MayGo) async -> CreditAnswer {
        guard let lock = try? ApplicationLock.acquire(at: directory.appending(path: ResetJournal.lock)) else {
            return .kept(.busy)
        }
        defer { lock.release() }
        // Nothing is said of an order that names no credit.
        func spends(_ attempt: CreditAttempt) -> Bool { order.credit.map(attempt.spends) ?? false }
        let used = judge(order.tool, order.account) { _ in listing }
        guard used.isEmpty else {
            return order.allowed == .person || used.contains { spends($0) } ? .done : .kept(.settling)
        }
        guard let journal = try? ResetJournal.load(path) else { return .kept(.noJournal) }
        let now = clock(), unresolved = CreditAttempt.unresolved(in: journal, order.tool, order.account)
        // One that can't name its credit never goes again: a second request could spend a second one.
        let earlier = unresolved.first { $0.entry.creditID != nil && spends($0) }
        guard !unresolved.contains(where: { $0.open(now) && $0.key != earlier?.key }),
              earlier.map({ now.timeIntervalSince($0.entry.lastAttempt) >= ResetJournal.shortestGap }) ?? true else {
            return .kept(.settling)
        }
        let hold = Self.holdKey(order.tool, order.account)
        let held = journal.filter { $0.key.caseInsensitiveCompare(hold) == .orderedSame }.compactMap(\.value.holdUntil).max()
        if earlier == nil, let held, now < held { return .kept(.turnedDown, certain: true) }
        var attempt = earlier ?? CreditAttempt(order, now: now)
        attempt.order(order)
        return await request(attempt, allowed: order.allowed, listing: listing, mayGo: mayGo)
    }

    /// Closes every unresolved attempt the newest answers decide, and sends nothing. Answers the credits it just
    /// confirmed used.
    func settle(_ tool: Tool, listing: (_ account: String) -> CreditListing?) -> [CreditFact] {
        guard let lock = try? ApplicationLock.acquire(at: directory.appending(path: ResetJournal.lock)) else { return [] }
        defer { lock.release() }
        return judge(tool, listing: listing).compactMap(\.fact)
    }

    /// Under the lock. Records which confirmed uses the lists now show, and settles the unresolved ones. A list proves
    /// the use, not when: the last request is the latest it can have been, so a limit since is real.
    private func judge(_ tool: Tool, _ account: String? = nil, listing: (String) -> CreditListing?) -> [CreditAttempt] {
        guard let journal = try? ResetJournal.load(path) else { return [] }
        let now = clock()
        let all = CreditAttempt.all(in: journal, tool, account)
        let shown = all.filter { $0.firstShows(in: listing($0.account)) }
        if !shown.isEmpty { write { journal in for use in shown { journal[use.key]?.listShowed = true } } }
        return CreditAttempt.unresolved(in: journal, tool, account).filter { attempt in
            switch attempt.end(listing(attempt.account), among: all, now: now) {
            case .used: return close(attempt, at: attempt.entry.lastAttempt) == .done
            case .dropped: write { $0[attempt.key] = nil }
            case nil: break
            }
            return false
        }
    }

    private func request(_ attempt: CreditAttempt, allowed: Order.Allowed, listing: CreditListing?,
                         mayGo: @escaping MayGo) async -> CreditAnswer {
        let path = path, clock = clock, tool = attempt.tool, account = attempt.account
        let saved = OSAllocatedUnfairLock(initialState: CreditAttempt?.none)
        // Decided on `listing`, `mayGo` with it, then saved. Nothing is awaited from here to the request.
        let commit: @Sendable (CreditListing?) throws -> String? = { listing in
            var sending = attempt
            let all = CreditAttempt.all(in: try ResetJournal.load(path), tool, account)
            // The time is read last: a wait on the hold or on the settings' lock counts against the reading's age.
            let may = mayGo(tool, account, allowed), now = clock()
            if let listing, !sending.sent { sending.take(from: listing) }
            if let why = sending.stays(listing, among: all, mayGo: may, now: now) { throw Unsent(why: why) }
            if sending.starts { sending.entry.started = now }
            sending.entry.lastAttempt = now
            try Self.update(path) { journal in
                // Two credits that expire together may count the same.
                if !sending.sent, journal[sending.key] != nil { sending.key += ":" + sending.entry.requestID }
                journal[sending.key] = sending.entry
            }
            saved.withLock { [sending] in $0 = sending }
            return sending.entry.creditID
        }
        let answer: Answer
        do {
            switch tool {
            case .claude:
                let login = try await claudeLogin(account)
                let grant = try commit(listing) ?? ""
                answer = switch try await claudeReset(login, account, grant, attempt.entry.requestID) {
                case .reset: .reset
                case .alreadyUsed: .alreadyUsed
                case .notLimited: .notReady(.nothingToReset)
                case .cooldown, .ineligible: .notReady(.turnedDown)
                case .unavailable: throw ClaudeResetClientError.invalidResponse
                }
            case .codex:
                answer = switch try await codex(account, attempt.entry.requestID, { usage, data in
                    try commit(CreditListing(usage, data, at: clock()))
                }) {
                case .reset: .reset
                case .alreadyRedeemed: .alreadyUsed
                case .nothingToReset: .notReady(.nothingToReset)
                case .noCredit: .notReady(.noCredit)
                }
            case .antigravity:
                return .kept(.noCredit)
            }
        } catch {
            let reason = (error as? ResetNotSent)?.reason ?? error
            if let unsent = reason as? Unsent { return finish(attempt, unsent.why) }
            if let sending = saved.withLock({ $0 }) {
                // The client checks these before it sends anything; any other error came after the request.
                guard [.invalidProfile, .loginExpired, .invalidIdentifier].contains(reason as? ClaudeResetClientError),
                      write({ $0[sending.key] = attempt.sent ? attempt.entry : nil }) else { return .unsure }
            }
            return Self.notSent(reason)
        }
        guard let sent = saved.withLock({ $0 }) else { return .unsure }
        let at = clock()
        switch answer {
        case .reset, .alreadyUsed:
            return close(sent, at: at)
        case .notReady(let reason):
            // After a request with no answer it may mean that one landed.
            if attempt.sent { return .unsure }
            var until = at.addingTimeInterval(ResetJournal.holdTime)
            if let expires = attempt.expires, expires < until { until = min(at.addingTimeInterval(60), expires) }
            let held = write { [until] journal in
                journal[sent.key] = nil
                journal[Self.holdKey(tool, account)] = ResetJournal.Entry(requestID: "", started: at, lastAttempt: at,
                                                                          state: "complete", holdUntil: until)
            }
            return held ? .kept(reason, certain: true) : .unsure
        }
    }

    /// The answer to an order that sent nothing.
    private func finish(_ attempt: CreditAttempt, _ why: CreditAttempt.Stay) -> CreditAnswer {
        switch why {
        case .used: close(attempt, at: attempt.entry.lastAttempt)
        // Another credit's use can hold this one back for an hour: refused, so the loop goes on without it.
        case .yield: .kept(.settling, certain: true)
        case .wait: .kept(attempt.sent ? .settling : .notNow)
        }
    }

    /// Confirmed used. For Claude the entry also makes the account's older limit notes untrue (`ClaudeRefills`).
    private func close(_ attempt: CreditAttempt, at: Date) -> CreditAnswer {
        var entry = attempt.entry
        entry.state = "complete"
        entry.completed = at
        return write { [entry] in $0[attempt.key] = entry } ? .done : .unsure
    }

    @discardableResult
    private func write(_ change: (inout [String: ResetJournal.Entry]) -> Void) -> Bool {
        (try? Self.update(path, change)) != nil
    }

    private static func update(_ path: URL, _ change: (inout [String: ResetJournal.Entry]) -> Void) throws {
        var journal = try ResetJournal.load(path)
        change(&journal)
        try ResetJournal.save(journal, path)
    }

    private static func holdKey(_ tool: Tool, _ account: String) -> String {
        "\(tool.rawValue):\(account):\(ResetJournal.holdSuffix)"
    }

    private static func notSent(_ reason: any Error) -> CreditAnswer {
        switch reason {
        case CodexAppServerError.signedOut, CodexAppServerError.unsupportedAccount,
             CodexAccountServiceError.credentialUnavailable, CodexAccountServiceError.identityMismatch,
             ClaudeAccountServiceError.credentialMissing, ClaudeResetClientError.invalidProfile:
            .kept(.signedOut, certain: true)
        case CodexResetError.accessTokenExpiresSoon, ClaudeResetClientError.loginExpired: .kept(.tokenExpiring)
        default: .kept(.unread)
        }
    }
}
