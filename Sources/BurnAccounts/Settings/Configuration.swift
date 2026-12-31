import BurnCore
import Foundation

public struct ClaudeProfile: Codable, Equatable, Sendable {
    public let accountUUID: String
    public let email: String

    public init(accountUUID: String, email: String) {
        self.accountUUID = accountUUID
        self.email = email
    }

    enum CodingKeys: String, CodingKey {
        case accountUUID = "account_uuid"
        case email
    }
}

public struct CodexProfile: Codable, Equatable, Sendable {
    public let accountID: String
    public let email: String
    public let plan: String

    public init(accountID: String, email: String, plan: String) {
        self.accountID = accountID
        self.email = email
        self.plan = plan
    }

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case email
        case plan
    }
}

/// What config.json means: every reader of its settings asks this decode.
public struct BurnConfiguration: Equatable, Sendable {
    public static let thresholds = 95.0...99.0, defaultThreshold = 98.0
    /// `threshold`: the percent used at which an account counts as empty, for both tools. Held to `thresholds`.
    public let threshold: Double
    public let claudeProfiles: [ClaudeProfile]
    /// Reserve account with paid usage enabled. It is used only when no subscription
    /// account is eligible.
    public let claudePaidFallbackAccountUUID: String?
    public let codexProfiles: [CodexProfile]
    /// The Codex account last known live. A switch sets it to the one it was decided for.
    public internal(set) var activeCodexAccountID: String?
    /// Usage and credit display only: Burn never switches an account. On when unset, so a new install only watches.
    public let usageOnly: Bool
    /// `automatic_resets`: let the service spend Codex reset credits and Claude reset grants on
    /// its own when one is due. Off by default, and ignored in
    /// usage-only mode. Turn it on for one Mac per set of accounts (docs/control.md).
    public let automaticResets: Bool
    /// `track_reset_credits`: read Claude's weekly reset grants in the usage poll. Off by default:
    /// the poll then sends only Burn's own User-Agent and the page shows no Claude reset credits.
    /// On, the poll sends the Claude CLI's User-Agent and `x-app: cli` headers, which the API
    /// needs before it answers with grants. Claude automatic resets need it on (docs/control.md).
    public let trackResetCredits: Bool
    /// `antigravity_cli_path`: the absolute path of the Antigravity CLI to read quota with
    /// (AntigravityBinaryLocator). Nil: look in the trusted folders.
    public var antigravityCLIPath: String? = nil
    /// `claude_cli_path` and `codex_cli_path`: the same rule for the Claude and Codex CLIs
    /// (ConfiguredBinary). Nil: the usual search.
    public var claudeCLIPath: String? = nil
    public var codexCLIPath: String? = nil
    /// `monthly_budget`, `currency` and `usd_per_currency`: what a month of paid Claude usage should come to. Nil: no target.
    public var paidBudget: PaidBudget? = nil
    /// `paid_usage_allowed`: only `true` allows paid usage. Missing or anything else denies, while
    /// `claude_paid_fallback_account_uuid` stays, so Burn knows which account to leave.
    public var paidUsageAllowed: Bool = false
    /// `claude_paid_fallback_account_uuid_denied`: a paying account some configs hold set aside.
    public var parkedPaidAccountUUID: String? = nil
    /// `hotkey`: the keys that open Burn. Nil: none.
    public var shortcut: Shortcut? = nil
    /// `menu_bar`: what the menu bar item shows. Numbers when unset.
    public var menuBar = MenuBarStyle.numbers
    /// `chart`, `theme` and `page_keys`: what the window opens on, and the keys that change it.
    public var page = PageSettings()
    /// `time_zone`: the zone Burn's times are shown in. Nil: this Mac's own.
    public var timeZone: TimeZone? = nil
    /// `other_computers`: the ssh names of your other computers with Burn, with commas between. Nil: none.
    public var otherComputers: String? = nil

    /// A setting of the wrong type reads as unset, which is off for a power. A broken account list throws: the file
    /// then means nothing, and Burn does nothing.
    public static func decode(_ data: Data) throws -> Self {
        let stored = try StoredConfiguration.read(data)
        // One spelling of the payer's ID, the enrolled one: every reader compares it as text.
        let payer = stored.claudeProfiles.first { stored.payer?.caseInsensitiveCompare($0.accountUUID) == .orderedSame }
        return Self(
            threshold: min(max(stored.threshold ?? defaultThreshold, thresholds.lowerBound), thresholds.upperBound),
            claudeProfiles: stored.claudeProfiles,
            claudePaidFallbackAccountUUID: payer?.accountUUID ?? stored.payer,
            codexProfiles: stored.codex?.profiles ?? [],
            activeCodexAccountID: stored.codex?.activeAccountID,
            usageOnly: stored.usageOnly ?? true,
            automaticResets: stored.automaticResets ?? false,
            trackResetCredits: stored.trackResetCredits ?? false,
            antigravityCLIPath: stored.antigravityCLIPath,
            claudeCLIPath: stored.claudeCLIPath,
            codexCLIPath: stored.codexCLIPath,
            paidBudget: PaidBudget(amount: stored.amount, currency: stored.currency, usdPerCurrency: stored.rate),
            paidUsageAllowed: stored.paidUsageAllowed ?? false,
            parkedPaidAccountUUID: stored.parkedPayer,
            shortcut: stored.shortcut,
            menuBar: stored.menuBar ?? .numbers,
            page: PageSettings(chart: stored.chart ?? .rate, theme: stored.theme ?? .mac, keys: stored.pageKeys ?? .standard),
            timeZone: stored.timeZone.flatMap(TimeZone.init(identifier:)),
            otherComputers: stored.otherComputers
        )
    }
}

private extension KeyedDecodingContainer {
    /// Nil for a missing key and for one of the wrong type.
    func read<Value: Decodable>(_ key: Key) -> Value? { try? decode(Value.self, forKey: key) }

    /// The same, and nil for an empty string.
    func text(_ key: Key) -> String? { read(key).flatMap { $0.isEmpty ? nil : $0 } }
}

/// The whole file as `BurnConfiguration` reads it.
/// Read only: writers edit the raw JSON in `ConfigurationStore`, so keys survive.
private struct StoredConfiguration: Decodable {
    let threshold, amount, rate: Double?
    let usageOnly, automaticResets, trackResetCredits, paidUsageAllowed: Bool?
    let payer, parkedPayer, currency, antigravityCLIPath, claudeCLIPath, codexCLIPath, timeZone, otherComputers: String?
    let shortcut: Shortcut?
    let menuBar: MenuBarStyle?
    let chart: PageSettings.Chart?
    let theme: PageSettings.Theme?
    let pageKeys: PageSettings.Keys?
    let claudeProfiles: [ClaudeProfile]
    let codex: StoredCodexConfiguration?

    enum CodingKeys: String, CodingKey {
        case threshold, currency, codex, hotkey, chart, theme
        case menuBar = "menu_bar"
        case pageKeys = "page_keys"
        case timeZone = "time_zone"
        case otherComputers = "other_computers"
        case amount = "monthly_budget"
        case rate = "usd_per_currency"
        case usageOnly = "usage_only"
        case automaticResets = "automatic_resets"
        case trackResetCredits = "track_reset_credits"
        case paidUsageAllowed = "paid_usage_allowed"
        case payer = "claude_paid_fallback_account_uuid"
        case parkedPayer = "claude_paid_fallback_account_uuid_denied"
        case antigravityCLIPath = "antigravity_cli_path"
        case claudeCLIPath = "claude_cli_path"
        case codexCLIPath = "codex_cli_path"
        case claudeProfiles = "claude_profiles"
    }

    /// Only a file `ConfigurationStore.editText` can change means anything, so no power is ever on that a command
    /// can't turn off.
    static func read(_ data: Data) throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(ConfigurationText.read(data).utf8))
    }

    init(from decoder: any Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        (threshold, amount, rate) = (keys.read(.threshold), keys.read(.amount), keys.read(.rate))
        (usageOnly, automaticResets) = (keys.read(.usageOnly), keys.read(.automaticResets))
        (trackResetCredits, paidUsageAllowed) = (keys.read(.trackResetCredits), keys.read(.paidUsageAllowed))
        (payer, parkedPayer, currency) = (keys.text(.payer), keys.text(.parkedPayer), keys.text(.currency))
        antigravityCLIPath = keys.text(.antigravityCLIPath)
        (claudeCLIPath, codexCLIPath) = (keys.text(.claudeCLIPath), keys.text(.codexCLIPath))
        (timeZone, otherComputers) = (keys.text(.timeZone), keys.text(.otherComputers))
        // `on` or true is the standard one; `off`, false or anything unreadable is none.
        shortcut = keys.text(.hotkey).flatMap { $0 == "on" ? .standard : Shortcut($0) } ?? (keys.read(.hotkey) == true ? .standard : nil)
        (menuBar, chart, theme) = (keys.read(.menuBar), keys.read(.chart), keys.read(.theme))
        pageKeys = keys.text(.pageKeys).flatMap(PageSettings.Keys.init)
        claudeProfiles = try keys.decodeIfPresent([ClaudeProfile].self, forKey: .claudeProfiles) ?? []
        // Strict, since the Codex account list is inside it.
        codex = try keys.decodeIfPresent(StoredCodexConfiguration.self, forKey: .codex)
    }
}

private struct StoredCodexConfiguration: Decodable {
    let activeAccountID: String?
    let profiles: [CodexProfile]

    enum CodingKeys: String, CodingKey {
        case activeAccountID = "active_account_id"
        case profiles
    }

    init(from decoder: any Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        activeAccountID = keys.read(.activeAccountID)
        profiles = try keys.decodeIfPresent([CodexProfile].self, forKey: .profiles) ?? []
    }
}
