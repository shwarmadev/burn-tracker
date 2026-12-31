import Foundation
import Testing
@testable import BurnAccounts

/// Pins config.json bytes on disk. Other programs (the app, older builds, a person's own scripts) share this file, so
/// every writer leaves each value it does not change exactly as it was spelled.
@Suite("config.json on-disk goldens")
struct ConfigurationGoldenTests {
    /// Settings of someone's own beside Burn's.
    static let extraKeys = #"""
    {"interval":300,"threshold":97,"usage_only":false,"private_host":"example","private_port":8473,"codex":{"active_account_id":"acct-1","private_restart":{"interrupt_running":false}}}
    """#
    static let plain = #"{"interval":300,"threshold":97}"#
    static let unknownKey = #"{"interval":300,"future_field":{"keep":[1,"two",null]},"codex":{"future_codex_field":7}}"#

    /// Each update, the top-level key it changes and that key's new value.
    static let updates: [(update: ConfigurationUpdate, key: String, value: String)] = [
        (.init(activeCodexAccountID: "acct-2"), "codex", #"{"active_account_id":"acct-2""#),
        (.init(enrollClaudeProfile: ClaudeProfile(accountUUID: "uuid-1", email: "a@example.com")),
         "claude_profiles", #"[{"account_uuid":"uuid-1","email":"a@example.com"}]"#),
        (.init(enrollCodexProfile: CodexProfile(accountID: "acct-3", email: "b@example.com", plan: "pro")),
         "codex", #""account_id":"acct-3","email":"b@example.com","enrolled_at":"2027-01-15T08:00:00.000Z","plan":"pro""#),
    ]

    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func write(_ input: String, _ update: ConfigurationUpdate) throws -> String {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "config.json")
        try Data(input.utf8).write(to: path)
        try ConfigurationStore(path: path).update(update, now: Self.now)
        return try String(decoding: Data(contentsOf: path), as: UTF8.self)
    }

    @Test("a writer changes only its own key", arguments: 0..<updates.count, [extraKeys, plain, unknownKey])
    func onlyItsOwnKey(index: Int, input: String) throws {
        let change = Self.updates[index]
        let written = try write(input, change.update)
        let before = try ConfigurationText.entries(input).entries.map { ($0.key, input[$0.valueStart..<$0.valueEnd]) }
        let after = try ConfigurationText.entries(written).entries.map { ($0.key, written[$0.valueStart..<$0.valueEnd]) }
        for (key, value) in before where key != change.key {
            #expect(after.first { $0.0 == key }?.1 == value)
        }
        #expect(Set(after.map(\.0)) == Set(before.map(\.0)).union([change.key]))
        let value = try #require(after.first { $0.0 == change.key }?.1)
        let object = try JSONSerialization.jsonObject(with: Data(value.utf8), options: .fragmentsAllowed)
        let compact = String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed]),
                             as: UTF8.self)
        #expect(compact.contains(change.value))
        // What the changed value held and the writer doesn't own stays.
        for kept in [#""private_restart":{"interrupt_running":false}"#, #""future_codex_field":7"#]
        where change.key == "codex" && input.contains(kept) {
            #expect(compact.contains(kept))
        }
    }
}
