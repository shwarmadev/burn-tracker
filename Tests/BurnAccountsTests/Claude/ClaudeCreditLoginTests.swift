import BurnCore
import Foundation
import Testing
@testable import BurnAccounts

@Suite("The Claude login a reset credit goes with")
struct ClaudeCreditLoginTests {
    private static func token(_ login: Data) throws -> String {
        try ClaudeCredentialDocuments.profileOAuth(in: login).accessToken
    }
    private static let ownCopy = Data(#"""
        {"schema_version":1,"account_uuid":"active","claude_ai_oauth":{"accessToken":"old-token","refreshToken":"active-refresh","expiresAt":1},
         "oauth_account":{"accountUuid":"active"}}
        """#.utf8)

    private static let wholeIdentity = Data(#"""
        {"oauthAccount":{"accountUuid":"active","organizationUuid":"11111111-1111-4111-8111-111111111111"}}
        """#.utf8)

    /// Claude Code renews the live login every few hours, and nothing copies that into the vault.
    @Test("a credit goes with the live login on the active account, the saved copy on another, renewing neither")
    func creditLogin() async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        try Self.wholeIdentity.write(to: fixture.state)
        let vault = MemoryClaudeCredentialVault(values: [
            "active": Self.ownCopy, "inactive": vaultCredential(uuid: "inactive", token: "inactive-token"),
        ])
        let shared = StubSharedClaudeCredentialStore(data: liveKeychain), api = StubClaudeAPI()
        let service = fixture.service(vault: vault, shared: shared, api: api)
        let enrolled = fixture.configuration.claudeProfiles

        let live = try await service.creditLogin("ACTIVE", enrolled: enrolled)
        #expect(try Self.token(live) == "active-token")
        #expect(try ClaudeCredentialDocuments.activeAccountUUID(in: Self.identity(live)) == "active")
        #expect(try Self.token(await service.creditLogin("inactive", enrolled: enrolled)) == "inactive-token")
        #expect(await shared.readCount == 1)
        #expect(await shared.checkReadCount == 0)
        #expect(await shared.writeCount == 0)
        #expect(await vault.writes.isEmpty)
        #expect(await api.refreshedTokens.isEmpty)
        await #expect(throws: ClaudeAccountServiceError.credentialMissing) {
            try await service.creditLogin("stranger", enrolled: enrolled)
        }
    }

    private static func identity(_ login: Data) throws -> Data {
        let document = try #require(try JSONSerialization.jsonObject(with: login) as? [String: Any])
        return try JSONSerialization.data(withJSONObject: ["oauthAccount": document["oauth_account"]])
    }

    /// The old copy would be refused, and a refused credit lets paid use start in the same pass.
    @Test("no credit goes while the live login can't be proved the account's, and its saved copy never stands in",
          arguments: ["a switch running", "a switch unfinished", "the Keychain unread", "another account's login",
                      "another account's login, its copy unreadable", "half an identity"])
    func creditLoginUnproved(_ why: String) async throws {
        let fixture = try ClaudeServiceFixture()
        defer { fixture.remove() }
        if why != "half an identity" { try Self.wholeIdentity.write(to: fixture.state) }
        let other = Data(#"{"claudeAiOauth":{"accessToken":"inactive-token","refreshToken":"x","expiresAt":1900000000000}}"#.utf8)
        let vault = MemoryClaudeCredentialVault(values: [
            "active": Self.ownCopy, "inactive": vaultCredential(uuid: "inactive", token: "inactive-token"),
        ], unreadable: why.hasSuffix("unreadable") ? ["inactive"] : [])
        let shared = StubSharedClaudeCredentialStore(data: why.hasPrefix("another account's login") ? other : liveKeychain,
                                                     readError: why == "the Keychain unread" ? CommandRunnerError.timedOut : nil)
        let service = fixture.service(vault: vault, shared: shared, api: StubClaudeAPI())
        let lock = why == "a switch running" ? try ApplicationLock.acquire(at: fixture.directory.appending(path: "switch.lock")) : nil
        defer { lock?.release() }
        if why == "a switch unfinished" { try Data().write(to: fixture.directory.appending(path: "switch-journal.json")) }

        do {
            _ = try await service.creditLogin("active", enrolled: fixture.configuration.claudeProfiles)
            Issue.record("sent with an unproved login")
        } catch {
            #expect(error as? ClaudeAccountServiceError != .credentialMissing, "only a missing copy needs a sign-in")
        }
    }
}
