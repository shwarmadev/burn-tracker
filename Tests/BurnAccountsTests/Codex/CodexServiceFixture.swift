import Foundation
import Testing
@testable import BurnAccounts

/// A login whose ID token and access token can name different accounts (nil: names none).
/// `accountID` (account_id) defaults to the access token's account; nil leaves it out.
func splitLogin(id: String?, access: String?, accountID: String?? = .none, from now: Date) -> Data {
    func token(_ account: String?) -> String {
        fakeToken(#"{\#(account.map { #""chatgpt_account_id":"\#($0)","# } ?? "")"exp":\#(Int(now.timeIntervalSince1970 + 86_400))}"#)
    }
    let named = (accountID ?? access).map { #","account_id":"\#($0)""# } ?? ""
    return Data(#"{"tokens":{"id_token":"\#(token(id))","access_token":"\#(token(access))","refresh_token":"real-refresh"\#(named)}}"#.utf8)
}

/// A fake Codex login whose access token expires `expiresIn` seconds after `now`; nil leaves out `exp`.
func resetLogin(account: String, expiresIn: TimeInterval?, from now: Date) -> Data {
    let expiry = expiresIn.map { #","exp":\#(Int(now.timeIntervalSince1970 + $0))"# } ?? ""
    let token = fakeToken(#"{"chatgpt_account_id":"\#(account)"\#(expiry)}"#)
    return Data(#"""
    {"OPENAI_API_KEY":null,"last_refresh":"2027-01-15T00:00:00Z","tokens":{"id_token":"\#(token)","access_token":"\#(token)","refresh_token":"real-refresh-\#(account)","account_id":"\#(account)"}}
    """#.utf8)
}

final class CodexServiceFixture {
    let directory: URL
    let baseHome: URL
    let configPath: URL
    let cachePath: URL
    var vaultDirectory: URL { directory.appending(path: "credentials/codex", directoryHint: .isDirectory) }
    // Every token names the account, so the identity and order rules can read them.
    let activeCredential = orderLogin("active", iat: 10, tag: "active-token")
    let targetCredential = orderLogin("target", iat: 10, tag: "target-token")
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let configuration: BurnConfiguration

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        baseHome = directory.appending(path: "codex", directoryHint: .isDirectory)
        configPath = directory.appending(path: "config.json")
        cachePath = directory.appending(path: "codex-cache.json")
        try FileManager.default.createDirectory(at: baseHome, withIntermediateDirectories: true)
        try activeCredential.write(to: baseHome.appending(path: "auth.json"))
        try Data(
            #"{"codex":{"active_account_id":"active","profiles":[{"account_id":"active","email":"active@example.com","plan":"pro"},{"account_id":"target","email":"target@example.com","plan":"pro"}]}}"#.utf8
        ).write(to: configPath)
        configuration = try ConfigurationStore(path: configPath).load()
    }

    func vault() -> CodexCredentialVault { CodexCredentialVault(directory: vaultDirectory) }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

extension CodexAccountServicing {
    func switchCodex(to target: CodexProfile, configuration: BurnConfiguration) async throws {
        try await switchCodex(to: target, configuration: configuration, beforeLiveWrite: nil)
    }
}

extension CodexAccountAPI {
    /// For fakes, which start no Codex process.
    func forcingFileLogin() -> any CodexAccountAPI { self }

    func consume(home: URL, requestID: String,
                        choose: @escaping @Sendable (CodexUsageSnapshot, Data) throws -> String?) async throws
        -> CodexResetCreditOutcome {
        throw CodexAppServerError.requestFailed
    }
}

struct StubCodexAPI: CodexAccountAPI {
    static let activeExpiries = [
        Date(timeIntervalSince1970: 1_800_100_000),
        Date(timeIntervalSince1970: 1_800_200_000),
    ]

    func read(home: URL) async throws -> CodexReadResult {
        let credential = try Data(contentsOf: home.appending(path: "auth.json"))
        let isTarget = String(decoding: credential, as: UTF8.self).contains("target-token")
        return CodexReadResult(
            identity: .init(
                accountID: isTarget ? "target" : "active",
                email: isTarget ? "target@example.com" : "active@example.com",
                plan: "pro"
            ),
            usage: .init(
                shortWindow: .init(utilization: isTarget ? 15 : 40, resetsAt: nil),
                weekly: .init(utilization: isTarget ? 25 : 50, resetsAt: nil),
                availableResetCredits: isTarget ? 1 : 2,
                resetCreditExpiries: isTarget ? nil : Self.activeExpiries
            )
        )
    }
}

/// Answers as the active account, but replaces the live auth.json with another account's login
/// first, as a sign-in outside Burn could while Codex shuts down.
struct SwappingCodexAPI: CodexAccountAPI {
    let authPath: URL
    let replacement: Data

    func read(home: URL) async throws -> CodexReadResult {
        let isLive = home.standardizedFileURL == authPath.deletingLastPathComponent().standardizedFileURL
        if isLive { try replacement.write(to: authPath) }
        return CodexReadResult(
            identity: .init(accountID: isLive ? "active" : "target", email: "x@example.com", plan: "pro"),
            usage: .init(shortWindow: nil, weekly: nil, availableResetCredits: nil, resetCreditExpiries: nil)
        )
    }
}

/// Records consume calls, and rewrites auth.json so a test can see the copy is never saved back.
actor RecordingCodexAPI: CodexAccountAPI {
    static let rotatedCredential = Data(#"{"tokens":{"access_token":"rotated-token"}}"#.utf8)
    private let outcome: CodexResetCreditOutcome
    private(set) var requests: [String] = []
    private(set) var consumeHomes: [URL] = []
    private(set) var credentialsSeen: [Data] = []

    init(outcome: CodexResetCreditOutcome) {
        self.outcome = outcome
    }

    func read(home: URL) async throws -> CodexReadResult {
        throw CodexAppServerError.requestFailed
    }

    func consume(home: URL, requestID: String,
                 choose: @escaping @Sendable (CodexUsageSnapshot, Data) throws -> String?) async throws
        -> CodexResetCreditOutcome {
        let authPath = home.appending(path: "auth.json")
        let credit = try choose(.init(shortWindow: nil, weekly: nil, availableResetCredits: 1), Data())
        requests.append("\(requestID) \(credit ?? "none")")
        consumeHomes.append(home)
        credentialsSeen.append(try Data(contentsOf: authPath))
        try Self.rotatedCredential.write(to: authPath)
        return outcome
    }
}

/// Reads like StubCodexAPI, then rotates the login the way an app-server refresh does.
struct RotatingCodexAPI: CodexAccountAPI {
    static func rotated(_ credential: Data, times: Int = 1) -> Data {
        var text = String(decoding: credential, as: UTF8.self)
        for _ in 0..<times { text = text.replacingOccurrences(of: "}}", with: #","rotated":true}}"#) }
        return Data(text.utf8)
    }

    /// Runs once per standby check, before the rotation: stands in for a sign-in saving meanwhile.
    var duringCheck: @Sendable () async throws -> Void = {}

    func read(home: URL) async throws -> CodexReadResult {
        let result = try await StubCodexAPI().read(home: home)
        let authPath = home.appending(path: "auth.json")
        // Only standby logins rotate here, so the live auth.json stays as the fixture wrote it.
        if result.identity.accountID == "target" {
            try await duringCheck()
            try Self.rotated(try Data(contentsOf: authPath)).write(to: authPath)
        }
        return result
    }
}

struct FailingCodexAPI: CodexAccountAPI {
    var error = CodexAppServerError.timedOut

    func read(home: URL) async throws -> CodexReadResult {
        throw error
    }

    func consume(home: URL, requestID: String,
                 choose: @escaping @Sendable (CodexUsageSnapshot, Data) throws -> String?) async throws
        -> CodexResetCreditOutcome {
        throw error
    }
}

actor RecordingCredentialChanges: CodexCredentialChangeRecording {
    private(set) var operations: [String] = []
    /// Runs inside prepare, the switch's last await before its live write.
    private let onPrepare: @Sendable () throws -> Void

    init(onPrepare: @escaping @Sendable () throws -> Void = {}) {
        self.onPrepare = onPrepare
    }

    func prepareCredentialChange() throws -> CodexCredentialChangeHandle {
        operations.append("prepare")
        try onPrepare()
        return CodexCredentialChangeHandle()
    }

    func commitCredentialChange(_ change: CodexCredentialChangeHandle) {
        operations.append("commit")
    }

    func cancelCredentialChange(_ change: CodexCredentialChangeHandle) {
        operations.append("cancel")
    }
}

/// Spending a credit marks a refusal before sending as `ResetNotSent`. Rethrows its reason,
/// and records an issue when the refusal was not marked.
func notSentReason(_ body: () async throws -> Void) async throws {
    do {
        try await body()
    } catch let notSent as ResetNotSent {
        throw notSent.reason
    } catch {
        Issue.record("refused before sending, but not marked ResetNotSent: \(error)")
        throw error
    }
}
