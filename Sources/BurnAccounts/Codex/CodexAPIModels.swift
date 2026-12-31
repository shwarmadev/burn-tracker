import Foundation

/// Result of `account/rateLimitResetCredit/consume`. Only `reset` spends a credit.
public enum CodexResetCreditOutcome: String, Equatable, Sendable {
    case reset
    case nothingToReset
    case noCredit
    case alreadyRedeemed
}

public struct CodexUsageSnapshot: Codable, Equatable, Sendable {
    public let shortWindow: UsageWindow?
    public let weekly: UsageWindow?
    public internal(set) var availableResetCredits: Int? = nil
    /// Expiries of available credits, soonest first. `nil` when the backend only reported a
    /// count; credits without an expiry are omitted, so this can be shorter than the count.
    public internal(set) var resetCreditExpiries: [Date]? = nil
    /// How long `shortWindow` runs, in minutes: any length under a week. Nil when the answer didn't say.
    public var shortMinutes: Int? = nil
    /// Every available credit's ID, sorted, when the list is complete: each has one and their number equals the reported
    /// count. Nil proves nothing about any one credit.
    public var creditIDs: [String]? = nil

    public static func decode(_ data: Data) throws -> Self {
        let payload = try JSONDecoder().decode(CodexUsagePayload.self, from: data)
        let windows = [payload.rateLimits.primary, payload.rateLimits.secondary]
            .compactMap { $0 }
        let short = windows
            .filter { ($0.windowDurationMinutes ?? .max) < 10_080 }
            .min { ($0.windowDurationMinutes ?? .max) < ($1.windowDurationMinutes ?? .max) }
            ?? payload.rateLimits.primary.flatMap {
                $0.windowDurationMinutes == nil ? $0 : nil
            }
        let weekly = windows
            .filter { ($0.windowDurationMinutes ?? 0) >= 10_080 }
            .min { ($0.windowDurationMinutes ?? .max) < ($1.windowDurationMinutes ?? .max) }
            ?? payload.rateLimits.secondary.flatMap {
                $0.windowDurationMinutes == nil ? $0 : nil
            }
        var snapshot = Self(
            shortWindow: short?.window,
            weekly: weekly?.window,
            availableResetCredits: payload.resetCredits?.availableCount,
            resetCreditExpiries: payload.resetCredits?.credits.map { credits in
                credits
                    .filter(\.isAvailable)
                    .compactMap(\.expiresAt)
                    .map(Self.date(fromUnix:))
                    .sorted()
            }
        )
        snapshot.shortMinutes = short?.windowDurationMinutes
        snapshot.creditIDs = completeIDs(payload.resetCredits)
        return snapshot
    }

    /// Every available credit with an ID and an expiry, one use each.
    static func credits(_ data: Data) throws -> [ResetCredit] {
        let payload = try JSONDecoder().decode(CodexUsagePayload.self, from: data)
        return (payload.resetCredits?.credits ?? []).compactMap { credit in
            guard let id = credit.id, !id.isEmpty, credit.isAvailable,
                  let expiry = credit.expiresAt else { return nil }
            return ResetCredit(id: id, expires: date(fromUnix: expiry))
        }
    }

    private static func completeIDs(_ listed: CodexUsagePayload.ResetCredits?) -> [String]? {
        guard let count = listed?.availableCount, let credits = listed?.credits else { return nil }
        let ids = credits.filter(\.isAvailable).map { $0.id ?? "" }
        guard !ids.contains(""), ids.count == count, Set(ids).count == count else { return nil }
        return ids.sorted()
    }

    /// The app-server reports unix seconds; tolerate milliseconds as well.
    static func date(fromUnix value: Double) -> Date {
        Date(timeIntervalSince1970: value > 100_000_000_000 ? value / 1_000 : value)
    }
}

private struct CodexUsagePayload: Decodable {
    let rateLimits: RateLimits
    let resetCredits: ResetCredits?

    enum CodingKeys: String, CodingKey {
        case rateLimits
        case resetCredits = "rateLimitResetCredits"
    }

    struct RateLimits: Decodable {
        let primary: RateWindow?
        let secondary: RateWindow?
    }

    struct ResetCredits: Decodable {
        let availableCount: Int?
        let credits: [Credit]?
    }

    struct Credit: Decodable {
        let id: String?
        let status: String?
        let expiresAt: Double?
        var isAvailable: Bool { status ?? "available" == "available" }
    }
}

private struct RateWindow: Decodable {
    let usedPercent: Double
    let windowDurationMinutes: Int?
    let resetsAt: Double?

    enum CodingKeys: String, CodingKey {
        case usedPercent
        case windowDurationMinutes = "windowDurationMins"
        case resetsAt
    }

    var window: UsageWindow {
        UsageWindow(utilization: usedPercent, resetsAt: resetsAt.map(CodexUsageSnapshot.date(fromUnix:)))
    }
}
