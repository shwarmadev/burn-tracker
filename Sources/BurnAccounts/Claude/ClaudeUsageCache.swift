import Foundation

typealias ClaudeUsageCache = UsageCache<ClaudeUsageSnapshot>
typealias CachedClaudeUsage = CachedUsage<ClaudeUsageSnapshot>

/// native-claude-cache.json and native-codex-cache.json: the last usage answer per account. Dates use JSONEncoder's
/// default (seconds since 2001).
struct UsageCache<Usage: Codable>: Codable {
    let schemaVersion: Int
    let accounts: [String: CachedUsage<Usage>]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case accounts
    }

    /// Nil when there is none, or it can't be read.
    static func load(file: URL) -> Self? {
        guard let data = try? Data(contentsOf: file),
              let cache = try? JSONDecoder().decode(Self.self, from: data), cache.schemaVersion == 1
        else { return nil }
        return cache
    }
}

struct CachedUsage<Usage: Codable>: Codable {
    let usage: Usage
    let updatedAt: Date
}

extension UsageCache where Usage == ClaudeUsageSnapshot {
    static func load(_ directory: URL) -> Self? {
        load(file: directory.appending(path: "native-claude-cache.json"))
    }

    /// The account's newest answer. Keys can differ only by case.
    func newest(_ account: String) -> CachedClaudeUsage? {
        accounts.filter { $0.key.caseInsensitiveCompare(account) == .orderedSame }.map(\.value)
            .max { $0.updatedAt < $1.updatedAt }
    }
}
