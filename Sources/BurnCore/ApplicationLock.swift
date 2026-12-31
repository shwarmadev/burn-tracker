import Darwin
import Foundation

/// One file's exclusive `flock`. It dies with its process, so nothing ever removes a stale one, and the file stays.
public final class ApplicationLock: @unchecked Sendable {
    private let stateLock = NSLock()
    private var descriptor: Int32?

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        release()
    }

    /// Makes the file, and its folder at 0700, when missing. `waiting` waits for its holder, else it throws `alreadyRunning`.
    public static func acquire(at path: URL, waiting: Bool = false) throws -> ApplicationLock {
        try FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return ApplicationLock(descriptor: try take(path, O_RDWR | O_CREAT, waiting ? LOCK_EX : LOCK_EX | LOCK_NB))
    }

    /// Whether another process holds it. A missing file is free; throws when it can't tell. Makes nothing.
    public static func isHeld(at path: URL) throws -> Bool {
        do {
            _ = ApplicationLock(descriptor: try take(path, O_RDONLY))
            return false
        } catch ApplicationLockError.alreadyRunning {
            return true
        } catch ApplicationLockError.unavailable(ENOENT) {
            return false
        }
    }

    private static func take(_ path: URL, _ flags: Int32, _ operation: Int32 = LOCK_EX | LOCK_NB) throws -> Int32 {
        let descriptor = open(path.path, flags | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw ApplicationLockError.unavailable(errno) }
        guard flock(descriptor, operation) == 0 else {
            let error = errno
            close(descriptor)
            throw error == EWOULDBLOCK ? ApplicationLockError.alreadyRunning : .unavailable(error)
        }
        return descriptor
    }

    /// Unlocks before closing: a program being started holds a copy of every open file for a moment, and the lock with it.
    public func release() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let descriptor else {
            return
        }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        self.descriptor = nil
    }
}

public enum ApplicationLockError: LocalizedError, Equatable {
    case alreadyRunning
    /// The file could not be opened or locked: its `errno`.
    case unavailable(Int32)

    public var errorDescription: String? {
        switch self {
        case .alreadyRunning: "it is held"
        case .unavailable(let number): String(cString: strerror(number))
        }
    }
}
