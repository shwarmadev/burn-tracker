// `config`, `budget`, `permissions` and `allow|deny`: the settings a person or agent may change.
// All are answered here, by editing config.json's text under the
// config lock (ConfigurationStore.editText): a refused value changes nothing, and keys this
// file does not know are never printed and never changed.
import BurnAccounts
import Darwin
import Foundation

extension ControlCommandEntry {
    static let config = ControlCommandEntry(name: "config", usage: ["config list", "config get [key]", "config set <key> <value>", "config unset <key>"]) { arguments in
        switch (arguments.first, arguments.count) {
        case ("list", 1), ("get", 1): return .local { ControlSettings(context: $0).list() }
        case ("get", 2): return .local { ControlSettings(context: $0).get(arguments[1]) }
        case ("set", 3): return .local { ControlSettings(context: $0).set(arguments[1], arguments[2]) }
        case ("unset", 2): return .local { ControlSettings(context: $0).set(arguments[1], nil) }
        default: return nil
        }
    }

    static let budget = ControlCommandEntry(name: "budget", usage: ["budget", "budget set <amount> <CUR> [--usd-per-unit <rate>]", "budget clear"]) { arguments in
        switch arguments.first {
        case nil: return .local { ControlSettings(context: $0).showBudget() }
        case "clear" where arguments.count == 1: return .local { ControlSettings(context: $0).clearBudget() }
        case "set" where arguments.count == 3: return .local { ControlSettings(context: $0).setBudget(arguments[1], arguments[2], rate: nil) }
        case "set" where arguments.count == 5 && arguments[3] == "--usd-per-unit":
            return .local { ControlSettings(context: $0).setBudget(arguments[1], arguments[2], rate: arguments[4]) }
        default: return nil
        }
    }

    static let permissions = local("permissions") { ControlSettings(context: $0).permissions() }

    static let allow = powerEntry("allow", on: true)
    static let deny = powerEntry("deny", on: false)

    private static func powerEntry(_ name: String, on: Bool) -> ControlCommandEntry {
        let usage = on ? ["allow switching|reset-credits", "allow paid-usage [<claude email or ID>]"] : ["deny switching|reset-credits|paid-usage"]
        return ControlCommandEntry(name: name, usage: usage) { arguments in
            guard let first = arguments.first, let power = ControlPower(rawValue: first) else { return nil }
            // Only `allow paid-usage` names an account: the one that pays.
            if on, power == .paidUsage, arguments.count == 2 {
                return .local { ControlSettings(context: $0).allowPaidUsage(account: arguments[1]) }
            }
            guard arguments.count == 1 else { return nil }
            return .local { ControlSettings(context: $0).setPower(power, on: on) }
        }
    }
}

enum ControlPower: String, CaseIterable, Sendable {
    case switching
    case resetCredits = "reset-credits"
    case paidUsage = "paid-usage"

    /// The settings that turn it off, for `deny` and a first install.
    var off: [ConfigurationStore.TextEdit] {
        switch self {
        case .switching: [("usage_only", "true")]
        case .resetCredits: [("automatic_resets", "false"), ("track_reset_credits", "false")]
        case .paidUsage: [(paidUsageAllowedKey, "false")]
        }
    }
}

extension PaidBudget {
    var text: String {
        currency == "USD"
            ? "\(ControlSettings.number(amount)) USD a month"
            : "\(ControlSettings.number(amount)) \(currency) a month (US$\(ControlSettings.number(usd)) a month) at US$\(ControlSettings.number(usdPerCurrency)) per \(currency)"
    }
    /// The budget in US dollars, as Burn counts spend. Read back to the person, since the
    /// rate may be one an agent looked up. Rounded to cents.
    var usd: Double { (amount * usdPerCurrency * 100).rounded() / 100 }
}

/// Some configs hold the paying account's ID set aside under this key; `allow paid-usage` brings it back.
let deniedPaidAccountKey = "claude_paid_fallback_account_uuid_denied"
let paidAccountKey = "claude_paid_fallback_account_uuid"
let paidUsageAllowedKey = "paid_usage_allowed"

extension BurnConfiguration {
    var switching: Bool { !usageOnly }
    /// The permission and an account to pay with.
    var paid: Bool { paidUsageAllowed && claudePaidFallbackAccountUUID != nil }

    func claudeProfile(_ id: String) -> ClaudeProfile? {
        claudeProfiles.first { $0.accountUUID.caseInsensitiveCompare(id) == .orderedSame }
    }
}

@MainActor
struct ControlSettings {
    let context: ControlContext
    private var paths: AppPaths { AppPaths(home: context.home) }
    var user: uid_t = getuid()

    // MARK: config

    func list() -> ControlAnswer {
        guard let saved = saved() else { return unreadable }
        let rows = ControlConfigKey.allCases.map { ($0, row($0, saved)) }
        return ControlAnswer(ok: true, code: "config", message: "Burn's settings.", data: [
            "config": .object(Dictionary(uniqueKeysWithValues: rows.compactMap { key, row in row.value.map { (key.rawValue, $0) } })),
            "invalid": .array(rows.filter(\.1.invalid).map(\.0.rawValue).sorted().map(ControlJSON.string)),
        ]).withText(rows.map(\.1.text).joined(separator: "\n"))
    }

    func get(_ name: String) -> ControlAnswer {
        guard let key = ControlConfigKey(rawValue: name) else { return unknownKey(name) }
        guard let saved = saved() else { return unreadable }
        let row = row(key, saved)
        var data: [String: ControlJSON] = ["key": .string(name), "value": row.value ?? .null]
        if row.invalid { data["invalid"] = .bool(true) }
        return ControlAnswer(ok: true, code: "config", message: row.text, data: data)
    }

    /// Both readings of the file, or nil when the service cannot read it.
    private func saved() -> (state: BurnConfiguration, keys: SavedKeys)? {
        guard let data = try? store?.data(), let state = try? BurnConfiguration.decode(data),
              let keys = try? JSONDecoder().decode(SavedKeys.self, from: data) else { return nil }
        return (state, keys)
    }

    /// One setting. A value `set` would refuse is `invalid` and never printed: an old config could hold anything there.
    private func row(_ key: ControlConfigKey, _ saved: (state: BurnConfiguration, keys: SavedKeys)) -> (value: ControlJSON?, invalid: Bool, text: String) {
        let stored = saved.keys.values[key]
        let value = stored.flatMap { key.shown($0, user: user) }
        let inUse = key == .threshold ? ", Burn uses \(Self.number(saved.state.threshold))" : ""
        let text = value.map(Self.shown) ?? (stored == nil ? "(not set\(inUse))" : "(invalid\(inUse))")
        return (value, stored != nil && value == nil, "\(key.rawValue): \(text)")
    }

    /// `set` with a value, `unset` with nil.
    func set(_ name: String, _ value: String?) -> ControlAnswer {
        guard let key = ControlConfigKey(rawValue: name) else { return unknownKey(name) }
        var json: String?
        if let value {
            guard let checked = key.json(for: value, user: user) else {
                return ControlAnswer(ok: false, code: "bad_value", message: "\(key.rawValue) must be \(key.allowed).", fix: "Run `\(burn) config set \(key.rawValue) <value>` with an allowed value.", data: ["allowed": .string(key.allowed)])
            }
            json = checked
        }
        var answer = ControlAnswer(ok: true, code: value == nil ? "unset" : "set", message: value.map { "\(key.rawValue) is now \($0)." } ?? "\(key.rawValue) is back to its default.")
        if key == .claudeCLIPath || key == .codexCLIPath {
            // The service picks these CLIs when it starts (antigravity's is read every poll).
            answer.message += " Restart Burn to use it."
            answer.fix = "Run `\(restartService)`."
        }
        return editRead { _ in ([(key.rawValue, json)], answer) }.answer
    }

    private func unknownKey(_ name: String) -> ControlAnswer {
        let keys = ControlConfigKey.allCases.map(\.rawValue)
        if let command = ControlConfigKey.otherCommands[name] {
            return ControlAnswer(ok: false, code: "use_other_command", message: "\(name) has its own command.", fix: "Run \(command).")
        }
        // The key is not echoed: config never prints a key it does not know.
        return ControlAnswer(ok: false, code: "unknown_key", message: "That is not a setting Burn changes.", fix: "Use one of: \(keys.joined(separator: ", ")).", data: ["allowed": .array(keys.map(ControlJSON.string))])
    }

    // MARK: budget

    func showBudget() -> ControlAnswer {
        guard let state = state() else { return unreadable }
        guard let budget = state.paidBudget else {
            return ControlAnswer(ok: true, code: "budget", message: "No monthly budget is set. Set one with `\(burn) budget set <amount> <CUR>`.", data: ["budget": .null])
        }
        return ControlAnswer(ok: true, code: "budget", message: "The monthly budget is \(budget.text).", data: ["budget": Self.json(budget)])
    }

    func setBudget(_ amountText: String, _ currencyText: String, rate rateText: String?) -> ControlAnswer {
        guard let amount = Double(amountText), amount.isFinite, amount > 0 else {
            return ControlAnswer(ok: false, code: "bad_amount", message: "The amount must be a number above 0.", fix: "Run `\(burn) budget set <amount> <CUR>`.")
        }
        let currency = currencyText.uppercased()
        guard currency.count == 3, currency.allSatisfy({ $0.isASCII && $0.isUppercase }) else {
            return ControlAnswer(ok: false, code: "bad_currency", message: "The currency must be a three letter code, such as USD or AUD.", fix: "Run `\(burn) budget set <amount> <CUR>`.")
        }
        // A rate given is checked whatever the currency, so a typo never passes as unused.
        let given = rateText.flatMap(Double.init).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        if rateText != nil, given == nil {
            return ControlAnswer(ok: false, code: "bad_rate", message: "The rate must be a number above 0: the US dollars one \(currency) is worth.", fix: "Run `\(burn) budget set \(amountText) \(currency) --usd-per-unit <rate>`.")
        }
        let rate = currency == "USD" ? nil : given
        if currency != "USD", rate == nil {
            return ControlAnswer(ok: false, code: "needs_rate", message: "A budget in \(currency) needs the number of US dollars one \(currency) is worth.", fix: "Run `\(burn) budget set \(amountText) \(currency) --usd-per-unit <rate>`.")
        }
        guard let budget = PaidBudget(amount: amount, currency: currency, usdPerCurrency: rate) else {
            return ControlAnswer(ok: false, code: "bad_amount", message: "That budget is not valid.", fix: "Run `\(burn) budget set <amount> <CUR>`.")
        }
        // One write: the three keys never disagree.
        return editRead { state in
            var answer = ControlAnswer(ok: true, code: "set", message: "The monthly budget is now \(budget.text).", data: ["budget": Self.json(budget)])
            if !state.paid { answer.fix = "Paid usage is off. If the person wants it, run `\(burn) allow paid-usage`." }
            return ([("monthly_budget", Self.number(budget.amount)), ("currency", Self.quoted(budget.currency)), ("usd_per_currency", rate.map(Self.number))], answer)
        }.answer
    }

    /// The budget keys only: whether Burn may pay is `allow|deny paid-usage`'s to say.
    func clearBudget() -> ControlAnswer {
        edit { state in
            var answer = ControlAnswer(ok: true, code: "cleared", message: "The budget is cleared.")
            if let state {
                answer.message += " Paid usage is still \(state.paid ? "allowed" : "denied")."
                answer.data = ["paidUsage": .bool(state.paid)]
                if state.paid { answer.fix = "To stop paid usage, run `\(burn) deny paid-usage`." }
            } else {
                answer.message += Self.restUnreadable
            }
            return ([("monthly_budget", nil), ("currency", nil), ("usd_per_currency", nil)], answer)
        }.answer
    }

    // MARK: powers

    func permissions() -> ControlAnswer {
        guard let state = state() else { return unreadable }
        let rows = Self.powerRows(state)
        return ControlAnswer(
            ok: true,
            code: "permissions",
            message: rows.map { "\($0.name): \($0.allowed ? "allowed" : "denied")" }.joined(separator: ", ") + ".",
            data: ["permissions": .array(rows.map { row in
                var fields: [String: ControlJSON] = ["name": .string(row.name), "allowed": .bool(row.allowed), "effective": .bool(row.effective), "why": .string(row.why)]
                fields["account"] = row.accountJSON
                return .object(fields)
            })]
        ).withText(rows.map(\.text).joined(separator: "\n"))
    }

    struct PowerRow {
        let power: ControlPower
        var name: String { power.rawValue }
        let allowed: Bool
        let effective: Bool
        let why: String
        /// For paid-usage: the account that pays, saved or set aside. Email nil when it is not in Burn.
        var account: (id: String, email: String?)? = nil
        var accountJSON: ControlJSON? {
            account.map { .object(["id": .string($0.id), "email": $0.email.map(ControlJSON.string) ?? .null]) }
        }
        var text: String {
            let pays = account.map { " Paid account: \($0.email ?? "not in Burn") (\($0.id))." } ?? ""
            return "\(name): \(allowed ? "allowed" : "denied"), \(effective ? "in effect" : "not in effect"). \(why)\(pays)"
        }
    }

    func powerRows() -> [PowerRow] { state().map { Self.powerRows($0) } ?? [] }

    static func powerRows(_ state: BurnConfiguration) -> [PowerRow] {
        let switching = state.switching
        let resets = state.automaticResets
        let payer = state.claudePaidFallbackAccountUUID
        let enrolled = payer.flatMap(state.claudeProfile) != nil
        let paidWhy = !state.paid ? "Burn never starts paid usage, and leaves the paid account as soon as a plan has room."
            : !switching ? "Saved, but switching is off, so it does nothing."
            : !enrolled ? "Saved, but the paying account is no longer in Burn, so it does nothing."
            : state.paidBudget == nil ? "Burn may use the paid account. No budget is set, so it cannot warn about spend."
            : "Burn may use the paid account, and warns once when the month's spend reaches the budget."
        let account = (payer ?? state.parkedPaidAccountUUID).map { id in (id: id, email: state.claudeProfile(id)?.email) }
        return [
            PowerRow(power: .switching, allowed: switching, effective: switching, why: switching ? "Burn may switch accounts." : "Burn only watches."),
            PowerRow(power: .resetCredits, allowed: resets, effective: resets && switching, why: !resets ? "Burn never spends reset credits." : switching ? "Burn may spend reset credits when its plan says using one now beats letting it expire." : "Saved, but switching is off, so it does nothing."),
            PowerRow(power: .paidUsage, allowed: state.paid, effective: state.paid && switching && enrolled, why: paidWhy, account: account),
        ]
    }

    /// Always writes the key, so the file says what the person chose, and answers with the state that results.
    func setPower(_ power: ControlPower, on: Bool) -> ControlAnswer {
        switch (power, on) {
        case (.switching, true): allow(.switching) { _ in ([("usage_only", "false")], Self.allowed) }
        case (.paidUsage, true): allowPaidUsage(account: nil)
        case (.resetCredits, true):
            allow(.resetCredits) { state in
                guard state.switching || (state.automaticResets && state.trackResetCredits) else { return ([], Self.needsSwitching("Reset credits need")) }
                return ([("automatic_resets", "true"), ("track_reset_credits", "true")], Self.allowed)
            }
        // The paying account stays saved, so Burn knows which one to leave.
        case (_, false): deny(power)
        }
    }

    /// `allow paid-usage [account]`. Needs switching and a budget, unless that account pays already. With no account named:
    /// the saved or set-aside one, and with none saved, Burn's Claude account when it has just one.
    func allowPaidUsage(account named: String?) -> ControlAnswer {
        allow(.paidUsage) { state in
            let pays = state.claudePaidFallbackAccountUUID
            let stands = state.paid && (named == nil || (try? NamedAccount.claude(named!, in: state.claudeProfiles))?.accountUUID == pays)
            guard state.switching || stands else { return ([], Self.needsSwitching("Paid usage needs")) }
            guard state.paidBudget != nil || stands else {
                return ([], ControlAnswer(ok: false, code: "needs_budget", message: "Paid usage needs a monthly budget first.", fix: "Ask the person for an amount and currency, then run `\(burn) budget set <amount> <CUR>`, then this command again."))
            }
            let profile: ClaudeProfile
            if let named {
                do throws(CommandRefusal) { profile = try NamedAccount.claude(named, in: state.claudeProfiles) } catch {
                    return ([], error.answer)
                }
            } else {
                let profiles = state.claudeProfiles
                let saved = state.claudePaidFallbackAccountUUID ?? state.parkedPaidAccountUUID
                // A saved payer no longer in Burn is never swapped for another account unasked.
                guard let known = saved.map(state.claudeProfile) ?? (profiles.count == 1 ? profiles[0] : nil) else {
                    // An email two accounts share names neither.
                    let names = profiles.map { one in
                        profiles.filter { $0.email.caseInsensitiveCompare(one.email) == .orderedSame }.count > 1 ? one.accountUUID : one.email
                    }
                    return ([], ControlAnswer(
                        ok: false,
                        code: "needs_account",
                        message: (saved == nil ? "" : "The saved paying account is no longer in Burn. ")
                            + (names.isEmpty ? "Burn has no Claude account to pay with." : "Say which Claude account pays: \(names.joined(separator: ", "))."),
                        fix: names.isEmpty ? "Add one with `\(burn) add claude`." : "Ask the person, then run `\(burn) allow paid-usage <email or ID>`.",
                        data: ["accounts": .array(names.map(ControlJSON.string))]
                    ))
                }
                profile = known
            }
            return ([(paidAccountKey, Self.quoted(profile.accountUUID)), (paidUsageAllowedKey, "true"), (deniedPaidAccountKey, nil)], Self.allowed)
        }
    }

    private static let allowed = ControlAnswer(ok: true, code: "allowed", message: "")

    private static func needsSwitching(_ what: String) -> ControlAnswer {
        ControlAnswer(ok: false, code: "needs_switching", message: "\(what) switching allowed first.", fix: "Ask the person, then run `\(burn) allow switching`, then this command again.")
    }

    private func allow(_ power: ControlPower, _ plan: (BurnConfiguration) -> Plan) -> ControlAnswer {
        let (answer, changed) = editRead(plan)
        return answer.ok ? standing(power, changed ? "allowed" : "already") : answer
    }

    /// Works whatever else in the file is broken.
    private func deny(_ power: ControlPower) -> ControlAnswer {
        let denied = ControlAnswer(ok: true, code: "denied", message: "\(power.rawValue) is denied." + Self.restUnreadable)
        let (answer, changed) = edit { _ in (power.off, denied) }
        return answer.ok && state() != nil ? standing(power, changed ? "denied" : "already") : answer
    }

    /// Where the power stands now, in the words `permissions` uses.
    private func standing(_ power: ControlPower, _ code: String) -> ControlAnswer {
        let rows = powerRows()
        guard let row = rows.first(where: { $0.power == power }) else { return unreadable }
        var answer = ControlAnswer(ok: true, code: code, message: (code == "already" ? "Nothing changed. " : "") + row.text)
        answer.data["account"] = row.accountJSON
        let kept = rows.dropFirst().filter(\.allowed).map(\.name)
        if power == .switching, !row.allowed, !kept.isEmpty {
            answer.message += " \(kept.joined(separator: " and ")) stay saved but do nothing until switching is allowed again."
        }
        return answer
    }

    // MARK: reading and writing

    /// Nil where the service refuses the account folder too: a file in it says nothing about what Burn does.
    private var store: ConfigurationStore? {
        let paths = paths
        return paths.accountFolder.refusal == nil ? ConfigurationStore(path: paths.configuration) : nil
    }

    /// config.json as the service reads it. A missing file is a new install (every power off); nil is one that does
    /// not decode, and nothing is claimed from it.
    private func state() -> BurnConfiguration? { try? store?.load() }

    private var unreadable: ControlAnswer {
        paths.accountFolder.refusal.map(ControlAnswer.accountFolder) ?? .configUnreadable
    }

    private static let restUnreadable = " The rest of config.json could not be read, so Burn does nothing until it is fixed."

    private typealias Plan = (edits: [ConfigurationStore.TextEdit], answer: ControlAnswer)

    /// The one way these commands change config.json: read, decide and write inside one hold of the config lock.
    /// `plan` sees the file as it is under the lock, nil when it does not decode; a refusal writes nothing.
    private func edit(_ plan: (BurnConfiguration?) -> Plan) -> (answer: ControlAnswer, changed: Bool) {
        guard let store else { return (unreadable, false) }
        do {
            let saved = try store.editText { state in
                let (edits, answer) = plan(state)
                return (answer.ok ? edits : [], answer)
            }
            return (saved.result, saved.changed)
        } catch {
            var answer = unreadable
            if state() != nil {
                answer.message = "config.json could not be edited, so nothing was changed."
                answer.fix = "Run the command again, or ask the person to check they can write config.json."
            }
            return (answer, false)
        }
    }

    /// For a change that rests on what the file says now.
    private func editRead(_ plan: (BurnConfiguration) -> Plan) -> (answer: ControlAnswer, changed: Bool) {
        edit { $0.map(plan) ?? ([], unreadable) }
    }

    nonisolated static func quoted(_ value: String) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data("\"\"".utf8), as: UTF8.self)
    }

    /// 5000 prints as 5000, 0.65 as 0.65.
    nonisolated static func number(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : String(value)
    }

    nonisolated static func shown(_ value: ControlJSON) -> String {
        switch value {
        case .string(let text): text
        case .number(let value): number(value)
        default: "(invalid)"
        }
    }

    nonisolated static func json(_ budget: PaidBudget) -> ControlJSON {
        .object(["amount": .number(budget.amount), "currency": .string(budget.currency), "usdPerUnit": .number(budget.usdPerCurrency), "usd": .number(budget.usd)])
    }
}
