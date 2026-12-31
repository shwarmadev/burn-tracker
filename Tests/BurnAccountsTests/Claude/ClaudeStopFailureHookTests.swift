import Foundation
import Testing
@testable import BurnAccounts

@Suite("Claude stop-failure hook")
struct ClaudeStopFailureHookTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("takes the limit from the newest matching transcript record")
    func readsTheLimitFromTheNewestTranscriptRecord() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        let transcript = """
        {"isApiErrorMessage":true,"error":"rate_limit","quotaLimits":{"rateLimitType":"five_hour","resetsAt":\(Int(now.timeIntervalSince1970) + 1_800)}}
        {"isApiErrorMessage":true,"error":"rate_limit","quotaLimits":{"rateLimitType":"seven_day_opus","resetsAt":\(Int(now.timeIntervalSince1970) + 7_200)}}
        """

        let outcome = fixture.record(transcript: transcript, now: now)

        #expect(outcome == .noted)
        let note = try #require(fixture.notes.notes().last)
        #expect(note.limitType == .sevenDayOpus)
        #expect(note.resetsAt == now.addingTimeInterval(7_200))
        #expect(note.resetsAtSource == .transcript)
        #expect(note.accountUUID == "pilot")
    }

    @Test("never borrows an older record's limit for a failure whose own record says less", arguments: [
        (#""quotaLimits":{"rateLimitType":"seven_day_opus"}"#, ClaudeLimitType.sevenDayOpus),
        (#""quotaLimits":{}"#, .fiveHour), (#""status":429"#, .fiveHour),
    ])
    func usesOnlyTheNewestRecord(says: String, limit: ClaudeLimitType) throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        let transcript = """
        {"isApiErrorMessage":true,"error":"rate_limit","quotaLimits":{"rateLimitType":"seven_day","resetsAt":\(Int(now.timeIntervalSince1970) + 1_800)}}
        {"isApiErrorMessage":true,"error":"rate_limit",\(says)}
        """

        #expect(fixture.record(transcript: transcript, now: now) == .noted)
        let note = try #require(fixture.notes.notes().last)
        #expect(note.limitType == limit)
        #expect(note.resetsAtSource == .default)
    }

    @Test("a record from an earlier failure is not this one's", arguments: [(-3.0, true), (-600, false)])
    func ignoresAnEarlierFailure(written: Double, counts: Bool) throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        let time = (now + written).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        let record = #"{"timestamp":"\#(time)","isApiErrorMessage":true,"error":"rate_limit","quotaLimits":{"rateLimitType":"seven_day","resetsAt":1800007200}}"#

        #expect(fixture.record(transcript: record, now: now) == .noted)
        #expect(fixture.notes.notes().last?.resetsAtSource == (counts ? .transcript : .default))
    }

    @Test("a five-hour limit named without its reset ends at the reset the app last saw")
    func usesTheCachedResetForANamedFiveHourLimit() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        try fixture.writeCache(fiveHourResetsAt: now + 300)
        let record = #"{"isApiErrorMessage":true,"error":"rate_limit","quotaLimits":{"rateLimitType":"five_hour"}}"#

        #expect(fixture.record(transcript: record, now: now) == .noted)
        #expect(fixture.notes.notes().last?.resetsAt == now + 300)
        #expect(fixture.notes.notes().last?.resetsAtSource == .cache)
    }

    /// The session hit the last account's limit, Burn switched, and the new account's own record is written late.
    @Test("waits past the last account's limit for the new account's", arguments: [-40.0, -20, nil])
    func waitsForTheNewAccountsRecord(old: Double?) throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        try fixture.writeSwitchLine(to: "pilot", outcome: "switched", time: now - 25)
        func record(_ type: String, _ written: Double?) -> String {
            let time = written.map { (now + $0).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)) }
            return #"{"timestamp":"\#(time ?? "")","isApiErrorMessage":true,"error":"rate_limit","quotaLimits":{"rateLimitType":"\#(type)","resetsAt":1800007200}}"# + "\n"
        }
        let first = record("five_hour", old)
        var reads = 0
        let outcome = fixture.recorder.record(
            payload: Data(#"{"error":"rate_limit","transcript_path":"/tmp/t.jsonl"}"#.utf8),
            transcriptReader: { _ in
                reads += 1
                return Data((reads < 3 ? first : first + record("seven_day_opus", -0.1)).utf8)
            },
            now: now
        )

        #expect(outcome == .noted)
        #expect(fixture.notes.notes().last?.limitType == .sevenDayOpus)
        // Never written at all: nothing is known of this limit but that it was hit.
        #expect(fixture.record(transcript: first, now: now) == .noted)
        #expect(fixture.notes.notes().last?.resetsAtSource == .default)
    }

    @Test("ignores transcript records that are not a rate limit")
    func ignoresNonRateLimitRecords() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        let transcript = """
        {"isApiErrorMessage":false,"error":"rate_limit","quotaLimits":{"rateLimitType":"seven_day","resetsAt":\(Int(now.timeIntervalSince1970) + 7_200)}}
        {"isApiErrorMessage":true,"error":"overloaded","quotaLimits":{"rateLimitType":"seven_day","resetsAt":\(Int(now.timeIntervalSince1970) + 7_200)}}
        """

        _ = fixture.record(transcript: transcript, now: now)

        let note = try #require(fixture.notes.notes().last)
        #expect(note.resetsAtSource == .default)
    }

    @Test("accepts a reset as an ISO string")
    func acceptsISOResets() throws {
        let iso = try HookFixture()
        defer { iso.remove() }

        _ = iso.record(
            transcript: #"{"isApiErrorMessage":true,"error":"rate_limit","quotaLimits":{"rateLimitType":"five_hour","resetsAt":"2027-01-15T09:00:00Z"}}"#,
            now: now
        )

        #expect(iso.notes.notes().last?.resetsAt == now.addingTimeInterval(3_600))
    }

    @Test("falls back to the cached five-hour reset the app wrote")
    func fallsBackToTheCachedFiveHourReset() throws {
        // The two files may spell one account in different case.
        let fixture = try HookFixture(state: #"{"oauthAccount":{"accountUuid":"PILOT"}}"#)
        defer { fixture.remove() }
        try fixture.writeCache(fiveHourResetsAt: now.addingTimeInterval(7_200))

        _ = fixture.record(transcript: "", now: now)

        let note = try #require(fixture.notes.notes().last)
        #expect(note.limitType == .fiveHour)
        #expect(note.resetsAt == now.addingTimeInterval(7_200))
        #expect(note.resetsAtSource == .cache)
    }

    @Test("ignores a cached reset that is in the past or further out than five hours")
    func ignoresACachedResetThatIsPastOrTooFar() throws {
        for offset in [-60.0, 9 * 3_600.0] {
            let fixture = try HookFixture()
            defer { fixture.remove() }
            try fixture.writeCache(fiveHourResetsAt: now.addingTimeInterval(offset))

            _ = fixture.record(transcript: "", now: now)

            #expect(fixture.notes.notes().last?.resetsAtSource == .default)
        }
    }

    @Test("defaults to a one hour block when nothing is known")
    func defaultsToOneHourWhenNothingIsKnown() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }

        _ = fixture.record(transcript: "", now: now)

        let note = try #require(fixture.notes.notes().last)
        #expect(note.resetsAt == now.addingTimeInterval(3_600))
        #expect(note.resetsAtSource == .default)
        #expect(note.limitType == .fiveHour)
    }

    @Test("clamps an absurd reset back to the default")
    func clampsAnAbsurdResetToTheDefault() throws {
        let tooLate = try HookFixture()
        defer { tooLate.remove() }
        let farFuture = try HookFixture()
        defer { farFuture.remove() }

        _ = tooLate.record(
            transcript: #"{"isApiErrorMessage":true,"error":"rate_limit","quotaLimits":{"rateLimitType":"five_hour","resetsAt":\#(Int(now.timeIntervalSince1970) + 9 * 3_600)}}"#,
            now: now
        )
        _ = farFuture.record(
            transcript: #"{"isApiErrorMessage":true,"error":"rate_limit","quotaLimits":{"rateLimitType":"seven_day","resetsAt":\#(Int(now.timeIntervalSince1970) + 30 * 86_400)}}"#,
            now: now
        )

        #expect(tooLate.notes.notes().last?.resetsAt == now.addingTimeInterval(3_600))
        #expect(tooLate.notes.notes().last?.resetsAtSource == .default)
        #expect(farFuture.notes.notes().last?.resetsAt == now.addingTimeInterval(3_600))
        #expect(farFuture.notes.notes().last?.resetsAtSource == .default)
    }

    @Test("writes nothing when Claude Code names no live account")
    func writesNothingWithoutAnActiveAccount() throws {
        let broken = try HookFixture(state: "{ not json")
        defer { broken.remove() }
        #expect(broken.record(transcript: "", now: now) == .noActiveAccount)
        #expect(broken.notes.notes().isEmpty)

        let missing = try HookFixture(state: nil)
        defer { missing.remove() }
        #expect(missing.record(transcript: "", now: now) == .noActiveAccount)
        #expect(missing.notes.notes().isEmpty)
    }

    @Test("skips a note while a swap is under way, or moments after one, though another failed since")
    func skipsANoteDuringASwap() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        let notice = ClaudeUnfinishedSwitch.noticePath(besides: fixture.marker)
        try Data().write(to: notice)
        #expect(fixture.record(transcript: "", now: now) == .swapRaced)

        try FileManager.default.removeItem(at: notice)
        try fixture.writeSwitchLine(to: "pilot", outcome: "switched", time: now.addingTimeInterval(-5))
        try fixture.writeSwitchLine(to: "other", outcome: "switch_busy", time: now.addingTimeInterval(-1))
        #expect(fixture.record(transcript: "", now: now) == .swapRaced)
        #expect(fixture.notes.notes().isEmpty)
    }

    @Test("writes the note when the last swap failed")
    func writesTheNoteWhenTheLastSwapFailed() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        try fixture.writeSwitchLine(to: "pilot", outcome: "switch_busy", time: now.addingTimeInterval(-1))

        #expect(fixture.record(transcript: "", now: now) == .noted)
        #expect(fixture.notes.notes().count == 1)
    }

    @Test("the tail drops the line it cuts into, keeps one that starts at the cut, and reads nothing before it")
    func tailKeepsOnlyWholeLines() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        try fixture.writeSwitchLine(to: "older", outcome: "switched", time: now.addingTimeInterval(-600))
        let afterFirst = try Data(contentsOf: fixture.switchLogPath).count
        try fixture.writeSwitchLine(to: "pilot", outcome: "switched", time: now.addingTimeInterval(-60))
        let total = try Data(contentsOf: fixture.switchLogPath).count

        // The window starts on the newline that ends the previous line, so the last line
        // is whole and must not be mistaken for a fragment.
        #expect(fixture.switchLog.lastTakeover(maxBytes: total - afterFirst) == now.addingTimeInterval(-60))
        #expect(fixture.switchLog.lastTakeover(maxBytes: total - afterFirst + 10) == now.addingTimeInterval(-60))
        #expect(fixture.switchLog.lastTakeover(maxBytes: total - afterFirst - 10) == nil)
    }

    @Test("reads a wide enough tail by default")
    func readsAWideEnoughTailByDefault() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        // A 6 KB line: a window too narrow for it sees only a fragment, finds no takeover and skips the swap race check.
        try fixture.writeSwitchLine(
            to: String(repeating: "pilot", count: 1_200),
            outcome: "switched",
            time: now.addingTimeInterval(-3)
        )

        #expect(fixture.switchLog.lastTakeover() == now.addingTimeInterval(-3))
    }

    @Test("writes a note only with positive evidence of a rate limit")
    func requiresPositiveEvidenceOfARateLimit() throws {
        // Nothing says this was a limit: the matcher alone is not evidence, because a
        // mis-scoped matcher would sideline a healthy account on every ordinary failure.
        let empty = try HookFixture()
        defer { empty.remove() }
        #expect(empty.recorder.record(payload: Data(), transcriptReader: { _ in nil }, now: now) == .notRateLimited)
        #expect(empty.notes.notes().isEmpty)

        let other = try HookFixture()
        defer { other.remove() }
        #expect(
            other.recorder.record(
                payload: Data(#"{"hook_event_name":"StopFailure","error":"overloaded"}"#.utf8),
                transcriptReader: { _ in nil },
                now: now
            ) == .notRateLimited
        )
        #expect(other.notes.notes().isEmpty)
    }

    @Test("accepts the transcript alone as evidence")
    func acceptsTheTranscriptAsEvidence() throws {
        let fromTranscript = try HookFixture()
        defer { fromTranscript.remove() }
        let record = #"{"isApiErrorMessage":true,"error":"rate_limit","quotaLimits":{"rateLimitType":"five_hour","resetsAt":1800003600}}"#
        #expect(
            fromTranscript.recorder.record(
                payload: Data(#"{"hook_event_name":"StopFailure","transcript_path":"/tmp/t.jsonl"}"#.utf8),
                transcriptReader: { _ in Data(record.utf8) },
                now: now
            ) == .noted
        )
        #expect(fromTranscript.notes.notes().last?.resetsAtSource == .transcript)
    }

    @Test("reports a note it could not write instead of claiming success")
    func reportsAFailedWrite() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        // A directory where the notes file should be: append can never succeed.
        try FileManager.default.createDirectory(at: fixture.notesPath, withIntermediateDirectories: true)

        #expect(fixture.record(transcript: "", now: now) == .writeFailed)
    }

    @Test("keeps the notes folder private")
    func keepsTheNotesFolderPrivate() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        let nested = fixture.directory.appending(path: "support", directoryHint: .isDirectory)
        let notes = ClaudeBlockNotesFile(path: nested.appending(path: "claude-block-notes.jsonl"))

        try notes.append(ClaudeBlockNote(
            time: now,
            accountUUID: "pilot",
            limitType: .fiveHour,
            resetsAt: now.addingTimeInterval(3_600),
            resetsAtSource: .default
        ))

        let permissions = try FileManager.default
            .attributesOfItem(atPath: nested.path)[.posixPermissions] as? Int
        #expect(permissions == 0o700)
    }

    @Test("stores no conversation text")
    func storesNoConversationText() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        let payload = #"""
        {"hook_event_name":"StopFailure","error":"rate_limit","transcript_path":"/tmp/t.jsonl","cwd":"/secret/workspace","last_assistant_message":"the-secret-sentence","session_id":"abc"}
        """#
        let transcript = #"""
        {"isApiErrorMessage":true,"error":"rate_limit","message":{"content":"another-secret-sentence"},"quotaLimits":{"rateLimitType":"five_hour","resetsAt":1800003600}}
        """#

        _ = fixture.recorder.record(
            payload: Data(payload.utf8),
            transcriptReader: { _ in Data(transcript.utf8) },
            now: now
        )

        let written = try #require(String(data: try Data(contentsOf: fixture.notesPath), encoding: .utf8))
        #expect(written.contains("the-secret-sentence") == false)
        #expect(written.contains("another-secret-sentence") == false)
        #expect(written.contains("/secret/workspace") == false)
        #expect(written.contains("abc") == false)
    }

    @Test("reads only the tail of a huge transcript")
    func readsOnlyTheTailOfAHugeTranscript() throws {
        let fixture = try HookFixture()
        defer { fixture.remove() }
        let record = #"{"isApiErrorMessage":true,"error":"rate_limit","quotaLimits":{"rateLimitType":"five_hour","resetsAt":1800003600}}"#
        let filler = String(repeating: "{\"filler\":\"\(String(repeating: "x", count: 200))\"}\n", count: 10_000)

        let atEnd = fixture.directory.appending(path: "tail.jsonl")
        try Data("\(filler)\(record)\n".utf8).write(to: atEnd)
        let atStart = fixture.directory.appending(path: "head.jsonl")
        try Data("\(record)\n\(filler)".utf8).write(to: atStart)

        let tail = try #require(ClaudeStopFailureHook.tail(of: atEnd))
        #expect(ClaudeStopFailureHook.limit(inTranscript: tail, since: .distantPast, now: now)?.type == .fiveHour)
        let head = try #require(ClaudeStopFailureHook.tail(of: atStart))
        #expect(ClaudeStopFailureHook.limit(inTranscript: head, since: .distantPast, now: now) == nil)
    }
}

private final class HookFixture {
    let directory: URL
    let notesPath: URL
    let switchLogPath: URL
    let marker: URL
    let statePath: URL
    let cachePath: URL
    let notes: ClaudeBlockNotesFile
    let switchLog: ClaudeSwitchLog
    let recorder: ClaudeBlockNoteRecorder

    init(state: String? = #"{"oauthAccount":{"accountUuid":"pilot"}}"#) throws {
        directory = try temporaryDirectory()
        notesPath = directory.appending(path: "claude-block-notes.jsonl")
        switchLogPath = directory.appending(path: "claude-switch-log.jsonl")
        marker = directory.appending(path: "switch-marker")
        statePath = directory.appending(path: ".claude.json")
        cachePath = directory.appending(path: "native-claude-cache.json")
        notes = ClaudeBlockNotesFile(path: notesPath)
        switchLog = ClaudeSwitchLog(path: switchLogPath)
        recorder = ClaudeBlockNoteRecorder(
            notes: notes,
            switchLog: switchLog,
            unfinishedMarker: marker,
            statePath: statePath,
            cachePath: cachePath,
            pause: {}
        )
        if let state {
            try Data(state.utf8).write(to: statePath)
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    func record(transcript: String, now: Date) -> ClaudeBlockNoteOutcome {
        recorder.record(
            payload: Data(#"{"hook_event_name":"StopFailure","error":"rate_limit","transcript_path":"/tmp/t.jsonl"}"#.utf8),
            transcriptReader: { _ in transcript.isEmpty ? nil : Data(transcript.utf8) },
            now: now
        )
    }

    /// Encoded as `ClaudeAccountService` does: a plain `JSONEncoder`, so dates are seconds since 2001, not ISO strings.
    func writeCache(fiveHourResetsAt: Date) throws {
        let cache = ClaudeUsageCache(
            schemaVersion: 1,
            accounts: ["pilot": CachedClaudeUsage(
                usage: ClaudeUsageSnapshot(
                    fiveHour: UsageWindow(utilization: 100, resetsAt: fiveHourResetsAt),
                    weekly: nil,
                    fable: nil
                ),
                updatedAt: Date(timeIntervalSince1970: 1_799_999_000)
            )]
        )
        try JSONEncoder().encode(cache).write(to: cachePath)
    }

    func writeSwitchLine(to accountUUID: String, outcome: String, time: Date) throws {
        try switchLog.append(ClaudeSwitchLogEntry(
            time: time,
            host: "test-host",
            fromAccountUUID: "other",
            fromEmail: "other@example.com",
            toAccountUUID: accountUUID,
            toEmail: "\(accountUUID)@example.com",
            reason: ClaudeSwitchReason.manual.rawValue,
            outcome: outcome,
            sessionsNotified: true
        ))
    }
}
