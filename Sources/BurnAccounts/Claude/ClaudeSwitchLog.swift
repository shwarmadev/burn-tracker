import Darwin
import Foundation

/// Why a Claude swap was asked for. The raw value is the word the swap log keeps.
public enum ClaudeSwitchReason: String, Sendable {
    /// Asked for by a person or their agent.
    case manual
    /// Burn's own decision.
    case automatic
    /// A sign-in to the active account (reauth) went live (ClaudeSwitchService.saveSignIn).
    case signIn = "sign_in"
}

/// One line of the swap log. Account identity only, never a credential.
public struct ClaudeSwitchLogEntry: Codable, Equatable, Sendable {
    public let time: Date
    public let host: String
    public let fromAccountUUID: String?
    public let fromEmail: String?
    public let toAccountUUID: String
    public let toEmail: String
    /// A `ClaudeSwitchReason`, or a word an older Burn wrote.
    public let reason: String
    /// `switched`, or the failure that stopped the swap.
    public let outcome: String
    /// Whether running sessions were told to re-read the login. Nil when nothing switched.
    public let sessionsNotified: Bool?

    enum CodingKeys: String, CodingKey {
        case time
        case host
        case fromAccountUUID = "from_account_uuid"
        case fromEmail = "from_email"
        case toAccountUUID = "to_account_uuid"
        case toEmail = "to_email"
        case reason
        case outcome
        case sessionsNotified = "sessions_notified"
    }
}

/// Append-only JSON Lines record of every Claude swap attempt on this machine.
public struct ClaudeSwitchLog: Sendable {
    public let path: URL

    public init(path: URL) {
        self.path = path
    }

    public func append(_ entry: ClaudeSwitchLogEntry) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        var line = try encoder.encode(entry)
        line.append(0x0A)
        try FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try appendLine(line, to: path)
    }

    /// When a switch last put another login live, however many failed since. Only the file's tail is read: a hook has
    /// milliseconds to finish.
    public func lastTakeover(maxBytes: Int = 64 << 10) -> Date? {
        tail(maxBytes: maxBytes).last { $0.outcome == "switched" }?.time
    }

    /// Whether a person put `account` live at or after `time`, here or through the command. Searched from the newest line
    /// back to `time`; the file is small, a line per switch.
    public func chosenByHand(_ account: String, since time: Date) -> Bool {
        guard let data = try? Data(contentsOf: path) else { return false }
        let decoder = Self.decoder
        for line in data.split(separator: 0x0A).reversed() {
            guard let entry = try? decoder.decode(ClaudeSwitchLogEntry.self, from: line) else { continue }
            guard entry.time >= time else { return false }
            if entry.outcome == "switched", entry.reason == "manual" || entry.reason == "command",
               entry.toAccountUUID.caseInsensitiveCompare(account) == .orderedSame { return true }
        }
        return false
    }

    /// Readable entries from the last `maxBytes`, oldest first. A line the cut runs through doesn't decode, and is
    /// skipped like any other unreadable one.
    private func tail(maxBytes: Int) -> [ClaudeSwitchLogEntry] {
        let decoder = Self.decoder
        return (ClaudeStopFailureHook.tail(of: path, maxBytes: maxBytes) ?? Data()).split(separator: 0x0A)
            .compactMap { try? decoder.decode(ClaudeSwitchLogEntry.self, from: Data($0)) }
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// Adds one line to a private log.
func appendLine(_ line: Data, to path: URL) throws {
    let descriptor = open(path.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(descriptor) }
    // One write per line, so O_APPEND keeps concurrent writers from interleaving.
    let written = line.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
    guard written == line.count else {
        throw POSIXError(written < 0 ? POSIXErrorCode(rawValue: errno) ?? .EIO : .EIO)
    }
}
