import BurnCore
import Foundation

/// One menu app at a time. main.swift takes this lock before SwiftUI starts: a menu item that starts hidden and is
/// shown once the lock is ours races SwiftUI, which quits an app whose only menu item is hidden.
@MainActor
public final class MenuAppStartup {
    private var lock: ApplicationLock?

    public init() {}

    /// Waits for an exiting copy to let go. Blocks: nothing is on screen yet.
    public func acquire(_ path: URL, timeout: Duration = .seconds(15), activateExisting: () -> Void) throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while true {
            do {
                lock = try ApplicationLock.acquire(at: path)
                return true
            } catch ApplicationLockError.alreadyRunning {
                guard ContinuousClock.now < deadline else {
                    activateExisting()
                    return false
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
    }
}
