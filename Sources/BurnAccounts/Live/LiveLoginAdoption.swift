import BurnCore
import Foundation

/// Saves the live login as an account's saved copy, for `add --existing`. One rule: nothing is
/// ever deleted, a newer saved copy is never replaced by an older live one, and when Burn can't
/// tell which is newer it refuses and changes nothing.
public enum LiveLoginAdoption {
    public enum Result: Equatable, Sendable {
        /// The live login is now the saved copy.
        case saved
        /// The saved copy is newer than the live login (an add cut short, say) and was kept.
        case keptNewer
        /// Another process holds the switch lock or Codex's login lock, or a Claude switch is unfinished.
        case busy
        /// The live login is not this account, or changed while it was read.
        case notLive
        /// Burn can't tell whether the saved copy or the live login is newer.
        case unclear
        /// The live login could not be read (a Keychain read refused or failed, say).
        case unreadable
        /// The two captures differ but still name this account: Claude renewed the login meanwhile.
        case changing
    }

    /// Under the switch lock: captures the live Claude login twice (each capture reads
    /// `.claude.json`, the Keychain, then `.claude.json` again, all naming `profile`) and goes on
    /// only if both captures match. Refuses (`unclear`) when the live login is, or may be, one of `others`'
    /// (`ClaudeCredentialVault.owner`). A saved copy is replaced, in one step, only by a live login that is clearly
    /// newer; equal or unknown is `unclear`.
    /// Refused (`busy`) while a Burn switch is unfinished (`unfinishedJournal` exists), the same
    /// rule as ClaudeAccountService: `.claude.json` may then name the wrong login.
    /// Accepted gap: an outside sign-in stopped half way (`.claude.json` naming this account, the
    /// Keychain holding a login of an account not enrolled) can't be told apart without a network
    /// call, the same limit as every live capture (switch, poll).
    public static func claude(
        _ profile: ClaudeProfile,
        others: [String] = [],
        unfinishedJournal: URL? = nil,
        vault: FileClaudeCredentialVault,
        shared: any ClaudeSharedCredentialStoring,
        state: any ClaudeStateStoring,
        lockPath: URL
    ) async throws -> Result {
        guard let lock = try? ApplicationLock.acquire(at: lockPath) else { return .busy }
        defer { lock.release() }
        if let unfinishedJournal, FileManager.default.fileExists(atPath: unfinishedJournal.path) { return .busy }
        let live: Data
        do {
            let first = try await ClaudeCredentialDocuments.liveCapture(shared: shared, state: state, profiles: [profile]).data
            let second = try await ClaudeCredentialDocuments.liveCapture(shared: shared, state: state, profiles: [profile]).data
            guard first == second else { return .changing }
            live = first
        } catch ClaudeSwitchError.liveIdentityUnverified {
            return .notLive
        } catch {
            // A read that failed says nothing about whose login is live.
            return .unreadable
        }
        guard await vault.owner(
            ofLive: ClaudeCredentialDocuments.savedTokens(in: live), named: profile.accountUUID, among: others
        ) == .named else { return .unclear }
        guard let saved = try await vault.load(accountUUID: profile.accountUUID) else {
            try await vault.save(live, accountUUID: profile.accountUUID)
            return .saved
        }
        if saved == live { return .saved }
        if ClaudeCredentialDocuments.isNewerSignIn(saved, than: live) { return .keptNewer }
        guard
            ClaudeCredentialDocuments.end("expiresAt", of: live) != nil,
            ClaudeCredentialDocuments.end("expiresAt", of: saved) != nil,
            ClaudeCredentialDocuments.isNewerSignIn(live, than: saved)
        else { return .unclear }
        guard try await vault.replace(saved, with: live, accountUUID: profile.accountUUID) else { return .unclear }
        return .saved
    }

    /// Adopts `live` (the bytes last read from auth.json in `home`) as `accountID`, all under Codex's
    /// own login lock (`CodexAuthLock`), so a Codex refresh or sign-in can't land between the last
    /// check and the writes and a refused add leaves nothing to take back: if auth.json still holds
    /// `live`, saves it as the account's copy unless the saved copy is newer or Burn can't tell
    /// (`CodexCredentialVault.saveLiveLogin`, the one way Burn saves a live Codex login), then runs
    /// `enroll` when it was saved or kept. `.notLive` when auth.json changed; `.busy` when Codex holds
    /// the lock too long. Nothing is written in either case.
    public static func codex(
        accountID: String, live: Data, home: URL, vault: CodexCredentialVault, enroll: () async throws -> Void
    ) async throws -> Result {
        do {
            return try await CodexAuthLock.whileHeld(home: home) {
                guard (try? Data(contentsOf: home.appending(path: "auth.json"))) == live else { return .notLive }
                let result: Result = switch try await vault.saveLiveLogin(accountID: accountID, login: live) {
                case .saved: .saved
                case .savedIsNewer: .keptNewer
                case .unclear: .unclear
                }
                if result != .unclear { try await enroll() }
                return result
            }
        } catch CodexAccountServiceError.liveLoginBusy {
            return .busy
        }
    }

    /// Whose login the live auth.json in `home` is, among `enrolled` (`accessTokenNames`, as the
    /// switch and poll decide it).
    public enum CodexLiveOwner: Equatable, Sendable {
        /// No live file, Codex doesn't use one, a signed-out file (`{}`, no tokens), or it names an
        /// account Burn hasn't enrolled.
        case none
        case enrolled(String)
        /// A live file whose account Burn can't read.
        case unknown
    }

    public static func codexLiveOwner(home: URL, enrolled: [CodexProfile]) -> CodexLiveOwner {
        guard CodexLoginStore.usesFile(home: home) else { return .none }
        let path = home.appending(path: "auth.json")
        guard FileManager.default.fileExists(atPath: path.path) else { return .none }
        guard let live = try? Data(contentsOf: path) else { return .unknown }
        if (try? JSONSerialization.jsonObject(with: live)) is [String: Any], !CodexIdentity.hasLogin(live) { return .none }
        if let owner = enrolled.first(where: { CodexIdentity.accessTokenNames($0, credential: live) }) {
            return .enrolled(owner.accountID)
        }
        return (try? CodexIdentity.accountID(fromCredential: live)) == nil ? .unknown : .none
    }

    /// Whether the person's Codex uses auth.json in `home` (CodexLoginStore). When not, the file
    /// says nothing about who is signed in.
    public static func codexUsesFile(home: URL) -> Bool { CodexLoginStore.usesFile(home: home) }

    /// Why a live Codex login is not looked at, for `found` and `add --existing`.
    public static let codexKeychainReason = "Codex keeps its login in the Keychain, so Burn can't read or watch it. To use it with Burn, " + CodexLoginStore.fix + "."
}
