// The one answer shape every `burn-control` command gives, for people and agents alike.
// With `--json` it prints as one JSON object on the last line of stdout; without, its
// `message` (and `fix`, when there is one) print as text.
import Foundation

/// A JSON value, for the extra fields an answer carries (`data`). Never holds a login,
/// token, code or a file's contents: accounts are named by email and ID only.
public enum ControlJSON: Codable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([ControlJSON])
    case object([String: ControlJSON])
    case null

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([ControlJSON].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: ControlJSON].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

public struct ControlAnswer: Equatable, Sendable {
    public var ok: Bool
    /// A fixed word an agent can branch on (`done`, `not_running`, `bad_usage`, ...). Each
    /// command documents its own in docs/control.md.
    public var code: String
    /// One sentence for a person.
    public var message: String
    /// What to run or ask next. Present whenever `ok` is false.
    public var fix: String?
    /// True when only the person can do the fix (click a button, sign in).
    public var needsPerson: Bool?
    /// The command's own fields, printed beside the ones above. A key that clashes with one
    /// of them is dropped.
    public var data: [String: ControlJSON]
    /// The process exit code. Not printed: 0 done, 1 the action failed, 2 bad usage or setup,
    /// 3 the service is not running (or is too old for the command), 4 no answer in time,
    /// 130 interrupted.
    public var exitCode: Int32

    public init(ok: Bool, code: String, message: String, fix: String? = nil, needsPerson: Bool? = nil, data: [String: ControlJSON] = [:], exitCode: Int32? = nil) {
        self.ok = ok
        self.code = code
        self.message = message
        self.fix = fix
        self.needsPerson = needsPerson
        self.data = data
        self.exitCode = exitCode ?? (ok ? 0 : 1)
    }

    static let reservedKeys: Set<String> = ["ok", "code", "message", "fix", "needsPerson"]

    /// One line, keys sorted, no pretty printing.
    public var json: String {
        var fields = data.filter { !Self.reservedKeys.contains($0.key) }
        fields["ok"] = .bool(ok)
        fields["code"] = .string(code)
        fields["message"] = .string(message)
        // `fix` is always there when `ok` is false; an older service's failure has none.
        if let fix = fix ?? (ok ? nil : "Check `\(burn) status`.") { fields["fix"] = .string(fix) }
        if let needsPerson { fields["needsPerson"] = .bool(needsPerson) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Encoding plain JSON values cannot fail.
        let data = (try? encoder.encode(fields)) ?? Data(#"{"ok":false,"code":"internal","message":"The answer could not be written."}"#.utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// Printed instead of `message` without `--json`, for a command whose text is longer
    /// than one sentence (`status`, `help`, `paths`). Never in the JSON.
    public var textOverride: String? = nil

    /// The text a person sees without `--json`.
    public var text: String {
        [textOverride ?? message, fix].compactMap(\.self).joined(separator: "\n")
    }

    /// Text goes to stdout for an answer (exit 0 or 1) and to stderr for usage, setup and
    /// service problems. JSON always goes to stdout.
    public var textGoesToStandardError: Bool { exitCode > 1 }
}

extension ControlAnswer {
    /// Bad arguments. Exit 2.
    static func badUsage(_ message: String = "That is not a \(burn) command.") -> ControlAnswer {
        ControlAnswer(ok: false, code: "bad_usage", message: message, fix: "Run `\(burn) help`.", exitCode: 2)
    }

    /// The service is not running, or has not answered for a while. Exit 3.
    static let notRunning = ControlAnswer(
        ok: false,
        code: "not_running",
        message: "Burn's service is not running.",
        fix: "Run `\(burn) setup`.",
        exitCode: 3
    )

    /// Nobody picked the request up in time, so the command took it back. Exit 3.
    static let takenBack = ControlAnswer(
        ok: false,
        code: notRunning.code,
        message: "Burn's service is not running or not answering. The request was taken back.",
        fix: notRunning.fix,
        exitCode: notRunning.exitCode
    )

    /// The service took the request and dropped it unanswered: it is an older build that does
    /// not know the command. Exit 3.
    static let updateNeeded = ControlAnswer(
        ok: false,
        code: "update_needed",
        message: "The running Burn service is too old for this command.",
        fix: "Run `\(burn) setup`, then try again.",
        exitCode: 3
    )

    /// The account folder can't be used, so nothing is read from it or saved into it.
    static func accountFolder(_ refusal: String) -> ControlAnswer {
        ControlAnswer(ok: false, code: "account_folder", message: "\(refusal) Nothing was changed.",
                      fix: "Fix the account folder, then run the command again.", needsPerson: true)
    }

    /// config.json is there but does not read as the service reads it.
    static let configUnreadable = ControlAnswer(
        ok: false,
        code: "config_unreadable",
        message: "config.json could not be read as Burn's settings, so nothing was changed.",
        fix: "Fix config.json by hand, or ask the person.",
        needsPerson: true
    )

    /// No one account in Burn matches the name given.
    static func noSuchAccount(_ message: String) -> ControlAnswer {
        ControlAnswer(ok: false, code: "no_such_account", message: message, fix: "Run `\(burn) status` to see the accounts in Burn.")
    }

    /// The request never reached the service: a full disk, or a folder that can't be written.
    static let notSent = ControlAnswer(
        ok: false, code: "failed", message: "The request could not be written.", fix: "Check `\(burn) status`."
    )

    /// The service's answer to a request. An older service sends no `code`.
    init(_ response: ControlResponse) {
        self.init(
            ok: response.ok,
            code: response.code ?? (response.ok ? "done" : "failed"),
            message: response.message,
            fix: response.fix,
            needsPerson: response.needsPerson,
            data: response.data ?? [:]
        )
    }
}

/// Why a command was not run, as the answer to give.
struct CommandRefusal: Error {
    let answer: ControlAnswer

    init(_ answer: ControlAnswer) { self.answer = answer }
    init(message: String) { answer = ControlAnswer(ok: false, code: "failed", message: message) }
}
