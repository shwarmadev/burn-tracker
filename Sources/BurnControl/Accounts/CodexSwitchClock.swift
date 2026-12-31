// When this service last finished writing a new Codex login, for the reopen line. In memory only:
// after a service restart nothing is flagged until the next switch.
import BurnAccounts
import Foundation

final class CodexSwitchClock: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Date?
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = Date.init) {
        self.now = now
    }

    public var lastSwitch: Date? { lock.withLock { last } }

    /// Stamps each committed login write, then passes every call on to `inner` unchanged.
    func recorder(wrapping inner: (any CodexCredentialChangeRecording)?) -> any CodexCredentialChangeRecording {
        Recorder(inner: inner, clock: self)
    }

    fileprivate func stamp() {
        let time = now()
        lock.withLock { last = time }
    }
}

private struct Recorder: CodexCredentialChangeRecording {
    let inner: (any CodexCredentialChangeRecording)?
    let clock: CodexSwitchClock

    func prepareCredentialChange() async throws -> CodexCredentialChangeHandle {
        try await inner?.prepareCredentialChange() ?? CodexCredentialChangeHandle()
    }

    func commitCredentialChange(_ change: CodexCredentialChangeHandle) async {
        clock.stamp()
        await inner?.commitCredentialChange(change)
    }

    func cancelCredentialChange(_ change: CodexCredentialChangeHandle) async throws {
        try await inner?.cancelCredentialChange(change)
    }
}
