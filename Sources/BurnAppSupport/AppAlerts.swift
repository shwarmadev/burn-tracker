import BurnCore
import Foundation

/// Posts the due alerts through a notification centre, asking permission only once there is something
/// to say, and records each posted ID once. The centre is injected, so tests never post for real.
@MainActor
public final class AppAlertPoster {
    public enum Permission: Sendable { case allowed, refused, notAsked }

    public struct Center: Sendable {
        public var permission: @Sendable () async -> Permission
        /// Asks once; true when allowed.
        public var ask: @Sendable () async -> Bool
        public var post: @Sendable (Report.Alert) async -> Bool

        public init(permission: @escaping @Sendable () async -> Permission, ask: @escaping @Sendable () async -> Bool,
                    post: @escaping @Sendable (Report.Alert) async -> Bool) {
            self.permission = permission
            self.ask = ask
            self.post = post
        }
    }

    private let file: URL
    private let center: Center
    private var busy = false

    public init(file: URL, center: Center) {
        self.file = file
        self.center = center
    }

    public func deliver(_ report: Report?) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        var record = AppAlertRecord.read(file)
        let due = record.due(report)
        let before = record
        defer { if record != before { try? record.write(file) } }
        // Refused before: read the setting again even with nothing due (the service took over those
        // alerts), so allowing notifications in System Settings is picked up. Never asks here.
        guard !due.isEmpty else {
            if record.refused, await center.permission() == .allowed { record.refused = false }
            return
        }
        var permission = await center.permission()
        if permission == .notAsked { permission = await center.ask() ? .allowed : .refused }
        record.refused = permission == .refused
        guard permission == .allowed else { return }
        for alert in due {
            if await center.post(alert) { record.markShown(alert.id) } else { record.markFailed(alert.id) }
        }
    }
}
