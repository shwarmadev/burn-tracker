import Foundation
import SQLite3

/// A value bound into or read from SQLite.
enum Value: Equatable {
    case null, int(Int64), real(Double), text(String)

    static func number(_ value: Double?) -> Value { value.map { .real($0) } ?? .null }
    static func whole(_ value: Int64?) -> Value { value.map { .int($0) } ?? .null }
}

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// One prepared statement, run once per set of arguments, finalized with its owner.
final class Statement {
    let handle: OpaquePointer
    private let db: OpaquePointer

    init(_ db: OpaquePointer, _ sql: String) throws {
        var handle: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &handle, nil) == SQLITE_OK, let handle else {
            throw StoreError(description: String(cString: sqlite3_errmsg(db)))
        }
        self.handle = handle
        self.db = db
    }

    deinit { sqlite3_finalize(handle) }

    func run(_ args: [Value]) throws { try each(args) { _ in } }

    /// Calls `body` with each row in turn; nothing is collected.
    func each(_ args: [Value], _ body: (Statement) throws -> Void) throws {
        sqlite3_reset(handle)
        for (i, arg) in args.enumerated() {
            let n = Int32(i + 1)
            switch arg {
            case .null: sqlite3_bind_null(handle, n)
            case .int(let v): sqlite3_bind_int64(handle, n, v)
            case .real(let v): sqlite3_bind_double(handle, n, v)
            case .text(let v): sqlite3_bind_text(handle, n, v, -1, transient)
            }
        }
        while true {
            switch sqlite3_step(handle) {
            case SQLITE_ROW: try body(self)
            case SQLITE_DONE: return
            default: throw StoreError(description: String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    func isNull(_ i: Int32) -> Bool { sqlite3_column_type(handle, i) == SQLITE_NULL }
    func int(_ i: Int32) -> Int64 { sqlite3_column_int64(handle, i) }
    func double(_ i: Int32) -> Double? { isNull(i) ? nil : sqlite3_column_double(handle, i) }
    func whole(_ i: Int32) -> Int64? { isNull(i) ? nil : int(i) }
    func text(_ i: Int32) -> String? { isNull(i) ? nil : String(cString: sqlite3_column_text(handle, i)) }
    func date(_ i: Int32) -> Date? { double(i).map { Date(timeIntervalSince1970: $0 / 1000) } }
}
