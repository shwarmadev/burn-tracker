import Foundation
import Testing
@testable import BurnAccounts

@Suite("What a Claude refill makes untrue")
struct ClaudeRefillsTests {
    static let now = Date(timeIntervalSince1970: 1_900_000_000)

    @Test("a request never answered counts as a refill once an answer after it shows the same week clearly less used",
          arguments: [
        ("refilled", 100, 0, true), ("saved past the limit by an older build, and still full", 104, 100, false),
    ] as [(String, Double, Double, Bool)])
    func unansweredRequestThatLanded(row: (name: String, before: Double, after: Double, landed: Bool)) throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sent = Self.now.addingTimeInterval(-120), ends = Self.now.addingTimeInterval(86_400)
        var entry = ResetJournal.Entry(requestID: "r", started: sent, lastAttempt: sent, state: "pending", creditID: "g1")
        (entry.weekUsed, entry.weekEnds) = (row.before, ends)
        try JSONEncoder().encode(["claude:c1:1:1": entry]).write(to: dir.appending(path: ResetJournal.file))
        let week = UsageWindow(utilization: row.after, resetsAt: ends)
        let listing = CreditListing(at: sent.addingTimeInterval(60), week: week, credits: [], ids: [],
                                    goneIsUsed: false, count: nil)

        let refills = ClaudeRefills(directory: dir, now: Self.now) { $0 == "c1" ? listing : nil }

        // A note seen up to the request is void; one seen later stands.
        #expect(refills.answered == (row.landed ? ["c1": sent] : [:]))
    }

    @Test("after a refill the old reading is unknown until a newer one this build can read", arguments: [
        (1, 5.0, false), (1, 60, true), (2, 5, true),
    ])
    func unreadUntilReadAgain(version: Int, readAgo: TimeInterval, unread: Bool) throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let used = Self.now.addingTimeInterval(-30)
        var entry = ResetJournal.Entry(requestID: "r", started: used, lastAttempt: used, state: "complete", creditID: "g1")
        entry.completed = used
        try JSONEncoder().encode(["claude:c1:1:1": entry]).write(to: dir.appending(path: ResetJournal.file))
        let usage = ClaudeUsageSnapshot(fiveHour: nil, weekly: UsageWindow(utilization: 5, resetsAt: nil), fable: nil)
        let answer = CachedClaudeUsage(usage: usage, updatedAt: Self.now - readAgo)
        try JSONEncoder().encode(ClaudeUsageCache(schemaVersion: version, accounts: ["C1": answer]))
            .write(to: dir.appending(path: "native-claude-cache.json"))

        #expect(ClaudeRefills(directory: dir, now: Self.now) { _ in nil }.unread == (unread ? ["c1"] : []))
    }
}
