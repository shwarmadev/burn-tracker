import BurnCore
import Foundation
import os
import Testing
@testable import BurnAccounts

final class SwitchFixture: Sendable {
    let root: URL
    let journal: URL
    let lockPath: URL
    let active = ClaudeProfile(
        accountUUID: "aaaaaaaa-0000-4000-8000-000000000001",
        email: "active@example.com"
    )
    let target = ClaudeProfile(
        accountUUID: "bbbbbbbb-0000-4000-8000-000000000002",
        email: "target@example.com"
    )
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let vault: FileClaudeCredentialVault
    let shared: StubSharedClaudeCredentialStore
    let state: StubClaudeStateStore
    let api: SwitchStubClaudeAPI
    let signal: StubSessionSignal
    let log: ClaudeSwitchLog
    let service: ClaudeSwitchService
    private let targetCredential: Data

    init(
        targetExpiresAt: Int64? = nil,
        failStateWriteNumber: Int? = nil,
        failSharedWriteNumbers: Set<Int> = [],
        ignoreStateWriteNumbers: Set<Int> = [],
        ignoreSharedWriteNumbers: Set<Int> = [],
        signalFails: Bool = false,
        sharedStore: (any ClaudeSharedCredentialStoring)? = nil,
        signInLockWait: Duration = .seconds(60),
        uptime: StubUptime = StubUptime(),
        sleepHold: SleepHold = .awake
    ) throws {
        root = try temporaryDirectory()
        journal = root.appending(path: "switch-journal.json")
        lockPath = root.appending(path: "switch.lock")
        vault = FileClaudeCredentialVault(directory: root.appending(path: "credentials"))
        shared = StubSharedClaudeCredentialStore(
            data: Data(#"{"claudeAiOauth":{"accessToken":"active-access","refreshToken":"active-refresh"},"mcpOAuth":{"marker":"keep-shared"}}"#.utf8),
            failingWriteNumbers: failSharedWriteNumbers,
            ignoredWriteNumbers: ignoreSharedWriteNumbers
        )
        state = StubClaudeStateStore(
            data: Data("""
            {"oauthAccount":{"accountUuid":"\(active.accountUUID)","emailAddress":"\(active.email)"},"preferences":{"marker":"keep-state"}}
            """.utf8),
            failingWriteNumber: failStateWriteNumber,
            ignoredWriteNumbers: ignoreStateWriteNumbers
        )
        api = SwitchStubClaudeAPI()
        signal = StubSessionSignal(fails: signalFails)
        log = ClaudeSwitchLog(path: root.appending(path: "switch-log.jsonl"))
        service = ClaudeSwitchService(
            vault: vault,
            sharedCredentials: sharedStore ?? shared,
            state: state,
            api: api,
            lockPath: lockPath,
            journalPath: journal,
            sessionSignal: signal,
            log: log,
            sleepHold: sleepHold,
            host: "test-host",
            signInLockWait: signInLockWait,
            uptime: { uptime.now }
        )
        targetCredential = Data("""
            {"schema_version":1,"account_uuid":"\(target.accountUUID)","email":"\(target.email)","claude_ai_oauth":{"accessToken":"target-access","refreshToken":"target-refresh","expiresAt":\(targetExpiresAt.map(String.init) ?? "1900000000000")},"oauth_account":{"accountUuid":"\(target.accountUUID)","emailAddress":"\(target.email)"}}
            """.utf8)
    }

    func prepare() async throws {
        try await vault.save(targetCredential, accountUUID: target.accountUUID)
    }

    /// Both accounts' saved copies, as a switch from the active account leaves them.
    func prepareBoth() async throws {
        try await prepare()
        try await saveCopy(of: active, access: "active-access", refresh: "active-refresh")
    }

    func saveCopy(of profile: ClaudeProfile, access: String, refresh: String) async throws {
        try await vault.save(Data("""
            {"schema_version":1,"account_uuid":"\(profile.accountUUID)","email":"\(profile.email)","claude_ai_oauth":{"accessToken":"\(access)","refreshToken":"\(refresh)"},"oauth_account":{"accountUuid":"\(profile.accountUUID)","emailAddress":"\(profile.email)"}}
            """.utf8), accountUUID: profile.accountUUID)
    }

    func stateNaming(_ profile: ClaudeProfile) -> Data {
        Data("""
        {"oauthAccount":{"accountUuid":"\(profile.accountUUID)","emailAddress":"\(profile.email)"},"preferences":{"marker":"keep-state"}}
        """.utf8)
    }

    /// What a switch that stopped half-way leaves behind; older builds put a login in the file.
    func leaveUnfinished(_ content: String = "") throws {
        try Data(content.utf8).write(to: journal)
    }

    var isUnfinished: Bool { FileManager.default.fileExists(atPath: journal.path) }

    @discardableResult
    func switchToTarget() async throws -> ClaudeSwitchResult {
        try await service.switchAccount(to: target, enrolledProfiles: [active, target], reason: .manual, now: now)
    }

    @discardableResult
    func signIn(to profile: ClaudeProfile, access: String = "fresh-access") async throws -> Bool {
        try await service.saveSignIn(
            Self.scratchSignIn(of: profile, access: access),
            of: profile,
            enrolledProfiles: [active, target],
            now: now
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    /// Both accounts' vault files, byte for byte (nil when absent).
    func vaultCopies() async throws -> [Data?] {
        [
            try await vault.load(accountUUID: active.accountUUID),
            try await vault.load(accountUUID: target.accountUUID),
        ]
    }

    /// A Claude Code sign-in to the target lands right after Burn's next Keychain read.
    func signInLandsAfterKeychainRead() async {
        let state = state
        let shared = shared
        let targetState = stateNaming(target)
        await shared.setAfterRead {
            await shared.replace(Data(#"{"claudeAiOauth":{"accessToken":"signed-in-access","refreshToken":"signed-in-refresh"}}"#.utf8))
            await state.replace(targetState)
        }
    }
}

extension SwitchFixture {
    /// Claude Code rotates the active account's own tokens; `.claude.json` still names it.
    static let rotatedActive = Data(#"{"claudeAiOauth":{"accessToken":"active-access-2","refreshToken":"active-refresh-2"},"mcpOAuth":{"marker":"keep-shared"}}"#.utf8)

    /// The live login a switch to the target writes.
    static let targetLogin = Data(#"{"claudeAiOauth":{"accessToken":"target-access","refreshToken":"target-refresh"},"mcpOAuth":{"marker":"keep-shared"}}"#.utf8)

    /// What the server answers a renewal of the target's login with.
    static let refreshedTarget = ClaudeOAuthCredential(accessToken: "refreshed-access", refreshToken: "rotated-refresh", expiresAtMilliseconds: 1_900_000_000_000)

    /// Not enrolled anywhere, or enrolled, as a test needs.
    static let third = ClaudeProfile(
        accountUUID: "cccccccc-0000-4000-8000-000000000003",
        email: "third@example.com"
    )
    static let thirdLogin = Data(#"{"claudeAiOauth":{"accessToken":"third-access","refreshToken":"third-refresh"}}"#.utf8)

    /// What a scratch-folder sign-in as `profile` reads back.
    static func scratchSignIn(of profile: ClaudeProfile, access: String) throws -> ClaudeSignIn {
        try #require(ClaudeSignIn(
            state: Data(#"{"oauthAccount":{"accountUuid":"\#(profile.accountUUID)","emailAddress":"\#(profile.email)"}}"#.utf8),
            shared: Data(#"{"claudeAiOauth":{"accessToken":"\#(access)","refreshToken":"\#(access)-refresh","expiresAt":1900000000000}}"#.utf8)
        ))
    }
}

actor StubSharedClaudeCredentialStore: ClaudeSharedCredentialStoring {
    private(set) var data: Data
    private let failingWriteNumbers: Set<Int>
    private let ignoredWriteNumbers: Set<Int>
    private(set) var writeCount = 0
    private(set) var readCount = 0
    private(set) var checkReadCount = 0
    /// Reads throw while set, as an unreadable or deleted Keychain item does.
    private var readError: (any Error)?
    /// Runs once, after the next read has taken its value, where a peer can act.
    private var afterRead: (@Sendable () async -> Void)?

    init(data: Data, readError: (any Error)? = nil, failingWriteNumbers: Set<Int> = [], ignoredWriteNumbers: Set<Int> = []) {
        self.data = data
        self.readError = readError
        self.failingWriteNumbers = failingWriteNumbers
        self.ignoredWriteNumbers = ignoredWriteNumbers
    }

    func setAfterRead(_ hook: @escaping @Sendable () async -> Void) { afterRead = hook }

    /// As `afterRead`, for the next check read.
    private var afterCheckRead: (@Sendable () async -> Void)?
    func setAfterCheckRead(_ hook: @escaping @Sendable () async -> Void) { afterCheckRead = hook }

    /// Swaps the live login as a peer would, without counting as Burn's write.
    func replace(_ data: Data) { self.data = data }

    func failReads(_ error: (any Error)?) { readError = error }

    private var failingCheckReads = 0
    /// The next `count` check reads fail, as a Keychain read that times out.
    func failCheckReads(_ count: Int) { failingCheckReads = count }

    func retryReads() {}

    func checkRead() async throws -> Data {
        checkReadCount += 1
        if let readError { throw readError }
        if failingCheckReads > 0 {
            failingCheckReads -= 1
            throw StubFailure.expected
        }
        let value = data
        if let hook = afterCheckRead {
            afterCheckRead = nil
            await hook()
        }
        return value
    }

    func read() async throws -> Data {
        readCount += 1
        if let readError { throw readError }
        let value = data
        if let hook = afterRead {
            afterRead = nil
            await hook()
        }
        return value
    }

    private var writeCreates = false
    /// A write ends a read failure, as writing a missing Keychain item creates it.
    func setWriteCreates() { writeCreates = true }

    func write(_ data: Data) throws {
        writeCount += 1
        if failingWriteNumbers.contains(writeCount) { throw StubFailure.expected }
        if ignoredWriteNumbers.contains(writeCount) { return }
        if writeCreates { readError = nil }
        self.data = data
    }
}

actor StubClaudeStateStore: ClaudeStateStoring {
    /// nil while the file is missing.
    private var data: Data?
    private let failingWriteNumber: Int?
    private let ignoredWriteNumbers: Set<Int>
    private(set) var writeCount = 0

    init(data: Data, failingWriteNumber: Int?, ignoredWriteNumbers: Set<Int>) {
        self.data = data
        self.failingWriteNumber = failingWriteNumber
        self.ignoredWriteNumbers = ignoredWriteNumbers
    }

    private var readCount = 0
    private var failingReadNumbers: Set<Int> = []

    func failReads(_ numbers: Set<Int>) { failingReadNumbers = numbers }

    func failNextRead() { failingReadNumbers = [readCount + 1] }

    /// Rewrites the file as a peer would, without counting as Burn's write.
    func replace(_ data: Data) { self.data = data }

    func remove() { data = nil }

    func read() throws -> Data {
        readCount += 1
        if failingReadNumbers.contains(readCount) { throw StubFailure.expected }
        guard let data else { throw CocoaError(.fileReadNoSuchFile) }
        return data
    }

    func write(_ data: Data) throws {
        writeCount += 1
        if writeCount == failingWriteNumber { throw StubFailure.expected }
        if ignoredWriteNumbers.contains(writeCount) { return }
        self.data = data
    }
}

actor SwitchStubClaudeAPI: ClaudeUsageAPI {
    private var refreshed: ClaudeOAuthCredential?
    private var usageError: ProviderAPIError?
    private var refreshError: ProviderAPIError?
    private(set) var requestedUsageTokens: [String] = []
    private(set) var refreshCount = 0
    /// Runs once, while the next refresh is waiting on the network, where a peer can act.
    private var duringRefresh: (@Sendable () async -> Void)?

    func setRefreshed(_ value: ClaudeOAuthCredential) { refreshed = value }
    func setDuringRefresh(_ hook: @escaping @Sendable () async -> Void) { duringRefresh = hook }
    func setUsageError(_ value: ProviderAPIError) { usageError = value }
    func setRefreshError(_ value: ProviderAPIError) { refreshError = value }

    func usage(accessToken: String, resetCredits: Bool) throws -> ClaudeUsageSnapshot {
        requestedUsageTokens.append(accessToken)
        if let usageError { throw usageError }
        return ClaudeUsageSnapshot(fiveHour: nil, weekly: nil, fable: nil)
    }

    func refresh(_ credential: ClaudeOAuthCredential, now: Date) async throws -> ClaudeOAuthCredential {
        refreshCount += 1
        if let hook = duringRefresh {
            duringRefresh = nil
            await hook()
        }
        if let refreshError { throw refreshError }
        guard let refreshed else { throw StubFailure.expected }
        return refreshed
    }
}

final class StubSessionSignal: ClaudeSessionSignaling, @unchecked Sendable {
    private let lock = NSLock()
    private var fails: Bool
    private var count = 0

    init(fails: Bool) { self.fails = fails }

    func heal() { lock.withLock { fails = false } }

    var signalCount: Int { lock.withLock { count } }

    func credentialsChanged() throws {
        lock.withLock { count += 1 }
        if lock.withLock({ fails }) { throw StubFailure.expected }
    }
}

/// Stands still until a test moves it on.
final class StubUptime: Sendable {
    private let instant = OSAllocatedUnfairLock(initialState: ContinuousClock.now)

    var now: ContinuousClock.Instant { instant.withLock { $0 } }

    func advance(by duration: Duration) { instant.withLock { $0 += duration } }
}

enum StubFailure: Error { case expected }

func string(_ keyPath: String, in data: Data?) -> String? {
    guard
        let data,
        var value = try? JSONSerialization.jsonObject(with: data)
    else { return nil }
    for key in keyPath.split(separator: ".").map(String.init) {
        guard let object = value as? [String: Any], let next = object[key] else { return nil }
        value = next
    }
    return value as? String
}

/// A vault that runs `afterSave` once each save has landed, where a peer can act.
actor HookedClaudeVault: ClaudeCredentialVault {
    private let base: any ClaudeCredentialVault
    private let afterSave: @Sendable (String) async -> Void
    private(set) var savedAccounts: [String] = []

    init(base: any ClaudeCredentialVault, afterSave: @escaping @Sendable (String) async -> Void) {
        self.base = base
        self.afterSave = afterSave
    }

    func load(accountUUID: String) async throws -> Data? {
        try await base.load(accountUUID: accountUUID)
    }

    func save(_ credential: Data, accountUUID: String) async throws {
        try await base.save(credential, accountUUID: accountUUID)
        savedAccounts.append(accountUUID)
        await afterSave(accountUUID)
    }

    func checkSave(accountUUID: String?) async throws { try await base.checkSave(accountUUID: accountUUID) }

    func replace(_ old: Data, with credential: Data, accountUUID: String) async throws -> Bool {
        try await base.replace(old, with: credential, accountUUID: accountUUID)
    }
}

/// Records what an activation check was handed.
final class SeenSpend: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [ClaudeUsageSnapshot?] = []
    func record(_ answer: ClaudeUsageSnapshot?) { lock.withLock { recorded.append(answer) } }
    var calls: [ClaudeUsageSnapshot?] { lock.withLock { recorded } }
}

extension ClaudeSwitching {
    /// A switch with nothing more asked before it goes live.
    func switchAccount(
        to target: ClaudeProfile,
        enrolledProfiles: [ClaudeProfile],
        reason: ClaudeSwitchReason,
        now: Date = Date()
    ) async throws -> ClaudeSwitchResult {
        try await switchAccount(to: target, enrolledProfiles: enrolledProfiles, reason: reason, now: now,
                                activationCheck: nil, expectedActive: nil)
    }
}
