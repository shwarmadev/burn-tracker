import os

/// The Mac is asleep, going to sleep or only half awake, so nothing that must finish may start.
public struct MacAsleep: Error {
    public init() {}
}

/// Renewing a login voids the one before it, so a Mac that sleeps before the answer is saved loses the account until a
/// new sign-in. Work that must finish runs in here: it starts only while the Mac is fully awake, and a sleep waits for it.
public final class SleepHold: Sendable {
    private struct State {
        /// Nil until the Mac first says.
        var isAwake: Bool?
        var running = 0
        /// Lets the sleep that waits go ahead.
        var allow: (@Sendable () -> Void)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let isAwakeNow: @Sendable () -> Bool

    /// `isAwakeNow` is asked until the first `willSleep` or `woke`: Burn may start in the middle of a sleep.
    public init(isAwakeNow: @escaping @Sendable () -> Bool) { self.isAwakeNow = isAwakeNow }

    public func whileAwake<T>(isolation: isolated (any Actor)? = #isolation, _ body: () async throws -> T) async throws -> T {
        let starts = state.withLock {
            guard $0.isAwake ?? isAwakeNow() else { return false }
            $0.running += 1
            return true
        }
        guard starts else { throw MacAsleep() }
        defer { ended() }
        return try await body()
    }

    /// Nothing new starts from here on. `allow` is called once what runs has ended.
    public func willSleep(allow: @escaping @Sendable () -> Void) {
        let isIdle = state.withLock {
            $0.isAwake = false
            if $0.running > 0 { $0.allow = allow }
            return $0.running == 0
        }
        if isIdle { allow() }
    }

    /// Fully awake. A sleep that did not wait long enough waits for nothing now.
    public func woke() {
        state.withLock { ($0.isAwake, $0.allow) = (true, nil) }
    }

    private func ended() {
        let allow = state.withLock { state -> (@Sendable () -> Void)? in
            state.running -= 1
            guard state.running == 0 else { return nil }
            defer { state.allow = nil }
            return state.allow
        }
        allow?()
    }
}
