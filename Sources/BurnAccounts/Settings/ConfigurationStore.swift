import BurnCore
import Darwin
import Foundation

public struct ConfigurationUpdate: Equatable, Sendable {
    /// Nil leaves it as it is, as with the two profiles.
    public let activeCodexAccountID: String?
    /// Adds the profile, or updates the existing entry with the same account (case-insensitive UUID).
    public let enrollClaudeProfile: ClaudeProfile?
    /// Adds the profile as standby, or updates the existing entry with the same account ID.
    /// Never changes `active_account_id`; the user switches explicitly afterwards.
    public let enrollCodexProfile: CodexProfile?

    public init(
        activeCodexAccountID: String? = nil,
        enrollClaudeProfile: ClaudeProfile? = nil,
        enrollCodexProfile: CodexProfile? = nil
    ) {
        self.activeCodexAccountID = activeCodexAccountID
        self.enrollClaudeProfile = enrollClaudeProfile
        self.enrollCodexProfile = enrollCodexProfile
    }
}

public struct ConfigurationStore: Sendable {
    private let path: URL
    private let lockPath: URL

    public init(path: URL) {
        self.path = path
        lockPath = path.deletingLastPathComponent().appending(path: "config.lock")
    }

    /// A fresh machine has no config file yet; that is an empty configuration, not an error.
    public func data() throws -> Data {
        FileManager.default.fileExists(atPath: path.path) ? try Data(contentsOf: path) : Data("{}".utf8)
    }

    public func load() throws -> BurnConfiguration { try BurnConfiguration.decode(data()) }

    public func update(_ update: ConfigurationUpdate, now: Date = Date()) throws {
        try editDocument { document in
            var codex = document["codex"] as? [String: Any] ?? [:]
            if let accountID = update.activeCodexAccountID { codex["active_account_id"] = accountID }
            if let profile = update.enrollCodexProfile {
                var profiles = codex["profiles"] as? [[String: Any]] ?? []
                Self.upsert(
                    &profiles,
                    matching: { $0["account_id"] as? String == profile.accountID },
                    fields: [
                        "account_id": profile.accountID,
                        "email": profile.email,
                        "plan": profile.plan,
                    ],
                    insertOnly: ["enrolled_at": Self.timestamp(now)]
                )
                codex["profiles"] = profiles
            }
            if update.activeCodexAccountID != nil || update.enrollCodexProfile != nil {
                document["codex"] = codex
            }
            if let profile = update.enrollClaudeProfile {
                var profiles = document["claude_profiles"] as? [[String: Any]] ?? []
                Self.upsert(
                    &profiles,
                    matching: {
                        ($0["account_uuid"] as? String)?
                            .caseInsensitiveCompare(profile.accountUUID) == .orderedSame
                    },
                    fields: [
                        "account_uuid": profile.accountUUID,
                        "email": profile.email,
                    ]
                )
                document["claude_profiles"] = profiles
            }
        }
    }

    /// Changes the settings as one document, and writes only the top-level values that came out different, through
    /// `editText`: the rest of the file keeps its bytes.
    @discardableResult
    func editDocument<Result>(_ change: (inout [String: Any]) throws -> Result) throws -> Result {
        try editText { _ in
            guard let before = try JSONSerialization.jsonObject(with: data()) as? [String: Any]
            else { throw ConfigurationStoreError.invalidDocument }
            var after = before
            let result = try change(&after)
            let keys = Set(before.keys).union(after.keys).sorted()
            return (try keys.compactMap { key in
                // Compared as JSON: to Foundation, a 0 someone wrote by hand equals the `false` it should become.
                let old = try before[key].map(Self.text), new = try after[key].map(Self.text)
                return old == new ? nil : (key, new)
            }, result)
        }.result
    }

    private static func text(_ value: Any) throws -> String {
        let options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .fragmentsAllowed]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: value, options: options), as: UTF8.self)
        return json.replacingOccurrences(of: "\n", with: "\n  ")
    }

    /// Updates the first matching entry in place (keeping any fields the app does not own,
    /// such as legacy `enrolled_at`), otherwise appends `fields` plus `insertOnly`.
    private static func upsert(
        _ profiles: inout [[String: Any]],
        matching: ([String: Any]) -> Bool,
        fields: [String: Any],
        insertOnly: [String: Any] = [:]
    ) {
        if let index = profiles.firstIndex(where: matching) {
            profiles[index].merge(fields) { _, updated in updated }
        } else {
            profiles.append(fields.merging(insertOnly) { current, _ in current })
        }
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    func withExclusiveLock<Result>(_ operation: () throws -> Result) throws -> Result {
        let lock = try ApplicationLock.acquire(at: lockPath, waiting: true)
        defer { lock.release() }
        return try operation()
    }
}

public enum ConfigurationStoreError: LocalizedError {
    /// Not what `ConfigurationText.read` takes.
    case invalidDocument
    /// Another program kept saving config.json while `editText` tried to change it.
    case changedWhileEditing

    public var errorDescription: String? {
        switch self {
        case .invalidDocument: "it must be one JSON object, in plain UTF-8, with each setting once and no number too large to read"
        case .changedWhileEditing: "another program kept saving it"
        }
    }
}

// Edits single top-level keys in config.json's own text, for `burn config|budget|allow|deny`.
// Every byte outside the edited values stays as it was (unknown keys, number spellings, order).
extension ConfigurationStore {
    /// One change: the key, and its new JSON text (nil removes the key).
    public typealias TextEdit = (key: String, json: String?)

    /// The service's reading of config.json, taken under the config lock, so it sees a whole
    /// write from `editText` or `update`, never half of one.
    public func loadLocked() throws -> BurnConfiguration {
        try withExclusiveLock { try load() }
    }

    /// Read, decide and write in one hold of the config lock. `plan` gets the file as the service reads it (nil when
    /// it does not decode) and returns the edits and a result; `changed` says whether they changed a byte. The edited
    /// text must be one JSON object, then it is renamed into place, always 0600. A symlinked config.json is written
    /// through to its target and stays a symlink. A file that is not one JSON object is refused with nothing changed,
    /// even when there are no edits.
    ///
    /// Writers that take the config lock (the service, burn-control) never lose a save. An editor
    /// that does not may save while this runs: the file is compared with what was read as the last
    /// step before the rename, and a change starts over from the new text, at most 3 times, then
    /// `changedWhileEditing`. What is not covered: a save that lands in the moment between that
    /// last compare and the rename (one file read, no lock can close it) is replaced.
    @discardableResult
    public func editText<Result>(_ plan: (BurnConfiguration?) throws -> ([TextEdit], Result)) throws -> (result: Result, changed: Bool) {
        try withExclusiveLock {
            for _ in 0..<3 {
                if let saved = try editOnce(plan) { return saved }
            }
            throw ConfigurationStoreError.changedWhileEditing
        }
    }

    /// One pass of `editText`, under its lock. Nil: the file changed before the rename.
    private func editOnce<Result>(_ plan: (BurnConfiguration?) throws -> ([TextEdit], Result)) throws -> (result: Result, changed: Bool)? {
        let target = path.resolvingSymlinksInPath()
        let fileExists = FileManager.default.fileExists(atPath: target.path)
        let before = fileExists ? try Data(contentsOf: target) : Data("{\n}\n".utf8)
        var text = try ConfigurationText.read(before)
        let (edits, result) = try plan(try? BurnConfiguration.decode(before))
        for edit in edits {
            text = try ConfigurationText.apply(edit, to: text)
        }
        let after = Data(text.utf8)
        _ = try ConfigurationText.read(after)
        guard after != before else { return (result, false) }
        let directory = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporaryPath = directory.appending(path: ".\(target.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporaryPath) }
        try PrivateAtomicFile.create(after, at: temporaryPath)
        // The last step before the rename, with nothing else in between.
        guard Self.unchanged(target, since: fileExists ? before : nil) else { return nil }
        guard rename(temporaryPath.path, target.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return (result, true)
    }

    /// config.json still holds `before` (nil: still missing).
    private static func unchanged(_ target: URL, since before: Data?) -> Bool {
        let current = FileManager.default.fileExists(atPath: target.path) ? try? Data(contentsOf: target) : nil
        return current == before
    }
}

/// A small scanner over a JSON object's text: where each top-level key and value sits. As lenient as JSONSerialization,
/// which takes a comma before a closing bracket; OrderedJSON's strict parser would refuse a hand-edited file Burn reads.
enum ConfigurationText {
    struct Entry {
        let key: String
        let keyStart: String.Index
        let valueStart: String.Index
        let valueEnd: String.Index
    }

    /// The one test of what config.json may be, for reading and for editing: one JSON object that parses whole, in
    /// UTF-8 with no byte order mark or NUL, with no top-level key twice.
    static func read(_ data: Data) throws -> String {
        guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any],
              !data.starts(with: [0xEF, 0xBB, 0xBF]), !data.contains(0), let text = String(data: data, encoding: .utf8)
        else { throw ConfigurationStoreError.invalidDocument }
        let keys = try entries(text).entries.map(\.key)
        guard Set(keys).count == keys.count else { throw ConfigurationStoreError.invalidDocument }
        return text
    }

    /// The top-level entries and the index of the closing brace. Throws when the text is not
    /// one object (the full parse after the edit is the real check).
    static func entries(_ text: String) throws -> (entries: [Entry], close: String.Index) {
        var i = text.startIndex
        func skipSpace() { while i < text.endIndex, text[i].isWhitespace { i = text.index(after: i) } }
        func skipString() throws {
            guard i < text.endIndex, text[i] == "\"" else { throw ConfigurationStoreError.invalidDocument }
            i = text.index(after: i)
            while i < text.endIndex, text[i] != "\"" {
                if text[i] == "\\" { i = text.index(after: i); guard i < text.endIndex else { break } }
                i = text.index(after: i)
            }
            guard i < text.endIndex else { throw ConfigurationStoreError.invalidDocument }
            i = text.index(after: i)
        }
        func skipValue() throws {
            guard i < text.endIndex else { throw ConfigurationStoreError.invalidDocument }
            switch text[i] {
            case "\"": try skipString()
            case "{", "[":
                var depth = 0
                repeat {
                    guard i < text.endIndex else { throw ConfigurationStoreError.invalidDocument }
                    switch text[i] {
                    case "\"": try skipString(); continue
                    case "{", "[": depth += 1
                    case "}", "]": depth -= 1
                    default: break
                    }
                    i = text.index(after: i)
                } while depth > 0
            default:
                while i < text.endIndex, !text[i].isWhitespace, !",}]".contains(text[i]) { i = text.index(after: i) }
            }
        }
        skipSpace()
        guard i < text.endIndex, text[i] == "{" else { throw ConfigurationStoreError.invalidDocument }
        i = text.index(after: i)
        var found: [Entry] = []
        while true {
            skipSpace()
            guard i < text.endIndex else { throw ConfigurationStoreError.invalidDocument }
            if text[i] == "}" { return (found, i) }
            if text[i] == "," { i = text.index(after: i); continue }
            let keyStart = i
            try skipString()
            let literal = String(text[keyStart..<i])
            guard let key = try? JSONSerialization.jsonObject(with: Data(literal.utf8), options: .fragmentsAllowed) as? String else {
                throw ConfigurationStoreError.invalidDocument
            }
            skipSpace()
            guard i < text.endIndex, text[i] == ":" else { throw ConfigurationStoreError.invalidDocument }
            i = text.index(after: i)
            skipSpace()
            let valueStart = i
            try skipValue()
            found.append(Entry(key: key, keyStart: keyStart, valueStart: valueStart, valueEnd: i))
        }
    }

    static func apply(_ edit: ConfigurationStore.TextEdit, to text: String) throws -> String {
        let (entries, close) = try entries(text)
        var text = text
        if let index = entries.firstIndex(where: { $0.key == edit.key }) {
            let entry = entries[index]
            if let json = edit.json {
                text.replaceSubrange(entry.valueStart..<entry.valueEnd, with: json)
            } else if index + 1 < entries.count {
                text.removeSubrange(entry.keyStart..<entries[index + 1].keyStart)
            } else if index > 0 {
                text.removeSubrange(entries[index - 1].valueEnd..<entry.valueEnd)
            } else {
                // With the comma that may trail it: `{,}` can't be read.
                let comma = text[entry.valueEnd..<close].lastIndex(of: ",")
                text.removeSubrange(entry.keyStart..<(comma.map(text.index(after:)) ?? entry.valueEnd))
            }
        } else if let json = edit.json {
            let key = String(decoding: try JSONSerialization.data(withJSONObject: edit.key, options: .fragmentsAllowed), as: UTF8.self)
            if let last = entries.last {
                text.insert(contentsOf: ",\n  \(key): \(json)", at: last.valueEnd)
            } else {
                text.insert(contentsOf: "\n  \(key): \(json)\n", at: close)
            }
        }
        return text
    }
}
