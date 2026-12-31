// What `config` may read and write: each key, the values it takes, and how a saved one is shown.
import BurnAccounts
import BurnCore
import Foundation

/// The keys `config` reads and writes, and nothing else.
enum ControlConfigKey: String, CaseIterable, CodingKey {
    /// The one switch point, for every account of both tools.
    case threshold
    case timeZone = "time_zone"
    case hotkey
    case menuBar = "menu_bar"
    /// The chart the window opens on.
    case chart
    /// The window in light or dark.
    case theme
    case pageKeys = "page_keys"
    /// The other computers with Burn that this one reaches.
    case otherComputers = "other_computers"
    case claudeCLIPath = "claude_cli_path"
    case codexCLIPath = "codex_cli_path"
    case antigravityCLIPath = "antigravity_cli_path"

    /// "95 to 99".
    static let thresholds = "\(ControlSettings.number(BurnConfiguration.thresholds.lowerBound)) to \(ControlSettings.number(BurnConfiguration.thresholds.upperBound))"

    var allowed: String {
        switch self {
        case .threshold: "a number from \(Self.thresholds) (\(ControlSettings.number(BurnConfiguration.defaultThreshold)) when not set)"
        case .timeZone: "an IANA time zone this Mac knows, such as Australia/Melbourne"
        case .hotkey: "on (Cmd+8), off, or keys such as cmd+shift+b: Cmd or Ctrl, then a digit or f1 to f20, or with one more of " +
                "ctrl, opt, shift and cmd, a letter, a sign or a key by name, such as space, left or escape"
        case .menuBar: "numbers (each tool's burn in %/h), or dials (a speed dial for each)"
        case .chart: "rate (the burn in %/h), or room (the room left, last week and two weeks ahead)"
        case .theme: "mac (light or dark as this Mac is), light, or dark, for the window"
        case .pageKeys: "three different letters or digits, such as c,d,l: the first swaps the window's chart, the second shows the " +
                "details, the third swaps light and dark"
        case .otherComputers: "the ssh names of your other computers with Burn, such as studio,mini: each one this computer signs in " +
                "to without a password, with commas between and no spaces"
        case .claudeCLIPath, .codexCLIPath, .antigravityCLIPath:
            "an absolute path to an executable file that you, root or an admin own, in folders nobody else can change"
        }
    }

    /// The value's JSON text, or nil when it is not allowed.
    func json(for value: String, user: uid_t) -> String? {
        switch self {
        case .timeZone:
            return TimeZone(identifier: value) == nil ? nil : ControlSettings.quoted(value)
        case .threshold:
            guard let number = Double(value), BurnConfiguration.thresholds.contains(number) else { return nil }
            return ControlSettings.number(number)
        case .hotkey:
            return ["on", "off"].contains(value) ? ControlSettings.quoted(value) : Shortcut(value).map { ControlSettings.quoted($0.text) }
        case .menuBar:
            return MenuBarStyle(rawValue: value).map { ControlSettings.quoted($0.rawValue) }
        case .chart:
            return PageSettings.Chart(rawValue: value).map { ControlSettings.quoted($0.rawValue) }
        case .theme:
            return PageSettings.Theme(rawValue: value).map { ControlSettings.quoted($0.rawValue) }
        case .pageKeys:
            return PageSettings.Keys(value).map { ControlSettings.quoted($0.text) }
        case .otherComputers:
            return OtherComputer.hosts(value) == nil ? nil : ControlSettings.quoted(value)
        case .claudeCLIPath, .codexCLIPath, .antigravityCLIPath:
            // The same rule as every CLI the service runs (BinaryTrust).
            guard value.hasPrefix("/"), case .success = BinaryTrust(user: user).check(value) else { return nil }
            return ControlSettings.quoted(value)
        }
    }

    /// A saved value as `config` shows it, or nil when `set` would refuse it.
    func shown(_ saved: ControlJSON, user: uid_t) -> ControlJSON? {
        switch (self, saved) {
        case (.threshold, .number(let number)):
            json(for: ControlSettings.number(number), user: user) == nil ? nil : saved
        case (.threshold, _): nil
        // The app also reads `"hotkey": true|false`.
        case (.hotkey, .bool(let on)): .string(on ? "on" : "off")
        case (_, .string(let text)): json(for: text, user: user) == nil ? nil : saved
        default: nil
        }
    }

    /// Keys with their own command: `config set` points there.
    static let otherCommands: [String: String] = [
        "usage_only": allowOrDeny(.switching),
        "automatic_resets": allowOrDeny(.resetCredits),
        "track_reset_credits": allowOrDeny(.resetCredits),
        "claude_paid_fallback_account_uuid": allowOrDeny(.paidUsage),
        "paid_usage_allowed": allowOrDeny(.paidUsage),
        "monthly_budget": "`\(burn) budget set <amount> <CUR>`",
        "currency": "`\(burn) budget set <amount> <CUR>`",
        "usd_per_currency": "`\(burn) budget set <amount> <CUR> --usd-per-unit <rate>`",
    ]

    private static func allowOrDeny(_ power: ControlPower) -> String {
        "`\(burn) allow \(power.rawValue)` or `\(burn) deny \(power.rawValue)`"
    }
}

/// config.json's keys as `config` and doctor show them, read by the decoder the service uses.
struct SavedKeys: Decodable {
    private(set) var values: [ControlConfigKey: ControlJSON] = [:]
    /// Switch points in the file that Burn does not read.
    private(set) var retired: [String] = []

    private enum Retired: String, CodingKey {
        case fiveHour = "five_hour_threshold", weekly = "weekly_threshold", codex, thresholds
    }

    init(from decoder: any Decoder) throws {
        let keys = try decoder.container(keyedBy: ControlConfigKey.self)
        for key in keys.allKeys {
            let value = try keys.decode(ControlJSON.self, forKey: key)
            if value != .null { values[key] = value }
        }
        let old = try decoder.container(keyedBy: Retired.self)
        retired = [Retired.fiveHour, .weekly].filter(old.contains).map(\.rawValue)
        if (try? old.nestedContainer(keyedBy: Retired.self, forKey: .codex))?.contains(.thresholds) == true {
            retired.append("codex.thresholds")
        }
    }
}
