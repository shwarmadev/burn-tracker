import Foundation

/// The parts of Claude Code's `StopFailure` payload the hook is allowed to keep.
/// Everything else in it (the session id, the working directory, the last message) is
/// conversation context and is deliberately dropped.
struct ClaudeStopFailurePayload: Equatable, Sendable {
    let error: String?
    let transcriptPath: String?
}

/// What the hook did with one limit report.
public enum ClaudeBlockNoteOutcome: String, Equatable, Sendable {
    case noted
    case swapRaced = "swap_raced"
    case noActiveAccount = "no_active_account"
    case notRateLimited = "not_rate_limited"
    case writeFailed = "write_failed"
}

/// Pure parsing for the `note-limit` hook mode. Nothing here opens the Keychain, takes a
/// lock, or reaches the network: the hook runs inside a Claude session and must return in
/// milliseconds.
public enum ClaudeStopFailureHook {
    /// Only the newest part of a transcript can hold the error that just happened, and
    /// transcripts grow without bound.
    public static let transcriptTailBytes = 256 << 10

    static func payload(_ data: Data) -> ClaudeStopFailurePayload? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return ClaudeStopFailurePayload(
            error: errorName(in: object),
            transcriptPath: object["transcript_path"] as? String
        )
    }

    /// The last `transcriptTailBytes` of a transcript, or nil when it cannot be read.
    public static func tail(of path: URL, maxBytes: Int = transcriptTailBytes) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: path) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let offset = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: offset)
        return try? handle.readToEnd()
    }

    /// What the record of the failure that just happened says, each part nil when it leaves it out. Nil when the
    /// transcript doesn't hold that record. Only the newest rate-limit record, written within a minute and not before
    /// `since`, can be it: an older one may name another limit, or another account's. One with no time may be a minute old.
    static func limit(inTranscript data: Data, since: Date, now: Date) -> (type: ClaudeLimitType?, resetsAt: Date?)? {
        for line in data.split(separator: 0x0A).reversed() {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any], isRateLimit(object)
            else { continue }
            let written = date(object["timestamp"]) ?? now - 60
            guard written >= max(since, now - 60), written <= now + 60 else { return nil }
            let quota = quotaLimits(in: object), resetsAt = date(quota?["resetsAt"])
            let type = (quota?["rateLimitType"] as? String).map { ClaudeLimitType(rawValue: $0) ?? .unknown }
            return (type ?? (resetsAt == nil ? nil : .unknown), resetsAt)
        }
        return nil
    }

    /// A reset is only worth storing when it is plausible for its window. A wrong date
    /// sidelines a healthy account for as long as it claims, so an implausible one is
    /// dropped in favour of the short default.
    static func clamped(_ resetsAt: Date, limitType: ClaudeLimitType, now: Date) -> Date? {
        let horizon: TimeInterval = limitType == .fiveHour ? 5 * 3_600 : 7 * 86_400
        guard resetsAt > now, resetsAt <= now.addingTimeInterval(horizon) else { return nil }
        return resetsAt
    }

    private static func isRateLimit(_ object: [String: Any]) -> Bool {
        object["isApiErrorMessage"] as? Bool == true && errorName(in: object) == "rate_limit"
    }

    /// `error` sits at the top level on some records and under `message` on others, and is
    /// sometimes an object rather than a string.
    private static func errorName(in object: [String: Any]) -> String? {
        for container in [object, object["message"] as? [String: Any] ?? [:]] {
            if let name = container["error"] as? String { return name }
            if let nested = container["error"] as? [String: Any] {
                if let name = nested["type"] as? String ?? nested["error"] as? String { return name }
            }
        }
        return nil
    }

    private static func quotaLimits(in object: [String: Any]) -> [String: Any]? {
        object["quotaLimits"] as? [String: Any]
            ?? (object["message"] as? [String: Any])?["quotaLimits"] as? [String: Any]
    }

    /// `resetsAt` is epoch seconds on the records seen so far, but an ISO string is accepted
    /// so a format change does not silently disable the hook.
    private static func date(_ value: Any?) -> Date? {
        if let seconds = value as? Double { return Date(timeIntervalSince1970: seconds) }
        guard let text = value as? String else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
            ?? (try? Date.ISO8601FormatStyle().parse(text))
    }
}

/// Turns one `StopFailure` payload into at most one block note.
public struct ClaudeBlockNoteRecorder: Sendable {
    private let notes: ClaudeBlockNotesFile
    private let switchLog: ClaudeSwitchLog
    private let switchNotice: URL
    private let statePath: URL
    private let cachePath: URL
    private let raceWindow: TimeInterval = 15
    private let defaultBlock: TimeInterval = 3_600
    private let pause: @Sendable () -> Void

    public init(
        notes: ClaudeBlockNotesFile,
        switchLog: ClaudeSwitchLog,
        unfinishedMarker: URL,
        statePath: URL,
        cachePath: URL,
        pause: @escaping @Sendable () -> Void = { usleep(150_000) }
    ) {
        self.notes = notes
        self.switchLog = switchLog
        switchNotice = ClaudeUnfinishedSwitch.noticePath(besides: unfinishedMarker)
        self.statePath = statePath
        self.cachePath = cachePath
        self.pause = pause
    }

    /// `transcriptReader` is injected so tests never read a real transcript.
    public func record(
        payload data: Data,
        transcriptReader: (URL) -> Data?,
        now: Date
    ) -> ClaudeBlockNoteOutcome {
        let payload = ClaudeStopFailureHook.payload(data)
        if let error = payload?.error, error != "rate_limit" { return .notRateLimited }

        guard let state = try? Data(contentsOf: statePath),
              let accountUUID = try? ClaudeCredentialDocuments.activeAccountUUID(in: state)
        else { return .noActiveAccount }

        // A note written during a swap or moments after it would blame the account that just took over.
        if FileManager.default.fileExists(atPath: switchNotice.path) { return .swapRaced }
        let settled = switchLog.lastTakeover().map { $0 + raceWindow }
        if let settled, now <= settled, now >= settled - raceWindow { return .swapRaced }

        // Nor may a record from then name the limit.
        let since = settled.flatMap { $0 < now ? $0 : nil } ?? .distantPast
        let limit = payload?.transcriptPath.flatMap {
            self.limit(in: URL(fileURLWithPath: $0), since: since, now: now, transcriptReader)
        }
        // Sideline an account only on positive evidence. A matcher scoped too widely, or a
        // payload we could not read, would otherwise block a healthy account on any failure.
        guard payload?.error == "rate_limit" || limit != nil else { return .notRateLimited }

        let limitType = limit?.type ?? .fiveHour
        var resetsAt = now.addingTimeInterval(defaultBlock)
        var source = ClaudeBlockSource.default
        if let named = limit?.resetsAt,
           let transcriptReset = ClaudeStopFailureHook.clamped(named, limitType: limitType, now: now) {
            resetsAt = transcriptReset
            source = .transcript
        } else if limit?.resetsAt == nil, limitType == .fiveHour,
                  let named = ClaudeUsageCache.load(file: cachePath)?.newest(accountUUID)?.usage.fiveHour?.resetsAt,
                  let cached = ClaudeStopFailureHook.clamped(named, limitType: .fiveHour, now: now) {
            resetsAt = cached
            source = .cache
        }

        do {
            try notes.append(ClaudeBlockNote(
                time: now,
                accountUUID: accountUUID,
                limitType: limitType,
                resetsAt: resetsAt,
                resetsAtSource: source
            ))
        } catch {
            // Reporting `noted` here would hide a block the app never learns about.
            return .writeFailed
        }
        return .noted
    }

    /// The record is sometimes not written yet when the hook fires, so it is looked for three times.
    private func limit(
        in transcript: URL, since: Date, now: Date, _ read: (URL) -> Data?
    ) -> (type: ClaudeLimitType?, resetsAt: Date?)? {
        for attempt in 0..<3 {
            if attempt > 0 { pause() }
            if let found = read(transcript).flatMap({ ClaudeStopFailureHook.limit(inTranscript: $0, since: since, now: now) }) {
                return found
            }
        }
        return nil
    }
}
