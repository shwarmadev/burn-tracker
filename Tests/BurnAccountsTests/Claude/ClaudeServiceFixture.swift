import BurnCore
import Foundation
import Testing
@testable import BurnAccounts

final class ClaudeServiceFixture {
    let directory: URL
    let state: URL
    let cache: URL
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let configuration: BurnConfiguration

    init() throws {
        directory = try temporaryDirectory()
        state = directory.appending(path: ".claude.json")
        cache = directory.appending(path: "cache.json")
        try Data(
            #"{"oauthAccount":{"accountUuid":"active","emailAddress":"active@example.com"}}"#.utf8
        ).write(to: state)
        configuration = try BurnConfiguration.decode(Data(
            #"{"claude_profiles":[{"account_uuid":"active","email":"active@example.com"},{"account_uuid":"inactive","email":"inactive@example.com"}]}"#.utf8
        ))
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    func service(
        vault: any ClaudeCredentialVault,
        shared: any ClaudeSharedCredentialStoring,
        api: StubClaudeAPI,
        signal: StubSessionSignal = StubSessionSignal(fails: false),
        sleepHold: SleepHold = .awake,
        beforeLock: (@Sendable () async -> Void)? = nil
    ) -> ClaudeAccountService {
        ClaudeAccountService(
            vault: vault,
            sharedCredentials: shared,
            api: api,
            statePath: state,
            cachePath: cache,
            lockPath: directory.appending(path: "switch.lock"),
            journalPath: directory.appending(path: "switch-journal.json"),
            sessionSignal: signal,
            sleepHold: sleepHold,
            beforeLock: beforeLock
        )
    }
}

extension ClaudeServiceFixture {
    /// Points `.claude.json` at an account, as a switch or a sign-in does.
    func signIn(_ uuid: String) throws {
        try Data(#"{"oauthAccount":{"accountUuid":"\#(uuid)","emailAddress":"\#(uuid)@example.com"}}"#.utf8).write(to: state)
    }

    /// The switch and sign-in service over the same files and lock as the poll.
    func switcher(
        vault: MemoryClaudeCredentialVault,
        shared: any ClaudeSharedCredentialStoring,
        api: StubClaudeAPI = StubClaudeAPI()
    ) -> ClaudeSwitchService {
        ClaudeSwitchService(
            vault: vault,
            sharedCredentials: shared,
            state: FileClaudeStateStore(path: state),
            api: api,
            lockPath: directory.appending(path: "switch.lock"),
            journalPath: directory.appending(path: "switch-journal.json"),
            sessionSignal: StubSessionSignal(fails: false),
            log: ClaudeSwitchLog(path: directory.appending(path: "switch-log.jsonl")),
            sleepHold: .awake,
            host: "test-host"
        )
    }
}

/// A real switch from "active" to "inactive" that could not check its own Keychain write and
/// stopped there, and the poll that comes after it. Both standby copies have expired access tokens.
struct HalfFinishedSwitch {
    let fixture: ClaudeServiceFixture
    let configuration: BurnConfiguration
    let journal: URL
    let runner = FakeKeychainRunner(item: Data(
        #"{"claudeAiOauth":{"accessToken":"active-token","refreshToken":"active-refresh","expiresAt":1}}"#.utf8
    ))
    let api: StubClaudeAPI
    let signal = StubSessionSignal(fails: false)
    private let service: ClaudeAccountService

    var isUnfinished: Bool { FileManager.default.fileExists(atPath: journal.path) }

    init(_ fault: FakeKeychainRunner.Fault) async throws {
        fixture = try ClaudeServiceFixture()
        configuration = try BurnConfiguration.decode(threeAccounts)
        journal = fixture.directory.appending(path: "switch-journal.json")
        let clock = KeychainClock()
        let shared = SecurityCLIClaudeCredentialStore(account: "tester", runner: runner, now: { clock.now })
        let vault = MemoryClaudeCredentialVault(values: [
            "inactive": Data(#"{"schema_version":1,"account_uuid":"inactive","claude_ai_oauth":{"accessToken":"inactive-token","refreshToken":"inactive-refresh","expiresAt":1900000000000},"oauth_account":{"accountUuid":"inactive","emailAddress":"inactive@example.com"}}"#.utf8),
            "third": Data(#"{"claude_ai_oauth":{"accessToken":"third-token","refreshToken":"third-refresh","expiresAt":1}}"#.utf8),
        ])
        let usage = ClaudeUsageSnapshot(fiveHour: .init(utilization: 20, resetsAt: nil), weekly: nil, fable: nil)
        api = StubClaudeAPI(
            usageByToken: ["inactive-token": usage, "renewed-token": usage, "new-token": usage],
            refreshed: renewedLogin
        )
        service = fixture.service(vault: vault, shared: shared, api: api, signal: signal)

        let switcher = fixture.switcher(vault: vault, shared: shared, api: api)
        let profiles = configuration.claudeProfiles
        let now = fixture.now
        await runner.failReadAfterNextWrite(fault)
        await #expect(throws: ClaudeSwitchError.recoveryRequired) {
            try await switcher.switchAccount(
                to: profiles[1],
                enrolledProfiles: profiles,
                reason: ClaudeSwitchReason.manual,
                now: now
            )
        }
        #expect(isUnfinished)
        #expect(await runner.writeCount == 1, "nothing is put back over a login Burn could not check")
        // The pause after a failed read is over by the next poll.
        clock.advance(300)
    }

    func poll() async -> [ClaudeAccountUsage] {
        await service.accounts(configuration: configuration, now: fixture.now)
    }
}

actor MemoryClaudeCredentialVault: ClaudeCredentialVault {
    private var values: [String: Data]
    private(set) var writes: [String] = []
    private let unreadable: Set<String>, error: any Error, isFull: Bool

    init(values: [String: Data], unreadable: Set<String> = [], error: any Error = CocoaError(.fileReadNoPermission),
         isFull: Bool = false) {
        self.values = values
        (self.unreadable, self.error, self.isFull) = (unreadable, error, isFull)
    }

    func checkSave(accountUUID: String?) throws {
        if isFull { throw POSIXError(.ENOSPC) }
    }

    func load(accountUUID: String) throws -> Data? {
        if unreadable.contains(accountUUID) { throw error }
        return values[accountUUID]
    }

    func save(_ credential: Data, accountUUID: String) {
        writes.append(accountUUID)
        values[accountUUID] = credential
    }

    func replace(_ old: Data, with credential: Data, accountUUID: String) -> Bool {
        if let saved = values[accountUUID], saved != old { return false }
        save(credential, accountUUID: accountUUID)
        return true
    }
}

actor StubClaudeAPI: ClaudeUsageAPI {
    private let usageByToken: [String: ClaudeUsageSnapshot]
    private let refreshed: ClaudeOAuthCredential?
    private let refreshError: ProviderAPIError?
    private let usageError: ProviderAPIError?
    /// Tokens the usage call refuses with a 401.
    private let rejectedTokens: Set<String>
    private(set) var refreshedTokens: [String] = []
    /// Runs while the server renews a login, where a finished sign-in can save.
    private let duringRefresh: (@Sendable () async -> Void)?
    /// Every usage call: the token and whether it asked for reset credits.
    private(set) var usageCalls: [(token: String, resetCredits: Bool)] = []

    init(
        usageByToken: [String: ClaudeUsageSnapshot] = [:],
        refreshed: ClaudeOAuthCredential? = nil,
        refreshError: ProviderAPIError? = nil,
        usageError: ProviderAPIError? = nil,
        rejectedTokens: Set<String> = [],
        duringRefresh: (@Sendable () async -> Void)? = nil
    ) {
        self.usageByToken = usageByToken
        self.refreshed = refreshed
        self.refreshError = refreshError
        self.usageError = usageError
        self.rejectedTokens = rejectedTokens
        self.duringRefresh = duringRefresh
    }

    func usage(accessToken: String, resetCredits: Bool) throws -> ClaudeUsageSnapshot {
        usageCalls.append((accessToken, resetCredits))
        if let usageError { throw usageError }
        if rejectedTokens.contains(accessToken) { throw ProviderAPIError.httpStatus(401) }
        guard let usage = usageByToken[accessToken] else {
            throw ProviderAPIError.invalidCredential
        }
        return usage
    }

    func refresh(_ credential: ClaudeOAuthCredential, now: Date) async throws -> ClaudeOAuthCredential {
        refreshedTokens.append(credential.accessToken)
        await duringRefresh?()
        if let refreshError { throw refreshError }
        guard let refreshed else {
            throw ProviderAPIError.invalidCredential
        }
        return refreshed
    }
}

/// A copy in the shape `FileClaudeCredentialVault` accepts.
func vaultCredential(uuid: String, token: String) -> Data {
    Data(
        #"{"schema_version":1,"account_uuid":"\#(uuid)","claude_ai_oauth":{"accessToken":"\#(token)","refreshToken":"r"},"oauth_account":{"accountUuid":"\#(uuid)"}}"#.utf8
    )
}

/// The fixture's two accounts and one more standby.
let threeAccounts = Data(
    #"{"claude_profiles":[{"account_uuid":"active","email":"active@example.com"},{"account_uuid":"inactive","email":"inactive@example.com"},{"account_uuid":"third","email":"third@example.com"}]}"#.utf8
)

/// The standby account's saved copy, due for a renewal.
let expiringStandby = [
    "inactive": Data(#"{"claude_ai_oauth":{"accessToken":"old","refreshToken":"refresh","expiresAt":1}}"#.utf8),
]

/// What the server answers a renewal with.
let renewedLogin = ClaudeOAuthCredential(
    accessToken: "new-token", refreshToken: "rotated-refresh", expiresAtMilliseconds: 1_900_000_000_000
)

/// A readable live login that is none of the vault copies above.
let liveKeychain = Data(
    #"{"claudeAiOauth":{"accessToken":"active-token","refreshToken":"active-refresh","expiresAt":1900000000000}}"#.utf8
)
