import BurnCore
import BurnProfile
import Darwin
import Foundation

/// The usage window Claude Code said was exhausted. Anthropic adds window names over
/// time, so an unrecognised one decodes to `unknown` rather than throwing the line away.
public enum ClaudeLimitType: String, Codable, Equatable, Sendable {
    case fiveHour = "five_hour"
    case sevenDay = "seven_day"
    case sevenDayOpus = "seven_day_opus"
    case sevenDaySonnet = "seven_day_sonnet"
    case sevenDayOverageIncluded = "seven_day_overage_included"
    case overage
    case unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ClaudeLimitType(rawValue: raw) ?? .unknown
    }
}

/// Where the block's reset time came from. It exists so the log proves whether the
/// transcript was readable or the fallback fired.
public enum ClaudeBlockSource: String, Codable, Equatable, Sendable {
    case transcript
    case cache
    case `default`
}

/// One hard limit error, as the `StopFailure` hook saw it. Account identity and times
/// only: no session id, no working directory, no message text.
public struct ClaudeBlockNote: Codable, Hashable, Sendable {
    public internal(set) var schemaVersion = 1
    public let time: Date
    public let accountUUID: String
    public let limitType: ClaudeLimitType
    public let resetsAt: Date
    public let resetsAtSource: ClaudeBlockSource

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case time
        case accountUUID = "account_uuid"
        case limitType = "limit_type"
        case resetsAt = "resets_at"
        case resetsAtSource = "resets_at_source"
    }
}

/// Several identical notes collapsed into the one block they describe.
///
/// `observedAt` is the newest note time in the group.
public struct ClaudeAccountBlock: Equatable, Sendable {
    public let accountUUID: String
    public let limitType: ClaudeLimitType
    public let resetsAt: Date
    public internal(set) var observedAt: Date
}

/// JSON Lines record of every limit error Claude Code reported on this machine. It says what was seen, never what still
/// holds: `LiveAccounts.standing` judges that.
///
/// Reads are deliberately tolerant: a torn final line written by a hook that was killed
/// must not hide every earlier block.
///
/// The file is only ever written under its lock. An append that can't get it leaves its note as a file of its own in
/// `waiting`, where the next rewrite finds it.
public struct ClaudeBlockNotesFile: Sendable {
    public let path: URL
    var waiting: URL { path.deletingLastPathComponent().appending(path: path.lastPathComponent + ".waiting") }

    public init(path: URL) {
        self.path = path
    }

    public func append(_ note: ClaudeBlockNote) throws {
        var line = try Self.encoder.encode(note)
        line.append(0x0A)
        try FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        // The hook must never hang Claude Code, so it waits at most 200 ms for a rewrite.
        guard let lock = Self.lock(path, waiting: .milliseconds(200)) else {
            // Never through a link: the write makes its folder private, whoever's it is.
            guard AccountFolder.isOwnFolder(waiting) || !FileManager.default.fileExists(atPath: waiting.path) else { throw POSIXError(.ENOTDIR) }
            return try PrivateAtomicFile.write(line, to: waiting.appending(path: UUID().uuidString + ".jsonl"))
        }
        defer { close(lock) }
        try appendLine(line, to: path)
    }

    /// The waiting notes are read first: one folded in between the two reads is seen twice, never missed.
    public func notes() -> [ClaudeBlockNote] {
        let waiting = ((try? waitingNotes()) ?? []).map(\.note)
        return waiting + ((try? contents()) ?? [])
    }

    /// Only what `append` leaves there: a plain file named by a UUID that holds one note. Anything else in the folder is
    /// not Burn's to read or delete. Throws when the folder is there and can't be listed.
    private func waitingNotes() throws -> [(file: URL, note: ClaudeBlockNote)] {
        guard AccountFolder.isOwnFolder(waiting) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: waiting.path).compactMap { name in
            let file = waiting.appending(path: name)
            guard file.pathExtension == "jsonl", UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil,
                  let line = readPlainFile(file.path), let note = try? Self.decoder.decode(ClaudeBlockNote.self, from: line)
            else { return nil }
            return (file, note)
        }
    }


    private func contents() throws -> [ClaudeBlockNote] {
        guard FileManager.default.fileExists(atPath: path.path) else { return [] }
        return try Data(contentsOf: path).split(separator: 0x0A).compactMap {
            try? Self.decoder.decode(ClaudeBlockNote.self, from: $0)
        }
    }

    /// Unexpired blocks, one per `(account, window, reset)`, newest observation kept.
    static func blocks(from notes: [ClaudeBlockNote], now: Date) -> [ClaudeAccountBlock] {
        var blocks: [ClaudeAccountBlock] = [], index: [String: Int] = [:]
        for note in notes where note.resetsAt > now {
            let key = "\(note.accountUUID.lowercased())|\(note.limitType.rawValue)|\(note.resetsAt.timeIntervalSince1970)"
            if let seen = index[key] {
                blocks[seen].observedAt = max(blocks[seen].observedAt, note.time)
            } else {
                index[key] = blocks.count
                blocks.append(ClaudeAccountBlock(accountUUID: note.accountUUID, limitType: note.limitType,
                                                 resetsAt: note.resetsAt, observedAt: note.time))
            }
        }
        return blocks
    }

    /// Folds the waiting notes in, and drops the expired ones once nothing has been written lately, so a burst of
    /// limit errors is not a burst of rewrites.
    public func compactIfNeeded(now: Date) {
        try? rewrite { notes in
            guard !notes.contains(where: { now.timeIntervalSince($0.time) < 60 }) else { return }
            notes.removeAll { $0.resetsAt <= now }
        }
    }

    /// Drops every note of an account leaving Burn, so adding its login back starts clean.
    public func forget(account: String) throws {
        try rewrite { $0.removeAll { $0.accountUUID.caseInsensitiveCompare(account) == .orderedSame } }
    }

    /// Replaces the file, atomically and private, when `change` or a waiting note changes it. Throws, with nothing
    /// changed, when another process keeps the lock or the notes can't all be read.
    private func rewrite(_ change: (inout [ClaudeBlockNote]) -> Void) throws {
        guard let lock = Self.lock(path, waiting: .seconds(2)) else { throw POSIXError(.EWOULDBLOCK) }
        defer { close(lock) }
        let folded = try waitingNotes(), before = try contents()
        var notes = before
        for (_, note) in folded where !notes.contains(note) { notes.append(note) }
        change(&notes)
        if notes != before {
            let lines = try notes.map(Self.encoder.encode)
            try PrivateAtomicFile.write(Data(lines.flatMap { $0 + [0x0A] }), to: path)
        }
        // One left behind is folded in again next time.
        for (waiting, _) in folded { try? FileManager.default.removeItem(at: waiting) }
    }

    /// One flock on a private sibling file, so an append and a rewrite never overlap. Polled, never blocking: nil after
    /// `waiting`, and the caller must not touch the notes file. Closing the descriptor lets go.
    private static func lock(_ path: URL, waiting: Duration) -> Int32? {
        let descriptor = open(path.path + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return nil }
        let deadline = ContinuousClock.now + waiting
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, ContinuousClock.now < deadline else {
                close(descriptor)
                return nil
            }
            usleep(10_000)
        }
        return descriptor
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
