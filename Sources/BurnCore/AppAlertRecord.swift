import Foundation

/// What the menu app tells the service in `app-alerts.json`: the IDs it posted, the IDs macOS would not
/// post, and whether macOS refused notifications. The service posts a failed ID, or everything while
/// refused, through osascript instead. Never both.
public struct AppAlertRecord: Codable, Equatable, Sendable {
    public var shown: [String] = []
    public var refused = false
    /// Optional so an older file still reads.
    public var failed: [String]? = nil
    public static let keep = 200

    public init(shown: [String] = [], refused: Bool = false, failed: [String]? = nil) {
        self.shown = shown
        self.refused = refused
        self.failed = failed
    }

    /// The report's alerts this app has not posted yet, oldest first.
    public func due(_ report: Report?) -> [Report.Alert] {
        let seen = Set(shown + (failed ?? []))
        return (report?.alerts ?? []).filter { !seen.contains($0.id) }
    }

    public mutating func markShown(_ id: String) {
        shown = Array((shown + [id]).suffix(Self.keep))
    }

    public mutating func markFailed(_ id: String) {
        failed = Array(((failed ?? []) + [id]).suffix(Self.keep))
    }

    public static func read(_ file: URL) -> AppAlertRecord {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(AppAlertRecord.self, from: $0) }
            ?? AppAlertRecord()
    }

    public func write(_ file: URL) throws {
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
    }
}
