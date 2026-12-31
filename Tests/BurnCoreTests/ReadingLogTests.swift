import Foundation
import Testing

@testable import BurnCore

@Suite("Reading log")
struct ReadingLogTests {
    let now = utc("2026-12-28T12:00:00Z")

    private func store() throws -> (store: Store, paths: BurnPaths) {
        let paths = BurnPaths(home: scratchHome())
        return (try Store(paths), paths)
    }

    /// `hours` before now.
    private func week(_ hours: Double, _ used: Double, account: String = "a1", tool: Tool = .claude, stale: Bool = false) -> Sample {
        Sample(at: now - hours * 3_600, tool: tool, account: account, weekPct: used,
               weekResetsAt: now + 86_400.123, fiveHourPct: 100.0 / 3, stale: stale, plan: "max", bills: false)
    }
    private func paid(_ hours: Double, _ amount: Double, account: String = "a1") -> Spend {
        Spend(account: account, at: now - hours * 3_600, paid: Paid(amount, currency: "AUD", usdPerUnit: 0.65))
    }
    private func quota(_ hours: Double, _ used: Double, ends: Double? = 24, group: String = "Pro") -> Quota {
        Quota(at: now - hours * 3_600, group: group, weekPct: used, weekResetsAt: ends.map { now + $0 * 3_600 })
    }

    /// Hands `to` all it lacks of `from`'s readings, as two computers do, and says how many pages it took.
    @discardableResult
    private func tell(_ to: (store: Store, paths: BurnPaths), of from: (store: Store, paths: BurnPaths)) throws -> Int {
        let theirs = try ReadingLog(from.paths, now: now), mine = try ReadingLog(to.paths, now: now)
        let has = theirs.shared(with: mine.weeks), known = mine.shared(with: theirs.weeks).digests
        var pages: [ReadingRows] = [], before: Int?
        repeat {
            let page = has.page(lackedBy: known, before: before)
            // As it goes over the wire.
            pages.append(try JSONDecoder().decode(ReadingRows.self, from: JSONEncoder().encode(page.rows)))
            before = page.before
        } while before != nil
        try to.store.add(heard: pages, now: now)
        return pages.count
    }

    /// Everything a store says of what its accounts used, but for who read it.
    private func readings(_ store: Store) throws -> [String] {
        var out: [String] = []
        try store.eachReading(since: .distantPast) {
            out.append("paid \($0.at.timeIntervalSince(now)) \($0.account) \($0.paid)")
        } sample: {
            out.append("""
                week \($0.at.timeIntervalSince(now)) \($0.tool) \($0.account) \($0.weekPct ?? -1) \($0.fiveHourPct ?? -1) \
                \($0.weekResetsAt?.timeIntervalSince(now) ?? -1) \($0.plan ?? "-") \($0.bills.map(String.init) ?? "-")
                """)
        }
        try store.eachQuota(since: .distantPast) {
            out.append("quota \($0.at.timeIntervalSince(now)) \($0.group) \($0.weekPct) \($0.weekResetsAt?.timeIntervalSince(now) ?? -1)")
        }
        return out
    }

    @Test func twoComputersEndUpWithTheSameReadings() throws {
        let a = try store(), b = try store()
        try a.store.add([week(5, 10), week(4, 11), week(2, 14), week(2, 3, account: "Q", tool: .codex)],
                        spend: [paid(5, 1.1), paid(2, 3.3)], quota: [quota(5, 1), quota(2, 2)])
        try b.store.add([week(5, 10), week(4.5, 10.5), week(3, 100.0 / 7)], spend: [paid(3, 2.2)], quota: [quota(4, 1.5)])
        try tell(b, of: a)
        try tell(a, of: b)
        let read = try readings(a.store)
        #expect(read == (try readings(b.store)))
        #expect(read.count == 12)
        let (left, right) = (try ReadingLog(a.paths, now: now), try ReadingLog(b.paths, now: now))
        #expect(left.shared(with: right.weeks).digests == right.shared(with: left.weeks).digests)
        // Nothing is left to say, and saying it all again adds nothing.
        #expect(left.shared(with: right.weeks).page(lackedBy: right.shared(with: left.weeks).digests).rows.isEmpty)
        try b.store.add(heard: [left.shared(with: right.weeks).page(lackedBy: [:]).rows], now: now)
        #expect(try readings(b.store) == read)
    }

    /// Two computers on different builds compare these, so what is hashed never changes: a changed one sends every hour again.
    @Test func aDigestIsTheSameInEveryBuild() {
        var rows = ReadingRows()
        rows.limits = [.init(at: 1_798_420_500_000, tool: .claude, account: "a1", week: 41.5, ends: 1_798_675_200_000, fiveHour: 12,
                             plan: "max", bills: false),
                       .init(at: 1_798_420_500_000, tool: .codex, account: "c1", week: nil, ends: nil, fiveHour: 3.25, plan: nil,
                             bills: nil)]
        rows.paid = [.init(at: 1_798_420_500_000, account: "a1", amount: 12.34, currency: "AUD", usdPerUnit: 0.65)]
        rows.groups = [.init(at: 1_798_420_500_000, group: "Pro", week: 7, ends: nil)]
        #expect(rows.digest == "73b651469b007328")
    }

    @Test func aThirdComputerHearsOfOneThroughTheOther() throws {
        let a = try store(), b = try store(), c = try store()
        try a.store.add([week(5, 10)], spend: [], quota: [])
        try tell(b, of: a)
        try tell(c, of: b)
        #expect(try readings(c.store) == readings(a.store))
    }

    @Test func whatAnotherComputerReadIsMarkedSoAndHasNoEmail() throws {
        let a = try store(), b = try store()
        try a.store.add([week(5, 10)], spend: [], quota: [])
        try b.store.add([week(4, 11)], spend: [], quota: [])
        // Older builds wrote the account's email in `label`.
        try a.store.exec("UPDATE usage_samples SET label = 'a1@example.com'")
        try tell(b, of: a)
        var read: [Sample] = []
        try b.store.eachSample(since: .distantPast) { read.append($0) }
        #expect(read.map(\.isHeard) == [true, false])
        #expect(read.map(\.stale) == [false, false])
        // An older build, which doesn't know the mark, passes over it: it would hold its limits as ones it saw.
        var stale: [Int64] = []
        try Statement(b.store.db, "SELECT stale FROM usage_samples ORDER BY at").each([]) { stale.append($0.int(0)) }
        #expect(stale == [1, 0])
        let page = try ReadingLog(a.paths, now: now).shared(with: []).page(lackedBy: [:]).rows
        #expect(!String(decoding: try JSONEncoder().encode(page), as: UTF8.self).contains("@"))
    }

    /// Antigravity names no account: two computers on two Google accounts read weeks that end apart.
    @Test func onlyAntigravityWeeksBothReadCross() throws {
        let a = try store(), b = try store(), c = try store()
        try a.store.add([], spend: [], quota: [quota(5, 10, ends: 24), quota(5, 20, ends: 24, group: "Other"), quota(5, 30, ends: nil)])
        try b.store.add([], spend: [], quota: [quota(4, 11, ends: 24.01)])
        try c.store.add([], spend: [], quota: [quota(4, 60, ends: 90)])
        try tell(b, of: a)
        #expect(try readings(b.store).count == 2)
        try tell(c, of: b)
        #expect(try readings(c.store).count == 1)
        // One it was told of is no week of its own.
        #expect(try ReadingLog(b.paths, now: now).weeks == [QuotaWeek(group: "Pro", ends: whole(now + 24.01 * 3_600))])
    }

    /// The middle one of three ends is near both others, which are not near each other.
    @Test func bothComputersPickTheSameWeeksWhenTheirEndsWobble() throws {
        let a = try store(), b = try store(), second = 1.0 / 3_600
        try a.store.add([], spend: [], quota: [quota(5, 1, ends: 24)])
        try b.store.add([], spend: [], quota: [quota(4, 2, ends: 24 + 45 * second), quota(3, 3, ends: 24 + 90 * second)])
        try tell(a, of: b)
        try tell(b, of: a)
        let (left, right) = (try ReadingLog(a.paths, now: now), try ReadingLog(b.paths, now: now))
        #expect(left.shared(with: right.weeks).digests == right.shared(with: left.weeks).digests)
        #expect(try readings(a.store).count == 2)
    }

    @Test func anOlderAnswerAgainIsNotTold() throws {
        let a = try store()
        try a.store.add([week(5, 10, stale: true)], spend: [], quota: [])
        #expect(try ReadingLog(a.paths, now: now).shared(with: []).digests.isEmpty)
    }

    @Test func aPageHoldsWholeHoursNewestFirst() throws {
        let a = try store(), b = try store()
        let each = ReadingHours.page / 2 - 1
        try a.store.add((0..<3).flatMap { hour in (0..<each).map { week(Double(hour) + 0.001 + Double($0) / 8_000, 5) } }, spend: [], quota: [])
        let hours = try ReadingLog(a.paths, now: now).shared(with: [])
        let first = hours.page(lackedBy: [:])
        #expect(first.rows.count == 2 * each)
        #expect(first.before == hours.hours.keys.sorted()[1])
        #expect(try tell(b, of: a) == 2)
        #expect(try readings(b.store) == readings(a.store))
    }

    @Test func impossibleReadingsAreLeftOut() throws {
        let b = try store()
        func limits(at: Double = -1, _ tool: Tool = .claude, _ account: String = "a1", week: Double? = 5, ends: Int64? = 0) -> ReadingRows.Limits {
            .init(at: whole(now + at * 3_600), tool: tool, account: account, week: week, ends: ends, fiveHour: nil, plan: nil, bills: nil)
        }
        var rows = ReadingRows()
        rows.limits = [limits(at: 1), limits(at: -36 * 24), limits(.antigravity), limits(.claude, ""), limits(week: -1), limits(week: 1e9),
                       limits(ends: -1), limits(ends: .max), limits(.claude, String(repeating: "a", count: 257))]
        rows.paid = [.init(at: whole(now + 1), account: "a1", amount: 1, currency: "USD", usdPerUnit: 1),
                     .init(at: whole(now - 1), account: "a1", amount: -1, currency: "USD", usdPerUnit: 1),
                     .init(at: -1, account: "a1", amount: 1, currency: "USD", usdPerUnit: 1)]
        rows.groups = [.init(at: whole(now + 1), group: "Pro", week: 1, ends: 0), .init(at: whole(now - 1), group: "", week: 1, ends: 0)]
        try b.store.add(heard: [rows], now: now)
        #expect(try readings(b.store).isEmpty)
        rows.limits.append(limits())
        try b.store.add(heard: [rows], now: now)
        #expect(try readings(b.store).count == 1)
    }

    /// An older build spelled a Claude account in capitals: it is the reading the other computer has.
    @Test func aReadingInAnotherSpellingIsTheSame() throws {
        let a = try store(), b = try store()
        try a.store.add([week(5, 10, account: "AB")], spend: [paid(5, 1, account: "AB")], quota: [])
        try b.store.add([week(5, 10, account: "ab")], spend: [paid(5, 1, account: "ab")], quota: [])
        #expect(try ReadingLog(a.paths, now: now).shared(with: []).digests == ReadingLog(b.paths, now: now).shared(with: []).digests)
        try a.store.add(heard: [ReadingLog(b.paths, now: now).shared(with: []).page(lackedBy: [:]).rows], now: now)
        #expect(try readings(a.store).count == 2)
    }

    /// What was paid before the month began goes when a later figure from before it is heard, on both alike.
    @Test func paidRowsAreKeptByOneRule() throws {
        let a = try store(), b = try store(), later = utc("2027-01-20T00:00:00Z")
        try a.store.add([], spend: [paid(40 * 24, 1), paid(30 * 24, 2)], quota: [])
        try b.store.add([], spend: [paid(50 * 24, 0.5), paid(20 * 24, 3)], quota: [])
        for (to, from) in [(a, b), (b, a)] {
            let told = try ReadingLog(from.paths, now: later).shared(with: []).page(lackedBy: [:]).rows
            try to.store.add(heard: [told], now: later)
        }
        #expect(try readings(a.store) == readings(b.store))
        let before = try readings(a.store)
        try a.store.prune(now: later)
        #expect(try readings(a.store) == before)
    }

    /// Heard rows come among the ones already counted: an hour both accounts worked in is no one's.
    @Test func theHoursWorkedAreReadAgain() throws {
        let a = try store(), b = try store()
        try a.store.addWork(usd: [.claude: [hourStart(now - 3 * 3_600): 5]])
        try a.store.add([week(4, 10), week(2.5, 12)], spend: [], quota: [])
        #expect(try a.store.work().hours.map(\.account) == ["a1"])
        try b.store.add([week(4, 10, account: "b1"), week(2.4, 12, account: "b1")], spend: [], quota: [])
        try tell(a, of: b)
        #expect(try a.store.work().hours.map(\.account) == [nil])
    }

    @Test func aStoreNotMadeYetCannotAnswer() {
        #expect(throws: StoreError.self) { try ReadingLog(BurnPaths(home: scratchHome()), now: now) }
    }
}
