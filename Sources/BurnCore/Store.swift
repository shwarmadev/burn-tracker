import BurnLogic
import Foundation
import SQLite3

/// One `usage_samples` row: a reading of one Claude or Codex account.
public struct Sample: Equatable, Sendable {
    public let at: Date
    public let tool: Tool
    public let account: String
    public let weekPct: Double?
    public let weekResetsAt: Date?
    /// Only ever from a 300-minute meter.
    public let fiveHourPct: Double?
    public let stale: Bool
    /// The plan's name at its provider; nil when it wasn't known.
    public let plan: String?
    /// Whether use past the plan could be charged then; nil when it wasn't known.
    public let bills: Bool?
    /// Another computer read it.
    public let isHeard: Bool

    public init(at: Date, tool: Tool, account: String, weekPct: Double?, weekResetsAt: Date?,
                fiveHourPct: Double? = nil, stale: Bool = false, plan: String? = nil, bills: Bool? = nil, isHeard: Bool = false) {
        self.at = at
        self.tool = tool
        self.account = account
        self.weekPct = weekPct
        self.weekResetsAt = weekResetsAt
        self.fiveHourPct = fiveHourPct
        self.stale = stale
        self.plan = plan
        self.bills = bills
        self.isHeard = isHeard
    }
}

/// One `spend_usd` row: an account's paid use so far this billing month, as the provider reported it.
public struct Spend: Equatable, Sendable {
    public let account: String
    public let at: Date
    public let paid: Paid

    public init(account: String, at: Date, paid: Paid) {
        self.account = account
        self.at = at
        self.paid = paid
    }
}

/// One `quota_samples` row: an Antigravity quota group's week.
public struct Quota: Equatable, Sendable {
    public let at: Date
    public let group: String
    public let weekPct: Double
    public let weekResetsAt: Date?
    /// Another computer read it.
    public let isHeard: Bool

    public init(at: Date, group: String, weekPct: Double, weekResetsAt: Date?, isHeard: Bool = false) {
        self.at = at
        self.group = group
        self.weekPct = weekPct
        self.weekResetsAt = weekResetsAt
        self.isHeard = isHeard
    }
}

/// The logged work of the clock hours whose logs were all read, and which hours those are: one in `read` and not in
/// `hours` had no work here.
public struct LoggedWork: Equatable, Sendable {
    public let hours: [WorkHour]
    public let read: [Tool: Set<Date>]
    /// Whether another computer's work is in it.
    public let isShared: Bool

    public init(hours: [WorkHour], read: [Tool: Set<Date>], isShared: Bool) {
        (self.hours, self.read, self.isShared) = (hours, read, isShared)
    }
}

/// The list price of one tool's logged work in one clock hour.
public struct WorkHour: Equatable, Sendable {
    public let hour: Date
    public let tool: Tool
    /// The one account whose meter rose that hour; nil when none or more than one did, or an account paid.
    public let account: String?
    /// Nil when some of the work ran on a model with no known price.
    public let usd: Double?
}

/// How far one log file has been read, and the running state a Codex session carries from line to line. A file is
/// known by its inode, so a renamed log carries on where it was.
public struct LogCursor: Equatable, Sendable {
    public let file: UInt64
    /// The file's creation time in nanoseconds, as a later file may reuse the inode.
    public let born: Int64
    /// Read up to here: the end of a line, or inside a long line whose rest is skipped.
    public var offset = 0
    public var model: String?
    public var tokens = Tokens()

    public struct Tokens: Equatable, Sendable {
        public var input = 0, cached = 0, output = 0
    }
}

public struct StoreError: Error, CustomStringConvertible {
    public let description: String
}

/// Burn's SQLite store, `burn.db`. Times are Unix ms; one process writes it, holding `engine.lock` until `close()`.
public final class Store {
    let db: OpaquePointer
    private let lock: ApplicationLock
    private var isOpen = true
    var tally = Tally()

    /// How long history is kept, here and in memory.
    public static let keep: TimeInterval = 35 * 86_400

    /// Older builds read `used_usd`, and wrote it alone. A sample's `label` was its account's email: now its ID again.
    static let schema = """
        CREATE TABLE IF NOT EXISTS usage_samples (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          at INTEGER NOT NULL,
          kind TEXT NOT NULL CHECK (kind IN ('claude', 'codex')),
          account_id TEXT NOT NULL,
          label TEXT NOT NULL,
          week_pct REAL,
          week_resets_at INTEGER,
          five_hour_pct REAL,
          stale INTEGER NOT NULL,
          plan TEXT,
          bills INTEGER,
          heard INTEGER
        );
        CREATE INDEX IF NOT EXISTS usage_samples_by_at ON usage_samples (at);
        CREATE TABLE IF NOT EXISTS spend_usd (
          account TEXT NOT NULL,
          at INTEGER NOT NULL,
          used_usd REAL NOT NULL,
          amount REAL,
          currency TEXT,
          usd_per_unit REAL
        );
        CREATE INDEX IF NOT EXISTS spend_usd_by_any_case ON spend_usd (account COLLATE NOCASE, at);
        CREATE INDEX IF NOT EXISTS spend_usd_by_at ON spend_usd (at);
        CREATE TABLE IF NOT EXISTS quota_samples (
          at INTEGER NOT NULL,
          group_name TEXT NOT NULL,
          week_pct REAL NOT NULL,
          week_resets_at INTEGER,
          heard INTEGER
        );
        CREATE INDEX IF NOT EXISTS quota_samples_by_at ON quota_samples (at);
        CREATE TABLE IF NOT EXISTS token_hours (
          hour INTEGER NOT NULL,
          tool TEXT NOT NULL,
          model TEXT NOT NULL,
          input REAL NOT NULL,
          output REAL NOT NULL,
          cache_read REAL NOT NULL,
          cache_write REAL NOT NULL,
          cache_write_hour REAL NOT NULL,
          PRIMARY KEY (hour, tool, model)
        );
        CREATE TABLE IF NOT EXISTS token_files (
          tool TEXT NOT NULL,
          file INTEGER NOT NULL,
          born INTEGER NOT NULL,
          offset INTEGER NOT NULL,
          model TEXT,
          input INTEGER NOT NULL,
          cached INTEGER NOT NULL,
          output INTEGER NOT NULL,
          read_at INTEGER NOT NULL,
          PRIMARY KEY (tool, file)
        );
        CREATE TABLE IF NOT EXISTS token_seen (
          hash INTEGER PRIMARY KEY,
          tool TEXT NOT NULL,
          at INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS token_scans (
          tool TEXT PRIMARY KEY,
          listed INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS token_read (
          tool TEXT NOT NULL,
          hour INTEGER NOT NULL,
          PRIMARY KEY (tool, hour)
        );
        """

    /// A time as it reads back.
    public static func kept(_ date: Date) -> Date { Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded() / 1000) }

    /// Takes `engine.lock` before SQLite opens anything, and throws while another process holds it.
    public init(_ paths: BurnPaths) throws {
        let lock: ApplicationLock
        do {
            lock = try ApplicationLock.acquire(at: paths.lock)
        } catch ApplicationLockError.alreadyRunning {
            throw StoreError(description: "another Burn holds engine.lock")
        } catch ApplicationLockError.unavailable(let code) {
            throw StoreError(description: "engine.lock could not be locked (errno \(code))")
        }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(paths.db.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close(handle)
            lock.release()
            throw StoreError(description: "\(paths.db.path): \(message)")
        }
        (db, self.lock) = (handle, lock)
        sqlite3_busy_timeout(db, 5000)
        do {
            try exec("PRAGMA journal_mode = WAL")
            try tx { try exec(Store.schema) }
        } catch {
            close()
            throw error
        }
    }

    deinit { close() }

    /// Closes the database, then lets go of the lock. The lock file stays: another process may be waiting on it.
    public func close() {
        guard isOpen else { return }
        isOpen = false
        sqlite3_close(db)
        lock.release()
    }

    /// Drops what is older than 35 days, messages remembered for long enough, and spend from before this
    /// billing month, except each account's last row.
    public func prune(now: Date) throws {
        let cut = ms(now - Store.keep)
        try tx {
            try Statement(db, "DELETE FROM usage_samples WHERE at < ?").run([cut])
            try Statement(db, "DELETE FROM quota_samples WHERE at < ?").run([cut])
            try Statement(db, "DELETE FROM token_hours WHERE hour < ?").run([cut])
            try Statement(db, "DELETE FROM token_read WHERE hour < ?").run([cut])
            try Statement(db, "DELETE FROM token_files WHERE read_at < ?").run([cut])
            try Statement(db, "DELETE FROM token_seen WHERE at < ?").run([ms(now - TokenScan.remembered)])
            try Statement(db, "DELETE FROM spend_usd WHERE \(Store.isSpent)").run(Store.spentBefore(now))
        }
        // Read afresh: what was dropped leaves the tally too, and SQLite may give a dropped row's id out again.
        tally = Tally()
    }

    public func add(_ samples: [Sample], spend: [Spend], quota: [Quota]) throws {
        try tx {
            let sample = try Statement(db, """
                INSERT INTO usage_samples (at, kind, account_id, label, week_pct, week_resets_at, five_hour_pct, stale,
                  plan, bills) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """)
            for s in samples {
                try sample.run([ms(s.at), .text(s.tool.rawValue), .text(s.account), .text(s.account), .number(s.weekPct),
                                ms(s.weekResetsAt), .number(s.fiveHourPct), .int(s.stale ? 1 : 0), s.plan.map(Value.text) ?? .null,
                                s.bills.map { .int($0 ? 1 : 0) } ?? .null])
            }
            let spendRow = try Statement(db, """
                INSERT INTO spend_usd (account, at, used_usd, amount, currency, usd_per_unit) VALUES (?, ?, ?, ?, ?, ?)
                """)
            for s in spend {
                try spendRow.run([.text(s.account), ms(s.at), .real(s.paid.usd), .real(s.paid.amount), .text(s.paid.currency),
                                  .real(s.paid.usdPerUnit)])
            }
            let quotaRow = try Statement(db, """
                INSERT INTO quota_samples (at, group_name, week_pct, week_resets_at) VALUES (?, ?, ?, ?)
                """)
            for q in quota { try quotaRow.run([ms(q.at), .text(q.group), .real(q.weekPct), ms(q.weekResetsAt)]) }
        }
    }

    /// Every Claude and Codex reading from `since` on, paid ones among them, oldest first, one at a time. At one time
    /// what was paid comes first, as when it was read.
    public func eachReading(since: Date, spend: (Spend) -> Void, sample: (Sample) -> Void) throws {
        var paid: [Spend] = [], next = 0
        try eachSpend(since: since) { paid.append($0) }
        func pay(to at: Date) {
            while next < paid.count, paid[next].at <= at {
                spend(paid[next])
                next += 1
            }
        }
        try eachSample(since: since) {
            pay(to: $0.at)
            sample($0)
        }
        pay(to: .distantFuture)
    }

    /// Every sample from `since` on, oldest first, one at a time.
    public func eachSample(since: Date, _ body: (Sample) -> Void) throws {
        try eachSample("WHERE at >= ?", ms(since)) { body($1) }
    }

    /// The samples `picked` picks, each with its row id, oldest first. At one time what they say orders them, so they come
    /// the same on every computer that has them.
    private func eachSample(_ picked: String, _ value: Value, _ body: (Int64, Sample) -> Void) throws {
        let rows = try Statement(db, """
            SELECT id, at, kind, \(Store.sampleAccount) AS account, week_pct, week_resets_at, five_hour_pct, stale,
              plan, bills, heard
            FROM usage_samples \(picked) ORDER BY at, account, week_pct, week_resets_at, five_hour_pct, plan, bills
            """)
        try rows.each([value]) { r in
            // The table's CHECK keeps `kind` to claude or codex.
            body(r.int(0), Sample(at: r.date(1)!, tool: Tool(rawValue: r.text(2)!)!, account: r.text(3)!,
                                  weekPct: r.double(4), weekResetsAt: r.date(5), fiveHourPct: r.double(6),
                                  stale: r.double(7) == 1 && r.int(10) == 0, plan: r.text(8), bills: r.whole(9).map { $0 == 1 }, isHeard: r.int(10) == 1))
        }
    }

    /// Every Antigravity quota row from `since` on, oldest first, one at a time.
    public func eachQuota(since: Date, _ body: (Quota) -> Void) throws {
        let rows = try Statement(db, """
            SELECT at, group_name, week_pct, week_resets_at, heard FROM quota_samples WHERE at >= ?
            ORDER BY at, group_name, week_pct, week_resets_at
            """)
        try rows.each([ms(since)]) { r in
            body(Quota(at: r.date(0)!, group: r.text(1)!, weekPct: r.double(2)!, weekResetsAt: r.date(3), isHeard: r.int(4) == 1))
        }
    }

    /// Every spend reading from `since` on, oldest first, one at a time.
    public func eachSpend(since: Date, _ body: (Spend) -> Void) throws {
        try eachSpend("WHERE at >= ?", ms(since)) { body($1) }
    }

    /// The spend readings `picked` picks, each with its row id, in the order `SettledSpend` takes them.
    private func eachSpend(_ picked: String, _ value: Value, _ body: (Int64, Spend) -> Void) throws {
        let rows = try Statement(db, """
            SELECT rowid, LOWER(account), at, COALESCE(amount, used_usd) AS paid, COALESCE(currency, 'USD'),
              COALESCE(usd_per_unit, 1)
            FROM spend_usd \(picked) ORDER BY at, paid DESC, 2, 5, 6
            """)
        try rows.each([value]) { r in
            body(r.int(0), Spend(account: r.text(1)!, at: r.date(2)!,
                                 paid: Paid(r.double(3)!, currency: r.text(4)!, usdPerUnit: r.double(5)!)))
        }
    }

    /// Paid use this billing month in US$, summed over every account ever read, removed ones included. An account's
    /// figure is its highest settled reading this month; nil while any account's figure may still be last month's.
    /// `rate` is what the settings say a unit of a currency is worth in US$.
    public func monthSpend(now: Date, rate: (String) -> Double? = { _ in nil }) throws -> Double? {
        try readOn()
        var spent = tally.spent
        if spent.values.contains(where: { $0.at.map { $0 > now } == true }) {
            // The clock stepped back: a figure from later than now is not spent yet.
            spent = [:]
            try eachSpend("WHERE at <= ?", ms(now)) { spent[$1.account, default: SettledSpend()].take($1.paid, at: $1.at) }
        }
        guard !spent.isEmpty else { return nil }
        var total = 0.0
        for account in spent.values {
            guard let usd = account.usd(in: billingMonth(of: now).start, rate: rate) else { return nil }
            total += usd
        }
        return total
    }

    /// Where a tool's next scan carries on from.
    public func scan(_ tool: Tool, roots: [URL]) throws -> TokenScan {
        var seen: Set<UInt64> = [], listed: Date?
        try Statement(db, "SELECT hash FROM token_seen WHERE tool = ?").each([.text(tool.rawValue)]) { seen.insert(UInt64(bitPattern: $0.int(0))) }
        try Statement(db, "SELECT listed FROM token_scans WHERE tool = ?").each([.text(tool.rawValue)]) {
            listed = $0.date(0)
        }
        return TokenScan(tool: tool, roots: roots, cursors: try cursors(of: tool), seen: seen, listed: listed)
    }

    /// Adds a finished scan: its tokens, the hours it read, how far each log was read and what was counted. In one
    /// transaction, so a crash can neither lose nor repeat work.
    public func save(_ scan: TokenScan) throws {
        guard let listed = scan.listed else { return }
        let tool = Value.text(scan.tool.rawValue), oldest = ms(scan.work.oldest)
        try tx {
            if scan.isAfresh {
                try Statement(db, "DELETE FROM token_hours WHERE tool = ? AND hour >= ?").run([tool, oldest])
                try Statement(db, "DELETE FROM token_files WHERE tool = ?").run([tool])
                try Statement(db, "DELETE FROM token_seen WHERE tool = ?").run([tool])
            }
            let tokens = try Statement(db, """
                INSERT INTO token_hours (hour, tool, model, input, output, cache_read, cache_write, cache_write_hour)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (hour, tool, model) DO UPDATE SET input = input + excluded.input,
                  output = output + excluded.output, cache_read = cache_read + excluded.cache_read,
                  cache_write = cache_write + excluded.cache_write,
                  cache_write_hour = cache_write_hour + excluded.cache_write_hour
                """)
            for (hour, models) in scan.work.hours {
                for (model, n) in models {
                    try tokens.run([ms(hour), tool, .text(model), .real(n.input), .real(n.output),
                                    .real(n.cacheRead), .real(n.cacheWrite), .real(n.cacheWriteHour)])
                }
            }
            try Statement(db, "DELETE FROM token_read WHERE tool = ? AND hour >= ?").run([tool, oldest])
            let read = try Statement(db, "INSERT INTO token_read (tool, hour) VALUES (?, ?)")
            for hour in scan.hours { try read.run([tool, ms(hour)]) }
            try Statement(db, "INSERT OR REPLACE INTO token_scans (tool, listed) VALUES (?, ?)")
                .run([tool, ms(listed)])
            let cursor = try Statement(db, """
                INSERT OR REPLACE INTO token_files (tool, file, born, offset, model, input, cached, output, read_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """)
            for c in scan.moved.compactMap({ scan.cursors[$0] }) {
                try cursor.run([tool, .int(Int64(bitPattern: c.file)), .int(c.born), .int(Int64(c.offset)),
                                c.model.map(Value.text) ?? .null,
                                .int(Int64(c.tokens.input)), .int(Int64(c.tokens.cached)), .int(Int64(c.tokens.output)),
                                ms(listed)])
            }
            let message = try Statement(db, "INSERT OR IGNORE INTO token_seen (hash, tool, at) VALUES (?, ?, ?)")
            for (hash, at) in scan.work.counted { try message.run([.int(Int64(bitPattern: hash)), tool, ms(at)]) }
        }
    }

    /// The tokens this computer's logs hold, for the hours whose logs were all read.
    public func logged() throws -> LoggedHours {
        var logged = LoggedHours()
        func hour(_ ms: Int64) -> Int { Int(ms / 3_600_000) }
        try Statement(db, "SELECT tool, hour FROM token_read").each([]) {
            logged.read[$0.text(0)!, default: []].insert(hour($0.int(1)))
        }
        let rows = try Statement(db, """
            SELECT hour, tool, model, input, output, cache_read, cache_write, cache_write_hour
            FROM token_hours JOIN token_read USING (tool, hour) ORDER BY hour, tool, model
            """)
        try rows.each([]) { r in
            logged.rows.append(.init(hour: hour(r.int(0)), tool: r.text(1)!, model: r.text(2)!, input: r.double(3)!,
                                     output: r.double(4)!, cacheRead: r.double(5)!, cacheWrite: r.double(6)!,
                                     cacheWriteHour: r.double(7)!))
        }
        return logged
    }

    /// Each tool's work by hour at today's list prices, oldest first, for the hours whose logs were all read: on every
    /// computer, when there are others.
    public func work(with other: LoggedHours? = nil) throws -> LoggedWork {
        try readOn()
        let mine = try logged(), all = other.map(mine.with) ?? mine
        var used: [HourKey: Double?] = [:], prices: [String: Price?] = [:], read: [Tool: Set<Date>] = [:]
        func date(_ hour: Int) -> Date { Date(timeIntervalSince1970: Double(hour) * 3_600) }
        for (name, hours) in all.read {
            // A tool this build doesn't know, such as one a newer build wrote, is no work of these.
            guard let tool = Tool(rawValue: name) else { continue }
            if !hours.isEmpty { read[tool] = Set(hours.map(date)) }
        }
        for row in all.rows {
            let hour = date(row.hour)
            guard let tool = Tool(rawValue: row.tool), read[tool]?.contains(hour) == true else { continue }
            let price = prices[row.model] ?? Price.of(row.model)
            prices.updateValue(price, forKey: row.model)
            let key = HourKey(tool: tool, hour: hour), before: Double? = used[key] ?? 0
            used.updateValue(before.flatMap { before in price.map { before + $0.usd(row.tokens) } }, forKey: key)
        }
        let hours = used.sorted { ($0.key.hour, $0.key.tool.rawValue) < ($1.key.hour, $1.key.tool.rawValue) }.map { key, usd in
            let (tool, hour) = (key.tool, key.hour)
            let who = tally.workers[HourKey(tool: tool, hour: hour)]
            // An account never read could be either tool's.
            let paid = tally.payers[hour, default: []].contains { (tally.meters[$0]?.tool ?? tool) == tool }
            let account = who?.count == 1 && !paid ? who?.first : nil
            return WorkHour(hour: hour, tool: tool, account: account, usd: usd)
        }
        return LoggedWork(hours: hours, read: read, isShared: other != nil)
    }

    func cursors(of tool: Tool) throws -> [LogCursor] {
        var cursors: [LogCursor] = []
        let rows = try Statement(db, "SELECT file, born, offset, model, input, cached, output FROM token_files WHERE tool = ?")
        try rows.each([.text(tool.rawValue)]) { r in
            cursors.append(LogCursor(file: UInt64(bitPattern: r.int(0)), born: r.int(1), offset: Int(r.int(2)),
                                     model: r.text(3),
                                     tokens: .init(input: Int(r.int(4)), cached: Int(r.int(5)), output: Int(r.int(6)))))
        }
        return cursors
    }

    /// Takes the rows written since the last call into the tally. They are told by row id, not time: a slow answer from
    /// one tool is written after a later reading of the other.
    private func readOn() throws {
        var next = tally, isInOrder = true
        // Without NOT INDEXED, SQLite walks the whole time index to save sorting a handful of rows.
        try eachSample("NOT INDEXED WHERE id > ?", .int(next.sampleRow)) { row, s in
            next.sampleRow = max(next.sampleRow, row)
            // One marked stale is an older answer again.
            guard !s.stale else { return }
            var meters = next.meters[s.account] ?? Meters(tool: s.tool)
            if let at = meters.at, s.at < at { isInOrder = false }
            if meters.rise(s) { next.workers[HourKey(tool: s.tool, hour: hourStart(s.at)), default: []].insert(s.account) }
            next.meters[s.account] = meters
        }
        try eachSpend("NOT INDEXED WHERE rowid > ?", .int(next.spendRow)) { row, s in
            var spent = next.spent[s.account] ?? SettledSpend()
            if spent.isLate(s.paid, at: s.at) { isInOrder = false }
            if spent.take(s.paid, at: s.at) > 0 { next.payers[hourStart(s.at), default: []].insert(s.account) }
            next.spent[s.account] = spent
            next.spendRow = max(next.spendRow, row)
        }
        tally = isInOrder ? next : Tally()
        // An account's readings only make sense oldest first, and one came late: read them all again.
        if !isInOrder { try readOn() }
    }

    func exec(_ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? "error"
            sqlite3_free(error)
            throw StoreError(description: message)
        }
    }

    /// `body` in one transaction: all of it or none.
    func tx<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try exec("COMMIT")
            return result
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }
}

/// Claude's billing month, and Burn's paid target's, starts at 00:00 UTC on the 1st.
public func billingMonth(of date: Date) -> DateInterval { utcCalendar.dateInterval(of: .month, for: date)! }

private let utcCalendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}()

public func hourStart(_ date: Date) -> Date {
    Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 3_600).rounded(.down) * 3_600)
}

/// Whole ms, to the nearest, so a time read back is written the same again.
func whole(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
func ms(_ date: Date) -> Value { .int(whole(date)) }
private func ms(_ date: Date?) -> Value { date.map(ms) ?? .null }

struct HourKey: Hashable {
    let tool: Tool
    let hour: Date
}

/// What the rows so far say of each hour and account, held so a pass reads only the new ones.
struct Tally {
    var sampleRow: Int64 = 0, spendRow: Int64 = 0
    var meters: [String: Meters] = [:]
    var spent: [String: SettledSpend] = [:]
    /// The accounts whose meters rose in each hour. A rise counts in the hour of the reading that shows it, even after a
    /// gap in the readings: the account may have worked in that hour, so it is no other's alone.
    var workers: [HourKey: Set<String>] = [:]
    /// The accounts that paid in each hour.
    var payers: [Date: Set<String>] = [:]
}

/// One account's limits, as last read, and whether they were used since.
struct Meters {
    let tool: Tool
    /// The newest reading.
    private(set) var at: Date?
    private var plan: String?
    private var week = Meter()
    private var fiveHour: Double?

    init(tool: Tool) { self.tool = tool }

    /// Whether either limit was used since it was last read. A reading may leave one out.
    mutating func rise(_ s: Sample) -> Bool {
        at = s.at
        // Both, as each keeps its reading.
        let long = weekRose(s), short = fiveHourRose(s.fiveHourPct)
        return long || short
    }

    /// By the rule that counts the points the week used.
    private mutating func weekRose(_ s: Sample) -> Bool {
        guard let used = s.weekPct else { return false }
        if let named = s.plan, named != plan {
            // A percent of one plan says nothing about the next.
            if plan != nil { week = Meter() }
            plan = named
        }
        func hours(_ date: Date) -> Double { date.timeIntervalSince1970 / 3_600 }
        return week.read(used, ends: s.weekResetsAt.map(hours), at: hours(s.at)) ?? 0 > 0
    }

    /// It falls only when its window ends, so any change to more than nothing is use. A false one only leaves an hour
    /// without its account.
    private mutating func fiveHourRose(_ used: Double?) -> Bool {
        guard let used else { return false }
        defer { fiveHour = used }
        return used > 0 && fiveHour.map { $0 != used } ?? false
    }
}
