import BurnCore
import BurnProfile
import Foundation
import os

public protocol LoginCommandRunning: Sendable {
    func run(
        executable: URL,
        arguments: [String],
        environment: [String: String]
    ) async throws
}

public actor ProviderAuthenticator {
    private static let logger = Logger(subsystem: BuildProfile.loggerSubsystem, category: "sign-in")

    private let codexBinary: URL?
    private let codexAPI: (any CodexAccountAPI)?
    private let codexVault: CodexCredentialVault
    private let codexHome: URL
    private let credentialChanges: (any CodexCredentialChangeRecording)?
    private let claudeBinary: URL?
    /// Where every sign-in, Claude's or Codex's, makes its scratch folder (ClaudeSignInScratch).
    private let signInDirectory: URL

    public init(
        codexBinary: URL?,
        codexAPI: (any CodexAccountAPI)?,
        codexVault: CodexCredentialVault,
        codexHome: URL,
        credentialChanges: (any CodexCredentialChangeRecording)? = nil,
        claudeBinary: URL? = nil,
        signInDirectory: URL
    ) {
        self.codexBinary = codexBinary
        self.codexAPI = codexAPI
        self.codexVault = codexVault
        self.codexHome = codexHome
        self.credentialChanges = credentialChanges
        self.claudeBinary = claudeBinary
        self.signInDirectory = signInDirectory
    }

    /// Runs `claude auth login` in a fresh 0700 scratch config folder (`CLAUDE_CONFIG_DIR`), so
    /// the live `~/.claude.json` and "Claude Code-credentials" Keychain item are never written
    /// while the person signs in. Reads the new login back, then discards the folder and its
    /// scratch Keychain item however the sign-in ends (ClaudeSignInScratch.discard); a failed
    /// removal never costs a finished sign-in, and one a crash skips is done at the next start.
    /// Holds no lock: the wait can take minutes, and polling and switching carry on. `email`
    /// presets the account on a reauth.
    public func signInClaude(
        email: String?,
        runner: any LoginCommandRunning,
        keychain: any ClaudeScratchKeychain = MacClaudeScratchKeychain()
    ) async throws -> ClaudeSignIn {
        guard let claudeBinary else { throw ProviderAuthenticatorError.cliUnavailable }
        // The CLI names its Keychain item after the folder path exactly as passed.
        let configDirectory = try ClaudeSignInScratch.make(in: signInDirectory)
        let service = ClaudeSignIn.keychainService(configDirectory: configDirectory)
        let result: Result<ClaudeSignIn, any Error>
        do {
            try await runner.run(
                executable: claudeBinary,
                arguments: ["auth", "login", "--claudeai"] + (email.map { ["--email", $0] } ?? []),
                environment: ["CLAUDE_CONFIG_DIR": configDirectory]
            )
            result = .success(try await Self.readSignIn(
                in: URL(filePath: configDirectory, directoryHint: .isDirectory),
                service: service,
                keychain: keychain
            ))
        } catch {
            result = .failure(error)
        }
        await ClaudeSignInScratch.discard(configDirectory, keychain: keychain)
        return try result.get()
    }

    private static func readSignIn(
        in scratch: URL,
        service: String,
        keychain: any ClaudeScratchKeychain
    ) async throws -> ClaudeSignIn {
        let file = scratch.appending(path: ".credentials.json")
        let shared = if let data = try? Data(contentsOf: file) {
            data
        } else {
            await ClaudeSignInScratch.login(service: service, keychain: keychain)
        }
        guard
            let shared,
            let state = try? Data(contentsOf: scratch.appending(path: ".claude.json")),
            let signIn = ClaudeSignIn(state: state, shared: shared)
        else {
            throw ProviderAuthenticatorError.credentialUnavailable
        }
        return signIn
    }

    /// Signs in to `profile` again in a scratch home and saves the new login as its saved copy.
    /// A standby account (decided at the start) never goes live. For the active account it is decided
    /// at the end, under Codex's lock: a switch or a sign-in of the person's own can land meanwhile.
    /// The live auth.json is replaced (this account's login only, other accounts kept) only if it is
    /// still strictly this account's, whatever its tokens (so a retry after a crash renews it), or is
    /// missing while this account is still the active one. Another account's stays. Returns whether it went
    /// live. Throws `liveLoginNotInFile` for the active account when Codex uses its Keychain login.
    public func reauthenticateCodex(
        _ profile: CodexProfile,
        runner: any LoginCommandRunning,
        configurationStore: ConfigurationStore,
        beforeSave: @Sendable () async throws -> Void = {}
    ) async throws -> Bool {
        // Decided once: a standby account's reauth never touches the live file, even if the
        // account goes live during the sign-in (the next poll saves that live login).
        // The live login says who is active before the settings do, as for a switch and a poll.
        let livePath = codexHome.appending(path: "auth.json"), configuration = try configurationStore.load()
        let live = CodexLoginStore.usesFile(home: codexHome) ? try? Data(contentsOf: livePath) : nil
        let activeID = CodexIdentity.account(in: live, among: configuration.codexProfiles)?.accountID ?? configuration.activeCodexAccountID
        let wasActive = activeID == profile.accountID
        let (identity, credential) = try await signInToCodex(runner)
        guard try await isSamePerson(identity, as: profile) else {
            throw ProviderAuthenticatorError.identityMismatch
        }
        // Who the live login is compared with: `profile`'s own entry may not know its email.
        let person = CodexProfile(accountID: profile.accountID, email: identity.email, plan: profile.plan)
        // After the browser, before either the saved or the live login is written (enrollCodex too).
        try await beforeSave()
        try await codexVault.save(accountID: profile.accountID, credential: credential)
        guard wasActive else { return false }
        // Codex runs on its Keychain login, so auth.json neither tells who is live nor changes it.
        // The saved copy is renewed; the live login was not.
        guard CodexLoginStore.usesFile(home: codexHome) else { throw ProviderAuthenticatorError.liveLoginNotInFile }
        let replaced = try await replaceLive(person, with: credential, at: livePath,
                                             configurationStore: configurationStore)
        // Written: the slot takes the live file's own login (never its other accounts). Not written but
        // this account's (it changed after the check): the vault keeps the newer.
        if let live = try? Data(contentsOf: livePath), CodexIdentity.isLogin(live, of: person) {
            _ = try await codexVault.saveLiveLogin(accountID: profile.accountID, login: live)
        }
        return replaced
    }

    private func replaceLive(_ profile: CodexProfile, with credential: Data, at livePath: URL,
                             configurationStore: ConfigurationStore) async throws -> Bool {
        guard try await isLive(profile, at: livePath, configurationStore: configurationStore) else { return false }
        let live = try? Data(contentsOf: livePath)
        let credentialChange = try await credentialChanges?.prepareCredentialChange()
        return try await CodexCredentialChangeHandle.recording(credentialChange, in: credentialChanges) {
            try await CodexLiveLogin.replace(with: credential, of: profile, home: codexHome, vault: codexVault, live: live) {
                try Self.liveLogin(ifStill: profile, at: livePath, configurationStore: configurationStore)
            } == .wrote
        }
    }

    /// `liveLogin(ifStill:)`, but a live login that names another enrolled account (`accessTokenNames`) is first
    /// saved under that account (it may be a sign-in Burn has no copy of), and is never replaced.
    private func isLive(_ profile: CodexProfile, at livePath: URL, configurationStore: ConfigurationStore) async throws -> Bool {
        if let live = try? Data(contentsOf: livePath),
           let owner = try configurationStore.load().codexProfiles.first(where: {
               $0.accountID != profile.accountID && CodexIdentity.accessTokenNames($0, credential: live)
           }) {
            // Never over a newer copy: a reauth of that account may have stopped before its live write.
            if try await codexVault.saveLiveLogin(accountID: owner.accountID, login: live) == .unclear {
                Self.logger.notice("Kept another Codex account's saved login: the live one could not be ordered against it")
            }
            return false
        }
        if case .ours = try Self.liveLogin(ifStill: profile, at: livePath, configurationStore: configurationStore) { return true }
        return false
    }

    /// The live file to replace when the live login at `livePath` is strictly `profile`'s (`CodexIdentity.isLogin`; its
    /// tokens need not be Burn's copy, so a retry after a crash still renews it), or there is no login
    /// to lose (no file, or a signed-out one) and the configuration still names `profile` active. Anything else is
    /// left alone: unreadable, a shape Burn doesn't know, an API key, another account's or another person's.
    private static func liveLogin(ifStill profile: CodexProfile, at livePath: URL,
                                  configurationStore: ConfigurationStore) throws -> CodexLiveLogin.Found {
        let live: Data?
        if FileManager.default.fileExists(atPath: livePath.path) {
            guard let readable = try? Data(contentsOf: livePath),
                  CodexIdentity.refreshTokens(in: readable) != nil else { return .other }
            live = readable
        } else {
            live = nil
        }
        guard let live, !CodexIdentity.isSignedOut(live) else {
            return try configurationStore.load().activeCodexAccountID == profile.accountID ? .ours(live) : .other
        }
        return CodexIdentity.isLogin(live, of: profile) ? .ours(live) : .other
    }

    /// Whether a finished sign-in is `profile`'s own person: one workspace ID is shared by its members, so the
    /// email decides. An entry with no email is whoever its saved login names; with neither known, no one.
    private func isSamePerson(_ signedIn: CodexProfile, as profile: CodexProfile) async throws -> Bool {
        var email = profile.email
        if email.isEmpty {
            email = try await codexVault.load(accountID: profile.accountID).flatMap(CodexIdentity.email(of:)) ?? ""
        }
        return signedIn.accountID == profile.accountID && signedIn.email.caseInsensitiveCompare(email) == .orderedSame
    }

    /// Signs in to a new Codex account in a scratch home and stores the credential in the vault.
    /// The live `auth.json` is never touched: the account is enrolled as standby. `beforeSave` runs
    /// after the browser returns and right before the save; throwing there saves nothing. A workspace has one saved
    /// login, so one `configurationStore` lists for another person throws `workspaceTaken`.
    public func enrollCodex(
        runner: any LoginCommandRunning,
        configurationStore: ConfigurationStore? = nil,
        beforeSave: @Sendable () async throws -> Void = {}
    ) async throws -> CodexProfile {
        let (identity, credential) = try await signInToCodex(runner)
        try await beforeSave()
        if let held = try configurationStore?.load().codexProfiles.first(where: { $0.accountID == identity.accountID }),
           try await !isSamePerson(identity, as: held) {
            throw ProviderAuthenticatorError.workspaceTaken(by: held.email.isEmpty ? held.accountID : held.email)
        }
        try await codexVault.save(accountID: identity.accountID, credential: credential)
        return identity
    }

    /// Runs `codex login` in a fresh 0700 `CODEX_HOME` and returns who signed in and their login. The home is removed at
    /// the end, and sits in the folder the service empties at start, so a login a killed sign-in leaves behind never
    /// outlives the next start.
    private func signInToCodex(_ runner: any LoginCommandRunning) async throws -> (identity: CodexProfile, credential: Data) {
        guard let codexBinary, let codexAPI else { throw ProviderAuthenticatorError.cliUnavailable }
        let scratch = URL(filePath: try ClaudeSignInScratch.make(in: signInDirectory), directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try CodexLoginStore.copySettings(from: codexHome, to: scratch)
        try await runner.run(
            executable: codexBinary,
            arguments: ["login"] + CodexAppServerClient.fileLoginOverride,
            environment: ["CODEX_HOME": scratch.path]
        )
        let identity = try await codexAPI.forcingFileLogin().read(home: scratch).identity
        return (identity, try Data(contentsOf: scratch.appending(path: "auth.json")))
    }
}

public enum ProviderAuthenticatorError: Error, Equatable, Sendable {
    case cliUnavailable
    case loginFailed
    case identityMismatch
    /// Burn already holds this workspace for another person (their email, or its ID when that isn't known).
    /// Nothing was saved.
    case workspaceTaken(by: String)
    case credentialUnavailable
    case timedOut
    /// The person's Codex keeps its login in the Keychain, so a new sign-in can't go live. The
    /// saved copy was renewed.
    case liveLoginNotInFile
    /// Claude refused the code as only part of one.
    case partialCode
}
