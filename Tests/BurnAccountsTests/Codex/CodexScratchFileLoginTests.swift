import Foundation
import Testing
@testable import BurnAccounts

@Suite("Codex scratch homes force the file login")
struct CodexScratchFileLoginTests {
    /// A person whose Codex config keeps the login in the Keychain: Burn's scratch homes must still
    /// use their own auth.json, and never the person's Codex Keychain item.
    @Test("with a keychain-configured live home, every scratch home forces the file login, and the live home is never read")
    func scratchHomesForceFileLogin() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let liveConfig = Data("cli_auth_credentials_store = \"keyring\"\r\nmodel = \"o3\"\r\n".utf8)
        try liveConfig.write(to: fixture.baseHome.appending(path: "config.toml"))
        try resetLogin(account: "active", expiresIn: 3_600, from: fixture.now)
            .write(to: fixture.baseHome.appending(path: "auth.json"))
        let vault = fixture.vault()
        for account in ["active", "target"] {
            try await vault.save(accountID: account, credential: resetLogin(account: account, expiresIn: 3_600, from: fixture.now))
        }
        let log = CodexCallLog()
        let service = fixture.service(vault: vault, api: FileLoginRecordingAPI(log: log))
        let target = fixture.configuration.codexProfiles[1]

        let accounts = await service.accounts(configuration: fixture.configuration, now: fixture.now)
        #expect(accounts.map(\.freshness) == [.unavailable, .fresh])
        for profile in fixture.configuration.codexProfiles {
            #expect(try await service.consumeCredit(profile: profile, requestID: "request") { _, _ in nil } == .reset)
        }

        let calls = await log.calls
        let isLive = { (home: URL) in home.standardizedFileURL == fixture.baseHome.standardizedFileURL }
        // Nothing there proves whose Keychain login Codex would run as.
        #expect(!calls.contains { isLive($0.home) })
        // The standby poll and both credits.
        let scratch = calls.filter { !isLive($0.home) }
        #expect(scratch.count == 3)
        #expect(scratch.allSatisfy { $0.forced && $0.config == liveConfig })

        // With the file login live, the switch's target check runs forced in a scratch home too.
        let fileConfig = Data("cli_auth_credentials_store = \"file\"\n".utf8)
        try fileConfig.write(to: fixture.baseHome.appending(path: "config.toml"))
        // Only the active poll runs in the live home, exactly as ordinary Codex would.
        _ = await service.accounts(configuration: fixture.configuration, now: fixture.now)
        #expect(await log.calls.filter { isLive($0.home) }.map(\.forced) == [false])
        try await service.switchCodex(to: target, configuration: fixture.configuration)
        #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == "target")
        let check = try #require(await log.calls.last)
        #expect(!isLive(check.home) && check.forced && check.config == fileConfig)
    }
}

private actor CodexCallLog {
    private(set) var calls: [(home: URL, forced: Bool, config: Data?)] = []

    func record(_ home: URL, forced: Bool) {
        calls.append((home, forced, try? Data(contentsOf: home.appending(path: "config.toml"))))
    }
}

/// Answers as whichever account the home's login names, and logs each call with its home,
/// whether it came through `forcingFileLogin()`, and that home's `config.toml`.
private struct FileLoginRecordingAPI: CodexAccountAPI {
    let log: CodexCallLog
    var forced = false

    func forcingFileLogin() -> any CodexAccountAPI { FileLoginRecordingAPI(log: log, forced: true) }

    func read(home: URL) async throws -> CodexReadResult {
        await log.record(home, forced: forced)
        let account = try CodexIdentity.accountID(fromCredential: Data(contentsOf: home.appending(path: "auth.json")))
        return CodexReadResult(
            identity: .init(accountID: account, email: "\(account)@example.com", plan: "pro"),
            usage: .init(shortWindow: nil, weekly: .init(utilization: 10, resetsAt: nil), availableResetCredits: 1)
        )
    }

    func consume(home: URL, requestID: String,
                 choose: @escaping @Sendable (CodexUsageSnapshot, Data) throws -> String?) async throws
        -> CodexResetCreditOutcome {
        await log.record(home, forced: forced)
        return .reset
    }
}
