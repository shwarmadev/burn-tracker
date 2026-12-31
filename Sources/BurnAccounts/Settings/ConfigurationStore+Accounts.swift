import Foundation

/// The two providers whose accounts live in config.json.
public enum AccountProvider: String, Codable, Sendable {
    case claude
    case codex
}

extension ConfigurationStore {
    /// Removes one account's entry, under the config lock. Removing the active Codex account sets
    /// `active_account_id` to null, and removing the paid Claude account drops
    /// `claude_paid_fallback_account_uuid` (and a parked `_denied` copy of it), so nothing points at
    /// an account Burn no longer has; paid usage is never moved to another account.
    /// Every other key is kept. False when no entry matched (nothing is written).
    @discardableResult
    public func removeAccount(_ provider: AccountProvider, id: String) throws -> Bool {
        try editDocument { document in
            switch provider {
            case .claude:
                let matches: ([String: Any]) -> Bool = {
                    ($0["account_uuid"] as? String)?.caseInsensitiveCompare(id) == .orderedSame
                }
                var profiles = document["claude_profiles"] as? [[String: Any]] ?? []
                guard profiles.contains(where: matches) else { return false }
                profiles.removeAll(where: matches)
                document["claude_profiles"] = profiles
                // A parked ID goes with the payer, whoever it names: a later `allow paid-usage` would bring back another
                // account. `paid_usage_allowed` is the person's permission and stays as it is.
                let paid = "claude_paid_fallback_account_uuid", parked = "claude_paid_fallback_account_uuid_denied"
                func names(_ key: String) -> Bool { (document[key] as? String)?.caseInsensitiveCompare(id) == .orderedSame }
                if names(paid) {
                    document.removeValue(forKey: paid)
                    document.removeValue(forKey: parked)
                } else if names(parked) {
                    document.removeValue(forKey: parked)
                }
            case .codex:
                var codex = document["codex"] as? [String: Any] ?? [:]
                var profiles = codex["profiles"] as? [[String: Any]] ?? []
                let matches: ([String: Any]) -> Bool = { $0["account_id"] as? String == id }
                guard profiles.contains(where: matches) else { return false }
                profiles.removeAll(where: matches)
                codex["profiles"] = profiles
                if codex["active_account_id"] as? String == id {
                    codex["active_account_id"] = NSNull()
                }
                document["codex"] = codex
            }
            return true
        }
    }
}
