import Foundation

/// Saved Codex logins: `<account id>.json` holding `{"schema_version":1,"account_id":…,"auth_json":…}`,
/// where `auth_json` is the login exactly as Codex keeps it in `auth.json` (`CredentialFiles` has
/// the file rules). A file is only read back for the account it names.
///
/// Every write of a slot goes through `write(_:accountID:)`, which saves only a login that
/// is strictly that account's (`CodexIdentity.isLogin`: access token and `account_id`), and throws
/// `identityMismatch` otherwise. A rotated login refused here stays where it came from (say, its
/// check folder) for recovery.
public actor CodexCredentialVault {
    private let files: CredentialFiles

    public init(directory: URL) {
        files = CredentialFiles(directory: directory)
    }

    /// Saves a finished sign-in. Another person's login found in the slot (their workspace has the same ID),
    /// or a file Burn can't read, may be someone's only copy, so it is moved aside, never written over.
    public func save(accountID: String, credential: Data) throws {
        let name = try Self.fileName(accountID: accountID)
        try files.refuseLinkedFolders()
        if CodexIdentity.isLogin(credential, of: accountID), try holdsAnother(name, accountID: accountID, than: credential) {
            _ = try files.setAside(name)
        }
        try write(credential, accountID: accountID)
    }

    /// Whether the slot has a file that isn't known to be `credential`'s own person's. Throws `unsafePath` for a link or
    /// a folder: only a removal moves one of those.
    private func holdsAnother(_ name: String, accountID: String, than credential: Data) throws -> Bool {
        do {
            guard let raw = try files.read(name) else { return false }
            let saved = try Self.credential(from: raw, accountID: accountID)
            return CodexIdentity.differ(CodexIdentity.email(of: saved), CodexIdentity.email(of: credential))
        } catch CredentialVaultError.unsafePath {
            throw CredentialVaultError.unsafePath
        } catch {
            return true
        }
    }

    /// The one place a slot is written: refuses a login that isn't strictly `accountID`'s. A slot is only
    /// its account's own login: `other_sessions` are never saved (`CodexIdentity.ownLogin`). An older slot
    /// file's are never used, and dropped at its next write.
    private func write(_ login: Data, accountID: String) throws {
        let login = CodexIdentity.ownLogin(login)
        let name = try Self.fileName(accountID: accountID)
        let document = try Self.document(login, accountID: accountID)
        guard CodexIdentity.isLogin(login, of: accountID) else { throw CredentialVaultError.identityMismatch }
        try files.write(document, as: name)
    }

    /// Throws `SetAsideRefused` when `setAside` could move a file out of the vault (a linked folder).
    public func checkSetAside() throws { try files.checkSetAside() }

    /// Forgets `accountID`'s saved file (never the live login) by moving it into
    /// the vault's private `set-aside/` folder, never deleting it: whether it held only this account's
    /// login is not Burn's call, and it may be some account's only copy (an old slot's
    /// `other_sessions` go with it, untouched). Returns the file's new full path, or nil when there
    /// was no file.
    public func setAside(accountID: String) throws -> String? {
        try files.setAside(Self.fileName(accountID: accountID))
    }

    /// Never leaves a newer login buried: each of `entries` (live `other_sessions` entries about to be
    /// dropped or renewed over) that is strictly the login of an account with a slot, and whose access
    /// token expires later than that slot's, is saved into that slot. Throws when a save fails, so the
    /// caller keeps the entry where it is. No slot file: skipped. A slot that can't be read: throws.
    /// A slot that holds another person of the same workspace is not this entry's: skipped. `enrolled` names the
    /// person behind a saved login that doesn't say.
    /// A slot that can't be decoded, or isn't that account's login, holds nothing usable: the entry
    /// is saved over it.
    func adoptNewer(_ entries: [Data], enrolled: [CodexProfile]) throws {
        try files.refuseLinkedFolders()
        for entry in entries {
            guard let accountID = try? CodexIdentity.accountID(fromCredential: entry),
                  CodexIdentity.isLogin(entry, of: accountID),
                  let expiry = CodexRefreshPolicy.accessTokenExpiry(credential: entry),
                  let name = try? Self.fileName(accountID: accountID),
                  let raw = try files.read(name)
            else { continue }
            let saved = (try? Self.credential(from: raw, accountID: accountID)).flatMap {
                CodexIdentity.isLogin($0, of: accountID) ? $0 : nil
            }
            if let saved {
                let person = CodexIdentity.person(saved, accountID: accountID, enrolled: enrolled)
                guard !CodexIdentity.differ(person, CodexIdentity.email(of: entry)),
                      expiry > CodexRefreshPolicy.accessTokenExpiry(credential: saved) ?? .distantPast else { continue }
            }
            try write(entry, accountID: accountID)
        }
    }

    /// Saves what `update` makes of the saved login, in one step, so a sign-in saved in the meantime
    /// always wins; nil from `update` keeps the saved login. False when nothing is saved or it was kept.
    func replace(accountID: String, using update: @Sendable (Data) -> Data?) throws -> Bool {
        let name = try Self.fileName(accountID: accountID)
        try files.refuseLinkedFolders()
        guard
            let saved = try files.read(name),
            let credential = update(try Self.credential(from: saved, accountID: accountID))
        else { return false }
        try write(credential, accountID: accountID)
        return true
    }

    /// Saves a live login under `accountID`, the one way Burn does so, and never over a newer
    /// copy (`CodexIdentity.isNewer`). Keeps the saved copy when it is newer or when it can't tell,
    /// and says which.
    /// A login that isn't strictly `accountID`'s (`CodexIdentity.isLogin`), or is another person's than the
    /// saved one, is never saved: unclear. A file that can't be read or holds no login gives nothing to compare, so it
    /// is moved aside, as at a sign-in.
    func saveLiveLogin(accountID: String, login: Data) throws -> LiveLoginSave {
        let name = try Self.fileName(accountID: accountID)
        try files.refuseLinkedFolders()
        guard CodexIdentity.isLogin(login, of: accountID) else { return .unclear }
        let saved: Data?
        do {
            saved = try load(accountID: accountID)
        } catch where Self.isDamaged(error) {
            _ = try files.setAside(name)
            saved = nil
        }
        if let saved {
            guard !CodexIdentity.differ(CodexIdentity.email(of: saved), CodexIdentity.email(of: login)) else {
                return .unclear
            }
            // Same tokens: the same login; rewritten only to drop an old slot's `other_sessions`.
            if CodexIdentity.sameLogin(saved, login) {
                if CodexIdentity.ownLogin(saved) != saved { try write(login, accountID: accountID) }
                return .saved
            }
            switch CodexIdentity.isNewer(login, than: saved, accountID: accountID) {
            case true?: try write(login, accountID: accountID)
            case false?: return .savedIsNewer
            case nil: return .unclear
            }
            return .saved
        }
        try write(login, accountID: accountID)
        return .saved
    }

    public func load(accountID: String) throws -> Data? {
        let name = try Self.fileName(accountID: accountID)
        try files.refuseLinkedFolders()
        return try files.read(name).map { try Self.credential(from: $0, accountID: accountID) }
    }

    /// `load` found a file that can't be read or holds no login. Moving it aside makes room for a new one, which nothing
    /// does for a link in its place or a folder that can't be opened.
    static func isDamaged(_ error: any Error) -> Bool {
        error is CredentialFileUnreadable || error as? CredentialVaultError == .invalidCredential
    }

    /// Codex account ids are opaque, so only a plain file name is accepted: letters, digits,
    /// `.`, `_` and `-`, not starting with a dot.
    private static func fileName(accountID: String) throws -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard
            !accountID.isEmpty,
            accountID.utf8.count <= 128,
            !accountID.hasPrefix("."),
            accountID.unicodeScalars.allSatisfy(allowed.contains)
        else {
            throw CredentialVaultError.invalidAccountID
        }
        return "\(accountID).json"
    }

    private static func document(_ credential: Data, accountID: String) throws -> Data {
        try validate(credential)
        guard let text = String(data: credential, encoding: .utf8) else {
            throw CredentialVaultError.invalidCredential
        }
        let document = Document(schemaVersion: 1, accountID: accountID, authJSON: text)
        return try JSONEncoder().encode(document)
    }

    private static func credential(from data: Data, accountID: String) throws -> Data {
        guard
            let document = try? JSONDecoder().decode(Document.self, from: data),
            document.schemaVersion == 1,
            document.accountID == accountID
        else {
            throw CredentialVaultError.invalidCredential
        }
        let credential = Data(document.authJSON.utf8)
        try validate(credential)
        return credential
    }

    /// A login Codex can use: a JSON object with a `tokens` object.
    private static func validate(_ credential: Data) throws {
        guard
            let auth = try? JSONSerialization.jsonObject(with: credential) as? [String: Any],
            auth["tokens"] is [String: Any]
        else {
            throw CredentialVaultError.invalidCredential
        }
    }

    /// The file. `auth_json` is the login's own bytes as a string, so it comes back byte for byte.
    private struct Document: Codable {
        let schemaVersion: Int
        let accountID: String
        let authJSON: String

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case accountID = "account_id"
            case authJSON = "auth_json"
        }
    }
}

public enum CredentialVaultError: Error, Equatable, Sendable {
    case invalidAccountID
    case invalidCredential
    case unsafePath
    /// The login isn't strictly the slot's account's (`CodexIdentity.isLogin`).
    case identityMismatch
}

/// What `CodexCredentialVault.saveLiveLogin` did.
enum LiveLoginSave: Equatable, Sendable {
    /// The live login is saved (or already was).
    case saved
    /// The saved copy is newer, so it was kept: the live login holds nothing it lacks.
    case savedIsNewer
    /// Burn can't tell which is newer, so the saved copy was kept.
    case unclear
}
