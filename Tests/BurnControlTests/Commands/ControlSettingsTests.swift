// `config`, `budget`, `permissions`, `allow|deny` against a scratch home. Nothing here starts a
// service or reads a login.
import BurnAccounts
import BurnProfile
import Foundation
import Testing
@testable import BurnControl

/// One saved value as JSON text, nil when the key is missing.
private func savedJSON(_ key: String, in text: String) -> String? {
    guard case .object(let fields)? = try? JSONDecoder().decode(ControlJSON.self, from: Data(text.utf8)), let value = fields[key] else { return nil }
    return (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/") }
}

@MainActor
struct ControlSettingsTests {
    let home: URL
    let settings: ControlSettings
    var file: URL { AppPaths(home: home).configuration }

    init() throws {
        home = FileManager.default.temporaryDirectory.appending(path: "settings-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: AppPaths(home: home).support, withIntermediateDirectories: true)
        settings = ControlSettings(context: ControlContext(folder: ControlFolder(home: home), home: home))
    }

    func write(_ text: String) throws {
        try Data(text.utf8).write(to: file)
    }

    func text() throws -> String {
        String(decoding: try Data(contentsOf: file), as: UTF8.self)
    }

    func row(_ name: String) -> ControlSettings.PowerRow? {
        settings.powerRows().first { $0.name == name }
    }

    // An old config with private keys, odd number spellings and an account entry.
    let oldConfig = """
    {"private_host": "secret-host", "interval": 300.0,
      "claude_profiles": [{"account_uuid": "11111111-1111-1111-1111-111111111111", "email": "a@example.com"}],
      "private_token": "do-not-print", "usage_only": true, "weekly_threshold": 97.50}

    """

    // MARK: one reading

    /// What a file means. Nil: nothing, since an account list in it is broken.
    struct Reading: Equatable {
        var switching = true, resets = true, paid = true
        var budget: Double? = 50
        var threshold = 96.0
    }

    nonisolated static let full = #"{"usage_only": false, "automatic_resets": true, "paid_usage_allowed": true, "claude_paid_fallback_account_uuid": "p1", "monthly_budget": 50, "threshold": 96, "claude_profiles": [{"account_uuid": "p1", "email": "pays@example.com"}]}"#

    /// `full` with one value replaced.
    nonisolated static func full(_ key: String, _ value: String) -> Data {
        let changed = full.replacing(try! Regex(#""\#(key)": ("[^"]*"|\[.*?\]|[^,}]+)"#), with: "\"\(key)\": \(value)")
        return Data(changed.utf8)
    }

    /// `full` with one more key.
    nonisolated static func more(_ key: String, _ value: String) -> Data {
        Data(#"{"\#(key)": \#(value), "#.utf8) + Data(full.dropFirst().utf8)
    }

    typealias File = (name: String, data: Data?, reading: Reading?)

    nonisolated static let files: [File] = [
        ("plain", Data(full.utf8), Reading()),
        ("no file", nil, Reading(switching: false, resets: false, paid: false, budget: nil, threshold: 98)),
        ("{}", Data("{}".utf8), Reading(switching: false, resets: false, paid: false, budget: nil, threshold: 98)),
        ("usage_only of the wrong type", full("usage_only", "\"no\""), Reading(switching: false)),
        ("automatic_resets of the wrong type", full("automatic_resets", "1"), Reading(resets: false)),
        ("paid_usage_allowed of the wrong type", full("paid_usage_allowed", "\"true\""), Reading(paid: false)),
        ("payer of the wrong type", full("claude_paid_fallback_account_uuid", "7"), Reading(paid: false)),
        ("monthly_budget of the wrong type", full("monthly_budget", "true"), Reading(budget: nil)),
        ("a budget whose rate is no number", more("currency", #""AUD", "usd_per_currency": true"#), Reading(budget: nil)),
        ("threshold of the wrong type", full("threshold", "\"97\""), Reading(threshold: 98)),
        ("threshold out of range", full("threshold", "90"), Reading(threshold: 95)),
        ("threshold past the range", full("threshold", "100"), Reading(threshold: 99)),
        ("a broken Claude account list", full("claude_profiles", "[7]"), nil),
        ("a broken Codex account list", more("codex", #"{"profiles": 5}"#), nil),
        ("not JSON", Data("{".utf8), nil),
        // What no command could edit means nothing either, so no power stays on that can't be denied.
        ("byte order mark", Data([0xEF, 0xBB, 0xBF]) + Data(full.utf8), nil),
        ("UTF-16", full.data(using: .utf16)!, nil),
        ("paid_usage_allowed twice", more("paid_usage_allowed", "false"), nil),
        ("a number too large to read", full("threshold", "1e309"), nil),
        ("a number too large to read, in a key Burn ignores", more("weekly_threshold", "1e309"), nil),
    ] + ["interval", "track_reset_credits", "currency", "usd_per_currency", "time_zone", "claude_cli_path", "codex_cli_path", "private_host", "other_computers"].map { key -> File in
        ("\(key) of the wrong type", more(key, "{}"), Reading())
    }

    /// The service, `permissions`, `config`, `budget` and doctor say the same about one file.
    @Test(arguments: files.indices)
    func everyCommandReadsTheFileAsTheServiceDoes(_ index: Int) throws {
        let (name, data, expected) = Self.files[index]
        try data?.write(to: file)
        let service = try? BurnConfiguration.decode(data ?? Data("{}".utf8))
        #expect(service.map { Reading(switching: $0.switching, resets: $0.automaticResets, paid: $0.paid, budget: $0.paidBudget?.amount, threshold: $0.threshold) } == expected, "\(name)")
        let doctor = ControlDoctor.configurationCheck(AppPaths(home: home), data: data)
        #expect(doctor.check.ok == (expected != nil), "\(name)")
        guard let expected else {
            #expect(doctor.check.needsPerson)
            for answer in [settings.permissions(), settings.list(), settings.get("threshold"), settings.showBudget()] {
                #expect(answer.code == "config_unreadable" && !answer.ok, "\(name)")
            }
            return
        }
        #expect(settings.powerRows().map(\.allowed) == [expected.switching, expected.resets, expected.paid], "\(name)")
        #expect(row("switching")?.effective == expected.switching, "\(name)")
        let budget = settings.showBudget().data["budget"]
        #expect(budget == (expected.budget.flatMap { PaidBudget(amount: $0, currency: nil, usdPerCurrency: nil) }.map(ControlSettings.json) ?? .null), "\(name)")
        // A value `config` refuses is not printed, and what Burn uses instead is, by doctor too.
        let threshold = settings.get("threshold"), used = ControlSettings.number(expected.threshold)
        let note = ControlDoctor.configValuesCheck(data, user: getuid()).problem
        if case .number(let value)? = threshold.data["value"] {
            #expect(value == expected.threshold && note?.contains("threshold") != true, "\(name)")
        } else {
            #expect(threshold.message.hasSuffix("Burn uses \(used))"), "\(name)")
            #expect((note?.hasSuffix("Burn uses \(used).") == true) == (threshold.data["invalid"] != nil), "\(name)")
        }
    }

    // MARK: config keys

    @Test(arguments: [
        ("time_zone", "Australia/Melbourne", "\"Australia/Melbourne\""),
        ("hotkey", "on", "\"on\""), ("hotkey", "Shift+Cmd+B", "\"shift+cmd+b\""), ("other_computers", "studio.local", "\"studio.local\""), ("other_computers", "studio,me@mini", "\"studio,me@mini\""),
        ("menu_bar", "numbers", "\"numbers\""), ("menu_bar", "dials", "\"dials\""),
        ("chart", "rate", "\"rate\""), ("chart", "room", "\"room\""), ("page_keys", "d,l,c", "\"d,l,c\""), ("page_keys", "G,1,t", "\"g,1,t\""),
        ("theme", "mac", "\"mac\""), ("theme", "light", "\"light\""), ("theme", "dark", "\"dark\""),
        ("threshold", "95", "95"), ("threshold", "97.5", "97.5"), ("threshold", "99", "99"),
    ])
    func goodValue(key: String, value: String, json: String) throws {
        let answer = settings.set(key, value)
        #expect(answer.ok && answer.code == "set")
        #expect(savedJSON(key, in: try text()) == json)
        #expect(settings.get(key).data["value"] != .null)
    }

    @Test(arguments: [
        ("time_zone", "Mars/Olympus"), ("time_zone", ""),
        ("hotkey", "yes"), ("hotkey", "cmd+c"), ("menu_bar", "words"), ("chart", "pie"),
        ("theme", "blue"),
        ("page_keys", "c,d"), ("page_keys", "c,d,c"), ("page_keys", "c,D,e,f"), ("page_keys", "c,d,é"), ("page_keys", "c, d,l"), ("page_keys", "c,d,"), ("other_computers", "-oProxyCommand=x"), ("other_computers", "studio,-oProxyCommand=x"), ("other_computers", "studio, mini"), ("other_computers", "studio,"), ("other_computers", "mini,mini"), ("other_computers", ""), ("threshold", "94"), ("threshold", "99.5"), ("threshold", "high"), ("threshold", "nan"),
        ("threshold", "-1"), ("threshold", "inf"),
        ("claude_cli_path", "claude"), ("codex_cli_path", "/no/such/codex"), ("antigravity_cli_path", "relative/agy"),
    ])
    func badValueChangesNothing(key: String, value: String) throws {
        try write(oldConfig)
        let answer = settings.set(key, value)
        #expect(!answer.ok && answer.code == "bad_value" && answer.exitCode == 1)
        #expect(answer.fix != nil && answer.data["allowed"] != nil)
        #expect(try text() == oldConfig)
    }

    @Test func cliPathNeedsTheChecksOfEveryCLIBurnRuns() throws {
        let tool = home.appending(path: "bin/claude")
        try FileManager.default.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: tool.path)
        #expect(settings.set("codex_cli_path", tool.path).code == "bad_value")
        // A system binary owned by root in root's folders passes.
        #expect(settings.set("antigravity_cli_path", "/bin/sh").code == "set")
    }

    @Test func setKeepsUnknownKeys() throws {
        try write(oldConfig)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        #expect(settings.set("threshold", "97").ok)
        #expect(settings.set("time_zone", "Australia/Melbourne").ok)
        #expect(settings.set("threshold", nil).code == "unset")
        let after = try text()
        // Everything but the one new key is as it was, byte for byte.
        #expect(after == oldConfig.replacingOccurrences(of: "\"weekly_threshold\": 97.50}", with: "\"weekly_threshold\": 97.50,\n  \"time_zone\": \"Australia/Melbourne\"}"))
        // Written 0600 even though it was 0640: config.json holds account details.
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func unsetOfEveryPositionKeepsValidJSON() throws {
        try write(#"{"hotkey": "on", "a": [1, {"b": "}"}], "time_zone": "UTC", "z": 1}"#)
        #expect(settings.set("hotkey", nil).ok)
        #expect(try text() == #"{"a": [1, {"b": "}"}], "time_zone": "UTC", "z": 1}"#)
        #expect(settings.set("time_zone", nil).ok)
        #expect(try text() == #"{"a": [1, {"b": "}"}], "z": 1}"#)
        // A number last before a newline ends at the newline.
        try write("{\"a\": 1,\r\n  \"threshold\": 96\n}\n")
        #expect(settings.set("threshold", "97").ok)
        #expect(try text() == "{\"a\": 1,\r\n  \"threshold\": 97\n}\n")
        try write(#"{"hotkey": "off"}"#)
        #expect(settings.set("hotkey", nil).ok)
        #expect((try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])?.isEmpty == true)
    }

    @Test func setNeverPrintsAccounts() throws {
        try write(oldConfig)
        for answer in [settings.list(), settings.get("time_zone"), settings.get("private_token"), settings.get("claude_profiles"), settings.set("private_host", "x")] {
            for printed in [answer.json, answer.text] {
                #expect(!printed.contains("example.com"))
                #expect(!printed.contains("do-not-print"))
                #expect(!printed.contains("secret-host"))
                #expect(!printed.contains("private_token"))
                #expect(!printed.contains("private_host"))
            }
        }
        #expect(settings.get("private_token").code == "unknown_key")
        // The retired switch points too.
        for key in ["five_hour_threshold", "weekly_threshold", "codex"] { #expect(settings.set(key, "97").code == "unknown_key") }
    }

    @Test func otherCommandKeysPointThere() {
        for key in ["usage_only", "automatic_resets", "monthly_budget", "currency", "claude_paid_fallback_account_uuid"] {
            let answer = settings.set(key, "1")
            #expect(answer.code == "use_other_command" && answer.fix?.contains("`burn ") == true)
        }
        #expect(settings.set("usage_only", "1").fix == "Run `burn allow switching` or `burn deny switching`.")
    }

    @Test func aFileTheServiceCannotReadIsNotChanged() throws {
        let broken = "{\(Self.brokenKey)}"
        try write(broken)
        #expect(settings.set("hotkey", "on").code == "config_unreadable")
        #expect(try text() == broken)
    }

    // MARK: budget

    @Test func budgetInOtherCurrencyNeedsRate() throws {
        try write(oldConfig)
        #expect(settings.setBudget("5000", "AUD", rate: nil).code == "needs_rate")
        #expect(settings.setBudget("5000", "AUD", rate: "0").code == "bad_rate")
        // A rate given is checked even where none is needed, before anything is written.
        #expect(settings.setBudget("100", "USD", rate: "garbage").code == "bad_rate")
        #expect(settings.setBudget("100", "USD", rate: "nan").code == "bad_rate")
        #expect(settings.setBudget("100", "AUD", rate: "-1").code == "bad_rate")
        #expect(settings.setBudget("0", "USD", rate: nil).code == "bad_amount")
        #expect(settings.setBudget("lots", "USD", rate: nil).code == "bad_amount")
        // Finite as typed, but not in US cents: the answer could not be written.
        #expect(settings.setBudget("1e308", "USD", rate: nil).code == "bad_amount")
        #expect(settings.setBudget("1e200", "AUD", rate: "1e200").code == "bad_amount")
        #expect(settings.setBudget("10", "AUDX", rate: nil).code == "bad_currency")
        #expect(try text() == oldConfig)
        let set = settings.setBudget("5000", "aud", rate: "0.65")
        #expect(set.code == "set")
        let after = try text()
        #expect(savedJSON("monthly_budget", in: after) == "5000")
        #expect(savedJSON("currency", in: after) == "\"AUD\"")
        #expect(savedJSON("usd_per_currency", in: after) == "0.65")
        #expect(settings.showBudget().message.contains("5000 AUD"))
        // The US$ amount the gate uses is read back, for the person to say yes to.
        #expect(set.message.contains("US$3250 a month") && settings.showBudget().message.contains("US$3250 a month"))
        #expect(settings.showBudget().data["budget"] == .object(["amount": .number(5000), "currency": .string("AUD"), "usdPerUnit": .number(0.65), "usd": .number(3250)]))
        // US dollars need no rate, and an old rate goes.
        #expect(settings.setBudget("100", "USD", rate: nil).code == "set")
        #expect(savedJSON("usd_per_currency", in: try text()) == nil)
    }

    /// Setting or clearing the budget never changes whether Burn may pay, even with an unrelated key of the wrong type.
    @Test(arguments: [true, false, nil])
    func aBudgetNeverTouchesPermission(_ allowed: Bool?) throws {
        let key = #""claude_paid_fallback_account_uuid": "dddddddd-0000-0000-0000-000000000001", "#
            + (allowed.map { #""paid_usage_allowed": \#($0), "# } ?? "")
        let saved = allowed.map { "\($0)" }
        try write("{" + key + #""usage_only": false}"#)
        #expect(settings.setBudget("100", "USD", rate: nil).fix?.contains("allow paid-usage") == (allowed == true ? nil : true))
        #expect(savedJSON("paid_usage_allowed", in: try text()) == saved)
        try write("{" + key + #""monthly_budget": 100, "automatic_resets": "maybe"}"#)
        let answer = settings.clearBudget()
        #expect(answer.code == "cleared" && answer.data["paidUsage"] == .bool(allowed == true))
        #expect(answer.message.hasSuffix(allowed == true ? "still allowed." : "still denied."))
        #expect(savedJSON("monthly_budget", in: try text()) == nil)
        #expect(savedJSON("paid_usage_allowed", in: try text()) == saved)
    }

    // MARK: powers

    @Test func resetCreditsNeedSwitching() throws {
        let refused = settings.setPower(.resetCredits, on: true)
        #expect(refused.code == "needs_switching" && !refused.ok)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try write(#"{"usage_only": false}"#)
        #expect(settings.setPower(.resetCredits, on: true).code == "allowed")
        let after = try text()
        #expect(savedJSON("automatic_resets", in: after) == "true")
        #expect(savedJSON("track_reset_credits", in: after) == "true")
        #expect(settings.setPower(.resetCredits, on: false).code == "denied")
        #expect(savedJSON("track_reset_credits", in: try text()) == "false")
    }

    /// Asking again answers `already`, exit 0, and writes nothing, whatever the power needed the first time.
    @Test func anApprovalThatChangesNothingSaysAlready() throws {
        let payer = #""claude_paid_fallback_account_uuid": "bbbbbbbb-0000-0000-0000-000000000001", "claude_profiles": [{"account_uuid": "bbbbbbbb-0000-0000-0000-000000000001", "email": "solo@example.com"}]"#
        for watching in [false, true] {
            let on = #"{"usage_only": \#(watching), "automatic_resets": true, "track_reset_credits": true, "paid_usage_allowed": true, \#(payer)}"#
            try write(on)
            let resets = settings.setPower(.resetCredits, on: true)
            #expect(resets.code == "already" && resets.exitCode == 0)
            #expect(resets.message.hasPrefix("Nothing changed. reset-credits: allowed, \(watching ? "not in" : "in") effect."))
            let paid = settings.setPower(.paidUsage, on: true)
            #expect(paid.code == "already" && paid.exitCode == 0)
            #expect(paid.data["account"] == .object(["id": .string("bbbbbbbb-0000-0000-0000-000000000001"), "email": .string("solo@example.com")]))
            #expect(settings.setPower(.switching, on: !watching).code == "already")
            #expect(try text() == on)
        }
        // Off because its key is missing: the first deny writes it down, the second has nothing to do.
        try write(#"{"hotkey": "on"}"#)
        for code in ["denied", "already"] {
            #expect(settings.setPower(.paidUsage, on: false).code == code)
            #expect(settings.setPower(.resetCredits, on: false).code == code)
            #expect(settings.setPower(.switching, on: false).code == code)
        }
    }

    /// An approval that changes something needs what a first one does, whatever is already on.
    @Test func aChangedApprovalNeedsWhatAFirstOneDoes() throws {
        func file(_ rest: String) -> String {
            let profiles = ["a", "b"].map { #"{"account_uuid": "\#($0)", "email": "\#($0)@example.com"}"# }
            return #"{"paid_usage_allowed": true, "claude_paid_fallback_account_uuid": "A", "claude_profiles": [\#(profiles.joined(separator: ", "))], \#(rest)}"#
        }
        for (rest, code) in [(#""usage_only": false"#, "needs_budget"), (#""usage_only": true, "monthly_budget": 10"#, "needs_switching")] {
            try write(file(rest))
            #expect(settings.allowPaidUsage(account: "b").code == code)
            #expect(try text() == file(rest))
            #expect(settings.allowPaidUsage(account: "a").ok)
        }
        try write(#"{"usage_only": true, "automatic_resets": true, "track_reset_credits": false}"#)
        #expect(settings.setPower(.resetCredits, on: true).code == "needs_switching")
    }

    /// What is missing is named, and then the same command works.
    @Test func aRefusedPowerSaysToRunTheCommandAgain() throws {
        #expect(settings.setPower(.resetCredits, on: true).fix == "Ask the person, then run `burn allow switching`, then this command again.")
        #expect(settings.setPower(.paidUsage, on: true).fix?.hasSuffix("then this command again.") == true)
        try write(#"{"usage_only": false}"#)
        #expect(settings.setPower(.paidUsage, on: true).fix?.hasSuffix("then this command again.") == true)
    }

    @Test func paidUsageNeedsBudget() throws {
        try write(#"{"usage_only": false, "claude_paid_fallback_account_uuid_denied": "44444444-4444-4444-4444-444444444444", "claude_profiles": [{"account_uuid": "44444444-4444-4444-4444-444444444444", "email": "p@example.com"}]}"#)
        let refused = settings.setPower(.paidUsage, on: true)
        #expect(refused.code == "needs_budget" && refused.fix?.contains("budget set") == true)
        #expect(settings.setBudget("50", "USD", rate: nil).ok)
        #expect(settings.setPower(.paidUsage, on: true).code == "allowed")
        #expect(try BurnConfiguration.decode(Data(contentsOf: file)).claudePaidFallbackAccountUUID == "44444444-4444-4444-4444-444444444444")
        #expect(row("paid-usage")?.effective == true)
        // Deny keeps which account, and allow brings the same one back.
        #expect(settings.setPower(.paidUsage, on: false).code == "denied")
        #expect(try BurnConfiguration.decode(Data(contentsOf: file)).claudePaidFallbackAccountUUID == "44444444-4444-4444-4444-444444444444")
        #expect(try BurnConfiguration.decode(Data(contentsOf: file)).paidUsageAllowed == false)
        #expect(row("paid-usage")?.allowed == false)
        #expect(settings.setPower(.paidUsage, on: true).code == "allowed")
        #expect(try BurnConfiguration.decode(Data(contentsOf: file)).paidUsageAllowed == true)
        #expect(try BurnConfiguration.decode(Data(contentsOf: file)).claudePaidFallbackAccountUUID == "44444444-4444-4444-4444-444444444444")
    }

    static let twoAccounts = """
    {"usage_only": false, "monthly_budget": 50, "claude_profiles": [
      {"account_uuid": "AAAAAAAA-0000-0000-0000-000000000001", "email": "one@example.com"},
      {"account_uuid": "aaaaaaaa-0000-0000-0000-000000000002", "email": "two@example.com"}]}
    """

    func paidID() throws -> String? {
        try BurnConfiguration.decode(Data(contentsOf: file)).claudePaidFallbackAccountUUID
    }

    @Test func paidUsageWithNoAccountSaysSo() throws {
        try write(#"{"usage_only": false, "monthly_budget": 50}"#)
        let none = settings.allowPaidUsage(account: nil)
        #expect(none.code == "needs_account" && !none.ok)
        try write(Self.twoAccounts)
        let two = settings.setPower(.paidUsage, on: true)
        #expect(two.code == "needs_account" && two.message.contains("one@example.com") && two.message.contains("two@example.com"))
        #expect(two.data["accounts"] == .array([.string("one@example.com"), .string("two@example.com")]))
        #expect(try text() == Self.twoAccounts)
        #expect(settings.allowPaidUsage(account: "three@example.com").code == "no_such_account")
        #expect(try text() == Self.twoAccounts)
    }

    /// An email two accounts share names neither, so they are listed by ID.
    @Test func accountsSharingAnEmailAreListedByID() throws {
        try write(Self.twoAccounts.replacingOccurrences(of: "two@example.com", with: "One@example.com"))
        let answer = settings.allowPaidUsage(account: nil)
        #expect(answer.data["accounts"] == .array([.string("AAAAAAAA-0000-0000-0000-000000000001"), .string("aaaaaaaa-0000-0000-0000-000000000002")]))
        #expect(answer.message.contains("aaaaaaaa-0000-0000-0000-000000000002") && !answer.message.contains("one@example.com"))
        #expect(answer.fix?.contains("<email or ID>") == true)
    }

    @Test func paidUsageNamesItsAccount() throws {
        try write(Self.twoAccounts)
        // By email, any case; the ID is saved as Burn has it.
        let byEmail = settings.allowPaidUsage(account: "TWO@example.com")
        #expect(byEmail.code == "allowed" && byEmail.message.contains("two@example.com"))
        #expect(byEmail.data["account"] == .object(["id": .string("aaaaaaaa-0000-0000-0000-000000000002"), "email": .string("two@example.com")]))
        #expect(try paidID() == "aaaaaaaa-0000-0000-0000-000000000002")
        // By ID, which replaces the saved one.
        #expect(settings.allowPaidUsage(account: "aaaaaaaa-0000-0000-0000-000000000001").code == "allowed")
        #expect(try paidID() == "AAAAAAAA-0000-0000-0000-000000000001")
        let rows = settings.permissions()
        #expect(rows.json.contains("one@example.com") && rows.json.contains("AAAAAAAA-0000-0000-0000-000000000001"))
        // Deny sets it aside; allow with no account brings the same one back.
        #expect(settings.setPower(.paidUsage, on: false).code == "denied")
        #expect(settings.permissions().json.contains("one@example.com"))
        #expect(settings.setPower(.paidUsage, on: true).code == "allowed")
        #expect(try paidID() == "AAAAAAAA-0000-0000-0000-000000000001")
    }

    @Test func paidUsageUsesTheOnlyAccount() throws {
        try write(#"{"usage_only": false, "monthly_budget": 50, "claude_profiles": [{"account_uuid": "bbbbbbbb-0000-0000-0000-000000000001", "email": "solo@example.com"}]}"#)
        #expect(settings.allowPaidUsage(account: nil).code == "allowed")
        #expect(try paidID() == "bbbbbbbb-0000-0000-0000-000000000001")
    }

    @Test func hotkeyAsABoolShowsOnOrOff() throws {
        try write(#"{"hotkey": true}"#)
        #expect(settings.get("hotkey").data["value"] == .string("on"))
        try write(#"{"hotkey": false}"#)
        #expect(settings.get("hotkey").message == "hotkey: off")
    }

    @Test func switchingOffLeavesTheOthersSavedButNotEffective() throws {
        try write(#"{"usage_only": true, "automatic_resets": true, "paid_usage_allowed": true, "claude_paid_fallback_account_uuid": "55555555-5555-5555-5555-555555555555"}"#)
        #expect(row("reset-credits").map { $0.allowed && !$0.effective } == true)
        #expect(row("paid-usage").map { $0.allowed && !$0.effective } == true)
        #expect(row("paid-usage")?.why.contains("switching is off") == true)
    }

    /// The last command counts, and each answers for itself.
    @Test func theLastWordOnSwitchingStands() throws {
        for last in [true, false] {
            try write(#"{"usage_only": \#(last)}"#)
            #expect(settings.setPower(.switching, on: !last).code == "already")
            #expect(settings.setPower(.switching, on: last).code == (last ? "allowed" : "denied"))
            #expect(savedJSON("usage_only", in: try text()) == "\(!last)")
        }
    }

    /// A link in place of the account folder: the service refuses it, so nothing here may read or change it and say it
    /// counts.
    @Test func aRefusedAccountFolderIsNeitherReadNorChanged() throws {
        try write(#"{"usage_only": false, "paid_usage_allowed": true}"#)
        let before = try text()
        let real = AccountFolder.folder(home: home), moved = home.appending(path: "moved")
        try FileManager.default.moveItem(at: real, to: moved)
        try FileManager.default.createSymbolicLink(at: real, withDestinationURL: moved)
        let why = try #require(AppPaths(home: home).accountFolder.refusal)

        let answers = [settings.list(), settings.get("chart"), settings.set("chart", "room"), settings.set("chart", nil),
                       settings.showBudget(), settings.setBudget("10", "USD", rate: nil), settings.clearBudget(),
                       settings.permissions(), settings.setPower(.paidUsage, on: false), settings.setPower(.resetCredits, on: true),
                       settings.setPower(.switching, on: false), settings.setPower(.switching, on: true)]
        for answer in answers {
            #expect(!answer.ok && answer.code == "account_folder" && answer.needsPerson == true)
            #expect(answer.message.hasPrefix(why))
        }
        #expect(try text() == before)
    }

    /// A known key holding the wrong type shows as invalid, never its value.
    @Test func aKnownKeyOfTheWrongTypeIsInvalidNotPrinted() throws {
        try write(#"{"hotkey": {"private_token": "do-not-print"}, "time_zone": ["do-not-print"], "threshold": "do-not-print"}"#)
        for answer in [settings.list(), settings.get("hotkey"), settings.get("time_zone"), settings.get("threshold")] {
            #expect(!answer.json.contains("do-not-print") && !answer.message.contains("do-not-print"))
            #expect(!answer.json.contains("private_token") && !answer.text.contains("private_token"))
        }
        #expect(settings.list().text.contains("hotkey: (invalid)"))
        #expect(settings.list().data["invalid"] == .array(["hotkey", "threshold", "time_zone"].map(ControlJSON.string)))
        #expect(settings.get("hotkey").message == "hotkey: (invalid)")
    }

    /// A saved payer that is no longer in Burn does nothing, and allow with no name asks.
    @Test func aPayerNoLongerInBurnIsNotEffective() throws {
        try write(Self.twoAccounts.replacingOccurrences(of: #""monthly_budget": 50,"#, with: #""monthly_budget": 50, "paid_usage_allowed": true, "claude_paid_fallback_account_uuid": "cccccccc-0000-0000-0000-000000000009","#))
        #expect(row("paid-usage").map { $0.allowed && !$0.effective } == true)
        #expect(row("paid-usage")?.why.contains("no longer in Burn") == true)
        #expect(settings.permissions().json.contains("cccccccc-0000-0000-0000-000000000009"), "named by ID")
        let before = try text()
        let answer = settings.allowPaidUsage(account: nil)
        #expect(answer.code == "needs_account" && answer.message.contains("no longer in Burn") && answer.message.contains("two@example.com"))
        #expect(try text() == before)
        // Set aside by deny, then gone from Burn, with only one other account: it still asks, never
        // swaps in the other account unasked.
        try write(#"{"usage_only": false, "monthly_budget": 50, "claude_paid_fallback_account_uuid_denied": "cccccccc-0000-0000-0000-000000000009", "claude_profiles": [{"account_uuid": "bbbbbbbb-0000-0000-0000-000000000001", "email": "solo@example.com"}]}"#)
        let parked = try text()
        let onlyOne = settings.allowPaidUsage(account: nil)
        #expect(onlyOne.code == "needs_account" && onlyOne.message.contains("no longer in Burn") && onlyOne.message.contains("solo@example.com"))
        #expect(try text() == parked)
        // Naming it works.
        #expect(settings.allowPaidUsage(account: "solo@example.com").code == "allowed")
        #expect(try paidID() == "bbbbbbbb-0000-0000-0000-000000000001")
    }

    /// Malformed JSON is refused with nothing changed, every command.
    @Test(arguments: [#"{"a": 1"#, #"{"a": 1} trailing"#, #"{"a": 1}{"b": 2}"#, "[1, 2]", "", "not json"])
    func malformedJSONIsNeverChanged(_ broken: String) throws {
        try write(broken)
        #expect(settings.set("hotkey", "on").code == "config_unreadable")
        #expect(settings.set("hotkey", nil).code == "config_unreadable")
        #expect(settings.setBudget("5", "USD", rate: nil).code == "config_unreadable")
        #expect(settings.clearBudget().code == "config_unreadable")
        #expect(settings.setPower(.paidUsage, on: false).code == "config_unreadable")
        #expect(try text() == broken)
    }

    /// The Codex account list is in `codex`, so the service cannot read a file with this in it.
    static let brokenKey = #""codex": 5"#

    /// Taking paid usage away works on the raw key even when another setting is broken, so
    /// repairing that setting later never turns paid usage back on.
    @Test func denyPaidUsageWorksWithABrokenUnrelatedKey() throws {
        try write(#"{"usage_only": false, "monthly_budget": 50, "claude_paid_fallback_account_uuid": "dddddddd-0000-0000-0000-000000000001", "# + Self.brokenKey + "}")
        #expect(settings.setPower(.paidUsage, on: false).code == "denied")
        let after = try text()
        #expect(savedJSON("paid_usage_allowed", in: after) == "false")
        // Repaired: paid usage stays off, and the account that bills is still known.
        let repaired = after.replacingOccurrences(of: Self.brokenKey, with: #""codex": {}"#)
        #expect(try BurnConfiguration.decode(Data(repaired.utf8)).paidUsageAllowed == false)
        #expect(try BurnConfiguration.decode(Data(repaired.utf8)).claudePaidFallbackAccountUUID == "dddddddd-0000-0000-0000-000000000001")
        try write(#"{"monthly_budget": 50, "# + Self.brokenKey + "}")
        for answer in [settings.setPower(.paidUsage, on: false), settings.clearBudget()] {
            #expect(answer.ok && answer.message.hasSuffix("so Burn does nothing until it is fixed."))
        }
        #expect(savedJSON("monthly_budget", in: try text()) == nil)
    }

    /// Taken away on the raw keys; giving a power still needs a file the service can read.
    @Test(arguments: [(ControlPower.resetCredits, ["automatic_resets", "track_reset_credits"], "false"), (.switching, ["usage_only"], "true")])
    func denyWorksWithABrokenUnrelatedKey(power: ControlPower, keys: [String], value: String) throws {
        try write(#"{"usage_only": false, "automatic_resets": true, "track_reset_credits": true, "# + Self.brokenKey + "}")
        for _ in 0..<2 {
            let answer = settings.setPower(power, on: false)
            #expect(answer.code == "denied" && answer.ok)
            for key in keys { #expect(savedJSON(key, in: try text()) == value) }
        }
        #expect(!settings.setPower(power, on: true).ok)
    }

    /// The service picks the Claude and Codex CLIs when it starts, so the answer says to restart.
    @Test func cliPathSaysRestartBurn() throws {
        for key in ["claude_cli_path", "codex_cli_path"] {
            let answer = settings.set(key, "/bin/sh")
            #expect(answer.ok && answer.message.contains("Restart Burn to use it."))
            #expect(answer.fix?.contains("launchctl") == true)
        }
        // Antigravity's is read every poll.
        #expect(settings.set("antigravity_cli_path", "/bin/sh").message.contains("Restart") == false)
    }

    /// The text scanner edits plain UTF-8 only. Any other file is refused, never answered as denied while the power
    /// stays on.
    @Test(arguments: ["bom", "utf16", "utf16be", "badUTF8"])
    func denyRefusesAFileItCannotScan(_ kind: String) throws {
        let json = #"{"usage_only": false, "automatic_resets": true, "monthly_budget": 50, "claude_paid_fallback_account_uuid": "eeeeeeee-0000-0000-0000-000000000001"}"#
        let data: Data = switch kind {
        case "bom": Data([0xEF, 0xBB, 0xBF]) + Data(json.utf8)
        case "utf16": json.data(using: .utf16)!
        case "utf16be": json.data(using: .utf16BigEndian)!
        default: Data(json.replacingOccurrences(of: "\"usage_only\"", with: "\"x\": \"#\", \"usage_only\"").utf8).map { $0 == UInt8(ascii: "#") ? 0xFF : $0 }.reduce(into: Data()) { $0.append($1) }
        }
        try data.write(to: file)
        for answer in [settings.setPower(.paidUsage, on: false), settings.clearBudget(), settings.setPower(.resetCredits, on: false)] {
            #expect(!answer.ok && answer.message.hasSuffix("nothing was changed."))
        }
        #expect(try Data(contentsOf: file) == data)
    }

    /// `allow reset-credits` sets both flags: tracking off is not allowed yet.
    @Test func allowResetCreditsSetsBothFlags() throws {
        try write(#"{"usage_only": false, "automatic_resets": true, "track_reset_credits": false}"#)
        #expect(settings.setPower(.resetCredits, on: true).code == "allowed")
        #expect(savedJSON("track_reset_credits", in: try text()) == "true")
    }

    /// An unreadable config claims nothing: an error. Missing: off.
    @Test func anUnreadableConfigClaimsNothing() throws {
        // Missing: a new install, and the answer is written down.
        #expect(settings.setPower(.paidUsage, on: false).code == "denied")
        try write(#"{"usage_only": true}"#)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        #expect(settings.setPower(.switching, on: false).code == "config_unreadable")
        #expect(settings.permissions().code == "config_unreadable")
    }

    /// An editor's save between our read and the rename is never lost: the edit starts over.
    @Test func anEditorSaveDuringTheEditIsKept() throws {
        try write(#"{"a": 1}"#)
        let store = ConfigurationStore(path: file)
        var saves = 0
        try store.editText { _ in
            saves += 1
            if saves == 1 { try? Data(#"{"a": 2}"#.utf8).write(to: file) }
            return ([("hotkey", #""on""#)], ())
        }
        #expect(saves == 2)
        #expect(savedJSON("a", in: try text()) == "2")
        #expect(savedJSON("hotkey", in: try text()) == #""on""#)
        // Saved over every time: a plain error, the editor's text kept.
        #expect(throws: ConfigurationStoreError.changedWhileEditing) {
            try store.editText { _ in
                try? Data("{\"b\": \(UUID().hashValue)}".utf8).write(to: file)
                return ([("hotkey", #""off""#)], ())
            }
        }
        #expect(savedJSON("hotkey", in: try text()) == nil)
    }

    /// An invalid time zone or CLI path string is never printed, only "invalid" and the key.
    @Test func anInvalidStringIsNotPrinted() throws {
        try write(#"{"time_zone": "do-not-print", "claude_cli_path": "do-not-print/x", "codex_cli_path": "/no/such/do-not-print", "antigravity_cli_path": "/bin/sh"}"#)
        for answer in [settings.list(), settings.get("time_zone"), settings.get("claude_cli_path"), settings.get("codex_cli_path")] {
            #expect(!answer.json.contains("do-not-print") && !answer.message.contains("do-not-print"))
        }
        #expect(settings.list().data["invalid"] == .array(["claude_cli_path", "codex_cli_path", "time_zone"].map(ControlJSON.string)))
        #expect(settings.get("antigravity_cli_path").data["value"] == .string("/bin/sh"))
    }

    @Test func commandLines() {
        for line in [["config", "list"], ["config", "get"], ["config", "get", "hotkey"], ["config", "set", "hotkey", "on"], ["config", "unset", "hotkey"],
                     ["budget"], ["budget", "clear"], ["budget", "set", "10", "USD"], ["budget", "set", "10", "AUD", "--usd-per-unit", "0.6"],
                     ["permissions"], ["allow", "switching"], ["deny", "paid-usage"], ["allow", "paid-usage", "a@example.com"], ["allow", "reset-credits", "--json"]] {
            guard case .command(.local, _) = ControlCommand.invocation(from: line) else {
                Issue.record("\(line) did not parse")
                continue
            }
        }
        for line in [["config"], ["config", "set", "hotkey"], ["budget", "set", "10"], ["budget", "set", "10", "AUD", "--rate", "1"], ["allow"], ["allow", "everything"], ["deny", "paid-usage", "a@example.com"], ["allow", "switching", "a@example.com"], ["permissions", "all"]] {
            guard case .badUsage = ControlCommand.invocation(from: line) else {
                Issue.record("\(line) should be bad usage")
                continue
            }
        }
    }
}
