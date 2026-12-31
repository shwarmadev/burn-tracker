import Foundation

/// What the service asks of `Setup`: the self-update, and the end of a first install's adding.
public protocol Updater: Sendable {
    /// Starts the job that replaces the app and restarts the service, when brew brought a new build.
    func update() async throws
    /// Before a person removes an account: a first install cut short must not add its login back. Throws while setup
    /// is adding.
    func stopAdding() async throws
}

/// `Setup` waits on launchctl, codesign and file copies, so each step runs off the service's threads.
struct SetupUpdater: Updater {
    let setup: Setup
    func update() async throws { try await blocking { _ = try setup.update() } }
    func stopAdding() async throws { try await blocking { try setup.stopAdding() } }
}
