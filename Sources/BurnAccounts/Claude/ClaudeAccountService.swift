import BurnCore
import Darwin
import Foundation

public actor ClaudeAccountService: ClaudeAccountServicing {
    private let vault: any ClaudeCredentialVault
    private let sharedCredentials: any ClaudeSharedCredentialStoring
    private let api: any ClaudeUsageAPI
    private let sleepHold: SleepHold
    private let statePath: URL
    private let cachePath: URL
    private let lockPath: URL
    private let unfinished: ClaudeUnfinishedSwitch
    /// Test seam: runs just before the poll takes the switch lock, where a peer process
    /// (another copy of Burn switching) can swap the live login.
    private let beforeLock: (@Sendable () async -> Void)?

    public init(
        vault: any ClaudeCredentialVault,
        sharedCredentials: any ClaudeSharedCredentialStoring,
        api: any ClaudeUsageAPI = ClaudeAPIClient(),
        statePath: URL,
        cachePath: URL,
        lockPath: URL,
        journalPath: URL,
        sessionSignal: any ClaudeSessionSignaling,
        sleepHold: SleepHold,
        beforeLock: (@Sendable () async -> Void)? = nil
    ) {
        self.vault = vault
        self.sharedCredentials = sharedCredentials
        self.api = api
        self.sleepHold = sleepHold
        self.statePath = statePath
        self.cachePath = cachePath
        self.lockPath = lockPath
        unfinished = ClaudeUnfinishedSwitch(
            path: journalPath,
            vault: vault,
            sharedCredentials: sharedCredentials,
            state: FileClaudeStateStore(path: statePath),
            sessionSignal: sessionSignal
        )
        self.beforeLock = beforeLock
    }

    public func accounts(
        configuration: BurnConfiguration,
        now: Date
    ) async -> [ClaudeAccountUsage] {
        var cache = loadCache()
        await beforeLock?()
        let lock: ApplicationLock
        do {
            lock = try ApplicationLock.acquire(at: lockPath)
        } catch {
            // A switch owns the live login: cached numbers only, no credential reads. The
            // identity here only picks which row reads as active.
            let active = activeIdentity()
            return configuration.claudeProfiles.map { profile in
                let isActive = Self.isLiveLogin(profile, active: active, enrolled: configuration.claudeProfiles)
                let cached = cache[profile.accountUUID.lowercased()]
                return Self.fallbackAccount(profile: profile, isActive: isActive, cached: cached,
                                            freshness: cached == nil ? .unavailable : .stale)
            }
        }
        defer { lock.release() }
        // A switch that stopped half-way is settled here, before Claude Code renews the live login
        // and no saved copy shows whose it is. Until it can be, `requireNotLiveLogin` refuses.
        try? await unfinished.resolve(enrolledProfiles: configuration.claudeProfiles)
        // Read under the lock every switch holds while it swaps the live login, so the identity can't change until
        // this poll is done. Read before it, a swap in between credited the new live login's usage to the old
        // account and marked the wrong row active.
        let active = activeIdentity()
        let knowsActiveAccount = !(active.uuid ?? "").isEmpty || !(active.email ?? "").isEmpty
        // The live login as the first standby refresh of this poll saw it. Taken lazily, so a poll with no expiring
        // standby copy never reads the Keychain for the guard. A failed check ends standby refreshes for this poll
        // only; a store paused after a failure fails it too, without asking the Keychain. Without the live tokens
        // Burn can't prove a copy is not the live login.
        var standbySnapshot: Data?
        var standbyCheckFailed = false
        var cacheChanged = false
        var accounts: [ClaudeAccountUsage] = []
        accounts.reserveCapacity(configuration.claudeProfiles.count)
        for profile in configuration.claudeProfiles {
            let isActive = Self.isLiveLogin(profile, active: active, enrolled: configuration.claudeProfiles)
            do {
                let data: Data
                if isActive {
                    // Until an unfinished switch is settled, the name proves nothing.
                    guard !unfinished.exists else { throw ClaudeAccountServiceError.liveLoginUnverified }
                    data = try await sharedCredentials.read()
                    // Another account's login under this name would report that account's usage as this one's. A copy
                    // that can't be read doesn't stop the poll, which saves nothing.
                    guard await owner(ofLive: ClaudeCredentialDocuments.liveTokens(in: data), profile,
                                      among: configuration.claudeProfiles) != .another else { throw ClaudeAccountServiceError.liveLoginUnverified }
                } else {
                    let stored: Data?
                    do {
                        stored = try await vault.load(accountUUID: profile.accountUUID)
                    } catch where error is POSIXError || error is CredentialFileUnreadable {
                        // The disk failed, which says nothing about the copy.
                        throw ClaudeAccountServiceError.credentialUnreadable
                    } catch {
                        // One that fails validation or sits behind a symlink fails every switch.
                        throw ClaudeAccountServiceError.credentialMalformed
                    }
                    guard let stored else {
                        throw ClaudeAccountServiceError.credentialMissing
                    }
                    data = stored
                }
                var oauth: ClaudeOAuthCredential
                do {
                    oauth = try isActive ? ClaudeCredentialDocuments.sharedOAuth(in: data)
                        : ClaudeCredentialDocuments.profileOAuth(in: data)
                } catch {
                    // Unparseable bytes are as unusable as a missing token.
                    throw ClaudeAccountServiceError.credentialMalformed
                }
                if oauth.expiresSoon(at: now) {
                    // Refresh tokens rotate, and presenting a superseded one can revoke the whole
                    // sign-in. Claude Code owns the live login's refresh, so it is never refreshed
                    // here; it reads as stale until Claude Code renews it. While the active account
                    // is unknown, any vault copy could be the live login's stale twin, so nothing
                    // is refreshed at all.
                    guard !isActive, knowsActiveAccount else {
                        throw ClaudeAccountServiceError.credentialUnavailable
                    }
                    var liveNow: Data?
                    if !standbyCheckFailed {
                        do {
                            liveNow = try await sharedCredentials.checkRead()
                        } catch {
                            standbyCheckFailed = true
                        }
                        if standbySnapshot == nil { standbySnapshot = liveNow }
                    }
                    try requireNotLiveLogin(oauth, live: liveNow, atStart: standbySnapshot, active: active)
                    oauth = try await sleepHold.whileAwake {
                        try await vault.checkSave(accountUUID: profile.accountUUID)
                        let renewed: ClaudeOAuthCredential
                        do {
                            renewed = try await api.refresh(oauth, now: now)
                        } catch ProviderAPIError.invalidGrant {
                            throw ClaudeAccountServiceError.credentialRejected
                        }
                        // False when a sign-in was saved while the server answered: that one is newer and
                        // stays. This poll still reads usage with the login it renewed.
                        _ = try await vault.replace(
                            data, with: ClaudeCredentialDocuments.replacingProfileOAuth(in: data, with: renewed),
                            accountUUID: profile.accountUUID)
                        return renewed
                    }
                }
                let usage: ClaudeUsageSnapshot
                do {
                    // The one Claude usage call per account per poll.
                    usage = try await api.usage(
                        accessToken: oauth.accessToken,
                        resetCredits: configuration.trackResetCredits
                    )
                } catch ProviderAPIError.httpStatus(401) {
                    // An unexpired token refused outright: the sign-in was revoked. On the active
                    // account this is what moves the machine to another one.
                    throw ClaudeAccountServiceError.credentialRejected
                }
                cache[profile.accountUUID.lowercased()] = CachedClaudeUsage(usage: usage, updatedAt: now)
                cacheChanged = true
                accounts.append(ClaudeAccountUsage(
                    accountUUID: profile.accountUUID,
                    email: profile.email,
                    isActive: isActive,
                    freshness: .fresh,
                    fiveHour: usage.fiveHour,
                    weekly: usage.weekly,
                    fable: usage.fable,
                    spend: Self.spendReading(usage, at: now),
                    spendAmountMissing: Self.amountMissing(usage),
                    paidUsageOff: Self.paidUsageOff(usage),
                    paidUsageOffReason: usage.extraUsageOffReason,
                    resetGrants: usage.resetGrants,
                    plan: ClaudeCredentialDocuments.plan(of: data)
                ))
            } catch {
                let cached = cache[profile.accountUUID.lowercased()]
                // Cached numbers stay on screen either way; only a usable credential reads as stale.
                let freshness: UsageFreshness = switch error as? ClaudeAccountServiceError {
                case .credentialRejected: .rejected
                // A missing or broken vault copy read as stale would be picked as a switch target, and every switch to
                // it fails. The live login is never a target, so it keeps the stale read.
                case .credentialMissing, .credentialMalformed: isActive && cached != nil ? .stale : .malformed
                // Never malformed or rejected: it must not raise a reauth.
                case .liveLoginUnverified, .credentialUnreadable: .unavailable
                case .credentialUnavailable, nil: cached == nil ? .unavailable : .stale
                }
                accounts.append(Self.fallbackAccount(profile: profile, isActive: isActive, cached: cached, freshness: freshness))
            }
        }
        if cacheChanged {
            try? saveCache(Self.spelled(cache, profiles: configuration.claudeProfiles))
        }
        return accounts
    }

    /// The login to spend one of the account's credits with, read as the poll reads it and never renewed: the live
    /// login where Claude Code keeps it, since only the other accounts' saved copies are kept fresh. Throws
    /// `credentialMissing` when there is no saved copy; any other error may pass by the next poll.
    func creditLogin(_ account: String, enrolled: [ClaudeProfile]) async throws -> Data {
        guard let profile = enrolled.first(where: { $0.accountUUID.caseInsensitiveCompare(account) == .orderedSame })
        else { throw ClaudeAccountServiceError.credentialMissing }
        let lock = try ApplicationLock.acquire(at: lockPath)
        defer { lock.release() }
        guard !unfinished.exists else { throw ClaudeAccountServiceError.liveLoginUnverified }
        guard Self.isLiveLogin(profile, active: activeIdentity(), enrolled: enrolled) else {
            guard let saved = try await vault.load(accountUUID: profile.accountUUID) else {
                throw ClaudeAccountServiceError.credentialMissing
            }
            return saved
        }
        let live = try await ClaudeCredentialDocuments.liveCapture(
            shared: sharedCredentials, state: FileClaudeStateStore(path: statePath), profiles: [profile]).data
        // Spending needs proof, where a poll goes on without it. Half an identity is a sign-in still being written.
        guard await owner(ofLive: ClaudeCredentialDocuments.savedTokens(in: live), profile, among: enrolled) == .named,
              ClaudeCredentialDocuments.organizationUUID(in: live) != nil else {
            throw ClaudeAccountServiceError.liveLoginUnverified
        }
        return live
    }

    /// Whether a profile is the login Claude Code is using now. UUIDs match in any case, as the
    /// vault and the switcher do, so the live login is never mistaken for a vault copy and refreshed.
    /// The email decides only when the live login has no UUID and one enrolled account has that email.
    private static func isLiveLogin(
        _ profile: ClaudeProfile,
        active: (uuid: String?, email: String?),
        enrolled: [ClaudeProfile]
    ) -> Bool {
        if let uuid = active.uuid, !uuid.isEmpty {
            return profile.accountUUID.caseInsensitiveCompare(uuid) == .orderedSame
        }
        guard let email = active.email, !email.isEmpty else { return false }
        let matches = enrolled.filter { $0.email.caseInsensitiveCompare(email) == .orderedSame }
        return matches.count == 1 && matches[0].accountUUID == profile.accountUUID
    }

    /// Guards a standby refresh, whatever the copy's label. A copy can hold the live login's tokens under another
    /// account's name (a split or interrupted switch, or a mislabeled capture), and refreshing it would rotate the
    /// refresh token Claude Code holds and sign it out. `live` is read right before the refresh, since the poll's
    /// usage calls are network waits. Anything unproven refuses (`liveLoginUnverified`), and so does an unfinished
    /// switch: `.claude.json` may name the wrong account, and any copy may be an old one of the live login.
    private func requireNotLiveLogin(
        _ copy: ClaudeOAuthCredential,
        live: Data?,
        atStart: Data?,
        active: (uuid: String?, email: String?)
    ) throws {
        guard
            let live,
            live == atStart,
            activeIdentity() == active,
            !ClaudeCredentialDocuments.mayBeLiveLogin(copy, live: live),
            !unfinished.exists
        else {
            throw ClaudeAccountServiceError.liveLoginUnverified
        }
    }

    private func owner(ofLive tokens: Set<String>, _ profile: ClaudeProfile, among enrolled: [ClaudeProfile]) async -> ClaudeLiveOwner {
        await vault.owner(ofLive: tokens, named: profile.accountUUID, among: enrolled.map(\.accountUUID))
    }

    private func activeIdentity() -> (uuid: String?, email: String?) {
        guard
            let data = try? Data(contentsOf: statePath),
            let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let account = document["oauthAccount"] as? [String: Any]
        else {
            return (nil, nil)
        }
        return (account["accountUuid"] as? String, account["emailAddress"] as? String)
    }

    private static func fallbackAccount(
        profile: ClaudeProfile,
        isActive: Bool,
        cached: CachedClaudeUsage?,
        freshness: UsageFreshness
    ) -> ClaudeAccountUsage {
        ClaudeAccountUsage(
            accountUUID: profile.accountUUID,
            email: profile.email,
            isActive: isActive,
            freshness: freshness,
            fiveHour: cached?.usage.fiveHour,
            weekly: cached?.usage.weekly,
            fable: cached?.usage.fable,
            spend: cached.flatMap { Self.spendReading($0.usage, at: $0.updatedAt) },
            spendAmountMissing: cached.map { Self.amountMissing($0.usage) },
            paidUsageOff: cached.map { Self.paidUsageOff($0.usage) },
            paidUsageOffReason: cached?.usage.extraUsageOffReason
        )
    }

    /// Paid usage is off and the answer names no amount: nothing to carry, but the account cannot bill.
    static func paidUsageOff(_ usage: ClaudeUsageSnapshot) -> Bool {
        usage.extraUsage == nil && usage.extraUsageEnabled == false
    }

    /// Paid usage is on but the answer names no amount.
    static func amountMissing(_ usage: ClaudeUsageSnapshot) -> Bool {
        usage.extraUsage == nil && usage.extraUsageEnabled == true
    }

    /// The answer's paid spend as a reading taken at `at`, nil when it names no valid amount. An answer saying paid
    /// usage is off is kept whatever its amount: off wins before any amount is looked at.
    static func spendReading(_ usage: ClaudeUsageSnapshot, at: Date) -> PaidSpendReading? {
        guard let extra = usage.extraUsage else { return nil }
        let reading = PaidSpendReading(
            usedMinor: extra.usedMinor,
            limitMinor: extra.limitMinor,
            currency: extra.currency,
            decimals: extra.decimals,
            enabled: extra.enabled,
            readAt: at
        )
        return reading.isValid || !extra.enabled ? reading : nil
    }

    private func loadCache() -> [String: CachedClaudeUsage] {
        Self.normalized(ClaudeUsageCache.load(file: cachePath)?.accounts ?? [:])
    }

    /// The cache keyed by lowercased account UUID, so no lookup sees another spelling. Of one account's entries under two
    /// spellings the newer answer stays.
    static func normalized(_ accounts: [String: CachedClaudeUsage]) -> [String: CachedClaudeUsage] {
        Dictionary(accounts.map { ($0.key.lowercased(), $0.value) }) { $0.updatedAt >= $1.updatedAt ? $0 : $1 }
    }

    /// The cache as saved: each enrolled account under its configured spelling, which older builds match
    /// exactly; any other entry stays lowercased.
    static func spelled(_ cache: [String: CachedClaudeUsage], profiles: [ClaudeProfile]) -> [String: CachedClaudeUsage] {
        let spelling = Dictionary(profiles.map { ($0.accountUUID.lowercased(), $0.accountUUID) }, uniquingKeysWith: { first, _ in first })
        return Dictionary(cache.map { (spelling[$0.key] ?? $0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
    }

    private func saveCache(_ accounts: [String: CachedClaudeUsage]) throws {
        let data = try JSONEncoder().encode(ClaudeUsageCache(schemaVersion: 1, accounts: accounts))
        try PrivateAtomicFile.write(data, to: cachePath)
    }
}

public enum ClaudeAccountServiceError: Error, Equatable, Sendable {
    case credentialUnavailable
    /// The vault holds no copy for an enrolled account, so it cannot be switched to.
    case credentialMissing
    case credentialMalformed
    /// A saved copy the disk failed to read this time. Until it can be, it is no switch target and no dead sign-in.
    case credentialUnreadable
    case credentialRejected
    /// The refresh guard could not prove a standby copy is not the live login, so it was not refreshed and is not
    /// offered as a switch target. Or the live login is another account's than `.claude.json` names, so its usage was
    /// not read. It reads as unavailable, never as a dead sign-in.
    case liveLoginUnverified
}
