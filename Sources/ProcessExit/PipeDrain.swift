import Darwin
import Dispatch
import Foundation

public enum PipeDrainError: Error, Equatable, Sendable {
    /// The pipe had not ended by the deadline: something the child started still holds it.
    case stillOpen
    /// read(2) failed with this errno.
    case readFailed(Int32)
}

/// Reads a child's pipe to its end while the child runs, so a large answer never fills the pipe and
/// stalls it. Create it right after `Process.run()`.
///
/// It reads on its own thread, not a GCD worker: those run out when a busy process blocks them, and
/// the read would never start. The read is nonblocking and polls a cancel flag, so `stop()` ends the
/// thread within one poll even while a grandchild holds the pipe open. Always `stop()` it when done
/// (a `defer` is enough); after the pipe ended that costs nothing.
public final class PipeDrain: @unchecked Sendable {
    /// How long each poll(2) waits before rechecking the cancel flag.
    static let pollInterval: Int32 = 50

    private let lock = NSLock()
    private let ended = DispatchSemaphore(value: 0)
    private let keep: Int
    private var bytes = Data()
    private var cancelled = false
    private var failure: Int32?

    /// Keeps the first `keep` bytes and reads past the rest, so a chatty child can't fill memory.
    /// Throws `readFailed` when the pipe cannot be made nonblocking; nothing is read then.
    public init(_ pipe: Pipe, keep: Int = .max) throws(PipeDrainError) {
        self.keep = keep
        // The child holds its own copy of the write end; ours would keep the pipe from ending.
        try? pipe.fileHandleForWriting.close()
        let handle = pipe.fileHandleForReading
        let descriptor = handle.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            throw .readFailed(errno)
        }
        let thread = Thread { [self] in
            drain(descriptor)
            // Only this thread touches the descriptor, so it closes it once it is done.
            try? handle.close()
            ended.signal()
        }
        thread.name = "PipeDrain"
        thread.start()
    }

    /// All it read, once the pipe ends by `deadline`. Past it, stops reading and throws `stillOpen`.
    public func read(until deadline: ContinuousClock.Instant) throws(PipeDrainError) -> Data {
        let left = max(ContinuousClock.now.duration(to: deadline), .zero)
        guard waitEnded(.now() + .milliseconds(Int(left / .milliseconds(1)))) else {
            stop()
            throw .stillOpen
        }
        lock.lock()
        let read = bytes
        let code = failure
        lock.unlock()
        if let code { throw .readFailed(code) }
        return read
    }

    /// The same as `read(until:)`, `limit` from now.
    public func read(within limit: Duration) throws(PipeDrainError) -> Data {
        try read(until: .now + limit)
    }

    /// Stops reading and returns what it read so far. The thread ends within one poll.
    @discardableResult
    public func stop() -> Data {
        lock.withLock { cancelled = true }
        // Bounded too: the loop sees the flag within one poll, so a second is far more than enough.
        _ = waitEnded(.now() + .seconds(1))
        return lock.withLock { bytes }
    }

    /// True once the reader thread has finished. Signals again on success, so every later call
    /// returns at once too.
    private func waitEnded(_ deadline: DispatchTime) -> Bool {
        guard ended.wait(timeout: deadline) == .success else { return false }
        ended.signal()
        return true
    }

    private func drain(_ descriptor: Int32) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while !lock.withLock({ cancelled }) {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count > 0 {
                lock.withLock {
                    let room = keep - bytes.count
                    if room > 0 { bytes.append(buffer, count: min(count, room)) }
                }
                continue
            }
            if count == 0 { return }
            if errno == EINTR { continue }
            if errno != EAGAIN, errno != EWOULDBLOCK {
                let code = errno
                lock.withLock { failure = code }
                return
            }
            var state = pollfd(fd: descriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
            _ = Darwin.poll(&state, 1, Self.pollInterval)
        }
    }
}
