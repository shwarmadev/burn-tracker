import Foundation
import Testing
@testable import BurnAccounts

@Suite("Shared configuration persistence")
struct ConfigurationStoreTests {
    /// A store on a file holding `text`, or on no file yet.
    private func store(_ text: String? = nil) throws -> (ConfigurationStore, URL) {
        let directory = try temporaryDirectory()
        let path = directory.appending(path: "config.json")
        if let text { try Data(text.utf8).write(to: path) }
        return (ConfigurationStore(path: path), path)
    }

    @Test("loads defaults on a fresh machine with no config file")
    func loadsDefaultsWhenFileMissing() throws {
        let (store, path) = try store()
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }

        let configuration = try store.load()

        #expect(configuration.claudeProfiles.isEmpty)
        #expect(configuration.codexProfiles.isEmpty)
    }

    @Test("an update keeps the enrolled profiles and unknown fields beside and inside the key it changes")
    func keepsNestedValues() throws {
        let (store, path) = try store(
            #"{"claude_profiles":[{"account_uuid":"c1","email":"claude@example.com"}],"usage_only":true,"future_field":{"keep":true},"codex":{"profiles":[{"account_id":"x1","email":"codex@example.com","plan":"pro"}],"future_codex_field":true}}"#
        )
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }

        try store.update(.init(activeCodexAccountID: "x1"))

        let configuration = try store.load()
        #expect(configuration.activeCodexAccountID == "x1")
        #expect(configuration.claudeProfiles.map(\.accountUUID) == ["c1"])
        #expect(configuration.codexProfiles.map(\.accountID) == ["x1"])
        let raw = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        #expect(raw["usage_only"] as? Bool == true)
        #expect((raw["future_field"] as? [String: Bool])?["keep"] == true)
        #expect((raw["codex"] as? [String: Any])?["future_codex_field"] as? Bool == true)
        #expect(try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? Int == 0o600)
    }

    @Test("a writer waits for the one that holds config.lock, then saves")
    func waitsForTheLock() async throws {
        let (store, path) = try store("{}")
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let holder = try LockHolder(path.deletingLastPathComponent().appending(path: "config.lock"))
        let write = Task.detached { try store.update(.init(activeCodexAccountID: "x1")) }

        try await Task.sleep(for: .milliseconds(200))
        #expect(try Data(contentsOf: path) == Data("{}".utf8))
        holder.stop()
        try await write.value
        #expect(try store.load().activeCodexAccountID == "x1")
    }

    @Test("reads and edits a file with a comma before a closing bracket, as JSONSerialization does")
    func trailingCommas() throws {
        let text = #"{"other":[1,],"usage_only":true,}"#
        #expect(try ConfigurationText.read(Data(text.utf8)) == text)
        #expect(try ConfigurationText.apply((key: "usage_only", json: "false"), to: text) == #"{"other":[1,],"usage_only":false,}"#)
        #expect(try ConfigurationText.apply((key: "threshold", json: nil), to: #"{"threshold":98 , }"#) == "{ }")
    }

    @Test("enrols a Codex profile as standby with an enrolment timestamp")
    func enrolsCodexProfile() throws {
        let (store, path) = try store(
            #"{"codex":{"active_account_id":"x1","profiles":[{"account_id":"x1","email":"codex@example.com","plan":"pro"}],"future_codex_field":true}}"#
        )
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }

        try store.update(
            .init(enrollCodexProfile: CodexProfile(accountID: "y1", email: "new@example.com", plan: "plus")),
            now: Date(timeIntervalSince1970: 1_800_000_000)
        )

        let configuration = try store.load()
        #expect(configuration.codexProfiles.map(\.accountID) == ["x1", "y1"])
        #expect(configuration.codexProfiles.last?.plan == "plus")
        #expect(configuration.activeCodexAccountID == "x1")
        let raw = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        let codex = try #require(raw["codex"] as? [String: Any])
        #expect(codex["future_codex_field"] as? Bool == true)
        #expect((codex["profiles"] as? [[String: Any]])?.last?["enrolled_at"] as? String == "2027-01-15T08:00:00.000Z")
    }

    @Test("re-enrolling a Codex profile updates it in place and keeps its original fields")
    func replacesExistingCodexProfile() throws {
        let (store, path) = try store(
            #"{"codex":{"profiles":[{"account_id":"x1","email":"old@example.com","plan":"plus","enrolled_at":"2026-01-01T00:00:00Z"}]}}"#
        )
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }

        try store.update(
            .init(enrollCodexProfile: CodexProfile(accountID: "x1", email: "new@example.com", plan: "pro"))
        )

        let configuration = try store.load()
        #expect(configuration.codexProfiles == [CodexProfile(accountID: "x1", email: "new@example.com", plan: "pro")])
        let raw = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any]
        )
        let profiles = try #require((raw["codex"] as? [String: Any])?["profiles"] as? [[String: Any]])
        #expect(profiles.count == 1)
        #expect(profiles[0]["enrolled_at"] as? String == "2026-01-01T00:00:00Z")
    }

    @Test("enrols a Claude profile into an empty configuration")
    func enrolsClaudeProfile() throws {
        let (store, path) = try store()
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let profile = ClaudeProfile(
            accountUUID: "aaaaaaaa-0000-4000-8000-000000000001",
            email: "claude@example.com"
        )

        try store.update(.init(enrollClaudeProfile: profile))

        #expect(try store.load().claudeProfiles == [profile])
    }

    @Test("re-enrolling a Claude profile matches its UUID case-insensitively")
    func replacesExistingClaudeProfile() throws {
        let (store, path) = try store(
            #"{"claude_profiles":[{"account_uuid":"AAAAAAAA-0000-4000-8000-000000000001","email":"old@example.com","keychain_service":"an older build's"}]}"#
        )
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let profile = ClaudeProfile(
            accountUUID: "aaaaaaaa-0000-4000-8000-000000000001",
            email: "new@example.com"
        )

        try store.update(.init(enrollClaudeProfile: profile))

        #expect(try store.load().claudeProfiles == [profile])
        // A field this build doesn't use stays in the file.
        #expect(try String(contentsOf: path, encoding: .utf8).contains("an older build's"))
    }
}
