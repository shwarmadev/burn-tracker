// ConfigurationStore.removeAccount: only the named entry goes, with the active and paid
// settings that point at it. Invented accounts only.
import Foundation
import Testing
@testable import BurnAccounts

struct ConfigurationStoreAccountsTests {
    static let claudeA = "11111111-1111-4111-8111-111111111111"
    static let claudeB = "22222222-2222-4222-8222-222222222222"

    static func store(_ document: [String: Any]) throws -> (ConfigurationStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "burn-accounts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appending(path: "config.json")
        try JSONSerialization.data(withJSONObject: document).write(to: path)
        return (ConfigurationStore(path: path), path)
    }

    static var document: [String: Any] { [
        "claude_profiles": [
            ["account_uuid": claudeA, "email": "a@example.com"],
            ["account_uuid": claudeB, "email": "b@example.com"],
        ],
        "claude_paid_fallback_account_uuid": claudeA,
        "codex": [
            "active_account_id": "acct-one",
            "profiles": [
                ["account_id": "acct-one", "email": "one@example.com", "plan": "pro"],
                ["account_id": "acct-two", "email": "two@example.com", "plan": "plus"],
            ],
        ],
        "private_owner_key": "kept",
    ] }

    @Test func removingThePaidClaudeAccountClearsThePaidSetting() throws {
        let (store, path) = try Self.store(Self.document)
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        #expect(try store.removeAccount(.claude, id: Self.claudeA.uppercased()))
        let configuration = try store.load()
        #expect(configuration.claudeProfiles.map(\.accountUUID) == [Self.claudeB])
        #expect(configuration.claudePaidFallbackAccountUUID == nil)
        #expect(configuration.codexProfiles.count == 2)
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any]
        #expect(raw?["private_owner_key"] as? String == "kept")
    }

    @Test(arguments: [claudeA, claudeB]) func removingThePayerAlsoClearsAnyParkedID(parked: String) throws {
        var document = Self.document
        document["paid_usage_allowed"] = true
        document["claude_paid_fallback_account_uuid_denied"] = parked
        let (store, path) = try Self.store(document)
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        #expect(try store.removeAccount(.claude, id: Self.claudeA))
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any]
        #expect(raw?["claude_paid_fallback_account_uuid"] == nil)
        #expect(raw?["claude_paid_fallback_account_uuid_denied"] == nil)
        #expect(raw?["paid_usage_allowed"] as? Bool == true)
        #expect(try store.load().claudePaidFallbackAccountUUID == nil)
    }

    @Test func removingANonPayerKeepsAParkedIDOfAnotherAccount() throws {
        var document = Self.document
        document.removeValue(forKey: "claude_paid_fallback_account_uuid")
        document["claude_paid_fallback_account_uuid_denied"] = Self.claudeA
        let (store, path) = try Self.store(document)
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        #expect(try store.removeAccount(.claude, id: Self.claudeB))
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any]
        #expect(raw?["claude_paid_fallback_account_uuid_denied"] as? String == Self.claudeA)
    }

    @Test func removingAnotherClaudeAccountKeepsThePaidSetting() throws {
        let (store, path) = try Self.store(Self.document)
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        #expect(try store.removeAccount(.claude, id: Self.claudeB))
        #expect(try store.load().claudePaidFallbackAccountUUID == Self.claudeA)
    }

    @Test func removingTheActiveCodexAccountClearsTheActiveID() throws {
        let (store, path) = try Self.store(Self.document)
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        #expect(try store.removeAccount(.codex, id: "acct-one"))
        let configuration = try store.load()
        #expect(configuration.codexProfiles.map(\.accountID) == ["acct-two"])
        #expect(configuration.activeCodexAccountID == nil)
        #expect(configuration.claudeProfiles.count == 2)
        // Written as null, not left out: other tools read this file.
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any]
        #expect((raw?["codex"] as? [String: Any])?["active_account_id"] is NSNull)
    }

    @Test func removingAStandbyCodexAccountKeepsTheActiveID() throws {
        let (store, path) = try Self.store(Self.document)
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        #expect(try store.removeAccount(.codex, id: "acct-two"))
        #expect(try store.load().activeCodexAccountID == "acct-one")
    }

    @Test func noMatchLeavesTheFileByteForByte() throws {
        let (store, path) = try Self.store(Self.document)
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let before = try Data(contentsOf: path)
        #expect(try store.removeAccount(.codex, id: "acct-none") == false)
        #expect(try store.removeAccount(.claude, id: "33333333-3333-4333-8333-333333333333") == false)
        #expect(try Data(contentsOf: path) == before)
    }
}
