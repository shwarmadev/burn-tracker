import BurnCore
import BurnProfile
import Darwin
import Foundation
import os

public enum ClaudeSwitchResult: Sendable {
    case alreadyActive, switched
}

public enum ClaudeSwitchFailureStage: String, Equatable, Sendable {
    case sharedCredentialWrite
    case claudeStateWrite
    case claudeStateVerification
    case journalCleanup
}

public enum ClaudeSwitchError: Error, Equatable, Sendable {
    case busy
    case targetNotEnrolled
    /// The target's sign-in is dead (refresh refused, or its token is rejected). Only a new
    /// sign-in recovers it.
    case targetUnavailable
    /// The target could not be checked right now (network, server error). Says nothing about
    /// its sign-in, so the next poll retries instead of asking for one.
    case targetCheckFailed
    /// The target's login is due for renewal, which must not start while the Mac sleeps (`SleepHold`).
    case macAsleep
    case activeAccountNotEnrolled
    case invalidCredential
    case activationFailed(ClaudeSwitchFailureStage)
    /// A switch stopped half-way and Burn can't tell whose login is live (`ClaudeUnfinishedSwitch`).
    /// The next poll looks again; a sign-in to the active account settles it.
    case recoveryRequired
    /// `.claude.json` could not prove whose login the Keychain holds (unreadable, malformed,
    /// or changed between reads), so nothing was captured. Or the Keychain changed during a
    /// switch: the switch stopped before writing anything live, though it may already have
    /// saved the first read, whose owner was proven, for the outgoing account. The live files are
    /// mid-change, so the next check retries instead of latching the attempt.
    case liveIdentityUnverified
    /// A sign-in was saved, but could not be put live or confirmed. Nothing older is written back.
    case signInNotLive
    /// The target's vault copy holds a token of the whole live login (a mislabelled copy). Refreshing
    /// it would sign Claude Code out, so it is neither refreshed nor
    /// switched in. Like `targetUnavailable`, a new sign-in to the target replaces the copy.
    case targetMayBeLiveLogin

    /// Stable code for the command response and the swap log.
    public var code: String {
        switch self {
        case .busy: "switch_busy"
        case .targetNotEnrolled: "account_not_enrolled"
        case .targetUnavailable: "reauthentication_required"
        case .targetCheckFailed: "target_check_failed"
        case .macAsleep: "mac_asleep"
        case .activeAccountNotEnrolled: "active_account_not_enrolled"
        case .invalidCredential: "invalid_credential"
        case let .activationFailed(stage): "activation_failed_\(stage.rawValue)"
        case .recoveryRequired: "recovery_required"
        case .liveIdentityUnverified: "live_identity_unverified"
        case .signInNotLive: "sign_in_not_live"
        case .targetMayBeLiveLogin: "target_may_be_live_login"
        }
    }

    /// Only a new sign-in to the target recovers it, so its reauth is offered.
    public var needsTargetSignIn: Bool {
        self == .targetUnavailable || self == .targetMayBeLiveLogin
    }
}

public actor ClaudeSwitchService {
    private let vault: any ClaudeCredentialVault
    private let sharedCredentials: any ClaudeSharedCredentialStoring
    private let state: any ClaudeStateStoring
    private let api: any ClaudeUsageAPI
    private let lockPath: URL
    private let unfinished: ClaudeUnfinishedSwitch
    private let log: ClaudeSwitchLog
    private let host: String
    private let sleepHold: SleepHold
    private let signInLockWait: Duration
    private let uptime: @Sendable () -> ContinuousClock.Instant

    /// `signInLockWait` is how long a finished sign-in waits for a poll or a switch to let go.
    /// `uptime` times a switch, whose log line says when it ended, not when it was asked for.
    public init(
        vault: any ClaudeCredentialVault,
        sharedCredentials: any ClaudeSharedCredentialStoring,
        state: any ClaudeStateStoring,
        api: any ClaudeUsageAPI,
        lockPath: URL,
        journalPath: URL,
        sessionSignal: any ClaudeSessionSignaling,
        log: ClaudeSwitchLog,
        sleepHold: SleepHold,
        host: String = ClaudeSwitchService.localHostName(),
        signInLockWait: Duration = .seconds(120),
        uptime: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.vault = vault
        self.sharedCredentials = sharedCredentials
        self.state = state
        self.api = api
        self.lockPath = lockPath
        unfinished = ClaudeUnfinishedSwitch(
            path: journalPath,
            vault: vault,
            sharedCredentials: sharedCredentials,
            state: state,
            sessionSignal: sessionSignal
        )
        self.log = log
        self.sleepHold = sleepHold
        self.host = host
        self.signInLockWait = signInLockWait
        self.uptime = uptime
    }

    private static let logger = Logger(subsystem: BuildProfile.loggerSubsystem, category: "claude-switch")

    /// `gethostname` is a local call. `ProcessInfo.hostName` resolves DNS and can stall
    /// the app's start when the network is away.
    public static func localHostName() -> String {
        var buffer = [UInt8](repeating: 0, count: Int(MAXHOSTNAMELEN))
        let status = buffer.withUnsafeMutableBufferPointer { raw in
            raw.withMemoryRebound(to: CChar.self) { gethostname($0.baseAddress, $0.count) }
        }
        guard status == 0 else { return "unknown" }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// Swaps the live Claude login, moves running sessions onto it, and logs the attempt. `activationCheck` gets the
    /// target's usage as this switch read it, before anything goes live, or nil when Claude gave none; false stops the
    /// switch with `targetCheckFailed`. `expectedActive`: the live account must still be this one, read under the lock,
    /// or the switch stops unwritten with `liveIdentityUnverified`.
    public func switchAccount(
        to requestedTarget: ClaudeProfile,
        enrolledProfiles: [ClaudeProfile],
        reason: ClaudeSwitchReason,
        now: Date,
        activationCheck: (@Sendable (ClaudeUsageSnapshot?) -> Bool)?,
        expectedActive: String? = nil
    ) async throws -> ClaudeSwitchResult {
        let started = uptime()
        let lock = try await acquireLock()
        // Held through the signal and the log line, so two swaps cannot interleave.
        defer { lock.release() }

        var fromAccountUUID: String?
        let result: ClaudeSwitchResult
        do {
            result = try await performSwitch(
                to: requestedTarget,
                enrolledProfiles: enrolledProfiles,
                now: now,
                activationCheck: activationCheck,
                expectedActive: expectedActive,
                fromAccountUUID: &fromAccountUUID
            )
        } catch {
            record(
                from: fromAccountUUID,
                to: requestedTarget,
                profiles: enrolledProfiles,
                reason: reason,
                outcome: (error as? ClaudeSwitchError)?.code ?? "unexpected_failure",
                sessionsNotified: nil,
                time: now + uptime().since(started)
            )
            throw error
        }
        guard case .switched = result else { return result }
        let tookOver = now + uptime().since(started)
        record(
            from: fromAccountUUID,
            to: requestedTarget,
            profiles: enrolledProfiles,
            reason: reason,
            outcome: "switched",
            sessionsNotified: notifySessions(),
            time: tookOver
        )
        return result
    }

    /// The login already changed. A failed signal is logged rather than undoing it.
    private func notifySessions() -> Bool {
        do {
            try unfinished.notify()
            return true
        } catch {
            Self.logger.error("Running Claude sessions were not told about the new login: \(error)")
            return false
        }
    }

    private func record(
        from fromAccountUUID: String?,
        to target: ClaudeProfile,
        profiles: [ClaudeProfile],
        reason: ClaudeSwitchReason,
        outcome: String,
        sessionsNotified: Bool?,
        time: Date
    ) {
        let from = fromAccountUUID.flatMap { uuid in
            profiles.first { $0.accountUUID.caseInsensitiveCompare(uuid) == .orderedSame }
        }
        // Logging must never fail a swap; the log is a record, not part of the transaction.
        do {
            try log.append(ClaudeSwitchLogEntry(
                time: time,
                host: host,
                fromAccountUUID: fromAccountUUID,
                fromEmail: from?.email,
                toAccountUUID: target.accountUUID,
                toEmail: target.email,
                reason: reason.rawValue,
                outcome: outcome,
                sessionsNotified: sessionsNotified
            ))
        } catch {
            Self.logger.error("Claude swap log write failed: \(error)")
        }
    }

    private func performSwitch(
        to requestedTarget: ClaudeProfile,
        enrolledProfiles: [ClaudeProfile],
        now: Date,
        activationCheck: (@Sendable (ClaudeUsageSnapshot?) -> Bool)?,
        expectedActive: String?,
        fromAccountUUID: inout String?
    ) async throws -> ClaudeSwitchResult {
        try await unfinished.resolve(enrolledProfiles: enrolledProfiles)
        guard let target = enrolledProfiles.first(where: {
            $0.accountUUID.caseInsensitiveCompare(requestedTarget.accountUUID) == .orderedSame
        }) else {
            throw ClaudeSwitchError.targetNotEnrolled
        }

        let originalState: Data
        let originalShared: Data
        do {
            originalState = try await state.read()
            let activeUUID = try ClaudeCredentialDocuments.activeAccountUUID(in: originalState)
            fromAccountUUID = activeUUID
            // `requireStillLive` below keeps it this account up to the live write.
            if let expectedActive, activeUUID.caseInsensitiveCompare(expectedActive) != .orderedSame {
                throw ClaudeSwitchError.liveIdentityUnverified
            }
            if activeUUID.caseInsensitiveCompare(target.accountUUID) == .orderedSame {
                return .alreadyActive
            }
            guard enrolledProfiles.contains(where: {
                $0.accountUUID.caseInsensitiveCompare(activeUUID) == .orderedSame
            }) else {
                throw ClaudeSwitchError.activeAccountNotEnrolled
            }
            originalShared = try await sharedCredentials.read()
        } catch {
            throw (error as? ClaudeSwitchError) ?? ClaudeSwitchError.invalidCredential
        }

        guard let rawTarget = try await vault.load(accountUUID: target.accountUUID) else {
            throw ClaudeSwitchError.targetUnavailable
        }
        // Before the refresh and the usage call below: refreshing a mislabelled copy that holds the live login would
        // sign Claude Code out. A copy that does not parse is judged below.
        if let copy = try? ClaudeCredentialDocuments.profileOAuth(in: rawTarget),
           ClaudeCredentialDocuments.mayBeLiveLogin(copy, live: originalShared) {
            // A live login that is not whole (no token, or one without the other) is fixed by the
            // active account's sign-in: a reauth of the target could not capture it first.
            throw (try? ClaudeCredentialDocuments.sharedOAuth(in: originalShared)) == nil
                ? ClaudeSwitchError.invalidCredential
                : ClaudeSwitchError.targetMayBeLiveLogin
        }
        // Before the refresh too: a live login that is, or may be, another account's stops the switch with nothing changed.
        let outgoing: Login
        do {
            outgoing = try ClaudeCredentialDocuments.profileFromActive(
                shared: originalShared,
                state: originalState,
                profiles: enrolledProfiles
            )
        } catch {
            throw (error as? ClaudeSwitchError) ?? ClaudeSwitchError.invalidCredential
        }
        guard await vault.owner(
            ofLive: ClaudeCredentialDocuments.liveTokens(in: originalShared), named: outgoing.accountUUID,
            among: enrolledProfiles.map(\.accountUUID)
        ) == .named else {
            throw ClaudeSwitchError.liveIdentityUnverified
        }
        let targetData: Data
        let targetOAuth: ClaudeOAuthCredential
        var checkedAnswer: ClaudeUsageSnapshot?
        do {
            var credential = try ClaudeCredentialDocuments.profileOAuth(in: rawTarget)
            var preparedTarget = rawTarget
            if credential.expiresSoon(at: now) {
                (credential, preparedTarget) = try await sleepHold.whileAwake {
                    try await vault.checkSave(accountUUID: target.accountUUID)
                    let renewed = try await api.refresh(credential, now: now)
                    let document = try ClaudeCredentialDocuments.replacingProfileOAuth(in: rawTarget, with: renewed)
                    // By design: the refresh rotated the target's tokens, so this is its only valid
                    // copy and must be kept even if the switch stops below. A sign-in saved meanwhile wins,
                    // and the next try switches to it.
                    guard try await vault.replace(rawTarget, with: document, accountUUID: target.accountUUID) else {
                        throw ClaudeSwitchError.targetCheckFailed
                    }
                    return (renewed, document)
                }
            }
            var answer: ClaudeUsageSnapshot?
            do {
                answer = try await api.usage(accessToken: credential.accessToken, resetCredits: false)
            } catch ProviderAPIError.httpStatus(429) {
                // Rate limiting answers only once the token is accepted, so the sign-in is live.
                // Refusing here left a Mac stuck on a blocked account for hours.
            }
            checkedAnswer = answer
            if let activationCheck, !activationCheck(answer) {
                // Nothing is live yet.
                throw ClaudeSwitchError.targetCheckFailed
            }
            targetData = preparedTarget
            targetOAuth = credential
        } catch let error as CredentialVaultError {
            throw error == .invalidAccountID
                ? ClaudeSwitchError.targetNotEnrolled
                : ClaudeSwitchError.invalidCredential
        } catch ClaudeSwitchError.invalidCredential {
            // A vault copy with no usable token needs a new sign-in like a dead one.
            throw ClaudeSwitchError.targetUnavailable
        } catch ProviderAPIError.invalidGrant {
            throw ClaudeSwitchError.targetUnavailable
        } catch ProviderAPIError.httpStatus(401) {
            throw ClaudeSwitchError.targetUnavailable
        } catch is MacAsleep {
            throw ClaudeSwitchError.macAsleep
        } catch {
            throw ClaudeSwitchError.targetCheckFailed
        }

        let updatedShared: Data
        do {
            // `originalState` was read before the Keychain; this read comes after it and after
            // every await, right before the outgoing save and the Keychain overwrite. A sign-in
            // that landed while the target was checked is refused, not saved or replaced.
            try await ClaudeCredentialDocuments.requireStillLive(outgoing.accountUUID, state: state)
            // A newer sign-in that could not go live is kept: the old live login must not
            // replace it. A copy that can't be loaded is saved over.
            let saved = try? await vault.load(accountUUID: outgoing.accountUUID)
            if !ClaudeCredentialDocuments.isNewerSignIn(saved, than: outgoing.data) {
                try await vault.save(outgoing.data, accountUUID: outgoing.accountUUID)
            }
            // Read again after every await and the save, the Keychain must still hold the login just saved, or the
            // switch stops before writing anything live. Claude Code may have rotated the account's tokens since the
            // first read (the old refresh token is then usually spent), or a sign-in may have written another
            // account's tokens before `.claude.json`. Neither is saved: a read this late has no `.claude.json` read
            // after it to prove its owner. `checkRead`, so a Keychain hiccup here is retried (unverified) and does
            // not pause the store.
            guard (try? await sharedCredentials.checkRead()) == originalShared else {
                throw ClaudeSwitchError.liveIdentityUnverified
            }
            updatedShared = try ClaudeCredentialDocuments.replacingSharedOAuth(
                in: originalShared,
                with: targetData
            )
            guard try ClaudeCredentialDocuments.profileOAuth(in: targetData) == targetOAuth else {
                throw ClaudeSwitchError.invalidCredential
            }
            // The activation check again, as the last step before the first live write with no
            // await in between, so a `deny` given while this switch ran still
            // stops it. A "no" in the few milliseconds left before the write is accepted.
            if let activationCheck, !activationCheck(checkedAnswer) {
                throw ClaudeSwitchError.targetCheckFailed
            }
            try unfinished.begin()
        } catch {
            throw (error as? ClaudeSwitchError) ?? ClaudeSwitchError.invalidCredential
        }

        try await activateOrRollBack(
            from: outgoing, to: (target.accountUUID, targetData), shared: updatedShared, targetOAuth: targetOAuth)
        return .switched
    }

    /// An account and its saved login.
    private typealias Login = (accountUUID: String, data: Data)

    /// With the marker in place: writes `target`'s login, reads it back, verifies it and clears the
    /// marker. A switch that fails is rolled back. When that can't be done, or the Keychain can't
    /// show the new login, the marker stays (`recoveryRequired`).
    private func activateOrRollBack(
        from outgoing: Login,
        to target: Login,
        shared: Data,
        targetOAuth: ClaudeOAuthCredential
    ) async throws {
        do {
            do {
                try await sharedCredentials.write(shared)
            } catch {
                throw ClaudeSwitchError.activationFailed(.sharedCredentialWrite)
            }
            do {
                try await state.setIdentity(from: target.data, over: outgoing.accountUUID)
            } catch {
                throw ClaudeSwitchError.activationFailed(.claudeStateWrite)
            }
            try await requireLive(targetOAuth, of: target.accountUUID)
            do {
                try unfinished.clear()
            } catch {
                throw ClaudeSwitchError.activationFailed(.journalCleanup)
            }
        } catch let activationError as ClaudeSwitchError where activationError != .recoveryRequired {
            do {
                try await rollBack(target, to: outgoing)
            } catch {
                throw ClaudeSwitchError.recoveryRequired
            }
            throw activationError
        }
    }

    /// Undoes only what is still Burn's own write. Both stores are read first: when either holds neither `target`
    /// nor `outgoing`, someone signed in or Claude Code renewed the login meanwhile. That newer login stays, nothing
    /// is written and the marker stays, so the next poll settles it. The login is read last, right before it is
    /// written over: a sign-in to the same account changes nothing in `.claude.json`.
    private func rollBack(_ target: Login, to outgoing: Login) async throws {
        let named = try ClaudeCredentialDocuments.liveAccountUUID(in: try await state.read())?.lowercased()
        let live = try await sharedCredentials.checkRead()
        let tokens = ClaudeCredentialDocuments.liveTokens(in: live)
        let holdsTarget = tokens == ClaudeCredentialDocuments.savedTokens(in: target.data)
        let namesTarget = named == target.accountUUID.lowercased()
        guard
            holdsTarget || tokens == ClaudeCredentialDocuments.savedTokens(in: outgoing.data),
            namesTarget || named == outgoing.accountUUID.lowercased()
        else {
            throw ClaudeSwitchError.recoveryRequired
        }
        if holdsTarget {
            try await sharedCredentials.write(
                ClaudeCredentialDocuments.replacingSharedOAuth(in: live, with: outgoing.data))
        }
        if namesTarget { try await state.setIdentity(from: outgoing.data, over: target.accountUUID) }
        try await requireLive(ClaudeCredentialDocuments.profileOAuth(in: outgoing.data), of: outgoing.accountUUID)
        try unfinished.clear()
    }

    /// Reads both live files back: they must hold `oauth` and name `accountUUID`.
    private func requireLive(_ oauth: ClaudeOAuthCredential, of accountUUID: String) async throws {
        // No answer, or another login than the one just written (Claude Code renewed it, or someone
        // signed in): nothing says what is live, so writing the old login back could end a newer one.
        guard
            let verifiedShared = try? await sharedCredentials.read(),
            (try? ClaudeCredentialDocuments.sharedOAuth(in: verifiedShared))?.accessToken == oauth.accessToken
        else {
            throw ClaudeSwitchError.recoveryRequired
        }
        let verifiedState: Data
        do {
            verifiedState = try await state.read()
        } catch {
            throw ClaudeSwitchError.activationFailed(.claudeStateVerification)
        }
        guard
            (try? ClaudeCredentialDocuments.activeAccountUUID(in: verifiedState))?
                .caseInsensitiveCompare(accountUUID) == .orderedSame
        else {
            throw ClaudeSwitchError.activationFailed(.claudeStateVerification)
        }
    }

    /// Whether Burn can read a usable live login for `accountUUID`: `.claude.json` names that
    /// account, and the Keychain reads, holds an access and a refresh token, and the access
    /// token has not expired. Burn never refreshes the live login, so an expired one is not
    /// usable to it. Whether the server still accepts the token is the poll's call (`.rejected`).
    /// When `.claude.json` names another account (a switch landed), or can't be read, this says
    /// usable, so a reauth is refused rather than run over a login it never judged.
    /// While a switch is unfinished nobody knows whose login is live, so it is not usable: this
    /// account's sign-in is what settles it. A check read, so a failure here never pauses the store.
    public func liveLoginUsable(of accountUUID: String, now: Date) async -> Bool {
        guard (try? await ClaudeCredentialDocuments.requireStillLive(accountUUID, state: state)) != nil else {
            return true
        }
        guard
            !unfinished.exists,
            let live = try? await sharedCredentials.checkRead(),
            let credential = try? ClaudeCredentialDocuments.sharedOAuth(in: live)
        else {
            return false
        }
        return !credential.expiresSoon(at: now, leeway: 0)
    }

    /// Settles a switch that stopped half-way (`ClaudeUnfinishedSwitch.resolve`), under the switch lock. Never waits
    /// for the lock: a switch holding it settles its own. Restores nothing from the marker.
    public func recover(enrolledProfiles: [ClaudeProfile]) async throws {
        let lock = try await acquireLock()
        defer { lock.release() }
        try await unfinished.resolve(enrolledProfiles: enrolledProfiles)
    }

    /// Repeats a notice that failed or that a crash skipped, once the login and the file agree. Never waits for the
    /// switch lock: whoever holds it may not have written the login yet, and tells the sessions itself.
    public func tellSessionsIfPending() {
        guard FileManager.default.fileExists(atPath: unfinished.noticePath.path),
              let lock = try? ApplicationLock.acquire(at: lockPath) else { return }
        defer { lock.release() }
        guard !unfinished.exists else { return }
        _ = notifySessions()
    }

    /// Whether a switch stopped half-way and is still unsettled, for status: the marker is there
    /// and no other process holds the switch lock (one that does is mid-switch, which is fine).
    public func switchUnfinished() -> Bool {
        guard unfinished.exists else { return false }
        do {
            try ApplicationLock.acquire(at: lockPath).release()
        } catch ApplicationLockError.alreadyRunning {
            return false
        } catch {}
        return unfinished.exists
    }

    /// Saves a login made in a scratch folder (ProviderAuthenticator.signInClaude) for
    /// `target`, which it must name (`identityMismatch`, nothing saved). Takes the switch lock only
    /// now, never while the person signs in, and waits for it. The login is saved first, so a
    /// finished sign-in is never lost. Then it goes live when `target` is the account in use, or
    /// when nobody is signed in on this Mac; otherwise nothing live is touched. Returns whether
    /// it went live. When that fails the saved login stays and nothing older is written back
    /// (`signInNotLive`): the login it replaces may be the dead one this sign-in is for. The same
    /// when the lock never comes, or an unfinished switch can't be checked: saved, never live.
    public func saveSignIn(
        _ signIn: ClaudeSignIn,
        of target: ClaudeProfile,
        enrolledProfiles: [ClaudeProfile],
        now: Date = Date()
    ) async throws -> Bool {
        guard signIn.profile.accountUUID.caseInsensitiveCompare(target.accountUUID) == .orderedSame else {
            throw ProviderAuthenticatorError.identityMismatch
        }
        let started = uptime()
        let login = try ClaudeCredentialDocuments.profileFromActive(
            shared: signIn.shared,
            state: signIn.state,
            profiles: [target]
        ).data
        // What this sign-in replaces: it may be the only copy that shows whose login is live. Nil when unreadable.
        let replaced = try? await vault.load(accountUUID: target.accountUUID)
            .map(ClaudeCredentialDocuments.savedTokens) ?? []
        // Saved before waiting for the lock, so a crash while waiting can't lose it. Not with an
        // unfinished switch: the old copy may be the only thing that shows whose login is live,
        // so resolve runs first. The save under the lock below still runs, since a switch in
        // another process may save the login it takes out of use in between. A poll never
        // replaces this save (ClaudeCredentialVault.replace).
        if !unfinished.exists {
            try await vault.save(login, accountUUID: target.accountUUID)
        }
        let lock: ApplicationLock
        do {
            lock = try await acquireLock(waiting: signInLockWait)
        } catch {
            try await saveNotLive(login, of: target, enrolledProfiles: enrolledProfiles, now: now, because: error)
        }
        defer { lock.release() }
        // The person is waiting, so ask the Keychain now even if an earlier failure paused it.
        await sharedCredentials.retryReads()
        do {
            // Before the save, which can replace the one copy that shows whose login is live.
            try await unfinished.resolve(enrolledProfiles: enrolledProfiles)
        } catch ClaudeSwitchError.recoveryRequired {
            // Only a sign-in to the active account settles this, so it carries on: going live
            // below checks `.claude.json` names this account.
        } catch {
            // Nothing live is touched and the marker stays. The next poll settles it, or, when a saved copy was
            // unreadable, the poll after a sign-in to that account (this save).
            try await saveNotLive(login, of: target, enrolledProfiles: enrolledProfiles, now: now, because: error)
        }
        try await vault.save(login, accountUUID: target.accountUUID)
        do {
            guard try await goLive(login, of: target) else {
                if let replaced { await saveMissingLiveCopy(replaced: replaced, enrolledProfiles: enrolledProfiles) }
                return false
            }
        } catch {
            try await saveNotLive(nil, of: target, enrolledProfiles: enrolledProfiles, now: now, because: error)
        }
        let tookOver = now + uptime().since(started)
        record(from: target.accountUUID, to: target, profiles: enrolledProfiles, reason: .signIn,
               outcome: "signed_in", sessionsNotified: notifySessions(), time: tookOver)
        return true
    }

    /// Saves the live login of an account in use that has no saved copy, when it is provably that account's, under the
    /// switch lock the caller holds. Without one, another account's unreadable copy leaves the live login's owner
    /// unknown, which refuses every switch. `replaced` holds the tokens of the copy the sign-in just replaced: a live
    /// login among them may have been that account's. The sign-in is already saved, so a failure here is not its own.
    private func saveMissingLiveCopy(replaced: Set<String>, enrolledProfiles: [ClaudeProfile]) async {
        guard
            !unfinished.exists,
            let live = try? await ClaudeCredentialDocuments.liveCapture(
                shared: sharedCredentials, state: state, profiles: enrolledProfiles),
            replaced.isDisjoint(with: ClaudeCredentialDocuments.savedTokens(in: live.data)),
            case .some(.none) = try? await vault.load(accountUUID: live.accountUUID),
            await vault.owner(ofLive: ClaudeCredentialDocuments.savedTokens(in: live.data), named: live.accountUUID,
                              among: enrolledProfiles.map(\.accountUUID)) == .named
        else { return }
        do { try await vault.save(live.data, accountUUID: live.accountUUID) } catch {
            Self.logger.error("The live Claude login could not be saved: \(error)")
        }
    }

    /// Ends a sign-in that must not go live: saves `login` when given (nil when already saved),
    /// records `signInNotLive` and throws it. Never touches the live login.
    private func saveNotLive(
        _ login: Data?,
        of target: ClaudeProfile,
        enrolledProfiles: [ClaudeProfile],
        now: Date,
        because error: any Error
    ) async throws -> Never {
        if let login { try await vault.save(login, accountUUID: target.accountUUID) }
        Self.logger.error("The new Claude sign-in was saved, but is not live: \(error)")
        record(from: target.accountUUID, to: target, profiles: enrolledProfiles, reason: .signIn,
               outcome: ClaudeSwitchError.signInNotLive.code,
               // Only a failed go-live may have changed the live login, so only then are sessions told.
               sessionsNotified: login == nil ? notifySessions() : nil, time: now)
        throw ClaudeSwitchError.signInNotLive
    }

    /// Puts a saved sign-in live and answers true, or false with nothing touched when it is not
    /// this Mac's login: `.claude.json` names another account, or names none while the Keychain
    /// holds somebody's token. A Keychain item that is missing or empty has nothing to keep; one
    /// that can't be read or parsed is left alone, since it may hold more than a login.
    private func goLive(_ login: Data, of target: ClaudeProfile) async throws -> Bool {
        let currentState: Data
        do {
            currentState = try await state.read()
        } catch CocoaError.fileReadNoSuchFile {
            // Claude Code has not run here yet.
            currentState = Data("{}".utf8)
        }
        let named = try ClaudeCredentialDocuments.liveAccountUUID(in: currentState)
        if let named, named.caseInsensitiveCompare(target.accountUUID) != .orderedSame { return false }
        let currentShared: Data
        do {
            currentShared = try await sharedCredentials.checkRead()
        } catch ClaudeSharedCredentialError.notFound, ClaudeSharedCredentialError.invalidCredential {
            currentShared = Data("{}".utf8)
        }
        if named == nil, !ClaudeCredentialDocuments.liveTokens(in: currentShared).isEmpty { return false }
        let updatedShared = try ClaudeCredentialDocuments.replacingSharedOAuth(in: currentShared, with: login)
        // The name first. Stopped before its login is live too, this Mac reads as signed out of
        // that account, which any sign-in fixes, so unlike a switch this needs no marker, only the notice.
        try unfinished.leaveNotice()
        try await state.setIdentity(from: login, over: named)
        try await sharedCredentials.write(updatedShared)
        try await requireLive(ClaudeCredentialDocuments.profileOAuth(in: login), of: target.accountUUID)
        try unfinished.clear()
        return true
    }

    /// Takes the switch lock, trying again for up to `waiting` while a poll or a switch holds it.
    private func acquireLock(waiting: Duration = .zero) async throws -> ApplicationLock {
        let deadline = ContinuousClock.now + waiting
        while true {
            do {
                return try ApplicationLock.acquire(at: lockPath)
            } catch ApplicationLockError.alreadyRunning {
                guard ContinuousClock.now < deadline else { throw ClaudeSwitchError.busy }
            } catch {
                throw ClaudeSwitchError.activationFailed(.claudeStateWrite)
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }
}

private extension ContinuousClock.Instant {
    func since(_ start: Self) -> TimeInterval { (self - start) / .seconds(1) }
}
