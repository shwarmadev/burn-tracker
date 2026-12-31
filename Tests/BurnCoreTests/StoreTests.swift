import Foundation
import Testing

@testable import BurnCore

func scratchHome() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appending(path: "burn-\(UUID().uuidString)", directoryHint: .isDirectory)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// A UTC time from `2026-12-28T01:15:00Z`.
func utc(_ text: String) -> Date { try! Date(text, strategy: .iso8601) }

extension Store {
    /// Work worth this many US$, in input tokens of claude-opus-5-5 at US$4 per 1M, in hours whose logs were all read.
    func addWork(usd work: [Tool: [Date: Double]]) throws {
        for (tool, hours) in work {
            for (hour, usd) in hours {
                let key = "\(Int(hour.timeIntervalSince1970 * 1_000)), '\(tool.rawValue)'"
                try exec("""
                    INSERT INTO token_hours VALUES (\(key), 'claude-opus-5-5', \(usd / 4 * 1e6), 0, 0, 0, 0);
                    INSERT INTO token_read (hour, tool) VALUES (\(key));
                    """)
            }
        }
    }
}

@Suite("Store")
struct StoreTests {
    let paths = BurnPaths(home: scratchHome())

    private func rows(_ store: Store, _ sql: String) throws -> [String] {
        var out: [String] = []
        try Statement(store.db, sql).each([]) { out.append($0.text(0)!) }
        return out
    }

    @Test func rowsKeepTheirColumnsAndUnits() throws {
        let store = try Store(paths)
        try store.add([Sample(at: utc("2026-12-28T01:15:00Z"), tool: .claude, account: "a1",
                              weekPct: 41.5, weekResetsAt: utc("2026-12-31T00:00:00Z"), fiveHourPct: 12, plan: "max", bills: false)],
                      spend: [Spend(account: "a1", at: utc("2026-12-28T01:15:00Z"), paid: Paid(usd: 12.34))],
                      quota: [Quota(at: utc("2026-12-28T01:15:00Z"), group: "Pro", weekPct: 7, weekResetsAt: nil)])
        #expect(try rows(store, """
            SELECT quote(at)||','||kind||','||account_id||','||label||','||quote(week_pct)||','||
              quote(week_resets_at)||','||quote(five_hour_pct)||','||stale||','||quote(plan)||','||quote(bills)
              FROM usage_samples
            """) == ["1798420500000,claude,a1,a1,41.5,1798675200000,12.0,0,'max',0"])
        #expect(try rows(store, "SELECT account||','||at||','||used_usd FROM spend_usd") == ["a1,1798420500000,12.34"])
        #expect(try rows(store, "SELECT at||','||group_name||','||week_pct||','||quote(week_resets_at) FROM quota_samples")
            == ["1798420500000,Pro,7.0,NULL"])
    }

    @Test func readingsComeInTheOrderTheyWereTaken() throws {
        let store = try Store(paths), start = utc("2026-12-28T01:15:00Z")
        func sample(_ minute: Double) -> Sample {
            Sample(at: start + minute * 60, tool: .claude, account: "a1", weekPct: minute, weekResetsAt: nil)
        }
        try store.add([sample(3), sample(1), sample(2)], spend: [4, 2, 0, -1].map {
            Spend(account: "a1", at: start + $0 * 60, paid: Paid(usd: 1))
        }, quota: [])
        var read: [String] = []
        func minute(_ at: Date) -> Int { Int(at.timeIntervalSince(start) / 60) }
        try store.eachReading(since: start, spend: { read.append("paid \(minute($0.at))") }, sample: { read.append("week \(minute($0.at))") })
        #expect(read == ["paid 0", "week 1", "paid 2", "week 2", "week 3", "paid 4"])
    }

    /// Whatever its fraction, a time reads back as `kept` says, and is written the same again.
    @Test func aTimeReadBackIsWrittenTheSame() throws {
        let store = try Store(paths), start = utc("2026-12-28T01:15:00Z")
        let times = (0..<1_000).map { start + Double($0) * 1.000_7 }
        func written(_ times: [Date]) throws -> [Date] {
            try store.exec("DELETE FROM quota_samples")
            try store.add([], spend: [], quota: times.map { Quota(at: $0, group: "g", weekPct: 1, weekResetsAt: $0) })
            var read: [Date] = []
            try store.eachQuota(since: .distantPast) {
                #expect($0.at == $0.weekResetsAt)
                read.append($0.at)
            }
            return read
        }
        let kept = try written(times)
        #expect(kept == times.map(Store.kept))
        #expect(try written(kept) == kept)
    }

    @Test func readsARowWrittenInRealNumbers() throws {
        let store = try Store(paths)
        try store.exec("""
            INSERT INTO usage_samples
              (at, kind, account_id, label, week_pct, week_resets_at, five_hour_pct, stale, plan)
            VALUES (1798420500000.0, 'codex', 'c1', 'c@example.com', 98.0, NULL, NULL, 1, 'pro')
            """)
        var read: [Sample] = []
        try store.eachSample(since: .distantPast) { read.append($0) }
        #expect(read == [Sample(at: utc("2026-12-28T01:15:00Z"), tool: .codex, account: "c1",
                                weekPct: 98, weekResetsAt: nil, stale: true, plan: "pro")])
    }

    @Test func oneProcessHoldsTheStoreAndTheLockFileStays() throws {
        let first = try Store(paths)
        #expect(throws: StoreError.self) { try Store(paths) }
        first.close()
        #expect(FileManager.default.fileExists(atPath: paths.lock.path))
        _ = try Store(paths)
    }

    @Test func monthSpendSumsEveryAccountAcrossAGap() throws {
        let store = try Store(paths)
        try store.add([], spend: [
            // Read before the month, then nothing for days: the new month's first reading is a day in and stands.
            Spend(account: "a1", at: utc("2026-11-28T00:00:00Z"), paid: Paid(usd: 40)),
            Spend(account: "a1", at: utc("2026-12-03T00:00:00Z"), paid: Paid(usd: 5)),
            // Removed on the 4th, its spend still counts.
            Spend(account: "b2", at: utc("2026-12-02T00:00:00Z"), paid: Paid(usd: 3)),
            Spend(account: "b2", at: utc("2026-12-04T00:00:00Z"), paid: Paid(usd: 7)),
        ], quota: [])
        #expect(try store.monthSpend(now: utc("2026-12-20T00:00:00Z")) == 12)
    }

    @Test func monthSpendIsUnknownWhileItMayBeLastMonths() throws {
        let store = try Store(paths)
        #expect(try store.monthSpend(now: utc("2026-12-01T05:00:00Z")) == nil)
        try store.add([], spend: [Spend(account: "a1", at: utc("2026-11-30T20:00:00Z"), paid: Paid(usd: 40)),
                                  Spend(account: "a1", at: utc("2026-12-01T02:00:00Z"), paid: Paid(usd: 40))], quota: [])
        #expect(try store.monthSpend(now: utc("2026-12-01T05:00:00Z")) == nil)
        try store.add([], spend: [Spend(account: "a1", at: utc("2026-12-01T04:00:00Z"), paid: Paid(usd: 1))], quota: [])
        #expect(try store.monthSpend(now: utc("2026-12-01T05:00:00Z")) == 1)
    }

    /// The amounts are compared as charged, so a new rate moves what they are worth and nothing else.
    @Test func aNewRateIsNoSpending() throws {
        let store = try Store(paths)
        func read(_ time: String, _ amount: Double, _ rate: Double) throws {
            try store.add([], spend: [Spend(account: "a1", at: utc(time), paid: Paid(amount, currency: "AUD", usdPerUnit: rate))], quota: [])
        }
        try read("2026-11-30T20:00:00Z", 100, 0.66)
        try read("2026-12-01T01:00:00Z", 100, 0.65)
        #expect(try store.monthSpend(now: utc("2026-12-01T01:00:00Z")) == nil)
        try read("2026-12-01T02:00:00Z", 0, 0.65)
        #expect(try store.monthSpend(now: utc("2026-12-01T02:00:00Z")) == 0)
        try read("2026-12-01T03:00:00Z", 10, 0.5)
        #expect(try store.monthSpend(now: utc("2026-12-01T03:00:00Z")) == 5)
        #expect(try store.monthSpend(now: utc("2026-12-01T03:00:00Z")) { $0 == "AUD" ? 0.75 : nil } == 7.5)
        #expect(try store.monthSpend(now: utc("2026-12-01T03:00:00Z")) { _ in nil } == 5)
    }

    /// Nothing paid is this month's figure on its 1st too, so an account removed after it leaves the month known.
    @Test func nothingPaidIsKnownAtOnce() throws {
        let store = try Store(paths)
        func read(_ time: String, _ paid: Paid) throws { try store.add([], spend: [Spend(account: "a1", at: utc(time), paid: paid)], quota: []) }
        try read("2026-11-30T20:00:00Z", Paid(usd: 66))
        try read("2026-12-01T01:00:00Z", Paid(0, currency: "AUD", usdPerUnit: 0.5))
        #expect(try store.monthSpend(now: utc("2026-12-03T00:00:00Z")) == 0)
        try read("2026-12-01T01:05:00Z", Paid(6, currency: "AUD", usdPerUnit: 0.5))
        #expect(try store.monthSpend(now: utc("2026-12-03T00:00:00Z")) == 3)
        try read("2026-12-01T01:10:00Z", Paid(usd: 5))
        #expect(try store.monthSpend(now: utc("2026-12-03T00:00:00Z")) == nil)
    }

    /// Before amounts were kept as charged, a row held US$ alone. The first one kept as charged says nothing was paid since.
    @Test func rowsInUSDollarsAloneAreReadAsThose() throws {
        let store = try Store(paths), now = utc("2026-12-03T00:05:00Z")
        try store.exec("""
            INSERT INTO spend_usd (account, at, used_usd) VALUES
              ('a1', \(Int(utc("2026-12-03T00:00:00Z").timeIntervalSince1970) * 1_000), 66),
              ('b2', \(Int(utc("2026-12-03T00:00:00Z").timeIntervalSince1970) * 1_000), 4);
            """)
        #expect(try store.monthSpend(now: now) == 70)
        let paid = [Spend(account: "a1", at: now, paid: Paid(100, currency: "AUD", usdPerUnit: 0.5)),
                    Spend(account: "b2", at: now, paid: Paid(usd: 6))]
        var rises = [String: Double](), settled = [String: SettledSpend]()
        try store.add([], spend: paid, quota: [])
        try store.eachSpend(since: .distantPast) { rises[$0.account] = settled[$0.account, default: SettledSpend()].take($0.paid, at: $0.at) }
        #expect(rises == ["a1": 0, "b2": 2])
        #expect(try store.monthSpend(now: now) == 56)
        #expect(try rows(store, "SELECT CAST(used_usd AS TEXT) FROM spend_usd ORDER BY at, account") == ["66.0", "4.0", "50.0", "6.0"])
    }

    @Test func aFigureFromLaterThanNowIsNotSpentYet() throws {
        let store = try Store(paths)
        try store.add([], spend: [Spend(account: "a1", at: utc("2026-12-03T00:00:00Z"), paid: Paid(usd: 5)),
                                  Spend(account: "a1", at: utc("2026-12-03T00:10:00Z"), paid: Paid(usd: 11)),
                                  Spend(account: "a1", at: utc("2027-01-01T00:00:00Z"), paid: Paid(usd: 1))], quota: [])
        #expect(try store.monthSpend(now: utc("2026-12-03T00:05:00Z")) == 5)
        #expect(try store.monthSpend(now: utc("2026-12-03T00:11:00Z")) == 11)
    }

    @Test func oneAccountInTwoSpellingsCountsOnce() throws {
        let store = try Store(paths)
        try store.add([], spend: [Spend(account: "acct", at: utc("2026-12-03T00:00:00Z"), paid: Paid(usd: 5)),
                                  Spend(account: "ACCT", at: utc("2026-12-03T00:10:00Z"), paid: Paid(usd: 6))], quota: [])
        #expect(try store.monthSpend(now: utc("2026-12-03T00:10:00Z")) == 6)
    }

    /// On the 1st, a smaller figure would mean the month had started afresh.
    @Test(arguments: [[1, 50], [50, 1]], [false, true])
    func twoFiguresAtOneTimeCountAsTheHigher(_ figures: [Double], together: Bool) throws {
        let store = try Store(paths), at = utc("2026-12-01T00:00:00Z")
        try store.add([], spend: [Spend(account: "a1", at: at - 60, paid: Paid(usd: 50))], quota: [])
        let readings = figures.map { Spend(account: "a1", at: at, paid: Paid(usd: $0)) }
        for batch in together ? [readings] : readings.map({ [$0] }) {
            try store.add([], spend: batch, quota: [])
            _ = try store.monthSpend(now: at)
        }
        #expect(try store.monthSpend(now: at) == nil)
    }

    @Test func pruneKeepsEachAccountsLastSpendBeforeTheMonth() throws {
        let store = try Store(paths)
        try store.add([Sample(at: utc("2026-10-01T00:00:00Z"), tool: .claude, account: "a1", weekPct: 1,
                              weekResetsAt: nil)],
                      spend: [Spend(account: "a1", at: utc("2026-09-01T00:00:00Z"), paid: Paid(usd: 1)),
                              Spend(account: "a1", at: utc("2026-09-20T00:00:00Z"), paid: Paid(usd: 30))], quota: [])
        try store.prune(now: utc("2026-12-20T00:00:00Z"))
        var samples = 0
        try store.eachSample(since: .distantPast) { _ in samples += 1 }
        #expect(samples == 0)
        #expect(try rows(store, "SELECT used_usd FROM spend_usd") == ["30.0"])
        #expect(try store.monthSpend(now: utc("2026-12-20T00:00:00Z")) == 0)
    }

    @Test func anHourBelongsToTheOneAccountWhoseMeterRose() throws {
        let store = try Store(paths)
        func sample(_ account: String, _ time: String, _ pct: Double) -> Sample {
            Sample(at: utc(time), tool: .claude, account: account, weekPct: pct, weekResetsAt: nil)
        }
        try store.add([sample("a1", "2026-12-28T00:55:00Z", 10), sample("b2", "2026-12-28T00:55:00Z", 10),
                       sample("a1", "2026-12-28T01:30:00Z", 12), sample("b2", "2026-12-28T01:30:00Z", 10),
                       sample("a1", "2026-12-28T02:30:00Z", 13), sample("b2", "2026-12-28T02:30:00Z", 11)],
                      spend: [], quota: [])
        try store.addWork(usd: [.claude: [utc("2026-12-28T01:00:00Z"): 4, utc("2026-12-28T02:00:00Z"): 2]])
        #expect(try store.work().hours.map(\.account) == ["a1", nil])
    }

    /// Whether an account worked is told by the rule that counts its points: each case is a1's and b2's readings in one
    /// hour, as minutes, week, week end in hours, five hours and stale, and whose the hour is.
    @Test(arguments: [
        ("the end wobbles by a millisecond", [(-5, 10, 50, nil, false), (5, 12, 50.000_000_3, nil, false)], "a1"),
        ("its first use gives the week its end", [(-5, 0, 168, nil, false), (5, 3, 169, nil, false)], "a1"),
        ("a new week began, no higher", [(-5, 8, 0.05, nil, false), (5, 8, 168, nil, false)], "a1"),
        ("one answer without the week", [(-5, 10, 50, 20, false), (2, nil, nil, 20, false), (5, 12, 50, 20, false)], "a1"),
        ("the same high again after a dip", [(-5, 10, 50, nil, false), (2, 9, 50, nil, false), (5, 10, 50, nil, false)], nil),
        ("the high before a stale answer", [(-5, 10, 50, nil, false), (2, 4, 50, nil, true), (5, 10, 50, nil, false)], nil),
        ("a dip stored twice", [(-5, 10, 50, nil, false), (2, 9, 50, nil, false), (2, 9, 50, nil, false), (5, 10, 50, nil, false)],
         nil),
    ] as [(String, [(Double, Double?, Double?, Double?, Bool)], String?)])
    func aWorkerIsToldByTheRuleOfItsPoints(what: String, readings: [(Double, Double?, Double?, Double?, Bool)], who: String?) throws {
        let hour = utc("2026-12-28T01:00:00Z")
        func samples(_ account: String, _ readings: [(Double, Double?, Double?, Double?, Bool)]) -> [Sample] {
            readings.map { minute, week, ends, fiveHour, stale in
                Sample(at: hour + minute * 60, tool: .claude, account: account, weekPct: week,
                       weekResetsAt: ends.map { hour + $0 * 3_600 }, fiveHourPct: fiveHour, stale: stale)
            }
        }
        let alone = try Store(paths)
        try alone.add(samples("a1", readings), spend: [], quota: [])
        try alone.addWork(usd: [.claude: [hour: 4]])
        #expect(try alone.work().hours.map(\.account) == [who], "\(what)")
        // Beside an account that worked, the hour is that one's only when this one didn't.
        try alone.add(samples("b2", [(-4, 10, 50, nil, false), (6, 12, 50, nil, false)]), spend: [], quota: [])
        #expect(try alone.work().hours.map(\.account) == [who == nil ? "b2" : nil], "\(what), beside b2")
    }

    /// A five-hour reading falls only when its window ends, so any change to more than nothing is use.
    @Test(arguments: [([2, 0, 0, 2], "a1"), ([90, 20], "a1"), ([2, 3], "a1"), ([2, 2], nil), ([2, 0], nil)] as [([Double], String?)])
    func aWorkerIsSeenInItsFiveHourWindows(readings: [Double], who: String?) throws {
        let store = try Store(paths), hour = utc("2026-12-28T06:00:00Z")
        try store.add(readings.enumerated().map { index, used in
            Sample(at: hour + Double(index) * 300 - 60, tool: .claude, account: "a1", weekPct: 10,
                   weekResetsAt: nil, fiveHourPct: used)
        }, spend: [], quota: [])
        try store.addWork(usd: [.claude: [hour: 4]])
        #expect(try store.work().hours.map(\.account) == [who])
    }

    /// A percent of one plan says nothing about the next, so the next one's readings are held against its own.
    @Test func aWorkerIsSeenOnAnotherPlan() throws {
        let store = try Store(paths), hour = utc("2026-12-28T01:00:00Z")
        func sample(_ minute: Double, _ week: Double, _ plan: String?) -> Sample {
            Sample(at: hour + minute * 60, tool: .codex, account: "a1", weekPct: week, weekResetsAt: hour + 360_000,
                   plan: plan)
        }
        try store.add([sample(-5, 5, "plus"), sample(2, 2, "pro"), sample(4, 2, nil), sample(8, 5, "pro")], spend: [], quota: [])
        try store.addWork(usd: [.codex: [hour: 4]])
        #expect(try store.work().hours.map(\.account) == ["a1"])
    }

    /// As the points do, a plan counts from the first week read on it.
    @Test func aPlanNamedWithoutItsWeekChangesNothing() throws {
        let store = try Store(paths), hour = utc("2026-12-28T01:00:00Z")
        func sample(_ minute: Double, _ week: Double?, _ fiveHour: Double?, _ plan: String?) -> Sample {
            Sample(at: hour + minute * 60, tool: .codex, account: "a1", weekPct: week, weekResetsAt: hour + 360_000,
                   fiveHourPct: fiveHour, plan: plan)
        }
        try store.add([sample(-5, 10, 0, "plus"), sample(2, nil, 0, "pro"), sample(8, 12, 0, nil)], spend: [], quota: [])
        try store.addWork(usd: [.codex: [hour: 4]])
        #expect(try store.work().hours.map(\.account) == ["a1"])
    }

    @Test func workOfAToolThisBuildDoesNotKnowIsLeftOut() throws {
        let store = try Store(paths), hour = utc("2026-12-28T01:00:00Z")
        try store.addWork(usd: [.claude: [hour: 4]])
        try store.exec("""
            INSERT INTO token_hours SELECT hour, 'newer', model, input, 0, 0, 0, 0 FROM token_hours;
            INSERT INTO token_read SELECT 'newer', hour FROM token_read;
            """)
        #expect(try store.work().hours.map(\.tool) == [.claude])
    }

    /// An hour counts once both Macs read their logs for it, with what both did in it.
    @Test func theWorkOfTwoMacsIsAddedUpByHour() throws {
        let store = try Store(paths), first = utc("2026-12-28T01:00:00Z"), hour = Int(first.timeIntervalSince1970 / 3_600)
        try store.addWork(usd: [.claude: [first: 4, first + 3_600: 2, first + 7_200: 1], .codex: [first: 3]])
        var other = LoggedHours()
        other.read = ["claude": [hour, hour + 1, hour + 9], "newer": [hour]]
        func row(_ hour: Int, _ model: String, tool: String = "claude") -> LoggedHours.Row {
            .init(hour: hour, tool: tool, model: model, input: 2.5e6, output: 0, cacheRead: 0, cacheWrite: 0, cacheWriteHour: 0)
        }
        other.rows = [row(hour, "claude-opus-5-5"), row(hour + 1, "a-model-with-no-price"), row(hour, "claude-opus-5-5", tool: "newer")]
        let work = try store.work(with: other)
        #expect(work.read == [.claude: [first, first + 3_600]])
        #expect(try work.isShared && !store.work().isShared)
        #expect(work.hours.map(\.usd) == [14, nil] && work.hours.map(\.tool) == [.claude, .claude])
        // What this Mac says to itself doubles it, and alone it says what it always did.
        #expect(try store.work(with: store.logged()).hours.map(\.usd) == store.work().hours.map { $0.usd.map { $0 * 2 } })
    }

    /// Older builds stored a Claude id as the config spelled it.
    @Test(arguments: [Tool.claude, .codex])
    func aClaudeAccountInTwoSpellingsIsOneWorker(tool: Tool) throws {
        let store = try Store(paths)
        func sample(_ account: String, _ time: String, _ pct: Double) -> Sample {
            Sample(at: utc(time), tool: tool, account: account, weekPct: pct, weekResetsAt: nil)
        }
        try store.add([sample("A1", "2026-12-28T00:55:00Z", 10), sample("A1", "2026-12-28T01:10:00Z", 11),
                       sample("a1", "2026-12-28T01:20:00Z", 11), sample("a1", "2026-12-28T01:30:00Z", 12)],
                      spend: [], quota: [])
        try store.addWork(usd: [tool: [utc("2026-12-28T01:00:00Z"): 4]])
        // Codex compares ids exactly, so there they are two accounts.
        #expect(try store.work().hours.map(\.account) == [tool == .claude ? "a1" : nil])
    }

    @Test func anHourIsFollowedAsItsReadingsComeIn() throws {
        let store = try Store(paths)
        let hour = utc("2026-12-28T01:00:00Z")
        try store.addWork(usd: [.claude: [hour: 4]])
        func account(after minutes: Double, _ account: String, _ pct: Double, usd: Double) throws -> String? {
            let at = hour + minutes * 60
            try store.add([Sample(at: at, tool: .claude, account: account, weekPct: pct, weekResetsAt: nil)],
                          spend: [Spend(account: account, at: at, paid: Paid(usd: usd))], quota: [])
            return try store.work().hours.first?.account
        }
        #expect(try account(after: -5, "a1", 10, usd: 5) == nil)
        #expect(try account(after: 5, "a1", 11, usd: 5) == "a1")
        #expect(try account(after: 10, "a1", 11, usd: 5) == "a1")
        #expect(try account(after: 15, "a1", 11, usd: 6) == nil)
    }

    /// One tool's slow answer is written after a later reading of the other, and a clock can step back.
    @Test(arguments: [[0, 1, 2, 3, 4, 5], [0, 1, 3, 2, 5, 4], [5, 4, 3, 2, 1, 0], [3, 0, 5, 1, 4, 2]])
    func rowsWrittenInAnyOrderReadAsAFreshOpenDoes(order: [Int]) throws {
        let hour = utc("2026-12-28T01:00:00Z")
        let rows: [(minute: Double, tool: Tool, account: String, pct: Double, usd: Double)] = [
            (-5, .claude, "a1", 10, 5), (-4, .codex, "c1", 10, 0), (20, .claude, "a1", 12, 5), (21, .codex, "c1", 11, 0),
            (70, .claude, "a1", 13, 7), (71, .codex, "c1", 12, 0),
        ]
        var store = try Store(paths)
        try store.addWork(usd: [.claude: [hour: 4, hour + 3_600: 2], .codex: [hour: 3, hour + 3_600: 1]])
        for row in order.map({ rows[$0] }) {
            let at = hour + row.minute * 60
            try store.add([Sample(at: at, tool: row.tool, account: row.account, weekPct: row.pct,
                                  weekResetsAt: nil)],
                          spend: [Spend(account: row.account, at: at, paid: Paid(usd: row.usd))], quota: [])
            _ = try store.work().hours
        }
        let (work, spend) = (try store.work().hours, try store.monthSpend(now: hour + 7_200))
        #expect(work.map(\.account) == ["a1", "c1", nil, "c1"])
        store.close()
        store = try Store(paths)
        #expect(try store.work().hours == work)
        #expect(try store.monthSpend(now: hour + 7_200) == spend)
    }

    /// An account whose meter rose in the hour from `since`, with its spend readings.
    private func workHour(spend: [Spend], since: String = "2026-12-01T00:00:00Z") throws -> String? {
        let store = try Store(paths)
        let hour = utc(since)
        try store.add([Sample(at: hour - 300, tool: .claude, account: "a1", weekPct: 99, weekResetsAt: nil),
                       Sample(at: hour + 1_800, tool: .claude, account: "a1", weekPct: 100, weekResetsAt: nil)],
                      spend: spend, quota: [])
        try store.addWork(usd: [.claude: [hour: 8]])
        return try store.work().hours.first?.account
    }

    @Test(arguments: [("2026-12-28T00:55:00Z", 10.0, 13.0), ("2026-12-27T22:50:00Z", 0, 3)])
    func anHourWhosePaidUseRoseIsNoAccounts(before: String, was: Double, became: Double) throws {
        #expect(try workHour(spend: [Spend(account: "a1", at: utc(before), paid: Paid(usd: was)),
                                     Spend(account: "a1", at: utc("2026-12-28T01:30:00Z"), paid: Paid(usd: became))],
                             since: "2026-12-28T01:00:00Z") == nil)
    }

    @Test func spendInANewBillingMonthIsARiseFromNothing() throws {
        #expect(try workHour(spend: [Spend(account: "a1", at: utc("2026-11-30T23:30:00Z"), paid: Paid(usd: 50)),
                                     Spend(account: "a1", at: utc("2026-12-01T00:30:00Z"), paid: Paid(usd: 3))]) == nil)
    }

    @Test func lastMonthsFigureStillShownOnThe1stIsNotPaidUse() throws {
        #expect(try workHour(spend: [Spend(account: "a1", at: utc("2026-11-30T23:30:00Z"), paid: Paid(usd: 50)),
                                     Spend(account: "a1", at: utc("2026-12-01T00:30:00Z"), paid: Paid(usd: 50))]) == "a1")
    }

    @Test func aBaselineOlderThan40DaysSaysNothingAboutTheMonth() throws {
        let store = try Store(paths)
        try store.add([], spend: [Spend(account: "a1", at: utc("2026-10-15T00:00:00Z"), paid: Paid(usd: 500)),
                                  Spend(account: "a1", at: utc("2026-12-01T01:00:00Z"), paid: Paid(usd: 500)),
                                  Spend(account: "a1", at: utc("2026-12-01T02:00:00Z"), paid: Paid(usd: 3))], quota: [])
        #expect(try store.monthSpend(now: utc("2026-12-01T03:00:00Z")) == 500)
    }

    @Test func pruningAHalfYearOfSpendIsQuick() throws {
        let store = try Store(paths)
        let start = utc("2026-07-01T00:00:00Z")
        let spend = (0..<4_320).map { Spend(account: "a1", at: start + Double($0) * 3_600, paid: Paid(usd: 1)) }
        try store.add([], spend: spend, quota: [])
        let clock = ContinuousClock.now
        try store.prune(now: utc("2026-12-28T00:00:00Z"))
        #expect(ContinuousClock.now - clock < .seconds(1))
    }
}
