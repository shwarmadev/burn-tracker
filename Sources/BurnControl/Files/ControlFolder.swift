import BurnCore
import Foundation

/// Where the service and its commands meet. Holds no login.
public struct ControlFolder: Sendable {
    public let directory: URL
    public var queue: ControlQueue { ControlQueue(directory: directory) }
    public var status: URL { directory.appending(path: "status.json") }
    /// What a person has been told, and the alerts waiting for the menu app (AlertBook).
    var alerts: URL { directory.appending(path: "alerts.json") }
    /// Sign-in alerts from other computers (`burn-control notify`).
    var inbox: URL { directory.appending(path: "inbox", directoryHint: .isDirectory) }
    /// Sign-in alerts still to send to `other_computers` (AlertRelay).
    var relay: URL { directory.appending(path: "relay.json") }

    /// What each computer's logs hold by hour, as it last said (SharedHours).
    var hours: SharedHours { SharedHours(folder: directory) }

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        directory = BurnPaths(home: home).control
    }
}
