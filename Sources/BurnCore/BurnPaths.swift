import Foundation

/// Where Burn keeps its own files. Nothing here belongs to a provider or its CLI.
public struct BurnPaths: Equatable, Sendable {
    public let data: URL
    /// What the service prints, such as why it could not start. launchd opens it, under the home folder.
    public let output: URL
    public static let outputName = "Library/Logs/burn-control.log"

    public init(home: URL) {
        output = home.appending(path: Self.outputName)
        data = home.appending(path: "Library/Application Support/Burn", directoryHint: .isDirectory)
    }

    public var db: URL { data.appending(path: "burn.db") }
    /// Held by the one process that writes `db`; its name is shared with older builds so the two never write at once.
    public var lock: URL { data.appending(path: "engine.lock") }
    /// Held by the menu app for as long as it is up.
    public var menuLock: URL { data.appending(path: "menu-app.lock") }
    public var report: URL { data.appending(path: "report.json") }
    /// Where the service and its commands meet, and the menu app's answers. Holds no login.
    public var control: URL { data.appending(path: "control", directoryHint: .isDirectory) }
    /// The service's heartbeat and the state of each login.
    public var status: URL { control.appending(path: "status.json") }
    /// What the menu app says about the alerts it posted (AppAlertRecord).
    public var appAlerts: URL { control.appending(path: "app-alerts.json") }
    /// Each switch, command and fault.
    public var serviceLog: URL { data.appending(path: "service.log") }
    /// A new build waits here while the old one drains.
    public var staging: URL { data.appending(path: "staging", directoryHint: .isDirectory) }
}
