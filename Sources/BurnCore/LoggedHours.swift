import Foundation

/// The tokens a computer's logs hold, by hour, tool and model, and the hours whose every log it read: no account, content
/// or name.
public struct LoggedHours: Codable, Equatable, Sendable {
    struct Row: Codable, Equatable, Sendable {
        /// Hours since 1970, as in `read`.
        let hour: Int, tool: String, model: String
        let input: Double, output: Double, cacheRead: Double, cacheWrite: Double, cacheWriteHour: Double

        var tokens: TokenCount {
            TokenCount(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite, cacheWriteHour: cacheWriteHour)
        }
    }

    /// By tool.
    var read: [String: Set<Int>] = [:]
    var rows: [Row] = []

    public init() {}

    /// Only the hours that were over at `time`. A clock that ran ahead may have called later ones read.
    public func over(by time: Date) -> LoggedHours {
        var kept = self
        kept.read = read.mapValues { $0.filter { (Double($0) + 1) * 3_600 <= time.timeIntervalSince1970 } }
        return kept
    }

    /// Both computers' work, for the hours both read.
    func with(_ other: LoggedHours) -> LoggedHours {
        var both = LoggedHours()
        for (tool, hours) in read { both.read[tool] = hours.intersection(other.read[tool] ?? []) }
        both.rows = rows + other.rows
        return both
    }

    public init(from decoder: any Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        read = try keys.decode([String: Set<Int>].self, forKey: .read)
        rows = try keys.decode([Row].self, forKey: .rows)
        guard rows.allSatisfy({ row in
            [row.input, row.output, row.cacheRead, row.cacheWrite, row.cacheWriteHour].allSatisfy { (0...1e15).contains($0) }
        }) else { throw DecodingError.dataCorruptedError(forKey: .rows, in: keys, debugDescription: "no such token count") }
    }
}

/// What one Burn tells another, so each knows all the work behind a percent: every computer's hours it knows of, its own
/// included. Each says whose they are and when, so they count once however many ways they come, and the newest stand.
public struct KnownHours: Codable, Equatable, Sendable {
    /// Raised when what is said changes, so a Burn that can't read another's knows it, whatever their versions.
    static let format = 2
    public static let maxBytes = 4 << 20

    struct Entry: Codable, Equatable, Sendable {
        /// When that computer said it, in seconds since 1970.
        let at: Int
        let hours: LoggedHours
        /// False when it was told something it can't read, so there is work nobody it tells can count. Said of it, not of
        /// what passes it on, so it goes as far as its hours do and ends once it says otherwise.
        var isWhole = true
    }

    /// The computer that tells it.
    public let from: String
    /// The `ReadingRows.format` it shares readings in: 0 for a Burn that can't share any.
    public let readings: Int
    private(set) var computers: [String: Entry] = [:]

    public init(from computer: String, own hours: LoggedHours, at time: Date) {
        (from, readings) = (computer, ReadingRows.format)
        computers[computer] = Entry(at: Int(time.timeIntervalSince1970), hours: hours)
    }

    /// False when any computer it knows of was told something it can't read.
    public var isWhole: Bool { computers.values.allSatisfy(\.isWhole) }

    /// The computer that tells it can't read what another told it.
    public mutating func missesWork() { computers[from]?.isWhole = false }

    /// When the computer that tells it last said its own.
    public var at: Date? { computers[from].map { Date(timeIntervalSince1970: Double($0.at)) } }

    /// Takes in what another told at `heard`, where it is newer, but nothing said before `oldest`. A clock that ran ahead
    /// can't make its word newer than when it was heard, nor an hour over that wasn't.
    public mutating func take(_ other: KnownHours, heard: Date, oldest: Date) {
        for (computer, entry) in other.computers where computer != from {
            let time = min(Double(entry.at), heard.timeIntervalSince1970), at = Date(timeIntervalSince1970: time)
            guard at > oldest, computers[computer].map({ Double($0.at) < time }) ?? true else { continue }
            computers[computer] = Entry(at: Int(time), hours: entry.hours.over(by: at), isWhole: entry.isWhole)
        }
    }

    /// All the other computers' work. Nil with none.
    public var others: LoggedHours? {
        let hours = computers.filter { $0.key != from }.map(\.value.hours)
        return hours.dropFirst().reduce(hours.first) { $0?.with($1) }
    }

    /// Sixteen lowercase hex digits: safe in a file name.
    static func isComputer(_ id: String) -> Bool { id.utf8.count == 16 && id.utf8.allSatisfy(Set("0123456789abcdef".utf8).contains) }

    private enum CodingKeys: CodingKey { case format, from, readings, computers }

    public init(from decoder: any Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        from = try keys.decode(String.self, forKey: .from)
        readings = try keys.decodeIfPresent(Int.self, forKey: .readings) ?? 0
        computers = try keys.decode([String: Entry].self, forKey: .computers)
        guard (computers.keys + [from]).allSatisfy(Self.isComputer) else {
            throw DecodingError.dataCorruptedError(forKey: .computers, in: keys, debugDescription: "no such computer")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var keys = encoder.container(keyedBy: CodingKeys.self)
        try keys.encode(Self.format, forKey: .format)
        try keys.encode(from, forKey: .from)
        try keys.encode(readings, forKey: .readings)
        try keys.encode(computers, forKey: .computers)
    }
}

/// What came from another Burn, of whatever version.
public enum ToldHours: Equatable, Sendable {
    case known(KnownHours)
    /// Its Burn is older, or newer, than this one can read. Who told it, when it says.
    case older(from: String?), newer(from: String?)

    /// What an older Burn, which has no such command, is written down as saying.
    public static let nothing = Data(#"{"format":0}"#.utf8)

    /// Nil unless another Burn could have said it.
    public init?(_ data: Data) {
        struct Said: Decodable { let format: Int, from: String? }
        let decoder = JSONDecoder()
        guard data.count <= KnownHours.maxBytes, let said = try? decoder.decode(Said.self, from: data) else { return nil }
        let from = said.from.flatMap { KnownHours.isComputer($0) ? $0 : nil }
        guard said.format == KnownHours.format else {
            self = said.format < KnownHours.format ? .older(from: from) : .newer(from: from)
            return
        }
        guard let known = try? decoder.decode(KnownHours.self, from: data) else { return nil }
        self = .known(known)
    }

    public var from: String? {
        switch self {
        case .known(let known): known.from
        case .older(let from), .newer(let from): from
        }
    }
}

/// What the other computers have said, taken together.
public enum OtherLogs: Equatable, Sendable {
    case hours(LoggedHours)
    /// A Burn among them is older, or newer, than this one can read.
    case older, newer
    /// Something was said, and can't be read back just now, here or by the one that passed it on.
    case unreadable
}
