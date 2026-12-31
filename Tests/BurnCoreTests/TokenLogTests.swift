import Foundation
import Testing

@testable import BurnCore

/// A Claude Code assistant line: 1M input tokens of claude-opus-5-5 is US$4.
func claudeLine(_ id: String, model: String = "claude-opus-5-5-20260901", millionTokens: Int = 1, padding: Int = 0,
                at: String = "2026-12-28T01:15:00.000Z") -> String {
    #"{"sessionId":"s1","message":{"id":"\#(id)","type":"message","role":"assistant","model":"\#(model)","#
        + #""content":[{"type":"text","text":"\#(String(repeating: "x", count: padding))"}],"#
        + #""usage":{"input_tokens":\#(millionTokens * 1_000_000),"output_tokens":0}},"#
        + #""type":"assistant","timestamp":"\#(at)"}"# + "\n"
}

/// A Codex model line; gpt-6.1-sol is US$2 per 1M input tokens, claude-haiku-5-5 is US$0.1.
func codexTurn(_ model: String) -> String {
    #"{"timestamp":"2026-12-28T01:10:00.000Z","type":"turn_context","payload":{"model":"\#(model)"}}"# + "\n"
}

/// A Codex token count: the session's running total.
func codexCount(millionInput: Int, cached: Int? = 0) -> String {
    let cached = cached.map { #""cached_input_tokens":\#($0 * 1_000_000),"# } ?? ""
    return #"{"timestamp":"2026-12-28T01:20:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"#
        + #""total_token_usage":{"input_tokens":\#(millionInput * 1_000_000),\#(cached)"output_tokens":0},"#
        + #""last_token_usage":{"input_tokens":1}}}}"# + "\n"
}

@Suite("Token logs")
struct TokenLogTests {
    let home = scratchHome()
    var paths: BurnPaths { BurnPaths(home: home) }
    var claude: URL { home.appending(path: "claude") }
    var codex: URL { home.appending(path: "codex") }

    private func write(_ text: String, to name: String, in root: URL, appending: Bool = false) throws {
        let url = root.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard appending, let handle = try? FileHandle(forWritingTo: url) else {
            return try Data(text.utf8).write(to: url)
        }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    private func set(_ attributes: [FileAttributeKey: Any], of claudeLog: String) throws {
        try FileManager.default.setAttributes(attributes, ofItemAtPath: claude.appending(path: claudeLog).path)
    }

    /// One scan of each tool to its end, saved as the service does, over a store that is opened and closed around it, as a
    /// restart would.
    @discardableResult
    private func read(maxBytes: Int = 32 << 20, now: Date = utc("2026-12-28T02:05:00Z")) throws -> LoggedWork {
        let store = try Store(paths)
        defer { store.close() }
        for (tool, root) in [(Tool.claude, claude), (.codex, codex)] {
            var scan = try store.scan(tool, roots: [root])
            scan.list(now: now)
            while scan.read(maxBytes: maxBytes) {}
            try store.save(scan)
        }
        return try store.work()
    }

    /// A newer model costs its own price, never an older one's whose name it starts with.
    @Test(arguments: [("claude-opus-5-6", 4.0), ("claude-opus-5-20260301", 5), ("claude-fable-5-2", 8), ("claude-haiku-4-5", 1),
                      ("claude-opus-5-5[1m]", 4), ("claude-opus-5-5-20260901[1m]", 4), ("gpt-6.1-sol-2026-12-28", 2)])
    func aModelIsPricedByItsWholeName(model: String, usd: Double) throws {
        try write(claudeLine("m1", model: model), to: "p/s.jsonl", in: claude)
        #expect(try read().usd == usd)
    }

    /// Counting only the rest of the hour's work would make a point look cheap.
    @Test(arguments: ["claude-opus-5-9", "claude-opus-5-turbo", "claude-opus-5-5-high"]) func anHourWithAModelNotOnTheListHasNoPrice(model: String) throws {
        try write(claudeLine("m1") + claudeLine("m2", model: model) + claudeLine("m3", at: "2026-12-28T00:15:00.000Z"),
                  to: "p/s.jsonl", in: claude)
        try write(codexTurn("gpt-9") + codexCount(millionInput: 1), to: "r.jsonl", in: codex)
        try read()
        try write(claudeLine("m4"), to: "p/s.jsonl", in: claude, appending: true)
        #expect(try read().hours.map(\.usd) == [4, nil, nil])
    }

    /// Claude Code writes its own notices as messages of no model, with no tokens.
    @Test func aNoticeWithNoTokensLeavesItsHourPriced() throws {
        try write(claudeLine("m1") + claudeLine("m2", model: "<synthetic>", millionTokens: 0), to: "p/s.jsonl", in: claude)
        #expect(try read().usd == 4)
    }

    /// Its work can't be taken for the model before it.
    @Test func workThatNamesNoModelLeavesItsHourWithoutAPrice() throws {
        try write(claudeLine("m1") + claudeLine("m2").replacing(#""model":"claude-opus-5-5-20260901","#, with: ""),
                  to: "p/s.jsonl", in: claude)
        try write(codexTurn("gpt-6.1-sol") + codexCount(millionInput: 1)
                    + codexTurn("").replacing(#""model":"""#, with: "") + codexCount(millionInput: 2), to: "r.jsonl", in: codex)
        #expect(try read().hours.map(\.usd) == [nil, nil])
    }

    /// Part of an hour's work would make its points look cheap, so a stop in the middle leaves nothing.
    @Test func aScanIsSavedOnlyWhole() throws {
        try write(claudeLine("m1"), to: "p/s.jsonl", in: claude)
        try read()
        // Two copied in later, for an hour already read.
        try write(claudeLine("m2") + claudeLine("m3"), to: "p/t.jsonl", in: claude)
        let store = try Store(paths)
        var scan = try store.scan(.claude, roots: [claude])
        scan.list(now: utc("2026-12-28T02:05:00Z"))
        let more = scan.read(maxBytes: 10)
        #expect(more)
        #expect(try store.work().usd == 4)
        store.close()
        #expect(try read(maxBytes: 10).usd == 12)
    }

    /// A log that can't be read may hold the work of any hour up to its last change. Only its own tool waits for it.
    @Test(arguments: [("q/t.jsonl", 0o000, 0o600), ("q", 0o000, 0o700)])
    func aLogThatCantBeReadLeavesItsHoursUnknownUntilItCan(path: String, closed: Int, open: Int) throws {
        func permit(_ mode: Int) throws {
            try set([.posixPermissions: mode], of: path)
        }
        try write(claudeLine("m1"), to: "p/s.jsonl", in: claude)
        try write(claudeLine("m2"), to: "q/t.jsonl", in: claude)
        try write(codexTurn("gpt-6.1-sol") + codexCount(millionInput: 1), to: "r.jsonl", in: codex)
        try permit(closed)
        defer { try? permit(open) }
        let work = try read()
        #expect(work.read[.claude] == nil && work.usd == 2)
        try permit(open)
        #expect(try read().usd == 10)
    }

    /// One that never opens, such as another user's, says nothing about the hours since.
    @Test func theHoursAfterALogThatCantBeReadAreKnown() throws {
        try write(claudeLine("m1"), to: "p/s.jsonl", in: claude)
        try write(claudeLine("m2"), to: "p/t.jsonl", in: claude)
        #expect(try read().usd == 8)
        try write(claudeLine("m3"), to: "p/u.jsonl", in: claude)
        try set([.posixPermissions: 0, .modificationDate: utc("2026-12-28T00:40:00Z")], of: "p/u.jsonl")
        let work = try read()
        #expect(work.read[.claude] == [utc("2026-12-28T01:00:00Z")] && work.usd == 8)
    }

    /// A tool with no folder of logs did no work here, which is an answer too.
    @Test func noLogsAtAllIsAWholeScan() throws {
        #expect(try read().read[.codex]?.count == 167)
    }

    /// The meter is read more often than the logs, so an hour counts once a scan that began well after it ended is done.
    @Test func anHourCountsOnceItsLogsWereReadAfterItEnded() throws {
        try write(claudeLine("m1") + claudeLine("m2", at: "2026-12-28T02:10:00.000Z"), to: "p/s.jsonl", in: claude)
        #expect(try read(now: utc("2026-12-28T03:04:00Z")).hours.map(\.usd) == [4])
        #expect(try read(now: utc("2026-12-28T03:05:00Z")).hours.map(\.usd) == [4, 4])
    }

    /// Two of the nine days off are past reading, and what was known before them stays known.
    @Test func aWeekAwayLosesNoHourReadBefore() throws {
        try write(claudeLine("m1"), to: "p/s.jsonl", in: claude)
        let before = try read().read[.claude] ?? [], after = try read(now: utc("2027-01-06T02:05:00Z"))
        #expect(after.usd == 4)
        #expect(after.read[.claude] == before.union((0..<167).map { utc("2026-12-30T03:00:00Z") + Double($0) * 3_600 }))
    }

    /// The first scan passed over m1 as too old; with the clock back it is young enough, and m2 is still to come.
    @Test func aClockPutBackCountsTheWeekAfresh() throws {
        try write(claudeLine("m1", at: "2026-12-21T01:30:00.000Z") + claudeLine("m2") + claudeLine("m3", at: "2026-12-27T01:30:00.000Z"),
                  to: "p/s.jsonl", in: claude)
        #expect(try read(now: utc("2026-12-28T02:30:00Z")).usd == 8)
        let back = try read(now: utc("2026-12-28T00:30:00Z"))
        #expect(back.usd == 8)
        #expect(back.read[.claude] == Set((0..<167).map { utc("2026-12-21T01:00:00Z") + Double($0) * 3_600 }))
        #expect(try read(now: utc("2026-12-28T02:30:00Z")).usd == 12)
    }

    /// Its work went with the rest of the week's, so its place in it goes too.
    @Test func aLogThatCantBeReadWithTheClockPutBackIsReadWholeLater() throws {
        func permit(_ mode: Int) throws {
            try set([.posixPermissions: mode], of: "p/t.jsonl")
        }
        try write(claudeLine("m1"), to: "p/s.jsonl", in: claude)
        try write(claudeLine("m2"), to: "p/t.jsonl", in: claude)
        try write(codexTurn("gpt-6.1-sol") + codexCount(millionInput: 1), to: "r.jsonl", in: codex)
        #expect(try read(now: utc("2026-12-28T02:30:00Z")).usd == 10)
        try permit(0)
        let store = try Store(paths)
        var scan = try store.scan(.claude, roots: [claude])
        scan.list(now: utc("2026-12-28T02:10:00Z"))
        while scan.read() {}
        try store.save(scan)
        store.close()
        try permit(0o600)
        #expect(try read(now: utc("2026-12-28T02:40:00Z")).usd == 10)
    }

    /// Written after the logs were listed, and copied a week later, when its hour is the oldest still counted.
    @Test func aMessageIsKnownForAsLongAsItsHourIsCounted() throws {
        try write(claudeLine("m1"), to: "p/s.jsonl", in: claude)
        let store = try Store(paths)
        var scan = try store.scan(.claude, roots: [claude])
        scan.list(now: utc("2026-12-28T01:58:00Z"))
        let late = claudeLine("m2", at: "2026-12-28T02:01:00.000Z")
        try write(late, to: "p/s.jsonl", in: claude, appending: true)
        while scan.read() {}
        try store.save(scan)
        let later = utc("2027-01-04T01:59:00Z")
        try store.prune(now: later)
        store.close()
        try write(late, to: "p/t.jsonl", in: claude)
        #expect(try read(now: later).usd == 4)
    }

    /// Its first line falls out of the week before its second, when a copy could count it again.
    @Test func aMessageWrittenOverTwoHoursCountsOnce() throws {
        let message = claudeLine("m1", at: "2026-12-28T01:59:50.000Z") + claudeLine("m1", at: "2026-12-28T02:00:10.000Z")
        try write(message, to: "p/s.jsonl", in: claude)
        #expect(try read().usd == 4)
        let later = utc("2027-01-04T01:59:55Z"), store = try Store(paths)
        try store.prune(now: later)
        store.close()
        try write(message, to: "p/t.jsonl", in: claude)
        #expect(try read(now: later).usd == 4)
    }

    /// Two disks can number their files alike, so the number alone doesn't say whose log it is.
    @Test func aFileNumberBothToolsUseKeepsAPlaceForEach() throws {
        try write(claudeLine("m1"), to: "p/s.jsonl", in: claude)
        let store = try Store(paths)
        for tool in [Tool.claude, .codex] {
            var scan = try store.scan(tool, roots: [claude])
            scan.list(now: utc("2026-12-28T02:05:00Z"))
            while scan.read() {}
            try store.save(scan)
        }
        #expect(try store.cursors(of: .claude).count == 1 && store.cursors(of: .codex).count == 1)
    }

    /// What it says isn't known yet, so its hour isn't either; the rest of the week is.
    @Test func anUnfinishedLineLeavesItsHourUnknownUntilItsEnd() throws {
        func touch(_ time: String) throws {
            try set([.modificationDate: utc(time)], of: "p/s.jsonl")
        }
        let line = claudeLine("m1"), hour = utc("2026-12-28T01:00:00Z")
        try write(claudeLine("m0", at: "2026-12-28T00:15:00.000Z") + String(line.prefix(60)), to: "p/s.jsonl", in: claude)
        try touch("2026-12-28T01:15:00Z")
        let before = try read()
        #expect(before.usd == 4)
        #expect(before.read[.claude]?.count == 166 && before.read[.claude]?.contains(hour) == false)
        try write(String(line.dropFirst(60)), to: "p/s.jsonl", in: claude, appending: true)
        let after = try read()
        #expect(after.usd == 8 && after.read[.claude]?.contains(hour) == true)
    }

    /// A log that can't be read keeps an hour unknown as it leaves the look-back: the rest of its work can't be counted.
    @Test func anHourTooOldToReadAgainStaysUnknown() throws {
        try write(claudeLine("m1", at: "2026-12-21T03:10:00.000Z"), to: "p/s.jsonl", in: claude)
        #expect(try read().usd == 4)
        try write(claudeLine("m2", at: "2026-12-21T03:15:00.000Z"), to: "p/t.jsonl", in: claude)
        try set([.posixPermissions: 0], of: "p/t.jsonl")
        #expect(try read().read[.claude] == nil)
        try set([.posixPermissions: 0o600], of: "p/t.jsonl")
        let work = try read(now: utc("2026-12-28T03:20:00Z"))
        #expect(work.usd == 0 && work.read[.claude]?.min() == utc("2026-12-21T04:00:00Z"))
    }

    @Test func aMessageCountsOnceWhereverItIsCopied() throws {
        try write(claudeLine("m1") + claudeLine("m1"), to: "p/one.jsonl", in: claude)
        try write(claudeLine("m1") + claudeLine("m2"), to: "p/resumed.jsonl", in: claude)
        #expect(try read().usd == 8)
    }

    @Test func eachRiseIsPricedAtTheModelInUseAndARestartCarriesOn() throws {
        try write(codexTurn("gpt-6.1-sol") + codexCount(millionInput: 1), to: "2026/12/28/r.jsonl", in: codex)
        #expect(try read().usd == 2)
        try write(codexTurn("claude-haiku-5-5") + codexCount(millionInput: 11), to: "2026/12/28/r.jsonl", in: codex,
                  appending: true)
        #expect(try read().usd == 3)
    }

    /// The next total holds its work too, and says how much of all of it was cached.
    @Test func aCodexTotalThatLeavesOutTheCachedPartWaitsForTheNext() throws {
        try write(codexTurn("gpt-6.1-sol") + codexCount(millionInput: 100, cached: nil) + codexCount(millionInput: 110, cached: 60),
                  to: "r.jsonl", in: codex)
        try read()
        let store = try Store(paths)
        defer { store.close() }
        let row = try #require(try store.logged().rows.first)
        #expect(row.input == 50e6 && row.cacheRead == 60e6)
    }

    /// Other computers refuse a count below nothing, and with it every hour this one shares.
    @Test func aCodexTotalWithMoreCachedThanReadIsNeverBelowNothing() throws {
        try write(codexTurn("gpt-6.1-sol") + codexCount(millionInput: 100) + codexCount(millionInput: 110, cached: 60),
                  to: "r.jsonl", in: codex)
        try read()
        let store = try Store(paths)
        defer { store.close() }
        let rows = try store.logged().rows
        #expect(rows.reduce(0) { $0 + $1.input } == 100e6 && rows.reduce(0) { $0 + $1.cacheRead } == 10e6)
    }

    @Test func aLineOver512KBIsSkippedWhole() throws {
        try write(claudeLine("big", padding: 30 << 20) + claudeLine("m2"), to: "p/s.jsonl", in: claude)
        #expect(try read().usd == 4)
    }

    @Test func aHardLinkedLogIsNeverRead() throws {
        try write(claudeLine("m1"), to: "p/s.jsonl", in: claude)
        try FileManager.default.linkItem(at: claude.appending(path: "p/s.jsonl"), to: claude.appending(path: "p/t.jsonl"))
        #expect(try read().usd == 0)
    }

    @Test func aTurnContextQuotedInsideAnotherEventNeverSetsTheModel() throws {
        let quoted = #"{"payload":{"output":{"model":"claude-haiku-5-5","type":"turn_context"},"#
            + #""type":"function_call_output"},"timestamp":"2026-12-28T01:12:00.000Z","type":"response_item"}"# + "\n"
        try write(codexTurn("gpt-6.1-sol") + quoted + codexCount(millionInput: 1), to: "r.jsonl", in: codex)
        #expect(try read().usd == 2)
    }

    @Test func aCopiedCodexSessionCountsOnce() throws {
        let session = codexTurn("gpt-6.1-sol") + codexCount(millionInput: 1)
        try write(session, to: "2026/12/27/a.jsonl", in: codex)
        try write(session + codexCount(millionInput: 2), to: "2026/12/28/b.jsonl", in: codex)
        #expect(try read().usd == 4)
    }

    @Test func anUnfinishedLongLineIsReadOnceAndOlderLogsStillGetTheirTurn() throws {
        try write(claudeLine("old"), to: "p/old.jsonl", in: claude)
        try set([.modificationDate: Date() - 3_600], of: "p/old.jsonl")
        try write(String(claudeLine("long", padding: 1_500_000).dropLast()), to: "p/new.jsonl", in: claude)
        try read(maxBytes: 1 << 20)
        #expect(try read(maxBytes: 1 << 20).usd == 4)
        try write("\n" + claudeLine("next"), to: "p/new.jsonl", in: claude, appending: true)
        #expect(try read().usd == 8)
    }

    @Test func manyUnfinishedLogsNeverKeepAnOlderOneWaiting() throws {
        try write(claudeLine("old"), to: "p/old.jsonl", in: claude)
        try set([.modificationDate: Date() - 3_600], of: "p/old.jsonl")
        for index in 0..<3 {
            try write(String(claudeLine("tail", padding: 1_000).dropLast()), to: "p/\(index).jsonl", in: claude)
        }
        let store = try Store(paths)
        defer { store.close() }
        var scan = try store.scan(.claude, roots: [claude]), reads = 1
        scan.list(now: utc("2026-12-28T02:05:00Z"))
        // Each read costs its bytes though its cursor stays, and the next goes on past it.
        while scan.read(maxBytes: 1_000) { reads += 1 }
        #expect(reads == 4)
        try store.save(scan)
        #expect(try store.work().usd == 4)
    }

    @Test func aLogIsFollowedByItsFileNotItsName() throws {
        try write(claudeLine("m1"), to: "p/a.jsonl", in: claude)
        try read()
        try FileManager.default.moveItem(at: claude.appending(path: "p/a.jsonl"), to: claude.appending(path: "p/b.jsonl"))
        #expect(try read().usd == 4)
        let store = try Store(paths)
        #expect(try store.cursors(of: .claude).count == 1)
    }

    @Test func aNewFileOnAReusedInodeIsReadFromTheStart() throws {
        try write(claudeLine("m1"), to: "p/a.jsonl", in: claude)
        try read()
        try write(claudeLine("m2") + claudeLine("m3"), to: "p/a.jsonl", in: claude)
        let store = try Store(paths)
        try store.exec("UPDATE token_files SET born = born + 1")
        store.close()
        #expect(try read().usd == 12)
    }

    @Test func aShortenedLogIsReadFromTheStart() throws {
        try write(claudeLine("m1") + claudeLine("m2"), to: "p/a.jsonl", in: claude)
        #expect(try read().usd == 8)
        let handle = try FileHandle(forWritingTo: claude.appending(path: "p/a.jsonl"))
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(claudeLine("m3").utf8))
        try handle.close()
        #expect(try read().usd == 12)
    }

    @Test func aCopyOfOldWorkNeverCountsAgain() throws {
        try write(claudeLine("m1"), to: "p/a.jsonl", in: claude)
        #expect(try read().usd == 4)
        for days in [6.0, 8] {
            let later = utc("2026-12-28T02:00:00Z") + days * 86_400
            let store = try Store(paths)
            try store.prune(now: later)
            store.close()
            try write(claudeLine("m1"), to: "p/copy.jsonl", in: claude)
            try set([.modificationDate: later], of: "p/copy.jsonl")
            #expect(try read(now: later).usd == 4)
        }
    }
}

extension LoggedWork {
    var usd: Double { hours.reduce(0) { $0 + ($1.usd ?? .nan) } }
}
