import BurnAccounts
import Foundation

/// What the service is doing, written beside the queue for `burn status`, `doctor` and `setup` to read. No credentials.
public struct ControlStatus: Codable, Equatable, Sendable {
    public let state: String
    public let message: String?
    public let usageOnly: Bool
    /// Something stopping the service would cut short: a request, switch or sign-in. `setup` waits for it, then
    /// refuses.
    public let busy: Bool
    public let codexSessions: String?
    public let polledAt: Date?
    public let claudeAccounts: [ClaudeAccountUsage]
    public let codexAccounts: [CodexAccountUsage]
    /// When the service last wrote this file, at least every `heartbeat`: its age shows the service is alive. Never part
    /// of a change check.
    public var checkedAt: Date? = nil
    /// Accounts that need a sign-in, by the one rule, each account's `needsSignIn`: the alert, the report and the doctor
    /// go by it too, and `burn reauth` takes every account it names. Claude IDs are lowercased, as in the
    /// report. Absent when none does.
    public struct NeedsSignIn: Codable, Equatable, Sendable {
        public var claude: [String]
        public var codex: [String]

        init?(_ read: LastRead) {
            claude = (read.claude ?? []).filter(\.needsSignIn).map { $0.accountUUID.lowercased() }
            codex = (read.codex ?? []).filter(\.needsSignIn).map(\.accountID)
            if claude.isEmpty, codex.isEmpty { return nil }
        }
    }
    public var needsSignIn: NeedsSignIn? = nil
    /// The Burn.app version the service runs from (its Info.plist). Absent outside an app and
    /// from older builds. A reader treats this and every other missing field as unknown.
    public var version: String? = nil
    /// The CLI path the service found for each provider ("claude", "codex", "antigravity"), absent when none was.
    public var tools: [String: String]? = nil
    /// Logins signed in on this Mac but not in Burn: provider, email and ID only. Absent until the first poll.
    public var found: [FoundLogin]? = nil
    /// Codex keeps its login in the Keychain, so it is never in `found`: why, and what to do, for the person. Absent
    /// when Codex uses its login file.
    public var codexKeychain: String? = nil
    /// Each tool not read for `unreadAfter`, by when it last was, or when the service started. Absent when all were.
    public var unread: [String: Date]? = nil
    /// Three normal poll gaps (`BurnService.pollEvery`).
    static let unreadAfter: TimeInterval = 15 * 60

    /// status.json is rewritten at least this often, for `checkedAt`.
    static let heartbeat: TimeInterval = 30
}
