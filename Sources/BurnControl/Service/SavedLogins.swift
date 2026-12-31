import BurnAccounts
import Foundation

/// What the person's commands do to the saved logins. The service runs one command at a time, and holds its own
/// passes off the tool while one works.
struct SavedLogins: Sendable {
    let configuration: ConfigurationStore
    let claudeVault: FileClaudeCredentialVault
    let claude: ClaudeSwitchService
    let authenticator: ProviderAuthenticator
    let removal: ControlAccountRemoval
    let existing: ControlExistingLogins
    /// The command lines this service started with, by tool.
    let tools: [String: String]
    let switches: CodexSwitchClock
    let blockNotes: ClaudeBlockNotesFile, switchLog: ClaudeSwitchLog
    private let home: URL, codexHome: URL, processes: (any CodexProcessReading)?
    /// `claude auth login`'s stand-in for tests; nil runs the real one.
    private let claudeSignIn: (@Sendable (String?) async throws -> ClaudeSignIn)?

    init(app: AppPaths, credentials: any ClaudeSharedCredentialStoring, claudeAPI: any ClaudeUsageAPI,
         codexVault: CodexCredentialVault, codexAPI: (any CodexAccountAPI)? = nil, tools: [String: URL] = [:],
         credentialChanges: (any CodexCredentialChangeRecording)? = nil,
         processes: (any CodexProcessReading)? = nil, sleepHold: SleepHold, now: @escaping @Sendable () -> Date = Date.init,
         claudeSignIn: (@Sendable (String?) async throws -> ClaudeSignIn)? = nil) {
        let state = FileClaudeStateStore(path: app.claudeState)
        configuration = ConfigurationStore(path: app.configuration)
        claudeVault = FileClaudeCredentialVault(directory: app.claudeCredentials)
        switchLog = ClaudeSwitchLog(path: app.claudeSwitchLog)
        blockNotes = ClaudeBlockNotesFile(path: app.claudeBlockNotes)
        claude = ClaudeSwitchService(
            vault: claudeVault, sharedCredentials: credentials, state: state, api: claudeAPI,
            lockPath: app.claudeSwitchLock, journalPath: app.claudeSwitchJournal,
            sessionSignal: ClaudeCredentialsFileSignal(configDirectory: app.claudeConfig),
            log: switchLog, sleepHold: sleepHold)
        switches = CodexSwitchClock(now: now)
        authenticator = ProviderAuthenticator(
            codexBinary: tools["codex"], codexAPI: codexAPI, codexVault: codexVault,
            codexHome: app.codexHome, credentialChanges: switches.recorder(wrapping: credentialChanges),
            claudeBinary: tools["claude"], signInDirectory: app.signInScratch)
        removal = ControlAccountRemoval(
            configurationStore: configuration, claudeVault: claudeVault, codexVault: codexVault,
            lockPath: app.claudeSwitchLock, marker: app.support.appending(path: "removing-account.json"),
            codexHome: app.codexHome, resetJournal: app.support.appending(path: ResetJournal.file), blockNotes: blockNotes)
        existing = ControlExistingLogins(
            configurationStore: configuration, claudeState: state, claudeShared: credentials, codexHome: app.codexHome,
            claudeVault: claudeVault, codexVault: codexVault, lockPath: app.claudeSwitchLock,
            claudeSwitchJournal: app.claudeSwitchJournal)
        self.tools = tools.mapValues(\.path)
        (home, codexHome, self.processes, self.claudeSignIn) = (app.home, app.codexHome, processes, claudeSignIn)
    }

    // MARK: Signing in

    func signInClaude(email: String?, runner: any LoginCommandRunning) async throws -> ClaudeSignIn {
        if let claudeSignIn { return try await claudeSignIn(email) }
        return try await authenticator.signInClaude(email: email, runner: runner)
    }

    /// Saves a finished Claude sign-in; true when it is live now. `expected` is the account a reauth asked for.
    func save(_ signIn: ClaudeSignIn, expected: String?, enrolled: [ClaudeProfile], now: Date) async throws -> Bool {
        func same(_ one: String, _ two: String) -> Bool { one.caseInsensitiveCompare(two) == .orderedSame }
        let known = enrolled.first { same($0.accountUUID, signIn.profile.accountUUID) }
        if let expected {
            guard same(signIn.profile.accountUUID, expected) else { throw ProviderAuthenticatorError.identityMismatch }
            guard known != nil else { throw AccountError.accountNotEnrolled }
        }
        let target = known ?? signIn.profile
        func enrol() throws { if known == nil { try configuration.update(.init(enrollClaudeProfile: target)) } }
        // Saved before a new account is enrolled, so an enrolled account always has a login. A crash in between leaves a
        // first account live but not listed: switches then refuse, saying to add it again.
        do {
            let live = try await claude.saveSignIn(
                signIn, of: target, enrolledProfiles: enrolled + (known == nil ? [target] : []), now: now)
            try enrol()
            return live
        } catch let error as ClaudeSwitchError where error == .signInNotLive {
            // Saved, only not live.
            try enrol()
            throw error
        }
    }

    /// When the account's saved Claude login ends; nil when unknown.
    func signInEnds(_ accountUUID: String) async -> Date? {
        guard let login = try? await claudeVault.load(accountUUID: accountUUID) else { return nil }
        return ClaudeCredentialDocuments.signInEnd(of: login)
    }

    // MARK: What status.json says about this Mac

    /// `restarts`: hosts whose Codex servers the extension restarts itself.
    func look(after last: HostStatus, restarts: Set<Int32>, now: Date) async -> HostStatus {
        var host = last
        (host.found, host.codexKeychain) = (await existing.found(), existing.codexKeychain)
        // Apps still running Codex on the login from before the last switch. Once none do, none can come back.
        guard let processes, let switched = switches.lastSwitch, now.timeIntervalSince(switched) < 86_400 else {
            host.reopen = CodexReopenApps()
            return host
        }
        if host.scanned != switched || !host.reopen.isEmpty {
            host.reopen = CodexReopen.apps(reader: processes, switchedAt: switched, uid: getuid(), codexHome: codexHome,
                                           home: home, skipParents: restarts)
            host.scanned = switched
        }
        return host
    }
}

struct HostStatus: Sendable {
    /// Logins the live apps hold that Burn does not have yet.
    var found: [FoundLogin]?
    /// Why Codex's can't be among them (`ControlExistingLogins.codexKeychain`).
    var codexKeychain: String?
    var reopen = CodexReopenApps()
    /// The Codex switch `reopen` was last looked up for.
    var scanned: Date?
}
