import Foundation
import SQLite3

/// The readings a store holds at one moment, for another computer. Read beside the service that writes the store, without its
/// lock, so a command can answer while Burn runs.
public struct ReadingLog: Sendable {
    /// The Antigravity weeks this computer read itself, not ones it was told of.
    public let weeks: [QuotaWeek]
    private let hours: [Int: ReadingRows]

    /// Everything the store would keep `now`. Throws when there is no store, or an older build made it.
    public init(_ paths: BurnPaths, now: Date) throws {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(paths.db.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = handle else {
            throw StoreError(description: handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open")
        }
        sqlite3_busy_timeout(db, 5000)
        // One snapshot for all of it.
        try Statement(db, "BEGIN").run([])
        let kept: [Value] = [ms(now - Store.keep), ms(now)]
        var weeks: [QuotaWeek] = [], hours: [Int: ReadingRows] = [:]
        func hour(_ at: Int64) -> Int { Int(at / 3_600_000) }
        try Statement(db, """
            SELECT DISTINCT group_name, week_resets_at FROM quota_samples
            WHERE at BETWEEN ? AND ? AND heard IS NULL AND week_resets_at IS NOT NULL
            """).each(kept) { weeks.append(QuotaWeek(group: $0.text(0)!, ends: $0.int(1))) }
        // The older builds of one computer may have written a reading twice, or a Claude account in capitals.
        try Statement(db, """
            SELECT DISTINCT at, kind, \(Store.sampleAccount), week_pct, week_resets_at, five_hour_pct, plan, bills
            FROM usage_samples WHERE at BETWEEN ? AND ? AND (stale = 0 OR heard = 1)
            """).each(kept) { r in
            hours[hour(r.int(0)), default: ReadingRows()].limits.append(.init(
                at: r.int(0), tool: Tool(rawValue: r.text(1)!)!, account: r.text(2)!, week: r.double(3), ends: r.whole(4),
                fiveHour: r.double(5), plan: r.text(6), bills: r.whole(7).map { $0 == 1 }))
        }
        try Statement(db, """
            SELECT DISTINCT at, LOWER(account), COALESCE(amount, used_usd), COALESCE(currency, 'USD'), COALESCE(usd_per_unit, 1)
            FROM spend_usd WHERE at <= ? AND NOT (\(Store.isSpent))
            """).each([ms(now)] + Store.spentBefore(now)) { r in
            hours[hour(r.int(0)), default: ReadingRows()].paid.append(.init(
                at: r.int(0), account: r.text(1)!, amount: r.double(2)!, currency: r.text(3)!, usdPerUnit: r.double(4)!))
        }
        try Statement(db, """
            SELECT DISTINCT at, group_name, week_pct, week_resets_at FROM quota_samples WHERE at BETWEEN ? AND ?
            """).each(kept) { r in
            hours[hour(r.int(0)), default: ReadingRows()].groups.append(.init(
                at: r.int(0), group: r.text(1)!, week: r.double(2)!, ends: r.whole(3)))
        }
        (self.weeks, self.hours) = (weeks, hours)
    }

    /// What a computer that read these Antigravity weeks itself may hold too: all but the weeks of another Google account.
    public func shared(with theirs: [QuotaWeek]) -> ReadingHours {
        // Each reading is held against both computers' own weeks, so both pick the same ones.
        func isRead(_ row: ReadingRows.GroupWeek, by weeks: [QuotaWeek]) -> Bool { weeks.contains { $0.isSame(row.group, ends: row.ends) } }
        return ReadingHours(hours: hours.mapValues { rows in
            var rows = rows
            rows.groups.removeAll { !isRead($0, by: weeks) || !isRead($0, by: theirs) }
            return rows
        }.filter { !$0.value.isEmpty })
    }
}

extension Store {
    /// A Claude ID is read lowercased, the one spelling readings have now: rows older builds wrote may hold another. Codex
    /// IDs differ by case, so theirs stay.
    static let sampleAccount = "CASE kind WHEN 'claude' THEN LOWER(account_id) ELSE account_id END"
    /// Paid rows to drop: older than kept, and not the account's last from before this billing month, which says what the
    /// month began with. Takes `spentBefore`.
    static let isSpent = """
        at < ? AND at < COALESCE((
          SELECT MAX(b.at) FROM spend_usd b WHERE b.account = spend_usd.account COLLATE NOCASE AND b.at < ?), 0)
        """
    static func spentBefore(_ now: Date) -> [Value] { [ms(now - keep), ms(billingMonth(of: now).start)] }

    /// Adds what other computers read, but for readings it has, any from after now, and any too old to keep. All of it or
    /// none. They are marked stale for older builds, which take any other reading for a limit this computer saw.
    public func add(heard: [ReadingRows], now: Date) throws {
        let kept = whole(now - Store.keep) ... whole(now)
        try tx {
            let sample = try Statement(db, """
                INSERT INTO usage_samples (at, kind, account_id, label, week_pct, week_resets_at, five_hour_pct, plan, bills, stale, heard)
                SELECT ?1, ?2, ?3, ?3, ?4, ?5, ?6, ?7, ?8, 1, 1 WHERE NOT EXISTS (
                  SELECT 1 FROM usage_samples WHERE at = ?1 AND kind = ?2 AND \(Store.sampleAccount) = ?3 AND week_pct IS ?4
                    AND week_resets_at IS ?5 AND five_hour_pct IS ?6 AND plan IS ?7 AND bills IS ?8 AND (stale = 0 OR heard = 1))
                """)
            let paid = try Statement(db, """
                INSERT INTO spend_usd (at, account, amount, currency, usd_per_unit, used_usd)
                SELECT ?1, ?2, ?3, ?4, ?5, ?3 * ?5 WHERE NOT EXISTS (
                  SELECT 1 FROM spend_usd WHERE at = ?1 AND account = ?2 COLLATE NOCASE AND COALESCE(amount, used_usd) = ?3
                    AND COALESCE(currency, 'USD') = ?4 AND COALESCE(usd_per_unit, 1) = ?5)
                """)
            let quota = try Statement(db, """
                INSERT INTO quota_samples (at, group_name, week_pct, week_resets_at, heard)
                SELECT ?1, ?2, ?3, ?4, 1 WHERE NOT EXISTS (
                  SELECT 1 FROM quota_samples WHERE at = ?1 AND group_name = ?2 AND week_pct = ?3 AND week_resets_at IS ?4)
                """)
            for rows in heard {
                for r in rows.limits where kept.contains(r.at) && r.isSound {
                    try sample.run([.int(r.at), .text(r.tool.rawValue), .text(r.account), .number(r.week), .whole(r.ends),
                                    .number(r.fiveHour), r.plan.map(Value.text) ?? .null, .whole(r.bills.map { $0 ? 1 : 0 })])
                }
                for r in rows.paid where (0 ... kept.upperBound).contains(r.at) && r.isSound {
                    try paid.run([.int(r.at), .text(r.account), .real(r.amount), .text(r.currency), .real(r.usdPerUnit)])
                }
                for r in rows.groups where kept.contains(r.at) && r.isSound {
                    try quota.run([.int(r.at), .text(r.group), .real(r.week), .whole(r.ends)])
                }
            }
            try Statement(db, "DELETE FROM spend_usd WHERE \(Store.isSpent)").run(Store.spentBefore(now))
        }
        // They come among the rows it has read.
        tally = Tally()
    }
}
