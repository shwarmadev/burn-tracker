import Foundation
import os
import Testing
@testable import BurnAccounts

struct CrashPoint: Sendable, CustomTestStringConvertible {
    let name: String
    let live: Data
    let active: String
    let saved: [String: Data]
    let newest: [String: Data]
    /// Written live, during the reauth of the other account, by the person signing in to it.
    var liveSignIn: Data? = nil
    var testDescription: String { name }

    static let all: [CrashPoint] = [
        // Reauth of the active account: saves A2, then writes it live.
        .init(name: "active reauth after its save", live: orderLogin("a", iat: 1), active: "a",
              saved: ["a": orderLogin("a", iat: 2), "b": orderLogin("b", iat: 1)],
              newest: ["a": orderLogin("a", iat: 2), "b": orderLogin("b", iat: 1)]),
        .init(name: "active reauth after its live write, or a switch after securing", live: orderLogin("a", iat: 2), active: "a",
              saved: ["a": orderLogin("a", iat: 2), "b": orderLogin("b", iat: 1)],
              newest: ["a": orderLogin("a", iat: 2), "b": orderLogin("b", iat: 1)]),
        // The same with B active: an expired live file and a renewed saved copy.
        .init(name: "active reauth of B after its save", live: orderLogin("b", iat: 1), active: "b",
              saved: ["a": orderLogin("a", iat: 1), "b": orderLogin("b", iat: 2)],
              newest: ["a": orderLogin("a", iat: 1), "b": orderLogin("b", iat: 2)]),
        // Switch A to B: secures A (live A renewed to 2), saves B's renewed check login, writes
        // B live, then saves B as active.
        .init(name: "switch after the check's save", live: orderLogin("a", iat: 2), active: "a",
              saved: ["a": orderLogin("a", iat: 2), "b": orderLogin("b", iat: 2)],
              newest: ["a": orderLogin("a", iat: 2), "b": orderLogin("b", iat: 2)]),
        .init(name: "switch after the live write", live: orderLogin("b", iat: 2), active: "a",
              saved: ["a": orderLogin("a", iat: 2), "b": orderLogin("b", iat: 2)],
              newest: ["a": orderLogin("a", iat: 2), "b": orderLogin("b", iat: 2)]),
        .init(name: "switch after saving the active account", live: orderLogin("b", iat: 2), active: "b",
              saved: ["a": orderLogin("a", iat: 2), "b": orderLogin("b", iat: 2)],
              newest: ["a": orderLogin("a", iat: 2), "b": orderLogin("b", iat: 2)]),
        // Codex renewed the live login after the switch's live write, before the active account was saved.
        .init(name: "switch after the live write, then a Codex renewal", live: orderLogin("b", iat: 3), active: "a",
              saved: ["a": orderLogin("a", iat: 2), "b": orderLogin("b", iat: 2)],
              newest: ["a": orderLogin("a", iat: 2), "b": orderLogin("b", iat: 3)]),
        // No crash: the person signs in live to B while Burn's reauth of B runs.
        .init(name: "a reauth while the person signs in live to the same account", live: orderLogin("a", iat: 1),
              active: "a", saved: ["a": orderLogin("a", iat: 1), "b": orderLogin("b", iat: 1)],
              newest: ["a": orderLogin("a", iat: 1)], liveSignIn: orderLogin("b", iat: 60)),
    ]
}

/// A JWT with these claims, as far as Burn reads one.
func fakeToken(_ claims: String, signature: String = "sig") -> String {
    let body = Data(claims.utf8).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    return "e30.\(body).\(signature)"
}

/// A fake Codex login: both tokens name `account` (the ID token `idTokenAccount` when set), the
/// access token carries `iat`, `tag` makes two otherwise equal logins differ, and the ID token names `email`.
func orderLogin(_ account: String, iat: Int?, refreshed: String? = nil, tag: String = "",
                idTokenAccount: String? = nil, workspace: String? = nil, exp: Int? = nil, email: String? = nil) -> Data {
    let issued = (iat.map { #","iat":\#($0)"# } ?? "") + (exp.map { #","exp":\#($0)"# } ?? "")
    let access = fakeToken(#"{"chatgpt_account_id":"\#(account)"\#(issued)}"#, signature: "sig\(tag)")
    let person = email.map { #","email":"\#($0)""# } ?? ""
    let id = fakeToken(#"{"chatgpt_account_id":"\#(idTokenAccount ?? account)"\#(person)}"#, signature: "sig\(tag)")
    let refresh = refreshed.map { #""last_refresh":"\#($0)","# } ?? ""
    return Data(#"{\#(refresh)"tokens":{"id_token":"\#(id)","access_token":"\#(access)","refresh_token":"r-\#(account)-\#(iat ?? 0)\#(tag)","account_id":"\#(workspace ?? account)"}}"#.utf8)
}

/// An auth.json as Codex 0.180 writes it: the active login at the root, other accounts' logins in
/// `other_sessions` (saved_sessions.rs).
func codexDocument(_ active: Data, others: [Data]) -> Data {
    var document = (try? JSONSerialization.jsonObject(with: active)) as? [String: Any] ?? [:]
    document["other_sessions"] = others.compactMap { try? JSONSerialization.jsonObject(with: $0) }
    return (try? JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])) ?? Data()
}

/// `login` with its refresh token set to `token`, or without one.
func withRefresh(_ login: Data, _ token: String?) -> Data { withToken(login, "refresh_token", token) }

/// `login` with no `tokens.account_id`, as an entry Burn can match only by its refresh token.
func withoutID(_ login: Data) -> Data { withToken(login, "account_id", nil) }

private func withToken(_ login: Data, _ key: String, _ value: String?) -> Data {
    var document = (try? JSONSerialization.jsonObject(with: login)) as? [String: Any] ?? [:]
    var tokens = document["tokens"] as? [String: Any] ?? [:]
    tokens[key] = value
    document["tokens"] = tokens
    return (try? JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])) ?? Data()
}

func json(_ data: Data) throws -> NSDictionary {
    try #require(JSONSerialization.jsonObject(with: data) as? NSDictionary)
}

final class OrderHome: Sendable {
    static let profileA = CodexProfile(accountID: "a", email: "a@example.com", plan: "pro")
    static let profileB = CodexProfile(accountID: "b", email: "b@example.com", plan: "pro")

    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    var codexHome: URL { root.appending(path: "codex", directoryHint: .isDirectory) }
    var vault: CodexCredentialVault { CodexCredentialVault(directory: root.appending(path: "vault")) }
    var store: ConfigurationStore { ConfigurationStore(path: root.appending(path: "config.json")) }

    init(live: Data? = nil, active: String? = nil, profiles: [String] = ["a", "b"]) throws {
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        if let live { try live.write(to: codexHome.appending(path: "auth.json")) }
        let activeField = active.map { #""active_account_id":"\#($0)","# } ?? ""
        let entries = profiles.map { #"{"account_id":"\#($0)","email":"\#($0)@example.com","plan":"pro"}"# }
        try Data(#"""
        {"codex":{\#(activeField)"profiles":[\#(entries.joined(separator: ","))]}}
        """#.utf8).write(to: root.appending(path: "config.json"))
    }

    func live() throws -> Data { try Data(contentsOf: codexHome.appending(path: "auth.json")) }

    /// Writes a slot file directly, as an old build or a mix-up could have: the vault itself refuses
    /// a login that isn't its account's.
    func plantSlot(_ accountID: String, _ login: Data) throws { try plantCodexSlot(root.appending(path: "vault"), accountID, login) }

    func service(_ api: any CodexAccountAPI,
                 credentialChanges: (any CodexCredentialChangeRecording)? = nil,
                 sleepHold: SleepHold = .awake) -> CodexAccountService {
        CodexAccountService(vault: vault, api: api, configurationStore: store, baseHome: codexHome,
                            cachePath: root.appending(path: "cache.json"), credentialChanges: credentialChanges,
                            checkHomes: root.appending(path: "checks", directoryHint: .isDirectory), sleepHold: sleepHold)
    }

    func authenticator(credentialChanges: (any CodexCredentialChangeRecording)? = nil) -> ProviderAuthenticator {
        ProviderAuthenticator(codexBinary: URL(filePath: "/test/codex"), codexAPI: OrderAPI(),
                              codexVault: vault, codexHome: codexHome, credentialChanges: credentialChanges,
                              signInDirectory: root.appending(path: "sign-in"))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

/// Codex's answer for `accountID`, with no usage in it.
func codexAnswer(as accountID: String) -> CodexReadResult {
    CodexReadResult(identity: .init(accountID: accountID, email: "\(accountID)@example.com", plan: "pro"),
                    usage: .init(shortWindow: nil, weekly: nil, availableResetCredits: nil, resetCreditExpiries: nil))
}

/// Answers as whichever account the home's login names, and never renews it.
actor OrderAPI: CodexAccountAPI {
    private(set) var homesRead: [String] = []

    func read(home: URL) async throws -> CodexReadResult {
        homesRead.append(home.path)
        return codexAnswer(as: try CodexIdentity.accountID(fromCredential: Data(contentsOf: home.appending(path: "auth.json"))))
    }
}

/// Records each standby check's refresh token; renews any check that can (a non-empty one) to
/// `renewed`, and writes `moved` live during it when set.
actor RenewingAPI: CodexAccountAPI {
    let base: URL, renewed: Data, moved: Data?
    private(set) var standbyRefreshTokens: [String] = []
    init(base: URL, renewed: Data, moved: Data? = nil) { self.base = base; self.renewed = renewed; self.moved = moved }

    func read(home: URL) async throws -> CodexReadResult {
        let path = home.appending(path: "auth.json")
        let login = try Data(contentsOf: path)
        let account = try CodexIdentity.accountID(fromCredential: login)
        if home.path != base.path {
            let token = (try? JSONSerialization.jsonObject(with: login) as? [String: Any])
                .flatMap { $0["tokens"] as? [String: Any] }?["refresh_token"] as? String ?? "missing"
            standbyRefreshTokens.append(token)
            if !token.isEmpty { try renewed.write(to: path) }
            try moved?.write(to: base.appending(path: "auth.json"))
        }
        return codexAnswer(as: account)
    }
}

/// Writes a vault slot file directly (`CodexCredentialVault`'s format), bypassing its identity check.
func plantCodexSlot(_ directory: URL, _ accountID: String, _ login: Data) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let document: [String: Any] = ["schema_version": 1, "account_id": accountID, "auth_json": String(decoding: login, as: UTF8.self)]
    try JSONSerialization.data(withJSONObject: document).write(to: directory.appending(path: "\(accountID).json"))
}

/// Stands in for `codex login`: writes `login` into the scratch home.
struct SignIn: LoginCommandRunning {
    let login: Data
    /// Runs while the person would be signing in.
    let during: (@Sendable () throws -> Void)?
    init(_ login: Data, during: (@Sendable () throws -> Void)? = nil) { self.login = login; self.during = during }

    func run(executable: URL, arguments: [String], environment: [String: String]) async throws {
        try during?()
        try login.write(to: URL(filePath: environment["CODEX_HOME"] ?? "/nonexistent").appending(path: "auth.json"))
    }
}

/// Holds an flock on `path`, as Codex would mid-refresh. A lock taken through another descriptor waits for it.
final class LockHolder: Sendable {
    private let descriptor: OSAllocatedUnfairLock<Int32>

    init(_ path: URL) throws {
        let held = open(path.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        try #require(held >= 0 && flock(held, LOCK_EX) == 0)
        descriptor = OSAllocatedUnfairLock(initialState: held)
    }

    func stop() {
        descriptor.withLock { held in
            if held >= 0 { close(held) }
            held = -1
        }
    }
}
