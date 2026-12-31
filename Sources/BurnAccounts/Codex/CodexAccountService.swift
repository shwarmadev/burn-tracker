import BurnCore
import BurnProfile
import CryptoKit
import Darwin
import Foundation
import os

public struct CodexReadResult: Equatable, Sendable {
    public let identity: CodexProfile
    public let usage: CodexUsageSnapshot
}

public protocol CodexAccountAPI: Sendable {
    func read(home: URL) async throws -> CodexReadResult
    func consume(home: URL, requestID: String,
                 choose: @escaping @Sendable (CodexUsageSnapshot, Data) throws -> String?) async throws
        -> CodexResetCreditOutcome
    /// The same API for Burn's scratch homes only: every Codex process it starts is forced to
    /// the file login, so Codex uses the scratch `auth.json` even if config.toml says `keyring`
    /// or `auto`, and never reads or writes the person's Codex Keychain item. Never use it on
    /// the live home, which must run as ordinary Codex.
    func forcingFileLogin() -> any CodexAccountAPI
}

public actor CodexAccountService: CodexAccountServicing {
    private let vault: CodexCredentialVault
    /// For the live home: the active poll.
    private let api: any CodexAccountAPI
    /// For scratch homes: standby polls, switch target checks and resets (`forcingFileLogin`).
    private let scratchAPI: any CodexAccountAPI
    private let configurationStore: ConfigurationStore
    private let baseHome: URL
    nonisolated private var liveAuthPath: URL { baseHome.appending(path: "auth.json") }
    private let cachePath: URL
    private let credentialChanges: (any CodexCredentialChangeRecording)?
    /// Parent of the standby check homes, inside Burn's data folder so a login Codex renewed
    /// there survives a crash (`recoverLeftoverChecks`). Only pass it from the process holding the application lock.
    private let checkHomes: URL
    /// Leftover recovery, started by the first call and awaited by every call after.
    private var recovery: Task<Void, Never>?
    private static let logger = Logger(subsystem: BuildProfile.loggerSubsystem, category: "codex-checks")
    static let checkHomePrefix = "usage-watch-poll-"
    private static let resetHomePrefix = "burn-reset-"
    /// Written in a check home before the login: the account it belongs to, then the digest of
    /// the saved login the check started from.
    static let checkOriginFile = "origin"
    private let sleepHold: SleepHold
    /// Checks reset logins for expiry. Injected so tests are deterministic.
    private let now: @Sendable () -> Date

    public init(
        vault: CodexCredentialVault,
        api: any CodexAccountAPI,
        configurationStore: ConfigurationStore,
        baseHome: URL,
        cachePath: URL,
        credentialChanges: (any CodexCredentialChangeRecording)? = nil,
        checkHomes: URL,
        sleepHold: SleepHold,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.vault = vault
        self.api = api
        self.scratchAPI = api.forcingFileLogin()
        self.configurationStore = configurationStore
        self.baseHome = baseHome
        self.cachePath = cachePath
        self.credentialChanges = credentialChanges
        self.checkHomes = checkHomes
        self.sleepHold = sleepHold
        self.now = now
    }

    /// Runs leftover recovery once, before this service's first check, so it never sees a check
    /// of its own in flight. Every entry point calls it first.
    private func recoverOnce() async {
        if recovery == nil {
            recovery = Task { await self.recoverLeftoverChecks() }
        }
        await recovery?.value
    }

    /// Saves logins a crash left in check homes: Codex may renew a standby login during a check,
    /// voiding the saved one, and the renewal reaches the vault only after the check returns.
    /// A leftover is saved only when its account is known, its access token names that account,
    /// it can still renew (non-empty refresh token, so never a reset copy) and the saved login is
    /// still the one the check started from, so the leftover can only be its renewal. Anything
    /// else is kept on disk, logged without details, and never used.
    private func recoverLeftoverChecks() async {
        guard
            Self.isOwn(checkHomes, S_IFDIR),
            let names = try? FileManager.default.contentsOfDirectory(atPath: checkHomes.path)
        else { return }
        let known = (try? configurationStore.load().codexProfiles) ?? []
        for name in names {
            let home = checkHomes.appending(path: name, directoryHint: .isDirectory), isReset = Self.isHome(name, Self.resetHomePrefix)
            guard isReset || Self.isHome(name, Self.checkHomePrefix), Self.isOwn(home, S_IFDIR) else { continue }
            // A reset's copy is never the only login: it can't renew.
            if !isReset, let kept = await recoverLeftover(home, known: known) {
                Self.logger.notice("Kept a leftover Codex check home: \(kept, privacy: .public)")
            } else {
                try? FileManager.default.removeItem(at: home)
            }
        }
    }

    /// nil when `home` holds nothing worth keeping (saved, identical, or no login at all),
    /// otherwise why it was kept.
    private func recoverLeftover(_ home: URL, known: [CodexProfile]) async -> String? {
        let authPath = home.appending(path: "auth.json")
        // Crashed before the login was written: nothing to lose.
        if Self.isMissing(authPath) { return nil }
        guard
            Self.isOwn(authPath, S_IFREG),
            let login = try? Data(contentsOf: authPath),
            let origin = try? String(contentsOf: home.appending(path: Self.checkOriginFile), encoding: .utf8)
                .split(separator: "\n").map(String.init),
            origin.count == 2, let accountID = origin.first,
            let profile = known.first(where: { $0.accountID == accountID })
        else { return "unreadable or unknown account" }
        guard CodexIdentity.isLogin(login, of: profile) else {
            return "login names another account"
        }
        guard CodexIdentity.refreshToken(login) != nil else { return "login cannot renew" }
        let startedFrom = origin[1]
        do {
            let replaced = try await vault.replace(accountID: accountID) { Self.digest($0) == startedFrom ? login : nil }
            // Read back what was saved, or find the login already saved before the crash.
            let saved = try await vault.load(accountID: accountID).map(CodexIdentity.ownLogin)
            if saved == CodexIdentity.ownLogin(login) { return nil }
            return replaced ? "saved login did not read back" : "saved login changed since the check"
        } catch {
            return "vault read or save failed"
        }
    }

    /// Only the exact names `makeHome` gives.
    private static func isHome(_ name: String, _ prefix: String) -> Bool {
        name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
    }

    private static func digest(_ login: Data) -> String {
        SHA256.hash(data: login).map { String(format: "%02x", $0) }.joined()
    }

    /// True when `url` itself is of `kind` and belongs to this user. Never follows a link, so
    /// recovery cannot read or delete anything outside Burn's own check homes.
    private static func isOwn(_ url: URL, _ kind: mode_t) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == kind && info.st_uid == getuid()
    }

    private static func isMissing(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) != 0 && errno == ENOENT
    }

    public func accounts(
        configuration: BurnConfiguration,
        now: Date
    ) async -> [CodexAccountUsage] {
        await recoverOnce()
        // The live login decides, saved or not: the next poll tries the save again.
        let live = accountLive(configuration), activeID = live ?? configuration.activeCodexAccountID
        do { try saveActive(live) } catch {
            Self.logger.error("The live Codex login names a standby account, but it could not be saved as active: \(error)")
        }
        var cache = UsageCache<CodexUsageSnapshot>.load(file: cachePath)?.accounts ?? [:]
        var changed = false
        var accounts: [CodexAccountUsage] = []
        accounts.reserveCapacity(configuration.codexProfiles.count)
        for profile in configuration.codexProfiles {
            let isActive = profile.accountID == activeID
            do {
                let result = try await isActive ? readActive(profile) : checkStandby(profile, enrolled: configuration.codexProfiles)
                guard result.identity.accountID == profile.accountID else {
                    throw CodexAccountServiceError.identityMismatch
                }
                cache[profile.accountID] = CachedUsage(usage: result.usage, updatedAt: now)
                changed = true
                accounts.append(account(
                    profile: profile,
                    active: isActive,
                    freshness: .fresh,
                    plan: result.identity.plan,
                    usage: result.usage
                ))
            } catch {
                let cached = cache[profile.accountID]
                var usage = account(
                    profile: profile,
                    active: isActive,
                    freshness: cached == nil ? .unavailable : .stale,
                    usage: cached?.usage,
                    issue: Self.issue(for: error)
                )
                usage.readAt = cached?.updatedAt
                // The active account's only skip is an unreadable live file.
                let skip = Self.skip(for: error)
                usage.checkSkipped = isActive && skip != .liveFileUnreadable ? nil : skip
                accounts.append(usage)
            }
        }
        if changed {
            try? saveCache(cache)
        }
        return accounts
    }

    /// Switches the live login to `target`. There is no rollback: nothing live changes until one
    /// atomic write at the end, so a failure before it has nothing to undo.
    ///
    /// 0. The live login must still be the active account the switch was decided for: when it has moved to
    ///    another enrolled account, that one is recorded as active (and its login saved) and the switch
    ///    stops with `liveLoginChanged`; the next poll decides again.
    /// 1. The outgoing live login is secured: saved under the active account only when it is that
    ///    account's (`CodexIdentity.isLogin`). Any other login, an API key, or any login with no active
    ///    account, is one Burn never saved (`liveLoginNotSaved`). A signed-out file has none to
    ///    secure. This runs first so a vault that can't be written stops the switch before Codex can
    ///    rotate the target's login.
    /// 2. The target's stored login is checked in a private temporary CODEX_HOME (the standby poll
    ///    path, `checkStandby`). Codex must report the target, and a login it rotated there is
    ///    saved back. The live file is never read or written by Codex here.
    /// 3. The live auth.json is replaced only if it still holds exactly the bytes secured in 1
    ///    (`liveLoginChanged` otherwise), so a sign-in outside Burn meanwhile stays live.
    ///
    /// The active account is saved after the live write, so a crash between the two leaves the
    /// target live under the old active ID. `accountLive` sees that, and it is saved first.
    ///
    /// `beforeLiveWrite`: asked as the last step before the live
    /// auth.json is written, with no await in between; false stops the switch with nothing live
    /// changed (`switchingDenied`).
    public func switchCodex(
        to target: CodexProfile,
        configuration: BurnConfiguration,
        beforeLiveWrite: (@Sendable () -> Bool)?
    ) async throws {
        await recoverOnce()
        // Writing auth.json would not change the account Codex runs as.
        guard CodexLoginStore.usesFile(home: baseHome) else { throw CodexAccountServiceError.liveLoginNotInFile }
        let live = accountLive(configuration), activeID = live ?? configuration.activeCodexAccountID
        // Stops the switch when it can't be saved: what is live and what Burn has as active would stay apart.
        try saveActive(live)
        let secured = try Self.readIfPresent(liveAuthPath)
        // Already in use, unless Codex was signed out since: then the switch signs it back in.
        guard target.accountID != activeID || secured.map(CodexIdentity.isSignedOut) ?? true else { return }
        let active = configuration.codexProfiles.first { $0.accountID == activeID }
        // With no active account yet there was no live account to decide for; the first switch goes on.
        guard configuration.activeCodexAccountID == nil || activeID == configuration.activeCodexAccountID else {
            if let active, let live = liveLogin(), CodexIdentity.isLogin(live, of: active) {
                _ = try await vault.saveLiveLogin(accountID: active.accountID, login: live)
            }
            throw CodexAccountServiceError.liveLoginChanged
        }
        if let secured, !CodexIdentity.isSignedOut(secured) {
            guard CodexIdentity.refreshTokens(in: secured) != nil else { throw CodexAccountServiceError.liveLoginUnreadable }
            guard let active, CodexIdentity.isLogin(secured, of: active) else {
                throw CodexAccountServiceError.liveLoginNotSaved
            }
            // Saved, or a newer saved copy kept. Other accounts stay in the live file (`liveDocument`).
            switch try await vault.saveLiveLogin(accountID: active.accountID, login: secured) {
            case .saved, .savedIsNewer: break
            case .unclear: throw CodexAccountServiceError.savedLoginKept
            }
        }
        // The switch drops live's entries of the target and the outgoing account: any newer than their
        // slots are saved first (the target's own first, so its newest token is matched), or the switch
        // stops. Only those: the write keeps every other entry as it is.
        let enrolled = configuration.codexProfiles
        if let secured {
            let targets = CodexIdentity.sessionLogins(secured).filter { CodexIdentity.isLogin($0, of: target) }
            try await vault.adoptNewer(targets, enrolled: enrolled)
            let dropped = CodexIdentity.dropped(try await savedLogin(target), live: secured, accountID: target.accountID, enrolled: enrolled)
            try await vault.adoptNewer(dropped, enrolled: enrolled)
        }
        // The check may renew a token live's entry of the target shares: the renewal is saved in the
        // target's slot and the write drops that entry. If the switch stops after it, the entry is renewed.
        var renewal: (old: Data, new: Data)?
        do {
            try await finishSwitch(to: target, enrolled: enrolled, secured: secured, beforeLiveWrite: beforeLiveWrite) {
                renewal = ($0, $1)
            }
        } catch {
            if let renewal { await renewLiveEntry(target, from: renewal.old, to: renewal.new) }
            throw error
        }
    }

    private func finishSwitch(to target: CodexProfile, enrolled: [CodexProfile], secured: Data?,
                              beforeLiveWrite: (@Sendable () -> Bool)?,
                              renewed: (Data, Data) -> Void) async throws {
        let result = try await checkStandby(target, enrolled: enrolled, renewingLiveEntry: true, renewed: renewed)
        guard result.identity.accountID == target.accountID else {
            throw CodexAccountServiceError.identityMismatch
        }
        // Reloaded, not taken from the check: the vault now holds the newest copy.
        let targetCredential = try await savedLogin(target)
        let credentialChange = try await credentialChanges?.prepareCredentialChange()
        try await CodexCredentialChangeHandle.recording(credentialChange, in: credentialChanges) {
            // No await between the switching check, this read and the write, and Codex's own lock held across both so
            // a Codex refresh can't land in between (`CodexAuthLock`).
            try CodexAuthLock.withLock(home: baseHome) {
                if let beforeLiveWrite, !beforeLiveWrite() {
                    throw CodexAccountServiceError.switchingDenied
                }
                let current = try Self.readIfPresent(liveAuthPath)
                guard current == secured else {
                    throw CodexAccountServiceError.liveLoginChanged
                }
                let document = try CodexIdentity.liveDocument(targetCredential, live: current, accountID: target.accountID, enrolled: enrolled)
                try PrivateAtomicFile.write(document, to: liveAuthPath, ownFolder: false)
            }
            return true
        }
        try configurationStore.update(.init(activeCodexAccountID: target.accountID))
    }

    /// The enrolled account the live auth.json names (`accessTokenNames`): the one Codex runs as. It is not the one saved
    /// as active after a switch that crashed between its live write and saving the active account (Codex may have renewed
    /// that login since), or a sign-in outside Burn. Nil, so the saved one stands, when the live file is missing,
    /// unreadable, Codex doesn't use it (`CodexLoginStore`) or names no enrolled account.
    private func accountLive(_ configuration: BurnConfiguration) -> String? {
        CodexIdentity.account(in: liveLogin(), among: configuration.codexProfiles)?.accountID
    }

    /// Compared with the settings as they are, not as a caller was given them: an automatic switch names the account it
    /// was decided for as the active one.
    private func saveActive(_ accountID: String?) throws {
        guard let accountID, try configurationStore.load().activeCodexAccountID != accountID else { return }
        try configurationStore.update(.init(activeCodexAccountID: accountID))
        Self.logger.notice("The live Codex login names a standby account; saved that account as active")
    }

    /// The saved login a check or switch may use: only when it is `profile`'s
    /// account. Anything else (say, another account's live login saved under this one) is never
    /// sent anywhere and its bytes stay as they are; the account needs a sign-in. So does one whose file can't be read
    /// or holds no login: a sign-in moves it aside and saves the new one.
    private func savedLogin(_ profile: CodexProfile) async throws -> Data {
        let saved: Data?
        do {
            saved = try await vault.load(accountID: profile.accountID)
        } catch where CodexCredentialVault.isDamaged(error) {
            Self.logger.error("A saved Codex login can't be used; it needs a sign-in: \(error)")
            saved = nil
        }
        guard let login = saved else { throw CodexAccountServiceError.credentialUnavailable }
        guard CodexIdentity.isLogin(login, of: profile) else {
            Self.logger.error("A saved Codex login does not name its account; it needs a sign-in")
            throw CodexAccountServiceError.credentialUnavailable
        }
        return login
    }

    public nonisolated func isLoginUnknown(among profiles: [CodexProfile]) -> Bool {
        guard CodexLoginStore.usesFile(home: baseHome) else { return true }
        let live: Data?
        do { live = try Self.readIfPresent(liveAuthPath) } catch { return true }
        guard let live, !CodexIdentity.isSignedOut(live) else { return false }
        return !profiles.contains { CodexIdentity.isLogin(live, of: $0) }
    }

    /// The live auth.json, or nil when it is missing, unreadable or not the login Codex uses.
    private func liveLogin() -> Data? {
        guard CodexLoginStore.usesFile(home: baseHome) else { return nil }
        return try? Self.readIfPresent(liveAuthPath)
    }

    private static func readIfPresent(_ path: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        return try Data(contentsOf: path)
    }

    /// `CreditSender`'s transport: the vaulted login. A failure before the session sent nothing.
    public func consumeCredit(profile: CodexProfile, requestID: String,
                              choose: @escaping @Sendable (CodexUsageSnapshot, Data) throws -> String?) async throws
        -> CodexResetCreditOutcome {
        await recoverOnce()
        var sent = false
        do {
            return try await withSpendOnlyHome(try await creditLogin(profile)) { home in
                sent = true
                return try await scratchAPI.consume(home: home, requestID: requestID, choose: choose)
            }
        } catch {
            if sent || error is ResetNotSent { throw error }
            throw ResetNotSent(reason: error)
        }
    }

    /// The vaulted login a reset spends with. A reset is isolated even for the active account, so a
    /// concurrent switch cannot replace the account under the request.
    private func creditLogin(_ profile: CodexProfile) async throws -> Data {
        guard let data = try await vault.load(accountID: profile.accountID) else {
            throw CodexAccountServiceError.credentialUnavailable
        }
        // The access token and account_id must name this account: a login whose access token is another
        // account's would spend that account's credit, whatever the ID token says.
        guard CodexIdentity.isLogin(data, of: profile) else {
            throw CodexAppServerError.unsupportedAccount
        }
        return data
    }

    /// Runs `body` in a private scratch home seeded with an access-token-only copy of `login`
    /// (`resetOnlyCredential`). Codex cannot rotate a login without a refresh token, so this never
    /// voids or replaces the real login, and the copy is never saved back. An access token that
    /// expires too soon stops here, before anything is sent.
    /// The scratch home is deleted when `body` returns, or at the next start after a crash.
    private func withSpendOnlyHome<T>(_ login: Data, _ body: (URL) async throws -> T) async throws -> T {
        let spendOnly = try Self.resetOnlyCredential(login, now: now())
        let scratch = try makeHome(Self.resetHomePrefix)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try CodexLoginStore.copySettings(from: baseHome, to: scratch)
        try PrivateAtomicFile.write(spendOnly, to: scratch.appending(path: "auth.json"))
        return try await body(scratch)
    }

    /// A reset needs more than this long left on the access token when it is sent. Codex
    /// refreshes a login on its own once it is within 5 minutes of expiry, and the reset copy
    /// has no refresh token, so a shorter margin would let Codex try an OAuth exchange instead
    /// of the reset. 10 minutes keeps the whole request clear of that window.
    public static let resetTokenMargin: TimeInterval = 10 * 60

    /// `credential` alone, without `other_sessions`, its refresh token blanked, so it can spend but nothing in it can
    /// rotate. The key is kept as `""` because Codex requires it in auth.json. Throws `accessTokenExpiresSoon`
    /// unless the access token is readable and valid for `margin` more. Public, with a margin, for an
    /// extension that checks a login with a copy that must never rotate it.
    public static func resetOnlyCredential(
        _ credential: Data, now: Date, margin: TimeInterval = resetTokenMargin
    ) throws -> Data {
        guard let expiry = CodexRefreshPolicy.accessTokenExpiry(credential: credential),
              expiry.timeIntervalSince(now) > margin
        else { throw CodexResetError.accessTokenExpiresSoon }
        guard
            var document = try? JSONSerialization.jsonObject(with: credential) as? [String: Any],
            var tokens = document["tokens"] as? [String: Any]
        else {
            throw CodexAccountServiceError.credentialUnavailable
        }
        tokens["refresh_token"] = ""
        document["tokens"] = tokens
        document["other_sessions"] = nil
        return try JSONSerialization.data(withJSONObject: document)
    }

    /// Reads `profile`, the active account, in the live home, then saves the (possibly rotated) live auth.json to the
    /// vault. A crash before the save leaves the renewed login in the live auth.json, which the next poll saves, and a
    /// switch secures it before anything else. Nothing here ever shows a Keychain prompt.
    private func readActive(_ profile: CodexProfile) async throws -> CodexReadResult {
        // Codex names the person it runs as, never the workspace: only its login file proves the
        // account, so what it answers on a Keychain login is no account's.
        guard CodexLoginStore.usesFile(home: baseHome) else { throw CodexAccountServiceError.liveLoginNotInFile }
        // Missing or empty: Codex is signed out (a sign-in fixes it). An API key is another login.
        // Unreadable or an unknown shape: `liveLoginUnreadable` (a sign-in in Burn doesn't).
        let live: Data?
        do { live = try Self.readIfPresent(liveAuthPath) } catch {
            throw CodexAccountServiceError.liveLoginUnreadable
        }
        guard let live else { throw CodexAppServerError.signedOut }
        guard let root = (try? JSONSerialization.jsonObject(with: live)) as? [String: Any] else {
            throw CodexAccountServiceError.liveLoginUnreadable
        }
        guard !CodexIdentity.isSignedOut(live) else { throw CodexAppServerError.signedOut }
        guard let tokens = root["tokens"], !(tokens is NSNull) else { throw CodexAccountServiceError.identityMismatch }
        guard CodexIdentity.refreshTokens(in: live) != nil else { throw CodexAccountServiceError.liveLoginUnreadable }
        // Codex sends exactly this file: it must be this account's.
        guard CodexIdentity.isLogin(live, of: profile) else { throw CodexAccountServiceError.identityMismatch }
        do {
            return try await sleepHold.whileAwake { try await renewingActive(profile) }
        } catch let asleep as MacAsleep {
            return try await readOnly(live, orThrow: asleep)
        }
    }

    /// Codex can renew any login it is given, due or not (it does when the server refuses the access token). So a
    /// sleeping Mac's check gets a copy that can't renew. `orThrow`: when the copy is too close to its end to spend.
    private func readOnly(_ login: Data, orThrow tooOld: any Error) async throws -> CodexReadResult {
        do {
            return try await withSpendOnlyHome(login) { try await scratchAPI.read(home: $0) }
        } catch CodexResetError.accessTokenExpiresSoon {
            throw tooOld
        }
    }

    private func renewingActive(_ profile: CodexProfile) async throws -> CodexReadResult {
        let result = try await api.read(home: baseHome)
        // The setting can change while Codex answers.
        guard CodexLoginStore.usesFile(home: baseHome) else { throw CodexAccountServiceError.liveLoginNotInFile }
        let credential = try Data(contentsOf: liveAuthPath)
        // The file can change after Codex answered (a sign-in outside Burn).
        guard CodexIdentity.isLogin(credential, of: profile) else {
            throw CodexAccountServiceError.identityMismatch
        }
        // A newer saved copy holds everything the live one does (a reauth that stopped before
        // its live write); one Burn can't order is kept and the poll fails.
        guard try await vault.saveLiveLogin(accountID: profile.accountID, login: credential) != .unclear else {
            throw CodexAccountServiceError.savedLoginKept
        }
        return result
    }

    /// Reads `profile`, a standby, in a scratch check home seeded from the vault, then saves the (possibly rotated)
    /// auth.json back to it. The check home sits in `checkHomes` with the account beside the login, so a crash before
    /// the save is recovered at the next start, and a refused save keeps the home for that recovery. Nothing here ever
    /// shows a Keychain prompt.
    ///
    /// A login whose refresh token live's `other_sessions` also holds is checked with a copy that can't renew
    /// (`readOnly`) and nothing is saved back, unless `renewingLiveEntry` (a switch, which drops that
    /// entry). `renewed` hears of every renewal, old login first.
    private func checkStandby(_ profile: CodexProfile, enrolled: [CodexProfile], renewingLiveEntry: Bool = false,
                              renewed: (Data, Data) -> Void = { _, _ in }) async throws -> CodexReadResult {
        // A newer login of this account Codex keeps in `other_sessions` is saved first, so the check
        // never renews a voided copy. Only this account's: other entries are none of this check's business.
        if let live = liveLogin() {
            try? await vault.adoptNewer(CodexIdentity.sessionLogins(live).filter { CodexIdentity.isLogin($0, of: profile) },
                                        enrolled: [profile])
        }
        let credential = try await savedLogin(profile)
        do {
            return try await sleepHold.whileAwake {
                try await renewingStandby(credential, of: profile, enrolled: enrolled, renewingLiveEntry: renewingLiveEntry, renewed: renewed)
            }
        } catch let asleep as MacAsleep {
            _ = try await refuseSharedLogin(credential, of: profile, enrolled: enrolled)
            return try await readOnly(credential, orThrow: asleep)
        }
    }

    private func renewingStandby(_ credential: Data, of profile: CodexProfile, enrolled: [CodexProfile], renewingLiveEntry: Bool,
                       renewed: (Data, Data) -> Void) async throws -> CodexReadResult {
        // From this live read to Codex's launch there is no await.
        if try await refuseSharedLogin(credential, of: profile, enrolled: enrolled), !renewingLiveEntry {
            // Too close to expiry to spend without renewing: skipped like any shared login.
            return try await readOnly(credential, orThrow: CodexAccountServiceError.standbyLoginIsLive)
        }
        let scratch = try makeHome(Self.checkHomePrefix)
        var keepScratch = false
        defer { if !keepScratch { try? FileManager.default.removeItem(at: scratch) } }
        try PrivateAtomicFile.write(Data("\(profile.accountID)\n\(Self.digest(credential))".utf8),
                                    to: scratch.appending(path: Self.checkOriginFile))
        try CodexLoginStore.copySettings(from: baseHome, to: scratch)
        let authPath = scratch.appending(path: "auth.json")
        try PrivateAtomicFile.write(credential, to: authPath)
        let outcome: Result<CodexReadResult, any Error>
        do {
            outcome = .success(try await scratchAPI.read(home: scratch))
        } catch {
            outcome = .failure(error)
        }
        // Codex can rotate the login and then fail (say, a timeout on the usage read). Rotation
        // voids the old refresh token, so the scratch copy is the only working one: keep it.
        let left: Data
        do {
            left = try Data(contentsOf: authPath)
        } catch {
            // Unreadable, not gone: it may be the only working login, so leave it for recovery.
            keepScratch = !Self.isMissing(authPath)
            _ = try outcome.get()
            throw error
        }
        let rotated = left != credential
        if rotated {
            renewed(credential, left)
            await renewLive(profile, from: credential, to: left)
        }
        var saveError: (any Error)?
        let succeeded = if case .success = outcome { true } else { false }
        if rotated || succeeded {
            do {
                // Only over the login this check started from: a sign-in saved while it ran is newer
                // than anything Codex renewed here, so that saved login is kept.
                let replaced = try await vault.replace(accountID: profile.accountID) { [credential] saved in
                    Self.standbySave(left, over: saved, startedFrom: credential)
                }
                if !replaced { Self.logger.notice("Kept the saved Codex login over its standby check's copy") }
            } catch {
                saveError = error
                if rotated {
                    keepScratch = true
                    Self.logger.error("Kept a renewed Codex login in its check home: the vault refused it")
                }
            }
        }
        let result = try outcome.get()
        if let saveError { throw saveError }
        return result
    }

    /// Codex may renew the login it checks, which voids every copy of that refresh token. Two accounts can share one
    /// after a workspace switch inside Codex (workspace_switching.rs). So this throws when another enrolled account's
    /// slot or the live login holds it, or the live login is this account's (`standbyLoginIsLive`), and when a slot or
    /// the live file can't be read and so may hold it (`otherLoginUnreadable`, `liveLoginUnreadable`). Each shows the
    /// last reading with its age and a `checkSkipped` reason, never a sign-in.
    ///
    /// True when only a live `other_sessions` entry holds it (Codex's own account picker keeps the accounts it left
    /// there): the caller checks without renewing, or renews and drops that entry (a switch).
    ///
    /// The slot reads finish first; then the live file is read under Codex's own lock, and the caller launches the
    /// check with no await in between. The lock can't be held while the check runs (Codex would stall on it), so a
    /// switch to this account can still happen during it: `renewLive` repairs that afterwards.
    private func refuseSharedLogin(_ credential: Data, of profile: CodexProfile, enrolled: [CodexProfile]) async throws -> Bool {
        for other in enrolled where other.accountID != profile.accountID {
            let saved: Data?
            do {
                saved = try await vault.load(accountID: other.accountID)
            } catch CredentialVaultError.invalidCredential, CredentialVaultError.invalidAccountID {
                continue // It was read and holds no login, or no slot can have that name.
            } catch {
                Self.logger.error("Skipped a standby Codex check: another account's saved login can't be read")
                throw CodexAccountServiceError.otherLoginUnreadable(accountID: other.accountID, damaged: CodexCredentialVault.isDamaged(error))
            }
            if let saved, CodexIdentity.sameRefreshToken(credential, saved) { throw CodexAccountServiceError.standbyLoginIsLive }
        }
        // Codex's Keychain login can't be read; its auth.json, if any, isn't what Codex runs on.
        guard CodexLoginStore.usesFile(home: baseHome) else { return false }
        // A busy lock is `liveLoginBusy`, as for a switch; the check runs on a later poll.
        return try CodexAuthLock.withLock(home: baseHome) {
            let live: Data?
            do { live = try Self.readIfPresent(liveAuthPath) } catch { throw CodexAccountServiceError.liveLoginUnreadable }
            guard let live else { return false }
            guard let tokens = CodexIdentity.refreshTokens(in: live) else { throw CodexAccountServiceError.liveLoginUnreadable }
            // The check renews only the slot's active login; one without a refresh token can't renew.
            let token = CodexIdentity.refreshToken(credential)
            if CodexIdentity.accessTokenNames(profile, credential: live)
                || (token != nil && CodexIdentity.refreshToken(live) == token) {
                throw CodexAccountServiceError.standbyLoginIsLive
            }
            return token.map(tokens.contains) == true
        }
    }

    /// After a standby check renewed `profile`'s login from `old` to `renewed`: when the live file now
    /// holds that account with the old token (Burn or the person switched to it during the check),
    /// the renewed login replaces it under Codex's lock, so the live copy isn't left dead. The live
    /// file's other accounts stay exactly as it has them, never the check's older copies. Only a strict login of `profile` is written; a failure is
    /// logged and leaves the live file as it was.
    private func renewLive(_ profile: CodexProfile, from old: Data, to renewed: Data) async {
        guard CodexLoginStore.usesFile(home: baseHome), CodexIdentity.isLogin(renewed, of: profile) else { return }
        guard let live = liveLogin(), CodexIdentity.isLogin(live, of: profile),
              CodexIdentity.sameRefreshToken(old, live) else { return }
        let credentialChange = try? await credentialChanges?.prepareCredentialChange()
        do {
            let replaced = try await CodexCredentialChangeHandle.recording(credentialChange, in: credentialChanges) {
                let outcome = try await CodexLiveLogin.replace(with: renewed, of: profile, home: baseHome, vault: vault, live: live) {
                    guard let current = try Self.readIfPresent(liveAuthPath), CodexIdentity.isLogin(current, of: profile),
                          CodexIdentity.sameRefreshToken(old, current) else { return .other }
                    return .ours(current)
                }
                if outcome == .keptChanging { Self.logger.error("Left a renewed Codex login out of the live file: it kept changing") }
                return outcome == .wrote
            }
            if replaced { Self.logger.notice("Wrote a standby check's renewed Codex login live: the account went live during the check") }
        } catch {
            Self.logger.error("Could not write a standby check's renewed Codex login live")
        }
    }

    /// After a switch stopped once its check renewed `profile`'s login from `old` to `renewed`: live's
    /// `other_sessions` entry of that account, if it still holds the old token, is now void, so it takes
    /// the renewed login under Codex's lock. Best effort: a failure is logged and changes nothing.
    private func renewLiveEntry(_ profile: CodexProfile, from old: Data, to renewed: Data) async {
        guard CodexLoginStore.usesFile(home: baseHome), CodexIdentity.isLogin(renewed, of: profile) else { return }
        let credentialChange = try? await credentialChanges?.prepareCredentialChange()
        do {
            let replaced = try await CodexCredentialChangeHandle.recording(credentialChange, in: credentialChanges) {
                try CodexAuthLock.withLock(home: baseHome) { () -> Bool in
                    guard let current = try Self.readIfPresent(liveAuthPath),
                          let updated = CodexIdentity.renewingEntry(in: current, accountID: profile.accountID, from: old, to: renewed)
                    else { return false }
                    try PrivateAtomicFile.write(updated, to: liveAuthPath, ownFolder: false)
                    return true
                }
            }
            if replaced { Self.logger.notice("A Codex switch stopped after renewing its target; renewed that account's live entry") }
        } catch {
            Self.logger.error("Could not renew a Codex account's live entry after a stopped switch")
        }
    }

    /// What a standby check saves over `saved`, nil to keep it: `left`, only while `saved` is still the
    /// login the check started from (same tokens). A sign-in saved meanwhile wins.
    static func standbySave(_ left: Data, over saved: Data, startedFrom: Data) -> Data? {
        saved == startedFrom || CodexIdentity.sameLogin(saved, startedFrom) ? left : nil
    }

    /// A fresh 0700 scratch home in `checkHomes`.
    private func makeHome(_ prefix: String) throws -> URL {
        try FileManager.default.createDirectory(at: checkHomes, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard Self.isOwn(checkHomes, S_IFDIR) else { throw CocoaError(.fileWriteNoPermission) }
        let home = checkHomes.appending(path: "\(prefix)\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return home
    }

    private func account(
        profile: CodexProfile,
        active: Bool,
        freshness: UsageFreshness,
        plan: String? = nil,
        usage: CodexUsageSnapshot?,
        issue: CodexUsageIssue? = nil
    ) -> CodexAccountUsage {
        var account = CodexAccountUsage(
            accountID: profile.accountID,
            email: profile.email,
            isActive: active,
            freshness: freshness,
            shortWindow: usage?.shortWindow,
            weekly: usage?.weekly,
            plan: plan ?? profile.plan,
            availableResetCredits: usage?.availableResetCredits,
            resetCreditExpiries: usage?.resetCreditExpiries,
            issue: issue
        )
        account.shortMinutes = usage?.shortMinutes
        account.creditIDs = usage?.creditIDs
        return account
    }

    /// A standby check Burn skipped on purpose (`refuseSharedLogin`), nil for any other failure.
    private static func skip(for error: Error) -> CodexCheckSkip? {
        switch error {
        case CodexAccountServiceError.standbyLoginIsLive, CodexAccountServiceError.otherLoginUnreadable: .sharedLogin
        case CodexAccountServiceError.liveLoginUnreadable: .liveFileUnreadable
        case CodexAccountServiceError.liveLoginBusy: .codexBusy
        default: nil
        }
    }

    private static func issue(for error: Error) -> CodexUsageIssue {
        switch error {
        case CodexAccountServiceError.credentialUnavailable:
            .credentialUnavailable
        case CodexAccountServiceError.identityMismatch:
            .identityMismatch
        case CodexAppServerError.requestFailed:
            .requestFailed
        case CodexAppServerError.timedOut:
            .timedOut
        case CodexAppServerError.signedOut:
            .signedOut
        case CodexAppServerError.unsupportedAccount:
            .unsupportedAccount
        case is DecodingError, is CodexIdentityError:
            .invalidResponse
        default:
            .unknown
        }
    }

    private func saveCache(_ accounts: [String: CachedUsage<CodexUsageSnapshot>]) throws {
        let data = try JSONEncoder().encode(UsageCache(schemaVersion: 1, accounts: accounts))
        try PrivateAtomicFile.write(data, to: cachePath)
    }
}

public enum CodexAccountServiceError: Error, Equatable, Sendable {
    case credentialUnavailable
    case identityMismatch
    /// The live login is one Burn never saved, so a switch did not replace it. Nothing changed.
    case liveLoginNotSaved
    /// The live login changed while a switch ran, so it was not replaced. Nothing changed live.
    case liveLoginChanged
    /// `deny switching` landed while an automatic switch ran. Nothing changed live.
    case switchingDenied
    /// Checking this standby login could void one in use: the live login is this account's, or the live file or another
    /// account holds its token. Nothing ran.
    case standbyLoginIsLive
    /// The saved login of another account, `accountID`, can't be read, so it may hold this standby's refresh token.
    /// Nothing ran. A `damaged` one is replaced by a sign-in; a link in its place or a closed folder is not.
    case otherLoginUnreadable(accountID: String, damaged: Bool)
    /// Codex's live login file can't be read or has a shape Burn doesn't know, so no standby check runs.
    case liveLoginUnreadable
    /// The person's Codex keeps its login in the Keychain (`cli_auth_credentials_store`), so
    /// writing auth.json would not change the account it runs as. Nothing changed.
    case liveLoginNotInFile
    /// Burn could not tell whether the live login is newer than the saved copy, so it kept the
    /// saved copy and changed nothing.
    case savedLoginKept
    /// Codex held its login lock for too long, so the live login was not replaced. Nothing changed.
    case liveLoginBusy
}

public enum CodexResetError: Error, Equatable, Sendable {
    /// The login's access token has expired, expires within the reset margin, or has no
    /// readable expiry. Resets never refresh it, but Burn's next poll does (polls renew Codex
    /// logins days ahead), so the reset can simply be tried again. Nothing was sent.
    case accessTokenExpiresSoon
    /// This service cannot run Codex at all, e.g. the Codex binary is missing. Nothing was sent.
    case codexUnavailable
}
