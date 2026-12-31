import Foundation

public protocol ClaudeCredentialVault: Sendable {
    func load(accountUUID: String) async throws -> Data?
    func save(_ credential: Data, accountUUID: String) async throws
    /// Throws when a save would fail right now (a linked file, no permission, a full disk). Asked before anything
    /// that voids the saved login or needs a person: a renewal, a sign-in. `accountUUID` is nil for an account not
    /// known yet.
    func checkSave(accountUUID: String?) async throws
    /// Saves `credential` unless a copy other than `old` has been saved since, and answers whether
    /// it did. A renewal uses it, so it never replaces a sign-in saved while the server answered.
    func replace(_ old: Data, with credential: Data, accountUUID: String) async throws -> Bool
}

/// Whose the live login is, as far as the saved copies can say.
enum ClaudeLiveOwner: Equatable, Sendable {
    /// Nothing says it isn't the account `.claude.json` names.
    case named
    /// Another account's saved copy holds one of its tokens: a sign-in caught half way, with `.claude.json` naming one
    /// account and the Keychain holding the other's login.
    case another
    /// Another account's copy can't be read, and the named account's own copy doesn't hold the login either.
    case unknown
}

extension ClaudeCredentialVault {
    /// Every capture asks before it saves the live login, and saves it only when it is `named`'s.
    func owner(ofLive tokens: Set<String>, named: String, among accounts: [String]) async -> ClaudeLiveOwner {
        func holds(_ copy: Data) -> Bool { !tokens.isDisjoint(with: ClaudeCredentialDocuments.savedTokens(in: copy)) }
        var unread = false
        for other in accounts where other.caseInsensitiveCompare(named) != .orderedSame {
            do {
                if let copy = try await load(accountUUID: other), holds(copy) { return .another }
            } catch {
                unread = true
            }
        }
        guard unread else { return .named }
        let own = try? await load(accountUUID: named)
        return own.map(holds) == true ? .named : .unknown
    }
}

/// Saved Claude logins: `<account uuid>.json`, each naming the account it belongs to
/// (`CredentialFiles` has the file rules). Like the Codex vault, it refuses a folder, or the one
/// holding it, that is a symbolic link, so logins are never read from or written to elsewhere.
public actor FileClaudeCredentialVault: ClaudeCredentialVault {
    private let files: CredentialFiles

    public init(directory: URL) {
        files = CredentialFiles(directory: directory)
    }

    public func load(accountUUID: String) throws -> Data? {
        let name = try fileName(accountUUID: accountUUID)
        try files.refuseLinkedFolders()
        guard let data = try files.read(name) else { return nil }
        try Self.validate(data, expectedAccountUUID: accountUUID)
        return data
    }

    public func save(_ credential: Data, accountUUID: String) throws {
        let name = try fileName(accountUUID: accountUUID)
        try Self.validate(credential, expectedAccountUUID: accountUUID)
        try files.refuseLinkedFolders()
        try files.write(credential, as: name)
    }

    /// Nothing else in this process runs between the read and the write (an actor, no `await`),
    /// and other processes save only under the switch lock, which the poll holds.
    public func replace(_ old: Data, with credential: Data, accountUUID: String) throws -> Bool {
        // A copy that is gone or unreadable is no newer sign-in, so the renewed login is saved.
        if let saved = try? load(accountUUID: accountUUID), saved != old { return false }
        try save(credential, accountUUID: accountUUID)
        return true
    }

    /// Throws `SetAsideRefused` when `setAside` could move a file out of the vault (a linked folder).
    public func checkSetAside() throws { try files.checkSetAside() }

    /// Forgets `accountUUID`'s saved copy (never the live login) by moving it into the vault's private
    /// `set-aside/` folder, never deleting it. Returns its new full path, or nil when there was none.
    public func setAside(accountUUID: String) throws -> String? {
        try files.setAside(fileName(accountUUID: accountUUID))
    }

    public func checkSave(accountUUID: String?) throws {
        let name = try fileName(accountUUID: accountUUID ?? UUID().uuidString)
        try files.refuseLinkedFolders()
        try files.checkWrite(name)
    }

    private func fileName(accountUUID: String) throws -> String {
        guard UUID(uuidString: accountUUID) != nil else {
            throw CredentialVaultError.invalidAccountID
        }
        return "\(accountUUID.lowercased()).json"
    }

    private static func validate(_ data: Data, expectedAccountUUID: String) throws {
        guard
            let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            (document["schema_version"] as? NSNumber)?.intValue == 1,
            let accountUUID = document["account_uuid"] as? String,
            accountUUID.caseInsensitiveCompare(expectedAccountUUID) == .orderedSame,
            let oauth = document["claude_ai_oauth"] as? [String: Any],
            let accessToken = oauth["accessToken"] as? String,
            !accessToken.isEmpty,
            let refreshToken = oauth["refreshToken"] as? String,
            !refreshToken.isEmpty,
            let account = document["oauth_account"] as? [String: Any],
            let identityUUID = account["accountUuid"] as? String,
            identityUUID.caseInsensitiveCompare(expectedAccountUUID) == .orderedSame
        else {
            throw CredentialVaultError.invalidCredential
        }
    }
}
