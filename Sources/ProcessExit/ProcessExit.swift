// Bounded waits on a child `Process`, shared by every caller that runs one.
//
// Never `Process.waitUntilExit()`: on macOS 26 it can miss an exit that lands right after SIGKILL
// and wait forever, with the child already gone. Everything here polls
// `isRunning` instead and gives up at a cap, so a lost exit costs at most the cap.
import Darwin
import Dispatch
import Foundation

public enum ProcessExitError: Error, Equatable, Sendable {
    /// The child was still running after the caller's limit, and was stopped.
    case timedOut(Duration)
}

/// How long each poll waits, in ms.
private let pollInterval = 10
/// Wakes the async polls. Its own serial queue, not a global one: a global queue runs only as
/// many blocks as there are cores, and when blocked work fills them a poll would wake late.
private let poller = DispatchQueue(label: "ProcessExit.poll")

/// One wait of an async poll. Not Task.sleep: callers stop children on cancellation too, where
/// Task.sleep returns at once and the poll would spin.
func pollTick() async {
    await withCheckedContinuation { done in
        poller.asyncAfter(deadline: .now() + .milliseconds(pollInterval)) { done.resume() }
    }
}

extension Process {
    /// True once the child has exited; false while it is still running after `limit`.
    /// Blocks the calling thread, so call it off the cooperative pool.
    public func exited(within limit: Duration) -> Bool {
        let deadline = ContinuousClock.now + limit
        while isRunning {
            guard ContinuousClock.now < deadline else { return false }
            usleep(useconds_t(pollInterval * 1_000))
        }
        return true
    }

    /// The same as the blocking `exited(within:)`, without holding a thread while it waits.
    public func exited(within limit: Duration) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while isRunning {
            guard ContinuousClock.now < deadline else { return false }
            await pollTick()
        }
        return true
    }

    /// SIGTERM, then SIGKILL after `grace`, then up to `reap` for Foundation to see it go.
    /// True once it is gone. A child that was never launched is never signalled.
    @discardableResult
    public func stop(grace: Duration = .seconds(1), reap: Duration = .seconds(5)) -> Bool {
        guard isRunning else { return true }
        terminate()
        if exited(within: grace) { return true }
        killHard()
        return exited(within: reap)
    }

    /// The same as the blocking `stop(grace:reap:)`, without holding a thread while it waits.
    @discardableResult
    public func stop(grace: Duration = .seconds(1), reap: Duration = .seconds(5)) async -> Bool {
        guard isRunning else { return true }
        terminate()
        if await exited(within: grace) { return true }
        killHard()
        return await exited(within: reap)
    }

    /// Waits up to `limit` for the child to exit. Past it, stops the child (see `stop`) and
    /// throws `ProcessExitError.timedOut`.
    public func finish(within limit: Duration) async throws {
        guard await exited(within: limit) else {
            await stop()
            throw ProcessExitError.timedOut(limit)
        }
    }

    /// SIGKILL at once, for a caller that is ending itself and can't wait. Only to a real child: `kill(0, …)` would signal
    /// this whole process group. Rechecks `isRunning` right before, so a pid freed by an exit Foundation already saw is never signalled.
    public func killHard() {
        let pid = processIdentifier
        if pid > 0, isRunning { kill(pid, SIGKILL) }
    }
}
