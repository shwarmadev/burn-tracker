import BurnCore
import Foundation

/// The live auth.json's own login replaced by a newer one of the same account.
enum CodexLiveLogin {
    /// What the live file holds, judged under Codex's lock: the login to replace (nil for no file), or one to leave alone.
    enum Found { case ours(Data?), other }

    enum Outcome { case wrote, left, keptChanging }

    /// Writes `login`, `profile`'s newest, live: only the entries the write drops are saved first, when newer than their
    /// slots. If live gained another since `live` was read, nothing is written and those are saved again; after 3 tries
    /// the live file stays as it is. Its other accounts stay in it.
    ///
    /// `find` is asked after the last await, with none between it and the write, and Codex's own lock is held across
    /// both, so a Codex refresh can't land in between.
    static func replace(with login: Data, of profile: CodexProfile, home: URL, vault: CodexCredentialVault, live: Data?,
                        isolation: isolated (any Actor)? = #isolation, find: () throws -> Found) async throws -> Outcome {
        let enrolled = [profile]
        var adopted = CodexIdentity.dropped(login, live: live, accountID: profile.accountID, enrolled: enrolled)
        for _ in 1...3 {
            try await vault.adoptNewer(adopted, enrolled: enrolled)
            let outcome = try CodexAuthLock.withLock(home: home) { () -> Outcome in
                guard case .ours(let live) = try find() else { return .left }
                let dropped = CodexIdentity.dropped(login, live: live, accountID: profile.accountID, enrolled: enrolled)
                guard dropped == adopted else {
                    adopted = dropped
                    return .keptChanging
                }
                let document = try CodexIdentity.liveDocument(login, live: live, accountID: profile.accountID, enrolled: enrolled)
                try PrivateAtomicFile.write(document, to: home.appending(path: "auth.json"), ownFolder: false)
                return .wrote
            }
            guard outcome == .keptChanging else { return outcome }
        }
        return .keptChanging
    }
}
