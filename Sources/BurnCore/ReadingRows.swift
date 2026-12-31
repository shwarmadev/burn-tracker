import CryptoKit
import Foundation

/// Readings as computers tell each other them: what a provider said an account had used, and when. A reading is a fact, so
/// two computers' readings are one set, and the same one from both counts once. Times are the store's whole ms. An account
/// is its ID: no email goes along.
public struct ReadingRows: Codable, Equatable, Sendable {
    /// Another number only when an older Burn would read what is said wrong. Each says its own with its hours.
    public static let format = 1

    /// A Claude or Codex account's limits.
    struct Limits: Codable, Equatable, Sendable {
        let at: Int64, tool: Tool, account: String, week: Double?, ends: Int64?, fiveHour: Double?, plan: String?, bills: Bool?

        var text: String { line("Limits", at, tool.rawValue, account, week, ends, fiveHour, plan, bills) }
        /// Whether a provider could have said it.
        var isSound: Bool {
            tool != .antigravity && isID(account) && [week, fiveHour].allSatisfy { $0.map(isPercent) ?? true }
                && ends.map(isTime) ?? true && plan.map(isID) ?? true
        }
    }

    /// What an account had paid so far in a billing month.
    struct PaidUse: Codable, Equatable, Sendable {
        let at: Int64, account: String, amount: Double, currency: String, usdPerUnit: Double

        var text: String { line("PaidUse", at, account, amount, currency, usdPerUnit) }
        var isSound: Bool { isID(account) && isID(currency) && (0...1e9).contains(amount) && (0...1e6).contains(usdPerUnit) }
    }

    /// An Antigravity quota group's week.
    struct GroupWeek: Codable, Equatable, Sendable {
        let at: Int64, group: String, week: Double, ends: Int64?

        var text: String { line("GroupWeek", at, group, week, ends) }
        var isSound: Bool { isID(group) && isPercent(week) && ends.map(isTime) ?? true }
    }

    var limits: [Limits] = [], paid: [PaidUse] = [], groups: [GroupWeek] = []

    public init() {}

    public var isEmpty: Bool { count == 0 }
    var count: Int { limits.count + paid.count + groups.count }

    mutating func append(_ other: ReadingRows) {
        limits += other.limits
        paid += other.paid
        groups += other.groups
    }

    /// The same on every computer that holds just these readings, in whatever order.
    public var digest: String {
        var hash = SHA256()
        for text in (limits.map(\.text) + paid.map(\.text) + groups.map(\.text)).sorted() { hash.update(data: Data(text.utf8)) }
        return hash.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// Every part, none left out, so two readings read alike only when they are the same.
private func line(_ kind: String, _ parts: Any?...) -> String {
    kind + parts.map { $0.map { "\u{1F}\($0)" } ?? "\u{1F}-" }.joined() + "\n"
}
private func isID(_ text: String) -> Bool { (1...256).contains(text.utf8.count) }
private func isPercent(_ used: Double) -> Bool { (0...1_000).contains(used) }
private func isTime(_ ms: Int64) -> Bool { (0...100_000_000_000_000).contains(ms) }

/// A quota group's week that one computer read itself. Antigravity names no account, and two accounts' weeks end at
/// different times, so a group whose week ends when another computer's does is the same account's.
public struct QuotaWeek: Codable, Equatable, Sendable {
    let group: String, ends: Int64

    func isSame(_ group: String, ends: Int64?) -> Bool { ends.map { group == self.group && abs($0 - self.ends) <= 60_000 } ?? false }
}

/// Readings by the clock hour they were taken in, counted from 1970: what two computers compare and send.
public struct ReadingHours: Sendable {
    /// About this many readings go at once, some half a megabyte. An hour is never cut in two.
    static let page = 4_000

    let hours: [Int: ReadingRows]

    /// Tells hours that hold the same readings from those that don't.
    public var digests: [Int: String] { hours.mapValues(\.digest) }

    /// The newest hours before `before` that the computer with these digests doesn't hold alike, and where the next page
    /// goes on from: nil after the last.
    public func page(lackedBy digests: [Int: String], before: Int? = nil) -> (rows: ReadingRows, before: Int?) {
        var page = ReadingRows(), last: Int?
        for hour in hours.keys.filter({ $0 < before ?? .max }).sorted(by: >) where hours[hour]!.digest != digests[hour] {
            if let last, page.count + hours[hour]!.count > Self.page { return (page, last) }
            page.append(hours[hour]!)
            last = hour
        }
        return (page, nil)
    }
}
