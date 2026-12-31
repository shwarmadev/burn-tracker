// `found` and `add claude|codex --existing <id>`: finding saves nothing; adding enrolls the live
// login as active with Burn's own copy, refuses a different live account, and never touches the
// live login. Scratch folders, a fake Keychain and invented accounts only.
import BurnAccounts
import BurnCore
import Foundation
import Testing
@testable import BurnControl

final class ControlExistingLoginsTests {
    let root = FileManager.default.temporaryDirectory.appending(path: "burn-existing-\(UUID().uuidString)")
    deinit { try? FileManager.default.removeItem(at: root) }

    static let claudeID = "11111111-1111-4111-8111-111111111111"
    static let claudeShared = Data(#"{"claudeAiOauth":{"accessToken":"live-access","refreshToken":"live-refresh","expiresAt":1900000000000}}"#.utf8)

    static func jwt(_ claims: [String: Any]) throws -> String {
        let body = try JSONSerialization.data(withJSONObject: claims).base64EncodedString()
            .replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        return "e30.\(body).sig"
    }

    /// A Codex login whose access token and `account_id` name `accountID`. `idAccount` and
    /// `fileAccount` let the ID token or `tokens.account_id` name another one.
    static func codexLogin(_ accountID: String, _ email: String, exp: Double = 1_900_000_000, idAccount: String? = nil, fileAccount: String? = nil) throws -> Data {
        func token(_ account: String) throws -> String {
            try jwt(["email": email, "exp": exp, "iat": exp - 3600, "https://api.openai.com/auth": ["chatgpt_account_id": account, "chatgpt_plan_type": "pro"]])
        }
        return try JSONSerialization.data(withJSONObject: ["tokens": [
            "id_token": try token(idAccount ?? accountID), "access_token": try token(accountID),
            "account_id": fileAccount ?? accountID, "refresh_token": "fake",
        ]], options: [.sortedKeys])
    }

    static func claudeState(_ id: String, _ email: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["oauthAccount": ["accountUuid": id, "emailAddress": email]])
    }

    struct Scratch {
        let root: URL
        let logins: ControlExistingLogins
        let credentials: MemoryClaudeCredentials
        var state: URL { root.appending(path: ".claude.json") }
        var auth: URL { root.appending(path: "codex/auth.json") }
        var config: URL { root.appending(path: "config.json") }
        var claudeCopy: URL { root.appending(path: "vault-claude/\(ControlExistingLoginsTests.claudeID).json") }
        var codexCopy: URL { root.appending(path: "vault-codex/acct-one.json") }
    }

    func scratch(config: [String: Any] = [:]) throws -> Scratch {
        try FileManager.default.createDirectory(at: root.appending(path: "codex"), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: config).write(to: root.appending(path: "config.json"))
        let credentials = MemoryClaudeCredentials(Self.claudeShared)
        return Scratch(root: root, logins: ControlExistingLogins(
            configurationStore: ConfigurationStore(path: root.appending(path: "config.json")),
            claudeState: FileClaudeStateStore(path: root.appending(path: ".claude.json")),
            claudeShared: credentials,
            codexHome: root.appending(path: "codex"),
            claudeVault: FileClaudeCredentialVault(directory: root.appending(path: "vault-claude")),
            codexVault: CodexCredentialVault(directory: root.appending(path: "vault-codex")),
            lockPath: root.appending(path: "claude-switch.lock"),
            claudeSwitchJournal: root.appending(path: "claude-switch-journal")
        ), credentials: credentials)
    }

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @Test func foundListsLiveLoginsNotInBurnAndSavesNothing() async throws {
        let s = try scratch()
        try Self.claudeState(Self.claudeID, "a@example.com").write(to: s.state)
        try Self.codexLogin("acct-one", "one@example.com").write(to: s.auth)
        let configBefore = try Data(contentsOf: s.config)
        #expect(await s.logins.found() == [
            FoundLogin(provider: .claude, email: "a@example.com", id: Self.claudeID),
            FoundLogin(provider: .codex, email: "one@example.com", id: "acct-one"),
        ])
        #expect(try Data(contentsOf: s.config) == configBefore)
        #expect(!Self.exists(s.root.appending(path: "vault-claude")))
        #expect(!Self.exists(s.root.appending(path: "vault-codex")))
    }

    @Test func foundSkipsEnrolledAccounts() async throws {
        let s = try scratch(config: [
            "claude_profiles": [["account_uuid": Self.claudeID.uppercased(), "email": "a@example.com"]],
            "codex": ["profiles": [["account_id": "acct-one", "email": "one@example.com", "plan": "pro"]]],
        ])
        try Self.claudeState(Self.claudeID, "a@example.com").write(to: s.state)
        try Self.codexLogin("acct-one", "one@example.com").write(to: s.auth)
        #expect(await s.logins.found().isEmpty)
    }

    /// A login in the Keychain is never found, so status says why and what to do.
    @Test func aCodexLoginInTheKeychainIsExplained() async throws {
        let harness = Harness(), service = await harness.service()
        try harness.folder.queue.prepare()
        // Never the person's own Codex folder, whatever CODEX_HOME says.
        try #require(harness.app.codexHome.path.hasPrefix(harness.home.path))
        try FileManager.default.createDirectory(at: harness.app.codexHome, withIntermediateDirectories: true)
        _ = await service.handle(ControlRequest(action: .refresh))
        await service.writeStatus()
        #expect(harness.status?.found == [] && harness.status?.codexKeychain == nil)
        try Data(#"cli_auth_credentials_store = "keyring""#.utf8).write(to: harness.app.codexHome.appending(path: "config.toml"))
        _ = await service.handle(ControlRequest(action: .refresh))
        await service.writeStatus()
        let status = try #require(harness.status), reason = LiveLoginAdoption.codexKeychainReason
        #expect(status.found == [] && status.codexKeychain == reason)
        #expect(StatusText.render(status, report: nil, now: Date()).contains(reason))
        #expect(ControlStatusRead.leftToDo(status, report: nil, now: Date()) == reason)
    }

    @Test func addExistingCodexEnrollsTheLiveLoginAsActiveWithItsOwnCopy() async throws {
        let s = try scratch()
        let live = try Self.codexLogin("acct-one", "one@example.com")
        try live.write(to: s.auth)
        #expect(try await s.logins.add(.codex, id: "acct-one") == .added(FoundLogin(provider: .codex, email: "one@example.com", id: "acct-one")))
        let configuration = try s.logins.configurationStore.load()
        #expect(configuration.activeCodexAccountID == "acct-one")
        #expect(configuration.codexProfiles == [CodexProfile(accountID: "acct-one", email: "one@example.com", plan: "pro")])
        #expect(try await s.logins.codexVault.load(accountID: "acct-one") == live)
        #expect(try Data(contentsOf: s.auth) == live)
        #expect(try await s.logins.add(.codex, id: "acct-one") == .alreadyAdded(email: "one@example.com"))
    }

    @Test func addExistingCodexRefusesAnotherLiveAccount() async throws {
        let s = try scratch()
        try Self.codexLogin("acct-two", "two@example.com").write(to: s.auth)
        let before = try Data(contentsOf: s.config)
        #expect(try await s.logins.add(.codex, id: "acct-one") == .wrongAccount(live: FoundLogin(provider: .codex, email: "two@example.com", id: "acct-two")))
        #expect(try Data(contentsOf: s.config) == before)
        #expect(!Self.exists(s.root.appending(path: "vault-codex")))
    }

    @Test func addExistingWithNobodySignedInAnswersNothingFound() async throws {
        let s = try scratch()
        #expect(try await s.logins.add(.codex, id: "acct-one") == .nothingFound)
        #expect(try await s.logins.add(.claude, id: Self.claudeID) == .nothingFound)
    }

    @Test func addExistingClaudeKeepsItsOwnCopyAndLeavesTheLiveLogin() async throws {
        let s = try scratch()
        let state = try Self.claudeState(Self.claudeID, "a@example.com")
        try state.write(to: s.state)
        #expect(try await s.logins.add(.claude, id: Self.claudeID) == .added(FoundLogin(provider: .claude, email: "a@example.com", id: Self.claudeID)))
        #expect(try s.logins.configurationStore.load().claudeProfiles.map(\.accountUUID) == [Self.claudeID])
        #expect(try await s.logins.claudeVault.load(accountUUID: Self.claudeID) != nil)
        #expect(await s.credentials.stored == Self.claudeShared)
        #expect(try Data(contentsOf: s.state) == state)
        #expect(try await s.logins.add(.claude, id: Self.claudeID) == .alreadyAdded(email: "a@example.com"))
    }

    @Test func addExistingClaudeRefusesAnotherLiveAccount() async throws {
        let s = try scratch()
        try Self.claudeState("22222222-2222-4222-8222-222222222222", "b@example.com").write(to: s.state)
        let before = try Data(contentsOf: s.config)
        let outcome = try await s.logins.add(.claude, id: Self.claudeID)
        #expect(outcome == .wrongAccount(live: FoundLogin(provider: .claude, email: "b@example.com", id: "22222222-2222-4222-8222-222222222222")))
        #expect(try Data(contentsOf: s.config) == before)
        #expect(!Self.exists(s.claudeCopy))
    }

    /// A crash after the copy, before the config write: the account is still not in Burn and is
    /// still found; the next add replaces the copy and enrolls it.
    @Test func crashAfterTheCopyLeavesTheAccountFoundAndAddableAgain() async throws {
        let s = try scratch()
        let live = try Self.codexLogin("acct-one", "one@example.com")
        try live.write(to: s.auth)
        struct Crash: Error {}
        await #expect(throws: Crash.self) {
            try await LiveLoginAdoption.codex(accountID: "acct-one", live: live, home: s.logins.codexHome, vault: s.logins.codexVault) { throw Crash() }
        }
        #expect(try await s.logins.codexVault.load(accountID: "acct-one") == live)
        #expect(try s.logins.configurationStore.load().codexProfiles.isEmpty)
        #expect(await s.logins.found().map(\.id) == ["acct-one"])
        #expect(try await s.logins.add(.codex, id: "acct-one") == .added(FoundLogin(provider: .codex, email: "one@example.com", id: "acct-one")))
    }

    /// A saved Claude copy in Burn's vault format, ending at `expiresAt` (milliseconds), or with no end date.
    static func claudeCopy(_ id: String = claudeID, _ email: String = "a@example.com", expiresAt: Double?, token: String) throws -> Data {
        var tokens: [String: Any] = ["accessToken": "\(token)-access", "refreshToken": "\(token)-refresh"]
        tokens["expiresAt"] = expiresAt
        return try JSONSerialization.data(withJSONObject: [
            "schema_version": 1, "account_uuid": id, "claude_ai_oauth": tokens,
            "oauth_account": ["accountUuid": id, "emailAddress": email],
        ])
    }

    @Test func busyClaudeAddDeletesNothing() async throws {
        let s = try scratch()
        try Self.claudeState(Self.claudeID, "a@example.com").write(to: s.state)
        let leftover = try Self.claudeCopy(expiresAt: 1_800_000_000_000, token: "old")
        try await s.logins.claudeVault.save(leftover, accountUUID: Self.claudeID)
        let lock = try ApplicationLock.acquire(at: s.logins.lockPath)
        defer { lock.release() }
        let before = try Data(contentsOf: s.config)
        #expect(try await s.logins.add(.claude, id: Self.claudeID) == .busy)
        #expect(try await s.logins.claudeVault.load(accountUUID: Self.claudeID) == leftover)
        #expect(try Data(contentsOf: s.config) == before)
    }

    @Test func claudeAddKeepsANewerSavedCopy() async throws {
        let s = try scratch()
        try Self.claudeState(Self.claudeID, "a@example.com").write(to: s.state)
        let newer = try Self.claudeCopy(expiresAt: 1_950_000_000_000, token: "newer")
        try await s.logins.claudeVault.save(newer, accountUUID: Self.claudeID)
        #expect(try await s.logins.add(.claude, id: Self.claudeID) == .added(FoundLogin(provider: .claude, email: "a@example.com", id: Self.claudeID)))
        #expect(try await s.logins.claudeVault.load(accountUUID: Self.claudeID) == newer)
    }

    @Test func claudeAddReplacesAnOlderSavedCopy() async throws {
        let s = try scratch()
        try Self.claudeState(Self.claudeID, "a@example.com").write(to: s.state)
        let older = try Self.claudeCopy(expiresAt: 1_800_000_000_000, token: "old")
        try await s.logins.claudeVault.save(older, accountUUID: Self.claudeID)
        #expect(try await s.logins.add(.claude, id: Self.claudeID) == .added(FoundLogin(provider: .claude, email: "a@example.com", id: Self.claudeID)))
        let saved = try #require(try await s.logins.claudeVault.load(accountUUID: Self.claudeID))
        #expect(saved != older)
        #expect(String(decoding: saved, as: UTF8.self).contains("live-refresh"))
    }

    // `.claude.json` still names A while the Keychain already holds enrolled B's
    // login (an outside sign-in caught half way). Adding A must not save B's tokens under A.
    @Test func claudeAddRefusesTokensThatAreAnotherEnrolledAccounts() async throws {
        let other = "22222222-2222-4222-8222-222222222222"
        let s = try scratch(config: [
            "claude_profiles": [["account_uuid": other, "email": "b@example.com"]],
        ])
        try Self.claudeState(Self.claudeID, "a@example.com").write(to: s.state)
        let theirs = try Self.claudeCopy(other, "b@example.com", expiresAt: 1_900_000_000_000, token: "live")
        try await s.logins.claudeVault.save(theirs, accountUUID: other)
        let before = try Data(contentsOf: s.config)
        #expect(try await s.logins.add(.claude, id: Self.claudeID) == .unclear)
        #expect(try Data(contentsOf: s.config) == before)
        #expect(!Self.exists(s.claudeCopy))
        #expect(try await s.logins.claudeVault.load(accountUUID: other) == theirs)
    }

    // A saved copy with other tokens is replaced only by a clearly newer live login.
    @Test("a saved copy is kept, and the add is unclear, unless the live login is clearly newer", arguments: [
        1_900_000_000_000.0, // the same end date as the live login
        1_899_999_970_000.0, // 30 s older: inside the 60 s margin
        nil,                 // no end date
    ] as [Double?])
    func claudeAddNeverOverwritesWithoutAClearlyNewerLogin(savedEnd: Double?) async throws {
        let s = try scratch()
        try Self.claudeState(Self.claudeID, "a@example.com").write(to: s.state)
        let saved = try Self.claudeCopy(expiresAt: savedEnd, token: "other")
        try await s.logins.claudeVault.save(saved, accountUUID: Self.claudeID)
        let before = try Data(contentsOf: s.config)
        #expect(try await s.logins.add(.claude, id: Self.claudeID) == .unclear)
        #expect(try await s.logins.claudeVault.load(accountUUID: Self.claudeID) == saved)
        #expect(try Data(contentsOf: s.config) == before)
    }

    /// An ordinary `add codex` cut short left a fresh login outside config; the live file is older.
    @Test func codexAddKeepsANewerSavedCopy() async throws {
        let s = try scratch()
        try Self.codexLogin("acct-one", "one@example.com", exp: 1_800_000_000).write(to: s.auth)
        let fresh = try Self.codexLogin("acct-one", "one@example.com", exp: 1_950_000_000)
        try await s.logins.codexVault.save(accountID: "acct-one", credential: fresh)
        #expect(try await s.logins.add(.codex, id: "acct-one") == .added(FoundLogin(provider: .codex, email: "one@example.com", id: "acct-one")))
        #expect(try await s.logins.codexVault.load(accountID: "acct-one") == fresh)
    }

    @Test func codexLiveChangeDuringCaptureLeavesWhatWasThere() async throws {
        let s = try scratch()
        let before = try Self.codexLogin("acct-one", "one@example.com", exp: 1_800_000_000)
        try await s.logins.codexVault.save(accountID: "acct-one", credential: before)
        let read = try Self.codexLogin("acct-one", "one@example.com", exp: 1_900_000_000)
        // The file moved on after it was read.
        try Self.codexLogin("acct-two", "two@example.com").write(to: s.auth)
        let result = try await LiveLoginAdoption.codex(accountID: "acct-one", live: read, home: s.auth.deletingLastPathComponent(), vault: s.logins.codexVault) {
            Issue.record("enrolled after the live file changed")
        }
        #expect(result == .notLive)
        #expect(try await s.logins.codexVault.load(accountID: "acct-one") == before)
    }

    @Test func codexWithEqualExpiryButOtherTokensIsUnclear() async throws {
        let s = try scratch()
        let live = try Self.codexLogin("acct-one", "one@example.com")
        try live.write(to: s.auth)
        let other = try Self.codexLogin("acct-one", "other@example.com")
        try await s.logins.codexVault.save(accountID: "acct-one", credential: other)
        #expect(try await s.logins.add(.codex, id: "acct-one") == .unclear)
        #expect(try await s.logins.codexVault.load(accountID: "acct-one") == other)
        #expect(try s.logins.configurationStore.load().codexProfiles.isEmpty)
    }

    /// Codex keeps its login in the Keychain: a stale auth.json names no one.
    @Test func codexOnTheKeychainIsNeverFoundOrAdded() async throws {
        let s = try scratch()
        try Data("cli_auth_credentials_store = \"keyring\"\n".utf8).write(to: s.root.appending(path: "codex/config.toml"))
        try Self.codexLogin("acct-one", "one@example.com").write(to: s.auth)
        #expect(await s.logins.found().isEmpty)
        let before = try Data(contentsOf: s.config)
        #expect(try await s.logins.add(.codex, id: "acct-one") == .codexInKeychain)
        #expect(try Data(contentsOf: s.config) == before)
        #expect(!Self.exists(s.root.appending(path: "vault-codex")))
    }

    // Identity is the access token and `tokens.account_id`, never the ID token.
    @Test func codexIdentityIgnoresAStaleIDToken() async throws {
        let s = try scratch()
        // A workspace switch inside Codex: the ID token still names acct-one, the rest acct-two.
        try Self.codexLogin("acct-two", "two@example.com", idAccount: "acct-one").write(to: s.auth)
        let two = FoundLogin(provider: .codex, email: "two@example.com", id: "acct-two")
        #expect(await s.logins.found() == [two])
        let before = try Data(contentsOf: s.config)
        #expect(try await s.logins.add(.codex, id: "acct-one") == .wrongAccount(live: two))
        #expect(try Data(contentsOf: s.config) == before)
        #expect(!Self.exists(s.root.appending(path: "vault-codex")))
    }

    @Test func codexTokensThatDisagreeAreNeverOfferedOrAdded() async throws {
        let s = try scratch()
        try Self.codexLogin("acct-two", "two@example.com", fileAccount: "acct-one").write(to: s.auth)
        #expect(await s.logins.found().isEmpty)
        let before = try Data(contentsOf: s.config)
        for id in ["acct-one", "acct-two"] {
            #expect(try await s.logins.add(.codex, id: id) == .couldNotRead(ControlExistingLogins.codexMixed))
        }
        #expect(try Data(contentsOf: s.config) == before)
        #expect(!Self.exists(s.root.appending(path: "vault-codex")))
    }

    // IDs that differ only by case share one saved file, so they are one account.
    @Test func codexIDThatDiffersOnlyByCaseIsAlreadyAdded() async throws {
        let s = try scratch(config: ["codex": ["profiles": [["account_id": "Acct-One", "email": "one@example.com", "plan": "pro"]]]])
        try Self.codexLogin("acct-one", "one@example.com").write(to: s.auth)
        #expect(await s.logins.found().isEmpty)
        let before = try Data(contentsOf: s.config)
        #expect(try await s.logins.add(.codex, id: "acct-one") == .alreadyAdded(email: "one@example.com"))
        #expect(try Data(contentsOf: s.config) == before)
        #expect(!Self.exists(s.root.appending(path: "vault-codex")))
    }

    // A Keychain read that fails is its own answer, never "another account".
    @Test func claudeKeychainReadFailureIsCouldNotRead() async throws {
        let s = try scratch()
        try Self.claudeState(Self.claudeID, "a@example.com").write(to: s.state)
        await s.credentials.failReads()
        let before = try Data(contentsOf: s.config)
        #expect(try await s.logins.add(.claude, id: Self.claudeID) == .couldNotRead(ControlExistingLogins.claudeUnreadable))
        #expect(try Data(contentsOf: s.config) == before)
        #expect(!Self.exists(s.claudeCopy))
    }

    // The Keychain item can outlive the login in it. "Another account is live" would then name the very account asked for.
    @Test func claudeKeychainItemWithNoLoginIsCouldNotRead() async throws {
        let s = try scratch()
        try Self.claudeState(Self.claudeID, "a@example.com").write(to: s.state)
        try await s.credentials.write(Data(#"{"mcpOAuth":{}}"#.utf8))
        #expect(try await s.logins.add(.claude, id: Self.claudeID) == .couldNotRead(ControlExistingLogins.claudeUnreadable))
        #expect(!Self.exists(s.claudeCopy))
    }

    // A renewal between the two captures is its own answer, not "A changed to A".
    @Test func claudeRenewedDuringTheCaptureAnswersRefreshing() async throws {
        let s = try scratch()
        try Self.claudeState(Self.claudeID, "a@example.com").write(to: s.state)
        await s.credentials.renewEachRead()
        let before = try Data(contentsOf: s.config)
        #expect(try await s.logins.add(.claude, id: Self.claudeID) == .refreshing)
        #expect(try Data(contentsOf: s.config) == before)
        #expect(!Self.exists(s.claudeCopy))
    }

    // Refused while a Burn switch is unfinished (ClaudeAccountService's `unfinished.exists`).
    @Test func claudeAddIsBusyWhileASwitchIsUnfinished() async throws {
        let s = try scratch()
        try Self.claudeState(Self.claudeID, "a@example.com").write(to: s.state)
        try Data().write(to: s.root.appending(path: "claude-switch-journal"))
        let before = try Data(contentsOf: s.config)
        #expect(try await s.logins.add(.claude, id: Self.claudeID) == .busy)
        #expect(try Data(contentsOf: s.config) == before)
        #expect(!Self.exists(s.claudeCopy))
    }

    // Enrolment holds Codex's own login lock from the last identity check through
    // the config write; while Codex holds it, nothing is enrolled.
    @Test func codexAddIsBusyWhileCodexHoldsItsLoginLock() async throws {
        let s = try scratch()
        try Self.codexLogin("acct-one", "one@example.com").write(to: s.auth)
        let held = try ApplicationLock.acquire(at: s.root.appending(path: "codex/auth.lock"))
        defer { held.release() }
        let before = try Data(contentsOf: s.config)
        #expect(try await s.logins.add(.codex, id: "acct-one") == .busy)
        #expect(try Data(contentsOf: s.config) == before)
        #expect(!FileManager.default.fileExists(atPath: s.codexCopy.path))
    }

    // A copy that was there before the refused add stays.
    @Test func busyCodexAddKeepsACopyThatWasThereBefore() async throws {
        let s = try scratch()
        let login = try Self.codexLogin("acct-one", "one@example.com")
        try login.write(to: s.auth)
        try await s.logins.codexVault.save(accountID: "acct-one", credential: login)
        let held = try ApplicationLock.acquire(at: s.root.appending(path: "codex/auth.lock"))
        defer { held.release() }
        #expect(try await s.logins.add(.codex, id: "acct-one") == .busy)
        #expect(FileManager.default.fileExists(atPath: s.codexCopy.path))
    }
}
