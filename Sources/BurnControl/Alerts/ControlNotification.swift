import Foundation
import ProcessExit

/// A LaunchAgent has no app to own UserNotifications, so post through osascript instead.
/// The text goes in as arguments, never as script source. osascript has no "default sound"
/// name, so it uses Glass.
enum ControlNotification {
    /// osascript posts in well under a second; one still running after this is stuck.
    static let limit: Duration = .seconds(10)

    /// True once osascript posted it. A failure is logged.
    static func post(title: String, body: String) async -> Bool {
        await run(URL(filePath: "/usr/bin/osascript"), arguments: [
            "-e", "on run argv",
            "-e", "display notification (item 2 of argv) with title (item 1 of argv) sound name \"Glass\"",
            "-e", "end run",
            title, body,
        ], limit: limit) == nil
    }

    /// Runs the poster and waits at most `limit`, then stops it. Returns the line it logged,
    /// nil on success.
    static func run(_ executable: URL, arguments: [String], limit: Duration) async -> String? {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let failure: String?
        do {
            try process.run()
            try await process.finish(within: limit)
            failure = process.terminationStatus == 0
                ? nil : "notification failed: osascript exited \(process.terminationStatus)"
        } catch ProcessExitError.timedOut {
            failure = "notification failed: osascript timed out after \(limit)"
        } catch {
            failure = "notification failed: \(error)"
        }
        if let failure { log(failure) }
        return failure
    }
}
