import BurnCore
import Foundation
import Testing
@testable import BurnAccounts

@Suite("Claude block notes")
struct ClaudeBlockNotesTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("pins the block note line shape")
    func pinsTheNoteLineShape() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }

        try fixture.file.append(note(resetsAt: now.addingTimeInterval(3_600)))

        let line = try #require(try Data(contentsOf: fixture.path).split(separator: 0x0A).first)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
        #expect(Set(object.keys) == [
            "schema_version", "time", "account_uuid", "limit_type", "resets_at", "resets_at_source",
        ])
        #expect(object["limit_type"] as? String == "five_hour")
        #expect(object["resets_at"] as? String == "2027-01-15T09:00:00Z")
        #expect(object["resets_at_source"] as? String == "transcript")
    }

    @Test("the hook waits only briefly for the notes lock, then keeps its note anyway; a rewrite waits for it")
    func notesLockIsShared() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        try fixture.file.append(note(resetsAt: now.addingTimeInterval(3_600)))
        let lock = open(fixture.path.path + ".lock", O_RDWR | O_CREAT, 0o600)
        #expect(lock >= 0)
        #expect(flock(lock, LOCK_EX) == 0)
        let start = Date()
        try fixture.file.append(note(resetsAt: now.addingTimeInterval(7_200)))
        let waited = Date().timeIntervalSince(start)
        #expect(waited >= 0.15 && waited < 1)
        // A rewrite never replaces the file while another holder may be appending: it waits for the lock.
        // Let go from a thread of its own: tests that block can hold up a shared queue past the rewrite's 2 s.
        Thread.detachNewThread { usleep(500_000); flock(lock, LOCK_UN); close(lock) }
        let rewrite = Date()
        try fixture.file.forget(account: "PILOT")
        #expect(Date().timeIntervalSince(rewrite) >= 0.4)
        #expect(fixture.file.notes().isEmpty)
    }

    @Test("drops a block whose reset has arrived")
    func dropsExpiredBlocks() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        try fixture.file.append(note(accountUUID: "past", resetsAt: now.addingTimeInterval(-1)))
        try fixture.file.append(note(accountUUID: "now", resetsAt: now))
        try fixture.file.append(note(accountUUID: "future", resetsAt: now.addingTimeInterval(1)))

        #expect(ClaudeBlockNotesFile.blocks(from: fixture.file.notes(), now: now).map(\.accountUUID) == ["future"])
    }

    @Test("keeps the newest observation time of a collapsed group")
    func keepsTheNewestObservationTime() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        let resetsAt = now.addingTimeInterval(3_600)
        for age in [300.0, 60.0, 5.0] {
            try fixture.file.append(note(time: now.addingTimeInterval(-age), resetsAt: resetsAt))
        }

        let blocks = ClaudeBlockNotesFile.blocks(from: fixture.file.notes(), now: now)
        #expect(blocks.count == 1)
        #expect(blocks.first?.observedAt == now.addingTimeInterval(-5))
    }

    @Test("keeps both windows when one account is blocked twice")
    func keepsBothWindowsForOneAccount() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        try fixture.file.append(note(limitType: .fiveHour, resetsAt: now.addingTimeInterval(3_600)))
        try fixture.file.append(note(limitType: .sevenDay, resetsAt: now.addingTimeInterval(86_400)))

        #expect(ClaudeBlockNotesFile.blocks(from: fixture.file.notes(), now: now).count == 2)
    }

    @Test("reads a limit type it does not know as unknown")
    func readsAnUnknownLimitTypeAsUnknown() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        try fixture.write(
            #"{"account_uuid":"pilot","limit_type":"quantum","resets_at":"2027-01-15T09:00:00Z","resets_at_source":"transcript","schema_version":1,"time":"2027-01-15T07:59:00Z"}"#
        )

        let blocks = ClaudeBlockNotesFile.blocks(from: fixture.file.notes(), now: now)
        #expect(blocks.count == 1)
        #expect(blocks.first?.limitType == .unknown)
    }

    @Test("skips a line it cannot read")
    func skipsUnreadableLines() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        try fixture.file.append(note(resetsAt: now.addingTimeInterval(3_600)))
        try fixture.append(#"{"trunc"#)

        #expect(ClaudeBlockNotesFile.blocks(from: fixture.file.notes(), now: now).count == 1)
    }

    @Test("reads a missing file as no blocks")
    func readsAMissingFileAsNoBlocks() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }

        #expect(fixture.file.notes().isEmpty)
        #expect(ClaudeBlockNotesFile.blocks(from: fixture.file.notes(), now: now).isEmpty)
    }

    @Test("leaves a file written lately alone")
    func leavesARecentlyWrittenFileAlone() throws {
        let busy = try BlockNotesFixture()
        defer { busy.remove() }
        try busy.fill(expired: 60, live: 1, newestAge: 10, now: now)
        let untouched = try Data(contentsOf: busy.path)

        busy.file.compactIfNeeded(now: now)

        #expect(try Data(contentsOf: busy.path) == untouched)
    }

    @Test("drops expired notes from a small file too, so old blocks never linger")
    func dropsExpiredNotesFromASmallFile() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        // Two expired notes next to today's live block.
        try fixture.fill(expired: 2, live: 1, newestAge: 300, now: now)

        fixture.file.compactIfNeeded(now: now)

        #expect(fixture.file.notes().map(\.accountUUID) == ["live-0"])
    }

    @Test("leaves a file with only live notes untouched")
    func leavesLiveNotesAlone() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        try fixture.fill(expired: 0, live: 2, newestAge: 300, now: now)
        let before = try FileManager.default.attributesOfItem(atPath: fixture.path.path)[.systemFileNumber] as? Int

        fixture.file.compactIfNeeded(now: now)

        let after = try FileManager.default.attributesOfItem(atPath: fixture.path.path)[.systemFileNumber] as? Int
        // Same inode: no atomic rewrite happened.
        #expect(before == after)
        #expect(fixture.file.notes().count == 2)
    }

    @Test("a note appended while a rewrite is stuck outlives that rewrite, and the next one folds it in")
    func stuckRewriteLosesNoNote() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        try fixture.file.append(note(accountUUID: "before", resetsAt: now.addingTimeInterval(3_600)))
        let read = try Data(contentsOf: fixture.path)
        // A rewrite that stopped between its read and its replace, still holding the lock.
        let lock = open(fixture.path.path + ".lock", O_RDWR | O_CREAT, 0o600)
        try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)

        try fixture.file.append(note(accountUUID: "during", resetsAt: now.addingTimeInterval(3_600)))
        try read.write(to: fixture.path, options: .atomic)
        // A child process another test starts can hold a copy of the descriptor, so closing it may not let go.
        flock(lock, LOCK_UN)
        close(lock)

        #expect(Set(fixture.file.notes().map(\.accountUUID)) == ["before", "during"])
        fixture.file.compactIfNeeded(now: now)
        #expect(Set(fixture.file.notes().map(\.accountUUID)) == ["before", "during"])
        #expect(fixture.file.notes().count == 2)
        #expect(String(decoding: try Data(contentsOf: fixture.path), as: UTF8.self).contains("during"))
    }

    @Test("a file in the waiting folder that isn't Burn's is neither read nor deleted")
    func strangersFilesSurvive() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        try fixture.file.append(note(accountUUID: "mine", resetsAt: now.addingTimeInterval(3_600)))
        let line = try Data(contentsOf: fixture.path)
        let own = fixture.file.waiting.appending(path: UUID().uuidString + ".jsonl")
        let strangers = ["notes.jsonl", UUID().uuidString + ".txt", UUID().uuidString + ".jsonl"]
            .map { fixture.file.waiting.appending(path: $0) }
        let waited = String(decoding: line, as: UTF8.self).replacingOccurrences(of: "mine", with: "waited")
        try PrivateAtomicFile.write(Data(waited.utf8), to: own)
        for (file, content) in zip(strangers, [line, line, Data("not a note\n".utf8)]) { try content.write(to: file) }

        try fixture.file.forget(account: "other")

        #expect(fixture.file.notes().map(\.accountUUID) == ["mine", "waited"])
        #expect(!FileManager.default.fileExists(atPath: own.path))
        for file in strangers { #expect(FileManager.default.fileExists(atPath: file.path)) }
    }

    @Test("a waiting folder that is a link is never read, written or cleared")
    func linkedWaitingFolderIsRefused() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        try fixture.file.append(note(resetsAt: now.addingTimeInterval(3_600)))
        let elsewhere = fixture.directory.appending(path: "elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let theirs = elsewhere.appending(path: UUID().uuidString + ".jsonl")
        try FileManager.default.copyItem(at: fixture.path, to: theirs)
        try FileManager.default.createSymbolicLink(at: fixture.file.waiting, withDestinationURL: elsewhere)

        #expect(fixture.file.notes().count == 1)
        try fixture.file.forget(account: "a")
        #expect(FileManager.default.fileExists(atPath: theirs.path))
        let lock = open(fixture.path.path + ".lock", O_RDWR | O_CREAT, 0o600)
        defer { close(lock) }
        try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)
        #expect(throws: POSIXError.self) { try fixture.file.append(note(resetsAt: now)) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).count == 1)
    }

    @Test("a rewrite that can't get the lock changes nothing")
    func rewriteNeedsTheLock() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        try fixture.file.append(note(resetsAt: now.addingTimeInterval(3_600)))
        let lock = open(fixture.path.path + ".lock", O_RDWR | O_CREAT, 0o600)
        defer { close(lock) }
        try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)

        #expect(throws: POSIXError.self) { try fixture.file.forget(account: "PILOT") }
        #expect(fixture.file.notes().count == 1)
    }

    @Test("forgetting an account drops its notes, the waiting ones too, and no other's; or it says it couldn't")
    func forgets() throws {
        let fixture = try BlockNotesFixture()
        defer { fixture.remove() }
        for account in ["pilot", "other"] { try fixture.file.append(note(accountUUID: account, resetsAt: now + 3_600)) }
        let read = try Data(contentsOf: fixture.path)
        try PrivateAtomicFile.write(read.split(separator: 0x0A)[0], to: fixture.file.waiting.appending(path: UUID().uuidString + ".jsonl"))
        for unreadable in [fixture.file.waiting, fixture.path] {
            chmod(unreadable.path, 0)
            #expect(throws: (any Error).self) { try fixture.file.forget(account: "pilot") }
            chmod(unreadable.path, 0o700)
        }
        #expect(fixture.file.notes().map(\.accountUUID) == ["pilot", "pilot", "other"])

        try fixture.file.forget(account: "PILOT")

        #expect(fixture.file.notes().map(\.accountUUID) == ["other"])
    }

    private func note(
        accountUUID: String = "pilot",
        limitType: ClaudeLimitType = .fiveHour,
        time: Date? = nil,
        resetsAt: Date
    ) -> ClaudeBlockNote {
        ClaudeBlockNote(
            time: time ?? now.addingTimeInterval(-60),
            accountUUID: accountUUID,
            limitType: limitType,
            resetsAt: resetsAt,
            resetsAtSource: .transcript
        )
    }
}

final class BlockNotesFixture {
    let directory: URL
    let path: URL
    let file: ClaudeBlockNotesFile

    init() throws {
        directory = try temporaryDirectory()
        path = directory.appending(path: "claude-block-notes.jsonl")
        file = ClaudeBlockNotesFile(path: path)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    func write(_ line: String) throws {
        try Data("\(line)\n".utf8).write(to: path)
    }

    func append(_ line: String) throws {
        let handle = try FileHandle(forWritingTo: path)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\(line)\n".utf8))
        try handle.close()
    }

    /// `expired` dead notes then `live` ones, with `newestAge` seconds since the last write.
    func fill(expired: Int, live: Int, newestAge: TimeInterval, now: Date) throws {
        for index in 0..<expired {
            try file.append(ClaudeBlockNote(
                time: now.addingTimeInterval(-newestAge - Double(expired - index)),
                accountUUID: "expired-\(index)",
                limitType: .fiveHour,
                resetsAt: now.addingTimeInterval(-1),
                resetsAtSource: .default
            ))
        }
        for index in 0..<live {
            try file.append(ClaudeBlockNote(
                time: now.addingTimeInterval(-newestAge),
                accountUUID: "live-\(index)",
                limitType: .fiveHour,
                resetsAt: now.addingTimeInterval(3_600),
                resetsAtSource: .transcript
            ))
        }
    }
}
