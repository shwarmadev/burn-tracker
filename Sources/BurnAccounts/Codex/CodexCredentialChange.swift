import Foundation

/// One Codex credential write, as seen by an observer that needs to react to it (for example by
/// refreshing sessions that still hold the old login). Opaque to the services that write
/// credentials: they only pass it back. Every handle gets a fresh random generation and there is
/// no way to build one for a chosen generation, so a caller cannot commit or cancel another
/// caller's change.
public struct CodexCredentialChangeHandle: Hashable, Sendable {
    public let generation: UUID

    public init() {
        generation = UUID()
    }
}

/// Wraps each write Burn makes to the live Codex login in prepare, then commit or cancel.
public protocol CodexCredentialChangeRecording: Sendable {
    func prepareCredentialChange() async throws -> CodexCredentialChangeHandle
    func commitCredentialChange(_ change: CodexCredentialChangeHandle) async
    func cancelCredentialChange(_ change: CodexCredentialChangeHandle) async throws
}

extension CodexCredentialChangeHandle {
    /// Runs `write` and ends `change`: committed when it wrote (true), cancelled when it did not or threw. The caller
    /// prepares, since a failed prepare stops a switch and a sign-in but not a repair of a dead login.
    @discardableResult
    static func recording(_ change: Self?, in recorder: (any CodexCredentialChangeRecording)?,
                          isolation: isolated (any Actor)? = #isolation, _ write: () async throws -> Bool) async throws -> Bool {
        do {
            let wrote = try await write()
            guard let change else { return wrote }
            if wrote { await recorder?.commitCredentialChange(change) } else { try? await recorder?.cancelCredentialChange(change) }
            return wrote
        } catch {
            if let change { try? await recorder?.cancelCredentialChange(change) }
            throw error
        }
    }
}
