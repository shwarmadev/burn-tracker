import Foundation

public struct UsageWindow: Codable, Equatable, Sendable {
    public let utilization: Double
    public let resetsAt: Date?

    public init(utilization: Double, resetsAt: Date?) {
        // Work that ends past the limit can read as more than all of it.
        self.utilization = min(utilization, 100)
        self.resetsAt = resetsAt
    }
}

public enum UsageFreshness: String, Codable, Equatable, Sendable {
    case fresh
    case stale
    case unavailable
    case malformed
    /// The server refused the stored refresh token, so only a new sign-in can recover it.
    case rejected

    /// Reads a state added in a later build as stale, instead of rejecting the whole snapshot.
    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: value) ?? .stale
    }
}

public struct ClaudeAccountUsage: Codable, Equatable, Sendable {
    public let accountUUID: String
    public let email: String
    public var isActive: Bool
    public internal(set) var freshness: UsageFreshness
    public let fiveHour: UsageWindow?
    public let weekly: UsageWindow?
    public let fable: UsageWindow?
    /// The paid spend this answer named, with the time Burn read it.
    public internal(set) var spend: PaidSpendReading? = nil
    /// The answer says paid usage is on but names no amount.
    public internal(set) var spendAmountMissing: Bool? = nil
    /// The answer says paid usage is off and names no amount: this account cannot bill.
    public internal(set) var paidUsageOff: Bool? = nil
    /// What Claude says when the switch is on and the prepaid credit behind it is used up.
    static let outOfCredits = "out_of_credits"
    /// Why Claude says paid usage is off, such as `outOfCredits`; nil when it gives no reason.
    public internal(set) var paidUsageOffReason: String? = nil
    /// The reset credits this answer listed. Nil when it listed none it could be read by, or wasn't asked.
    public internal(set) var resetGrants: [ClaudeResetGrant]? = nil
    /// The plan its login names, such as "default_claude_max_5x". Nil when the login wasn't read or names none.
    public internal(set) var plan: String? = nil

    /// Whether work past its plan is charged for, by this answer; nil when it doesn't say.
    public var bills: Bool? { paidUsageOff == true ? false : spendAmountMissing == true ? true : spend?.bills }

    /// Only a new sign-in brings it back: the server refused its login, or a standby's saved copy is gone or broken. The
    /// active account reads the live login, which the next poll reads again.
    public var needsSignIn: Bool { freshness == .rejected || (!isActive && freshness == .malformed) }
}

/// One Claude account's paid (extra usage) spend this billing month as Claude reported it, in the currency's minor
/// units, and when Burn read it.
public struct PaidSpendReading: Codable, Equatable, Sendable {
    public let usedMinor: Double
    public let limitMinor: Double?
    public let currency: String
    public let decimals: Int
    /// Paid usage is on for the account. Only an explicit true counts as on.
    public let enabled: Bool
    public let readAt: Date

    /// Claude charges for work past the plan: paid usage is on and under the limit set at Claude, which isn't Burn's budget.
    public var bills: Bool { enabled && !isAtLimit }
    var isAtLimit: Bool { limitMinor.map { usedMinor >= $0 } ?? false }

    /// An amount at or above zero, a sane number of decimals and a three letter currency. Anything else is
    /// treated as no reading.
    public var isValid: Bool {
        usedMinor >= 0
            && (limitMinor.map { $0 >= 0 } ?? true)
            && (0...6).contains(decimals)
            && currency.count == 3 && currency.allSatisfy { $0.isASCII && $0.isUppercase }
    }
}
