import Foundation

/// Counts the tokens one tool's command line logged on this Mac, by hour and model. It reads only what was appended since the
/// last scan, newest files first, back 7 days, and touches no store, so it can run anywhere while the store goes on.
/// Saved once it is done, so what is stored never holds part of an hour's work it calls read.
public struct TokenScan: Sendable {
    /// Work older than this is left out.
    static let lookBack: TimeInterval = 7 * 86_400
    /// What was counted is remembered a day longer, so a session copied into a new log never counts again: a message can be
    /// written over two hours, and the clock put back.
    static let remembered = lookBack + 86_400
    /// A line reaches its log within this long of the time it carries.
    static let settle: TimeInterval = 300

    public let tool: Tool
    let roots: [URL]
    /// When the logs were listed, by this scan or else the last.
    private(set) var listed: Date?
    /// The clock was put back since the last scan, so which lines that one passed over as too old no longer holds: every
    /// log is read again, and what is found replaces what was stored.
    private(set) var isAfresh = false
    /// How far each log was read, and which of them moved.
    private(set) var cursors: [UInt64: LogCursor], moved: Set<UInt64> = []
    private(set) var work: Work
    private var unread: [Log] = []
    /// Times a line that wasn't read may carry.
    private var missed: [ClosedRange<Date>] = []

    private struct Log { let path: String, modified: Date }

    init(tool: Tool, roots: [URL], cursors: [LogCursor], seen: Set<UInt64>, listed: Date?) {
        (self.tool, self.roots, self.listed, work) = (tool, roots, listed, Work(seen: seen))
        self.cursors = Dictionary(uniqueKeysWithValues: cursors.map { ($0.file, $0) })
    }

    /// The hours every log was read for, once this scan is done.
    var hours: [Date] {
        guard let listed else { return [] }
        return stride(from: work.oldest, to: hourStart(listed - Self.settle), by: 3_600).filter { hour in
            !missed.contains { $0.overlaps(hour..<hour + 3_600) }
        }
    }

    /// Whether every log listed could be opened and read.
    public var isWhole: Bool { !missed.contains { $0.lowerBound == .distantPast } }

    /// Lists every log changed within the look-back, newest last. A busy Mac keeps tens of thousands of files beside them,
    /// so the walk makes nothing of the rest.
    public mutating func list(now: Date) {
        if let listed, now < listed { (isAfresh, cursors, work) = (true, [:], Work(seen: [])) }
        // From a whole hour, so none is ever half counted.
        (listed, work.oldest) = (now, hourStart(now - Self.lookBack) + 3_600)
        var isListed = true
        for root in roots {
            var start = [strdup(root.path), nil]
            defer { free(start[0]) }
            guard let tree = fts_open(&start, FTS_PHYSICAL | FTS_COMFOLLOW | FTS_NOCHDIR, nil) else { isListed = false; continue }
            defer { fts_close(tree) }
            while let entry = fts_read(tree)?.pointee {
                switch Int32(entry.fts_info) {
                case FTS_F:
                    let modified = Date(timeIntervalSince1970: Double(entry.fts_statp.pointee.st_mtimespec.tv_sec))
                    guard modified >= work.oldest else { continue }
                    let path = String(cString: entry.fts_path)
                    if path.hasSuffix(".jsonl") { unread.append(Log(path: path, modified: modified)) }
                // A tool never used here has no folder, and so no logs.
                case FTS_NS where Int32(entry.fts_level) == FTS_ROOTLEVEL && entry.fts_errno == ENOENT: continue
                case FTS_NS, FTS_DNR, FTS_ERR: isListed = false
                default: continue
                }
            }
            if errno != 0 { isListed = false }
        }
        if !isListed { missed.append(.distantPast ... .distantFuture) }
        unread.sort { $0.modified < $1.modified }
    }

    /// Reads about `maxBytes` more, an unfinished last line included. False once nothing is left.
    public mutating func read(maxBytes: Int = 32 << 20) -> Bool {
        var budget = maxBytes, chunk = [UInt8](repeating: 0, count: 1 << 20)
        while budget > 0, let log = unread.popLast() {
            // Its lines may carry any time up to its last change.
            func miss() { missed.append(.distantPast ... log.modified) }
            // One plain file, never a link; what is read is what the cursor is kept for.
            guard let fd = try? openPlainFile(log.path) else { miss(); continue }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0 else { miss(); continue }
            let id = UInt64(info.st_ino)
            let born = Int64(info.st_birthtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_birthtimespec.tv_nsec)
            // Both CLIs only append, so a cursor holds until another file takes its inode. One past the
            // file's end no longer fits it.
            let before = cursors[id]
            var cursor = before.flatMap { $0.born == born && $0.offset <= Int(info.st_size) ? $0 : nil }
                ?? LogCursor(file: id, born: born)
            if cursor.offset < Int(info.st_size) {
                // What a read that fails counted is not counted twice: the cursor stays, and its lines are seen.
                guard let got = LineReader.read(fd, from: cursor.offset, budget: budget, chunk: &chunk, { line in
                    work.take(line, tool: tool, cursor: &cursor)
                }) else { miss(); continue }
                budget -= got.bytes
                if !got.ended {
                    unread.append(log)
                } else if got.next < cursor.offset + got.bytes {
                    // Its last line was still being written when it last changed.
                    missed.append(log.modified - Self.settle ... log.modified)
                }
                cursor.offset = got.next
            }
            if cursor != before { (cursors[id], _) = (cursor, moved.insert(id)) }
        }
        return !unread.isEmpty
    }
}

/// What a scan found: tokens by hour and model, and the hash and time of each message it counted.
struct Work: Sendable {
    var oldest = Date.distantPast
    var seen: Set<UInt64>
    private(set) var hours: [Date: [String: TokenCount]] = [:]
    private(set) var counted: [UInt64: Date] = [:]
    private let decoder = LogLine.decoder()

    init(seen: Set<UInt64>) { self.seen = seen }

    mutating func take(_ line: [UInt8], tool: Tool, cursor: inout LogCursor) {
        let use: LogLine.Use?
        // Most lines are content: only those that can hold what Burn needs are decoded.
        switch tool {
        case .claude where line.contains(LogLine.usage):
            use = (try? decoder.decode(LogLine.Claude.self, from: Data(line)))?.use
        case .codex where line.contains(LogLine.tokenCount) || line.contains(LogLine.turnContext):
            use = (try? decoder.decode(LogLine.Codex.self, from: Data(line)))?.use(&cursor)
        default:
            use = nil
        }
        // Claude Code writes a message once per content block, and both CLIs copy a session into a resumed one.
        guard let use, use.at >= oldest, seen.insert(use.hash).inserted else { return }
        counted[use.hash] = use.at
        hours[hourStart(use.at), default: [:]][use.model, default: TokenCount()] += use.tokens
    }
}

/// The few scalars Burn takes from a log line, by their place in it. Every other key, message content included, is
/// parsed past and never kept.
private enum LogLine {
    /// `model` is as logged, empty when the log named none, so its work is never taken for another model's.
    typealias Use = (hash: UInt64, at: Date, model: String, tokens: TokenCount)

    static let usage = [UInt8](#""usage""#.utf8)
    static let tokenCount = [UInt8](#""token_count""#.utf8), turnContext = [UInt8](#""turn_context""#.utf8)

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        let time = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            try time.parse(try decoder.singleValueContainer().decode(String.self))
        }
        return decoder
    }

    /// A Claude Code message. Cache writes are priced by lifetime when the line splits them, else all at 5 minutes.
    struct Claude: Decodable {
        let timestamp: Date
        let message: Message

        struct Message: Decodable {
            let id: String
            let role: String
            let model: String?
            let usage: Usage
        }

        struct Usage: Decodable {
            let inputTokens: Double?, outputTokens: Double?, cacheReadInputTokens: Double?
            let cacheCreationInputTokens: Double?, cacheCreation: CacheCreation?
        }

        struct CacheCreation: Decodable {
            let ephemeral5mInputTokens: Double?, ephemeral1hInputTokens: Double?
        }

        var use: Use? {
            guard message.role == "assistant" else { return nil }
            let u = message.usage
            let input = u.inputTokens ?? 0, output = u.outputTokens ?? 0, cached = u.cacheReadInputTokens ?? 0
            let fiveMinutes = u.cacheCreation?.ephemeral5mInputTokens ?? u.cacheCreationInputTokens ?? 0
            let hour = u.cacheCreation?.ephemeral1hInputTokens ?? 0
            // Claude Code's own notices are messages too, of no model and no tokens.
            guard input + output + cached + fiveMinutes + hour > 0 else { return nil }
            return (fnv1a(message.id), timestamp, message.model ?? "",
                    TokenCount(input: input, output: output, cacheRead: cached, cacheWrite: fiveMinutes, cacheWriteHour: hour))
        }
    }

    /// A Codex event: the model a turn runs on, or the session's running token total.
    struct Codex: Decodable {
        let timestamp: Date
        let type: String
        let payload: Payload

        struct Payload: Decodable {
            let type: String?
            let model: String?
            let info: Info?
        }

        struct Info: Decodable {
            let totalTokenUsage: Total
        }

        struct Total: Decodable {
            let inputTokens: Int, cachedInputTokens: Int, outputTokens: Int
        }

        /// Folded into the session's cursor. The work is the rise since the last total; a total below it is a resumed
        /// session, taken whole. One that doesn't say how much was cached can't be priced: the next holds its work too.
        /// A copied session repeats a total at the same time, so the two make its hash.
        func use(_ cursor: inout LogCursor) -> Use? {
            if type == "turn_context" {
                cursor.model = payload.model
                return nil
            }
            guard type == "event_msg", payload.type == "token_count", let total = payload.info?.totalTokenUsage else {
                return nil
            }
            let now = LogCursor.Tokens(input: total.inputTokens, cached: total.cachedInputTokens,
                                       output: total.outputTokens)
            let before = cursor.tokens
            let rise = now.input < before.input || now.output < before.output ? now
                : LogCursor.Tokens(input: now.input - before.input, cached: max(0, now.cached - before.cached),
                                   output: now.output - before.output)
            cursor.tokens = now
            guard rise.input + rise.output > 0 else { return nil }
            // A total can first say later how much of all of it was cached: never more than this rise.
            let cached = min(rise.cached, rise.input)
            return (fnv1a("\(timestamp.timeIntervalSince1970) \(now.input) \(now.cached) \(now.output)"), timestamp,
                    cursor.model ?? "", TokenCount(input: Double(rise.input - cached), output: Double(rise.output),
                                                   cacheRead: Double(cached)))
        }
    }

    /// FNV-1a: a hash that stays the same from one run to the next, unlike Swift's.
    static func fnv1a(_ text: String) -> UInt64 {
        text.utf8.reduce(0xcbf2_9ce4_8422_2325) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
    }
}

private extension [UInt8] {
    func contains(_ needle: [UInt8]) -> Bool {
        withUnsafeBytes { bytes in
            needle.withUnsafeBytes { memmem(bytes.baseAddress, bytes.count, $0.baseAddress, $0.count) != nil }
        }
    }
}

/// Streams complete lines with memory that doesn't grow with them. A line over 512 KB, which only tool output reaches,
/// is skipped whole; where a pass stops inside one, the next skips the rest.
enum LineReader {
    static let longLine = 512 << 10

    /// Lines from `offset`, until the budget is spent at a line's end or inside a long line, or the file ends. Answers
    /// where the next read starts, whether the file ended, and the bytes read; nil when it could not be read. An unfinished
    /// short line at the end is left for later. `chunk` holds what is read, one buffer for every file.
    static func read(_ fd: Int32, from offset: Int, budget: Int, chunk: inout [UInt8],
                     _ body: ([UInt8]) -> Void) -> (next: Int, ended: Bool, bytes: Int)? {
        var line: [UInt8] = []
        var position = offset, end = offset
        if offset > 0 { guard pread(fd, &chunk, 1, off_t(offset - 1)) == 1 else { return nil } }
        var skipping = offset > 0 && chunk[0] != 10

        func append(_ bytes: ArraySlice<UInt8>) {
            guard !skipping else { return }
            line.append(contentsOf: bytes)
            guard line.count > longLine else { return }
            skipping = true
            line.removeAll(keepingCapacity: true)
        }

        while true {
            let n = chunk.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(position)) }
            guard n >= 0 else { return nil }
            guard n > 0 else { return (skipping ? position : end, true, position - offset) }
            let chunkStart = position
            position += n
            var start = 0
            while let newline = newline(in: chunk, from: start, to: n) {
                append(chunk[start..<newline])
                if !skipping { body(line) }
                line.removeAll(keepingCapacity: true)
                skipping = false
                end = chunkStart + newline + 1
                start = newline + 1
                if end - offset >= budget { return (end, false, position - offset) }
            }
            append(chunk[start..<n])
            if skipping && position - offset >= budget { return (position, false, position - offset) }
        }
    }

    private static func newline(in chunk: [UInt8], from start: Int, to end: Int) -> Int? {
        chunk.withUnsafeBytes { bytes in
            memchr(bytes.baseAddress! + start, 10, end - start)
                .map { bytes.baseAddress!.distance(to: UnsafeRawPointer($0)) }
        }
    }
}
