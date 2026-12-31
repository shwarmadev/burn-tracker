import BurnCore
import Foundation

public protocol ClaudeSharedCredentialStoring: Sendable {
    func read() async throws -> Data
    /// A read that only checks the live login (the poll's standby refresh guard). Its failure
    /// is the caller's alone and must not pause the store for later reads and switches.
    func checkRead() async throws -> Data
    func write(_ data: Data) async throws
    /// Ends a pause from an earlier failure, so the next read asks the Keychain. Only an active
    /// sign-in uses it (ClaudeSwitchService.saveSignIn): a reauth must not wait out the pause.
    func retryReads() async
}

/// `.claude.json`. An actor whose read and write don't suspend, so `setIdentity` runs both in one step.
public protocol ClaudeStateStoring: Actor {
    func read() throws -> Data
    func write(_ data: Data) throws
}

extension ClaudeStateStoring {
    /// The only way Burn changes `.claude.json`: `login`'s account goes into the file as it is at this moment, and
    /// the rest of the file stays. Refused with `liveIdentityUnverified`, nothing written, unless the file names
    /// `named` (nil: no account). What is left: a save by Claude Code in the few milliseconds between this read and
    /// the rename is lost, since it takes no lock Burn could share.
    func setIdentity(from login: Data, over named: String?) throws {
        let current: Data
        do {
            current = try read()
        } catch CocoaError.fileReadNoSuchFile {
            // Claude Code has not run here yet.
            current = Data("{}".utf8)
        }
        guard try ClaudeCredentialDocuments.liveAccountUUID(in: current)?.lowercased() == named?.lowercased() else {
            throw ClaudeSwitchError.liveIdentityUnverified
        }
        try write(ClaudeCredentialDocuments.replacingActiveAccount(in: current, with: login))
    }
}

public actor FileClaudeStateStore: ClaudeStateStoring {
    private let path: URL

    public init(path: URL) {
        self.path = path
    }

    public func read() throws -> Data {
        try Data(contentsOf: path)
    }

    public func write(_ data: Data) throws {
        try PrivateAtomicFile.write(data, to: path, ownFolder: false)
    }
}
