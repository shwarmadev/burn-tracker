import BurnProfile
import CryptoKit
import Darwin
import Foundation
import Security
import os

/// A Claude login made in a scratch config folder (ProviderAuthenticator.signInClaude): the
/// folder's `.claude.json` and its credentials document (`{"claudeAiOauth": ...}`). Never live.
public struct ClaudeSignIn: Sendable {
    public let state: Data
    public let shared: Data
    public let profile: ClaudeProfile

    /// Nil unless `.claude.json` names an account and `shared` holds a whole login.
    init?(state: Data, shared: Data) {
        guard
            let document = try? JSONSerialization.jsonObject(with: state) as? [String: Any],
            let account = document["oauthAccount"] as? [String: Any],
            let accountUUID = account["accountUuid"] as? String, !accountUUID.isEmpty,
            let email = account["emailAddress"] as? String, !email.isEmpty,
            (try? ClaudeCredentialDocuments.sharedOAuth(in: shared)) != nil
        else {
            return nil
        }
        self.state = state
        self.shared = shared
        profile = ClaudeProfile(accountUUID: accountUUID, email: email)
    }

    /// The Keychain item the CLI uses for a custom config folder: "Claude Code-credentials-"
    /// plus the first 8 hex characters of the SHA-256 of the folder path.
    static func keychainService(configDirectory: String) -> String {
        let digest = SHA256.hash(data: Data(configDirectory.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return SecurityCLIClaudeCredentialStore.service + "-" + hex.prefix(8)
    }
}

/// Scratch config folders for Claude sign-ins, one per sign-in, kept in one 0700 folder of Burn's
/// own (AppPaths.signInScratch), so one a crash leaves behind is found at the next start.
public enum ClaudeSignInScratch {
    private static let logger = Logger(subsystem: BuildProfile.loggerSubsystem, category: "sign-in")

    /// The path passed as `CLAUDE_CONFIG_DIR`. Always parent plus name, never a URL listed from
    /// disk (which can turn `/var` into `/private/var`): the Keychain item is named after it.
    static func configDirectory(in parent: URL, name: String) -> String {
        parent.appending(path: name).path
    }


    /// Makes a fresh 0700 folder for one sign-in and returns its path. Refuses a `parent` that is a link.
    static func make(in parent: URL) throws -> String {
        try FileManager.default.createDirectory(
            at: parent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        guard AccountFolder.isOwnFolder(parent) else { throw CredentialVaultError.unsafePath }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
        let path = configDirectory(in: parent, name: UUID().uuidString)
        try FileManager.default.createDirectory(
            atPath: path,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        return path
    }

    /// Deletes the folder's scratch Keychain item, then the folder. When the item can't be
    /// deleted the folder is emptied but kept, as the reminder for the next start.
    static func discard(_ path: String, keychain: any ClaudeScratchKeychain) async {
        do {
            try await keychain.delete(service: ClaudeSignIn.keychainService(configDirectory: path))
            try? FileManager.default.removeItem(atPath: path)
        } catch {
            logger.error("A scratch Claude sign-in item could not be deleted: \(String(describing: error), privacy: .public)")
            for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] {
                try? FileManager.default.removeItem(atPath: path + "/" + name)
            }
        }
    }

    /// The login in the folder's scratch Keychain item, or nil; a refused read is logged.
    static func login(service: String, keychain: any ClaudeScratchKeychain) async -> Data? {
        do {
            return try await keychain.read(service: service)
        } catch {
            logger.error("A new Claude login could not be read back: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Discards every scratch folder left in `parent`: a real folder with a UUID name, as `make`
    /// leaves. Anything else is not Burn's to touch. The service runs it at start, before it
    /// takes a request, so no sign-in is running. All at once, so a Keychain that hangs holds the
    /// start up for one time limit, not one per folder.
    public static func discardLeftovers(
        in parent: URL,
        keychain: any ClaudeScratchKeychain = MacClaudeScratchKeychain()
    ) async {
        guard AccountFolder.isOwnFolder(parent) else { return }
        let paths = ((try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? [])
            .filter { UUID(uuidString: $0) != nil }
            .map { configDirectory(in: parent, name: $0) }
            .filter { AccountFolder.isOwnFolder(URL(filePath: $0)) }
        await withTaskGroup(of: Void.self) { group in
            for path in paths {
                group.addTask { await discard(path, keychain: keychain) }
            }
        }
    }
}

/// The one scratch Keychain item a sign-in in a custom config folder leaves behind.
public protocol ClaudeScratchKeychain: Sendable {
    func read(service: String) async throws -> Data?
    func delete(service: String) async throws
}

/// Goes through macOS's `security` tool, as the live login does (SecurityCLIClaudeCredentialStore).
/// The CLI makes the item with that tool, so only that tool may read or delete it: Burn's own
/// Keychain calls are refused.
public struct MacClaudeScratchKeychain: ClaudeScratchKeychain {
    private let runner: any SecureCommandRunning
    private let isLocked: @Sendable () -> Bool

    public init() {
        self.init(runner: FoundationSecureCommandRunner())
    }

    init(
        runner: any SecureCommandRunning,
        isLocked: @escaping @Sendable () -> Bool = { MacClaudeScratchKeychain.isLocked() }
    ) {
        self.runner = runner
        self.isLocked = isLocked
    }

    public func read(service: String) async throws -> Data? {
        // No account name: the service name alone is unique to this sign-in.
        guard let output = try await security(["find-generic-password", "-s", service, "-w"], service: service) else {
            return nil
        }
        return SecurityCLIClaudeCredentialStore.printedLogin(output)
    }

    public func delete(service: String) async throws {
        _ = try await security(["delete-generic-password", "-s", service], service: service)
    }

    /// Whether the keychain (the default one when nil) is locked, so no item in it can be read without a prompt.
    /// Any error counts as locked: callers wait rather than act.
    static func isLocked(_ given: SecKeychain? = nil) -> Bool {
        var keychain = given
        if keychain == nil {
            guard SecKeychainCopyDefault(&keychain) == errSecSuccess else { return true }
        }
        var status: SecKeychainStatus = 0
        guard SecKeychainGetStatus(keychain, &status) == errSecSuccess else { return true }
        return status & SecKeychainStatus(kSecUnlockStateStatus) == 0
    }

    /// The tool's output, or nil when there is no such item. Its output is never logged.
    private func security(_ arguments: [String], service: String) async throws -> Data? {
        // Only scratch items: the live "Claude Code-credentials" item is never touched here.
        guard service.hasPrefix(SecurityCLIClaudeCredentialStore.service + "-") else {
            throw KeychainError(status: errSecParam)
        }
        // A locked Keychain would prompt. Refused, the folder is kept and the next start retries.
        guard !isLocked() else {
            throw KeychainError(status: errSecInteractionNotAllowed)
        }
        let result = try await runner.run(CommandRequest(
            executable: URL(filePath: "/usr/bin/security"),
            arguments: arguments,
            standardInput: nil,
            timeout: 10
        ))
        if result.exitCode == 44 { return nil } // `security`'s "item not found"
        guard result.exitCode == 0 else { throw ClaudeSharedCredentialError.unavailable }
        return result.standardOutput
    }
}

public struct KeychainError: Error, Equatable, Sendable {
    public let status: OSStatus
}
