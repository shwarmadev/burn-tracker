import BurnProfile
import Foundation

/// The service's first step (`burn-control run`): the account folder (AccountFolder), created 0700 on a new install.
/// On a refusal it writes status.json with the reason, so `burn status` shows it, and returns the reason. The
/// service then exits 1 and launchd retries a minute later (ThrottleInterval): one log line a minute, no alerts.
enum ServiceAccountFolder {
    static func prepare(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        folder: ControlFolder,
        now: Date = Date()
    ) -> String? {
        do {
            _ = try AccountFolder.create(home: home)
            return nil
        } catch {
            let reason = (error as? AccountFolderRefused)?.message
                ?? "The account folder could not be created."
            var status = ControlStatus(
                state: "failed",
                message: reason,
                usageOnly: true,
                busy: false,
                codexSessions: nil,
                polledAt: nil,
                claudeAccounts: [],
                codexAccounts: [],
                version: ControlVersion.current
            )
            status.checkedAt = now
            try? folder.queue.prepare()
            try? StateFile.write(status, to: folder.status)
            return reason
        }
    }
}
