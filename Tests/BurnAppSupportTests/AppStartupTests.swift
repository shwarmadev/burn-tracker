import BurnCore
import Foundation
import Testing
@testable import BurnAppSupport

@MainActor
struct AppStartupTests {
    @Test func secondLaunchActivatesTheFirstWhenItKeepsRunning() throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let lock = scratch.appending(path: "menu-app.lock")
        let first = MenuAppStartup()
        let second = MenuAppStartup()
        var activations = 0
        let started = try first.acquire(lock) { activations += 1 }
        #expect(started)
        defer { withExtendedLifetime(first) {} }
        let duplicate = try second.acquire(lock, timeout: .milliseconds(50)) { activations += 1 }
        #expect(!duplicate)
        #expect(activations == 1)
    }

    @Test func newLaunchWaitsForExitingOwner() async throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let lock = scratch.appending(path: "menu-app.lock")
        let exitingCopy = try ApplicationLock.acquire(at: lock)
        // Off the main actor: acquire blocks it, as it blocks the launch.
        let exiting = Task.detached {
            try await Task.sleep(for: .milliseconds(50))
            exitingCopy.release()
        }
        let replacement = MenuAppStartup()
        let acquired = try replacement.acquire(lock, timeout: .seconds(30)) {
            Issue.record("The old app exited before the deadline")
        }
        #expect(acquired)
        try await exiting.value
    }

    /// An app whose only menu item starts hidden can be quit by SwiftUI before the item is shown.
    @Test func menuItemIsNeverHidden() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: root.appending(path: "Sources/BurnApp/main.swift"), encoding: .utf8)
        #expect(!app.contains("isInserted"))
        let lock = try #require(app.range(of: "startup.acquire("))
        let start = try #require(app.range(of: "BurnApp.main()"))
        #expect(lock.lowerBound < start.lowerBound)
    }
}
