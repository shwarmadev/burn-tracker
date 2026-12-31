import Foundation

public struct CodexAccountUsage: Codable, Equatable, Sendable {
    public let accountID: String
    public let email: String
    public var isActive: Bool
    public let freshness: UsageFreshness
    public let shortWindow: UsageWindow?
    public let weekly: UsageWindow?
    /// As Codex named it with a fresh reading; otherwise as saved at sign-in.
    public let plan: String
    public let availableResetCredits: Int?
    /// Soonest-first expiries of the available credits; `nil` when only the count is known.
    public let resetCreditExpiries: [Date]?
    public let issue: CodexUsageIssue?
    /// Set when Burn skipped this standby's check on purpose: a sign-in would not fix it, so it
    /// never asks for one. Optional, so older readers ignore it and older files read as nil.
    public var checkSkipped: CodexCheckSkip? = nil
    /// When the reading shown was taken, for a reading that is not fresh. Optional, as above.
    public var readAt: Date? = nil
    /// How long `shortWindow` runs, in minutes, when the answer said: it may be any length under a week.
    public var shortMinutes: Int? = nil
    /// Every available credit's ID, when the answer listed them all (`CodexUsageSnapshot.creditIDs`).
    public var creditIDs: [String]? = nil

    public init(
        accountID: String,
        email: String,
        isActive: Bool,
        freshness: UsageFreshness,
        shortWindow: UsageWindow?,
        weekly: UsageWindow?,
        plan: String = "unknown",
        availableResetCredits: Int? = nil,
        resetCreditExpiries: [Date]? = nil,
        issue: CodexUsageIssue? = nil
    ) {
        self.accountID = accountID
        self.email = email
        self.isActive = isActive
        self.freshness = freshness
        self.shortWindow = shortWindow
        self.weekly = weekly
        self.plan = plan
        self.availableResetCredits = availableResetCredits
        self.resetCreditExpiries = resetCreditExpiries
        self.issue = issue
    }

    /// Only a new sign-in brings it back. Not an account whose check was skipped: its state is unknown. A standby with
    /// no saved login Burn can use can only come back that way; the active account reads the live login.
    public var needsSignIn: Bool {
        guard checkSkipped == nil else { return false }
        return [.signedOut, .identityMismatch].contains(issue) || (!isActive && issue == .credentialUnavailable)
    }
}

/// Why Burn skipped a standby Codex check (`CodexAccountUsage.checkSkipped`).
public enum CodexCheckSkip: String, Codable, Equatable, Sendable {
    /// Its refresh token is in Codex's live login file or another account's saved login, or one of those
    /// saved logins can't be read, so it may be.
    case sharedLogin
    /// Codex's live login file can't be read or has a shape Burn doesn't know.
    case liveFileUnreadable
    /// Codex held its login lock; the next poll tries again.
    case codexBusy
    /// A reason this build doesn't know (a newer service wrote it): still skipped, never a sign-in.
    case unknown

    /// An unknown reason reads as `.unknown`, so one new value can't fail the whole status file.
    public init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

public enum CodexUsageIssue: String, Codable, Equatable, Sendable {
    case cliUnavailable
    case credentialUnavailable
    case identityMismatch
    case requestFailed
    case timedOut
    case signedOut
    case unsupportedAccount
    case invalidResponse
    case unknown
}
