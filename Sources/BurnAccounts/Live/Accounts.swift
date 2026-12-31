import BurnCore
import BurnLogic
import Foundation

/// The whole of what the service may ask of the providers. It reads accounts and carries out a switch or a credit
/// safely: it may refuse, never choose. Which account and when is `BurnLogic`'s.
public protocol Accounts: Sendable {
    /// Every enrolled account, one reading each. Nil when config.json can't say which those are.
    func poll(_ tool: Tool) async -> Poll?
    /// Stops unwritten when the live account is no longer `expectActive` or the basis no longer holds.
    func switchTo(_ account: String, tool: Tool, mode: Mode, expectActive: String?, basis: Basis) async -> ActResult
    /// Spends this use: the credit and the week exactly as the deciding poll read them. Stops unsent when the basis no
    /// longer holds.
    func useCredit(_ credit: CreditFact, week: Window?, tool: Tool, basis: Basis) async -> ActResult
    /// Decides the credit requests still without an answer on the last poll, every pass, and sends nothing. Answers the
    /// credits it just confirmed used.
    func settle(_ tool: Tool) async -> [CreditFact]
    func unfinishedSwitch(_ tool: Tool) -> Bool
    func recover(_ tool: Tool) async
    /// Rises on a sign-in save, an enrolment change or a switch: a pass begun on an older one does not act.
    var generation: Int { get }
    /// A sign-in was saved, or an account added or removed: whatever was read before is about other logins.
    func signInSaved()
    /// The service is closing: from here nothing Burn decides goes live and no credit is sent. A switch a person
    /// ordered finishes.
    func stop()
    /// What the last reads of Claude and Codex answered, for the cards, the alerts and status.json.
    var lastRead: LastRead { get }
    /// Throws the provider's own error, for the person who asked.
    func manualSwitch(_ account: String, tool: Tool) async throws
    func manualReset(_ account: String, tool: Tool) async -> CreditAnswer
}

/// What an automatic act was decided on. Checked again right before the live write or the request: once a sign-in, an
/// enrolment, a switch, a new switch point or the end of a limit has changed it, the act stops and the next pass decides
/// afresh.
public struct Basis: Equatable, Sendable {
    public let generation: Int
    public let switchPoint: Double
    /// When the first limit that had an account passed over ends; nil when none is known to.
    public let until: Date?

    public init(generation: Int, switchPoint: Double, until: Date? = nil) {
        self.generation = generation
        self.switchPoint = switchPoint
        self.until = until
    }
}

/// Each tool's accounts as its services read them; nil until its first read.
public struct LastRead: Equatable, Sendable {
    public var claude: [ClaudeAccountUsage]?
    public var codex: [CodexAccountUsage]?
}

public struct Poll: Equatable, Sendable {
    public let at: Date
    public let readings: [Reading]
    /// The account in use, whichever accounts were read; nil when there is none or it can't be told.
    public let active: String?
    /// The tool is signed in to a login Burn never saved, or can't tell. A switch would lose it, so Burn acts on nothing meanwhile.
    public internal(set) var isLoginUnknown = false
    /// Accounts whose last credit request may still show its use. No other credit of theirs goes meanwhile.
    public internal(set) var settling: Set<String> = []
}

public struct Reading: Equatable, Sendable {
    /// Its ID in one spelling, whatever config.json's: a Claude ID is the same account in either case.
    public let account: String
    public let email: String?
    public let at: Date
    public let windows: [Window]
    public let login: Login
    /// Work past the plan would be charged for; nil when the provider didn't say.
    public let bills: Bool?
    /// Its paid use this billing month; nil when not known.
    public let paid: Paid?
    /// The most its provider lets it charge in a billing month, in the currency of `paid`; nil while paid use is off for
    /// any reason but `needsTopUp`, and when there is no limit or it isn't known.
    public internal(set) var limit: Double? = nil
    /// Why its provider says paid use is off; nil when it gives no reason.
    public internal(set) var paidOffReason: String? = nil
    /// Paid use is on and under its limit, but its prepaid credit is used up: only a top-up brings it back.
    public internal(set) var needsTopUp = false
    public let refusal: Refusal?
    /// This account's reset credits; nil when the answer carried none: omitted is not empty.
    public let credits: [CreditFact]?
    /// The plan's name at its provider; nil when it isn't known.
    public internal(set) var plan: String? = nil
}

public struct Window: Equatable, Sendable {
    /// The plan's own week, and its five hours; any other name is a narrower limit.
    public static let week = "week", fiveHour = "five_hour"
    public let name: String
    public let minutes: Int
    /// Percent used.
    public let used: Double
    public let ends: Date

    public init(name: String, minutes: Int, used: Double, ends: Date) {
        self.name = name
        self.minutes = minutes
        self.used = used
        self.ends = ends
    }
}

/// Rejected: only a new sign-in brings the account back, so it has no room until then.
public enum Login: Equatable, Sendable { case ok, rejected }

public struct Refusal: Equatable, Sendable {
    public enum Source: Equatable, Sendable { case note, provider }
    public let source: Source
    /// When the limit it refused for resets; nil when unknown.
    public let until: Date?

    public init(source: Source, until: Date?) {
        self.source = source
        self.until = until
    }

    /// Whether the limit it refused for is still on.
    public func holds(at now: Date) -> Bool { until ?? .distantFuture > now }
}

public enum Mode: Equatable, Sendable { case plan, lastPoints, paid }

/// One use of a reset credit: a grant with n uses is n facts.
public struct CreditFact: Equatable, Sendable {
    /// Its account, its credit and which use it is, so one grant ID on two accounts is two ids. Compared, never parsed.
    public let id: String
    public let account: String
    /// Claude's grant ID. Nil for Codex, whose readings name a credit only by its expiry.
    public let grant: String?
    public let kind: Room.Credit.Kind
    public let expires: Date
    /// Only works once the account is at 100%.
    public let needsFull: Bool
    public let usable: Bool

    static func id(_ account: String, grant: String?, expires: Date, use: Int) -> String {
        "\(account)/\(grant ?? String(Int(expires.timeIntervalSince1970)))#\(use)"
    }
}

public enum ActResult: Equatable, Sendable {
    case done
    /// For certain: the candidate is marked refusing and the pass decides once more.
    case refused
    /// A passing failure, such as a busy lock: nothing is marked and the next pass tries again.
    case notNow(String)
    /// Sent, outcome unknown: journalled, settled by a later pass.
    case unsure
}

/// What became of one order for a credit.
public enum CreditAnswer: Equatable, Sendable {
    case done
    /// Sent, outcome unknown: journalled, settled by a later pass.
    case unsure
    /// No credit went; `certain` as `ActResult.refused` means it.
    case kept(Reason, certain: Bool = false)

    public enum Reason: String, CaseIterable, Sendable {
        case nothingToReset = "no limit is exhausted"
        case noCredit = "no credit is left"
        case signedOut = "the account needs a new sign-in"
        case tokenExpiring = "the access token is about to expire"
        case held = "an agent run is using the tool"
        case settling = "an earlier reset is still being confirmed"
        /// The provider refused one in the last ten minutes.
        case turnedDown = "the provider just turned a reset down"
        case unread = "the account can't be read"
        case busy = "another reset is running"
        case noJournal = "the reset journal can't be read"
        case notNow = "the credit can't go now"
    }

    var act: ActResult {
        switch self {
        case .done: .done
        case .unsure: .unsure
        case .kept(let reason, let certain): certain ? .refused : .notNow(reason.rawValue)
        }
    }
}

/// Why an account action was refused before anything was sent or written.
public enum AccountError: Error, Equatable, Sendable {
    case accountNotEnrolled
    /// `usage_only` is on, so no login is ever written.
    case switchingDisabled
    /// The extension keeps Burn off the live Codex login for now.
    case codexHeld
}
