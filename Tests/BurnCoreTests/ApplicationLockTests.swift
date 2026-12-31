import BurnCore
import Foundation
import Testing

@Suite("ApplicationLockTests: one holder at a time")
struct ApplicationLockTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "application-lock-\(UUID().uuidString)")

    @Test func onlyOneHolderAtATime() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "app.lock")
        let first = try ApplicationLock.acquire(at: path)
        #expect(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int == 0o700)
        #expect(throws: ApplicationLockError.alreadyRunning) { try ApplicationLock.acquire(at: path) }
        first.release()
        try ApplicationLock.acquire(at: path).release()
    }

    @Test func lookingTakesNothingMakesNothingAndSaysWhenItCannotTell() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "app.lock")
        #expect(try !ApplicationLock.isHeld(at: path))
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        let lock = try ApplicationLock.acquire(at: path)
        #expect(try ApplicationLock.isHeld(at: path))
        lock.release()
        #expect(try !ApplicationLock.isHeld(at: path))
        try ApplicationLock.acquire(at: path).release()
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path.path)
        #expect(throws: ApplicationLockError.unavailable(EACCES)) { try ApplicationLock.isHeld(at: path) }
    }
}
