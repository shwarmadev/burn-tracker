// Logins signed in on this Mac but not in Burn (`found` in `status`), and
// `add claude|codex --existing <id>`, which enrolls the live one as the active account.
//
// Finding reads Claude's `.claude.json` and the identity claims of Codex's live auth.json, and
// nothing else: it saves, copies and renews nothing, and keeps only provider, email and ID.
//
// Adding saves Burn's own copy of the live login first, then writes the config entry, which is
// the commit point (as in ControlAccountRemoval). Nothing is deleted on the way: a crash between
// the two leaves a copy for an account Burn does not have, which nothing reads, and the next
// `add --existing` keeps whichever of it and the live login is newer.
import BurnAccounts
import Foundation

public struct FoundLogin: Codable, Equatable, Sendable {
    public let provider: AccountProvider
    public let email: String
    public let id: String
}

struct ControlExistingLogins: Sendable {
    let configurationStore: ConfigurationStore
    /// The live `.claude.json` (FileClaudeStateStore in the service, a scratch file in tests).
    let claudeState: any ClaudeStateStoring
    /// The live Claude Keychain login, through the service's injected store.
    let claudeShared: any ClaudeSharedCredentialStoring
    /// The person's Codex home. Its auth.json is read for identity claims, and copied by
    /// `add --existing`, only when Codex keeps its login there (LiveLoginAdoption.codexUsesFile).
    let codexHome: URL
    let claudeVault: FileClaudeCredentialVault
    let codexVault: CodexCredentialVault
    /// The cross-process switch lock.
    let lockPath: URL
    /// Burn's unfinished-switch journal: `add --existing claude` is refused while it exists.
    var claudeSwitchJournal: URL? = nil

    var codexAuth: URL { codexHome.appending(path: "auth.json") }

    enum Outcome: Equatable {
        case added(FoundLogin)
        case alreadyAdded(email: String)
        /// The live login is another account (or changed while it was read). Nothing changed.
        case wrongAccount(live: FoundLogin?)
        case nothingFound
        /// The live login could not be read, or its tokens name different accounts. Nothing changed.
        case couldNotRead(String)
        /// Claude renewed the live login while Burn read it. Nothing changed.
        case refreshing
        /// Codex keeps its login in the Keychain. Nothing changed.
        case codexInKeychain
        /// Burn can't tell whether its saved copy or the live login is newer. Nothing changed.
        case unclear
        case busy
    }

    func liveClaude() async -> FoundLogin? {
        guard
            let data = try? await claudeState.read(),
            let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let account = document["oauthAccount"] as? [String: Any],
            let id = account["accountUuid"] as? String, !id.isEmpty,
            let email = account["emailAddress"] as? String, !email.isEmpty
        else { return nil }
        return FoundLogin(provider: .claude, email: email, id: id)
    }

    /// Nil when Codex keeps its login in the Keychain: a leftover auth.json then names no one.
    func liveCodex() -> (login: FoundLogin, identity: CodexProfile, data: Data)? {
        guard
            LiveLoginAdoption.codexUsesFile(home: codexHome),
            let data = try? Data(contentsOf: codexAuth),
            let identity = CodexIdentity.fromCredential(data)
        else { return nil }
        return (FoundLogin(provider: .codex, email: identity.email, id: identity.accountID), identity, data)
    }

    /// Why no Codex login is ever found here, in words for the person; nil when Codex uses its login file.
    var codexKeychain: String? {
        LiveLoginAdoption.codexUsesFile(home: codexHome) ? nil : LiveLoginAdoption.codexKeychainReason
    }

    /// The live logins whose account is not in Burn.
    func found() async -> [FoundLogin] {
        guard let configuration = try? configurationStore.load() else { return [] }
        return [await liveClaude(), liveCodex()?.login].compactMap { $0 }.filter {
            Self.enrolledEmail($0.provider, $0.id, configuration) == nil
        }
    }

    static let claudeUnreadable = "Burn could not read the live Claude login from the Keychain, so nothing changed."
    /// `CodexIdentity.fromCredential`: the access token and `tokens.account_id` must agree.
    static let codexMixed = "Codex's live login names different accounts in its tokens (or none), so Burn can't tell whose it is and offers nothing."

    static func enrolledEmail(_ provider: AccountProvider, _ id: String, _ configuration: BurnConfiguration) -> String? {
        switch provider {
        case .claude: configuration.claudeProfile(id)?.email
        // Case-insensitive: IDs that differ only by case share one saved file, so they count as one account.
        case .codex: configuration.codexProfiles.first { $0.accountID.caseInsensitiveCompare(id) == .orderedSame }?.email
        }
    }

    /// Saves Burn's copy, then writes the config entry.
    func add(_ provider: AccountProvider, id: String) async throws -> Outcome {
        let configuration = try configurationStore.load()
        if let email = Self.enrolledEmail(provider, id, configuration) {
            if provider == .codex, let live = liveCodex()?.login, live.id == id, CodexIdentity.differ(live.email, email) {
                throw ProviderAuthenticatorError.workspaceTaken(by: email)
            }
            return .alreadyAdded(email: email)
        }
        switch provider {
        case .claude:
            guard let live = await liveClaude() else { return .nothingFound }
            guard live.id.caseInsensitiveCompare(id) == .orderedSame else { return .wrongAccount(live: live) }
            let profile = ClaudeProfile(accountUUID: live.id, email: live.email)
            switch try await LiveLoginAdoption.claude(profile, others: configuration.claudeProfiles.map(\.accountUUID), unfinishedJournal: claudeSwitchJournal, vault: claudeVault, shared: claudeShared, state: claudeState, lockPath: lockPath) {
            case .saved, .keptNewer: break
            case .busy: return .busy
            case .unclear: return .unclear
            case .notLive: return .wrongAccount(live: await liveClaude())
            case .unreadable: return .couldNotRead(Self.claudeUnreadable)
            case .changing: return .refreshing
            }
            try configurationStore.update(.init(enrollClaudeProfile: profile))
            return .added(live)
        case .codex:
            guard LiveLoginAdoption.codexUsesFile(home: codexHome) else { return .codexInKeychain }
            guard let live = liveCodex() else { return FileManager.default.fileExists(atPath: codexAuth.path) ? .couldNotRead(Self.codexMixed) : .nothingFound }
            guard live.login.id == id else { return .wrongAccount(live: live.login) }
            // Copy and enrolment under Codex's lock (`LiveLoginAdoption.codex`): a busy lock or a
            // changed live file stops it before anything is written.
            let result = try await LiveLoginAdoption.codex(accountID: id, live: live.data, home: codexHome, vault: codexVault) {
                try configurationStore.update(.init(
                    activeCodexAccountID: id,
                    enrollCodexProfile: live.identity
                ))
            }
            switch result {
            case .saved, .keptNewer: break
            case .busy: return .busy
            case .unclear: return .unclear
            case .notLive: return .wrongAccount(live: liveCodex()?.login)
            case .unreadable, .changing: return .couldNotRead(Self.codexMixed)
            }
            return .added(live.login)
        }
    }
}
