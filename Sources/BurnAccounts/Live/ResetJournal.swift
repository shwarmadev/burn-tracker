import BurnCore
import Foundation

/// The reset journal and its lock, one file each: what `CreditSender` sent and what came of it.
public enum ResetJournal {
    public static let file = "automatic-reset-journal.json", lock = "automatic-reset.lock"
    /// How long after a request a new answer is taken to show whether it landed.
    static let answerWindow: TimeInterval = 600
    /// How soon after a request the same credit may be asked for again.
    static let shortestGap: TimeInterval = 60
    /// How long a credit waits after "nothing to reset".
    static let holdTime: TimeInterval = 600
    /// How long after a use the provider's list may still show that credit as unspent. Past this the list is right.
    static let spentWindow: TimeInterval = 3_600
    /// An answer whose week ends within this long is treated as last week's: the reset could land after the rollover,
    /// when its 100% is gone. The answer after the rollover decides instead.
    static let rolloverMargin: TimeInterval = 60
    static let holdSuffix = "hold"

    /// An optional field is missing in an entry an older build wrote or rewrote.
    struct Entry: Codable {
        let requestID: String
        var started: Date
        var lastAttempt: Date
        var state: String
        /// The credit asked for. Nil too when Codex listed only a count, and so picks it itself.
        var creditID: String?
        /// Resets that credit had left just before.
        var creditLeft: Int?
        /// When the answer arrived, or the last send when a later list proved the use. Missing while there is neither.
        var completed: Date?
        /// When the credit asked for expires, saved when the attempt opens.
        var creditExpires: Date?
        /// On the account's hold entry (`holdSuffix`) only: after the provider refused, no new attempt goes before this
        /// time. Missing: no hold.
        var holdUntil: Date?
        /// The use as ordered (`CreditFact.id`), and the week its last order was decided on.
        var factID: String?
        var weekUsed: Double?
        var weekEnds: Date?
        /// Once complete: a later answer's list showed the use, so no answer after that can be late with it.
        var listShowed: Bool?
    }

    static func load(_ path: URL) throws -> [String: Entry] {
        guard FileManager.default.fileExists(atPath: path.path) else { return [:] }
        return try JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: path))
    }

    static func save(_ journal: [String: Entry], _ path: URL) throws {
        try JSONEncoder().encode(journal).write(to: path, options: .atomic)
    }

    /// True while the journal at `path` holds an attempt for this account that is still open (`CreditAttempt.open`),
    /// or can't be read (then nobody can tell, so callers wait). A missing journal is false.
    public static func attemptOpen(_ tool: Tool, account: String, journal path: URL, now: Date = Date()) -> Bool {
        guard let journal = try? load(path) else { return true }
        return CreditAttempt.all(in: journal, tool, account).contains { $0.open(now) }
    }
}
