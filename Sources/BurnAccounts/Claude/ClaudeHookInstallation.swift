import Foundation

public enum ClaudeHookStatus: Equatable, Sendable {
    case installed
    case missing
    /// Claude Code's settings turn every hook off, so it runs none, `installed` or not.
    case disabled(installed: Bool)
}

/// Checks that Claude Code is set up to report rate limits to the Claude helper.
/// Burn writes `~/.claude/settings.json` only through `burn hook install|remove`
/// (`edit` below), and then only its own entry.
public enum ClaudeHookInstallation {
    /// The helper a hook command must run, matched against the binary's file name.
    public static let helperName = "burn-claude"
    /// Its path in a Burn.app. Install and remove name the same one: remove takes out only the command that matches it.
    public static func helper(in app: URL) -> String { app.appending(path: "Contents/MacOS/\(helperName)").path }
    public static let argumentMarker = "note-limit"

    /// The hook has to name a binary that can actually run. A command left pointing at a
    /// bundle that has moved or been replaced fails on every limit, which is worse than no
    /// hook at all: the session stalls and nothing tells the user why. Settings that can't be read hold no hook.
    public static func status(settings data: Data?) -> ClaudeHookStatus {
        guard let data, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .missing }
        let groups = (object["hooks"] as? [String: Any])?[event] as? [[String: Any]] ?? []
        let installed = groups.contains { group in
            guard group["matcher"] as? String == matcher else { return false }
            let hooks = group["hooks"] as? [[String: Any]] ?? []
            return hooks.contains { hook in
                guard let command = hook["command"] as? String, let binary = binaryPath(in: command) else { return false }
                return isPlain(hook) && runsHook(command, binary: binary) && FileManager.default.isExecutableFile(atPath: binary)
            }
        }
        if object["disableAllHooks"] as? Bool == true { return .disabled(installed: installed) }
        return installed ? .installed : .missing
    }

    /// Whether `command` runs the helper in hook mode. It must be byte for byte the documented form,
    /// `'<binary>' note-limit`: single quotes make the path literal to the shell, nothing is
    /// trimmed, and the binary is a clean absolute path (no PATH search, no `.`, `..`, empty
    /// or NUL parts) to a regular file with that name. Compared as UTF-8 bytes, and no
    /// apostrophe scalar allowed in the path, so Unicode equivalence or combining marks cannot
    /// hide a quote. Anything looser can read as installed while the shell runs something else.
    static func runsHook(_ command: String, binary: String) -> Bool {
        // Path parts as raw bytes, so a combining mark cannot fold a `.` part into a Character.
        let parts = binary.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        return binary.hasPrefix("/")
            && !binary.unicodeScalars.contains("'")
            && !binary.utf8.contains(0)
            && !parts.dropFirst().contains { $0.isEmpty || $0.elementsEqual(".".utf8) || $0.elementsEqual("..".utf8) }
            && parts.last?.elementsEqual(helperName.utf8) == true
            && command.utf8.elementsEqual(Self.command(helper: binary).utf8)
            && isRegularFile(binary)
    }

    /// The documented hook entry and nothing Claude Code would treat differently: a `command`
    /// hook with only `type`, `command` and `timeout` (no `args`, which changes how the command
    /// runs, and no `if` filter, which skips it).
    static func isPlain(_ hook: [String: Any]) -> Bool {
        hook["type"] as? String == "command"
            && Set(hook.keys).isSubset(of: ["type", "command", "timeout"])
    }

    /// A regular file once symlinks are followed, as exec sees it: not a directory or a FIFO.
    static func isRegularFile(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    /// What stands where the documented form, `'<binary>' note-limit`, has its binary. `runsHook` then checks it all.
    static func binaryPath(in command: String) -> String? {
        let bytes = command.utf8, end = "' \(argumentMarker)".utf8
        guard bytes.count > end.count, bytes.first == UInt8(ascii: "'"), bytes.suffix(end.count).elementsEqual(end)
        else { return nil }
        return String(bytes.dropFirst().dropLast(end.count))
    }
}

// MARK: Adding and removing Burn's entry (`burn hook install|remove`)

public enum ClaudeHookEdit: Equatable, Sendable {
    case install
    case remove
}

public enum ClaudeHookEditResult: Equatable, Sendable {
    /// Written. `backup` is the private copy of the file as it was; nil when there was no file.
    case changed(backup: URL?)
    /// Nothing to do: the entry was already there (install) or not there (remove).
    case already
    /// Nothing written: a hook runs Burn's helper but someone changed it (an extra key such as
    /// an `if` filter or a timeout, or another matcher). It is not Burn's to replace or remove.
    case customised
}

public enum ClaudeHookEditError: Error, Equatable, Sendable {
    /// Not valid JSON, not an object, or `hooks` / `StopFailure` of the wrong type. Nothing written.
    case settingsUnreadable
    /// The helper path cannot be written in the one form `status` accepts.
    case badHelper
    /// The file kept changing under the edit (Claude Code writing it). Nothing written.
    case settingsBusy
    /// The file is there but could not be read (permissions, say). Nothing written.
    case readFailed(String)
    case writeFailed(String)
}

extension ClaudeHookInstallation {
    /// Claude Code's user settings. The service runs under launchd without
    /// `CLAUDE_CONFIG_DIR`, so it always reads this file; the hook command writes the same one.
    public static func settingsFile(home: URL) -> URL {
        home.appending(path: ".claude/settings.json")
    }

    /// The exact hook command for `helper`, the documented form.
    public static func command(helper: String) -> String {
        "'\(helper)' \(argumentMarker)"
    }

    static let matcher = "rate_limit"
    static let event = "StopFailure"

    /// Adds or removes Burn's one entry (`StopFailure`, matcher `rate_limit`, a command hook
    /// running `helper` exactly) and nothing else. Every other key keeps its place and its exact
    /// text; the layout becomes Claude Code's own two-space one. Before writing, a 0600 backup
    /// of the file as it was goes beside it. A symlinked settings file is followed: the real file
    /// is replaced by rename and the link stays. Twice is `.already`. A changed copy of the
    /// hook (`.customised`) is left alone.
    ///
    /// `beforeCheck` runs once per attempt, after the backup and temp file are written and
    /// before the file is checked again: tests save the file there.
    public static func edit(
        _ edit: ClaudeHookEdit,
        helper: String,
        settings: URL,
        now: Date = Date(),
        beforeCheck: () -> Void = {}
    ) throws(ClaudeHookEditError) -> ClaudeHookEditResult {
        let command = command(helper: helper)
        if edit == .install, !runsHook(command, binary: helper) { throw .badHelper }
        let target = settings.resolvingSymlinksInPath()
        for _ in 0..<3 {
            let before = try snapshot(target)
            let updated = try updatedText(edit, command: command, original: before?.data)
            // Someone's changed copy of the hook is theirs: never added beside, never removed.
            let changedCopy = customised(command: command, original: before?.data)
            guard let updated else { return edit == .remove && changedCopy ? .customised : .already }
            if edit == .install, changedCopy { return .customised }
            // Only an attempt that replaces the file leaves anything beside it.
            var made: [URL] = []
            defer { for file in made { unlink(file.path) } }
            var backup: URL?
            if let before {
                let file = try writeBackup(before.data, beside: target, now: now)
                made.append(file)
                backup = file
            }
            let temp = try writeTemp(Data(updated.utf8), beside: target, modeFrom: before == nil ? nil : target)
            made.append(temp)
            beforeCheck()
            // The last step before the rename: if anything saved the file since it was read,
            // throw this attempt away and start again. The few microseconds between this check
            // and the rename cannot be closed, because Claude Code takes no lock on the file.
            if try snapshot(target) != before { continue }
            guard rename(temp.path, target.path) == 0 else {
                throw .writeFailed("could not replace \(target.lastPathComponent)")
            }
            made = []
            return .changed(backup: backup)
        }
        throw .settingsBusy
    }

    /// The file as it was read. Nil only when there is no file; any other failure to read it stops the edit.
    struct Snapshot: Equatable {
        let data: Data
        /// Its inode, then the seconds and nanoseconds of its modification time.
        let file: [Int]
    }

    static func snapshot(_ url: URL) throws(ClaudeHookEditError) -> Snapshot? {
        var info = stat()
        guard stat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw .readFailed("could not look at \(url.lastPathComponent) (errno \(errno))")
        }
        let data: Data
        do { data = try Data(contentsOf: url) } catch { throw .readFailed("could not read \(url.lastPathComponent)") }
        return Snapshot(data: data, file: [Int(truncatingIfNeeded: info.st_ino), info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec])
    }

    /// True when a hook runs `command` but is not Burn's exact entry.
    static func customised(command: String, original: Data?) -> Bool {
        guard let original, let text = String(data: original, encoding: .utf8), let root = try? OrderedJSON.parse(text),
              case .array(let entries)? = root["hooks"]?[event] else { return false }
        return entries.contains { entry in
            guard case .array(let list)? = entry["hooks"] else { return false }
            return list.contains { hook in
                hook["command"]?.stringValue == command && !(isOurs(hook, command: command) && entry["matcher"]?.stringValue == matcher)
            }
        }
    }

    /// Burn's exact hook: `type` "command" and `command`, and no other key.
    static func isOurs(_ hook: OrderedJSON, command: String) -> Bool {
        guard case .object(let pairs) = hook, pairs.count == 2 else { return false }
        return hook["type"]?.stringValue == "command" && hook["command"]?.stringValue == command
    }

    /// The new file text, or nil when there is nothing to change.
    static func updatedText(_ edit: ClaudeHookEdit, command: String, original: Data?) throws(ClaudeHookEditError) -> String? {
        var root: OrderedJSON = .object([])
        var trailingNewline = true
        if let original {
            guard (try? JSONSerialization.jsonObject(with: original)) is [String: Any],
                  let text = String(data: original, encoding: .utf8),
                  let parsed = try? OrderedJSON.parse(text),
                  case .object = parsed else { throw .settingsUnreadable }
            root = parsed
            trailingNewline = text.hasSuffix("\n")
        }
        var hooks = root["hooks"] ?? .object([])
        guard case .object = hooks else { throw .settingsUnreadable }
        let entries: [OrderedJSON]
        switch hooks[event] {
        case nil: entries = []
        case .array(let items)?: entries = items
        default: throw .settingsUnreadable
        }
        let ours: (OrderedJSON) -> Bool = { isOurs($0, command: command) }
        let isRateLimit: (OrderedJSON) -> Bool = { $0["matcher"]?.stringValue == matcher }
        let present = entries.contains { entry in
            guard isRateLimit(entry), case .array(let list)? = entry["hooks"] else { return false }
            return list.contains(where: ours)
        }
        var updated = entries
        switch edit {
        case .install:
            guard !present else { return nil }
            let hook: OrderedJSON = .object([OrderedJSON.Member(key: "\"type\"", value: .string("command")), OrderedJSON.Member(key: "\"command\"", value: .string(command))])
            // Joins an existing rate_limit entry when there is one with a plain hook list.
            if let index = updated.firstIndex(where: { entry in
                guard isRateLimit(entry), case .array? = entry["hooks"] else { return false }
                return true
            }), case .array(let list)? = updated[index]["hooks"] {
                updated[index].set("hooks", .array(list + [hook]))
            } else {
                updated.append(.object([OrderedJSON.Member(key: "\"matcher\"", value: .string(matcher)), OrderedJSON.Member(key: "\"hooks\"", value: .array([hook]))]))
            }
        case .remove:
            guard present else { return nil }
            updated = entries.compactMap { entry in
                guard isRateLimit(entry), case .array(let list)? = entry["hooks"], list.contains(where: ours) else { return entry }
                let kept = list.filter { !ours($0) }
                // Only a group exactly as Burn adds it (matcher and hooks, nothing else) goes
                // when it empties; one with other keys is someone's and keeps an empty list.
                if kept.isEmpty, case .object(let members) = entry, members.count == 2 { return nil }
                var copy = entry
                copy.set("hooks", .array(kept))
                return copy
            }
        }
        // Containers left empty by a remove go too, as they were before the install.
        hooks.set(event, updated.isEmpty ? nil : .array(updated))
        if case .object(let pairs) = hooks, pairs.isEmpty { root.set("hooks", nil) } else { root.set("hooks", hooks) }
        return root.text() + (trailingNewline ? "\n" : "")
    }

    /// `<file>.burn-backup-<time>`, 0600, never through an existing file or link.
    static func writeBackup(_ data: Data, beside target: URL, now: Date) throws(ClaudeHookEditError) -> URL {
        let stamp = Int(now.timeIntervalSince1970 * 1000)
        let backup = target.deletingLastPathComponent().appending(path: "\(target.lastPathComponent).burn-backup-\(stamp)")
        try writeNew(data, to: backup)
        return backup
    }

    /// Writes a new private file; fails if anything is already there, and leaves no part of one.
    static func writeNew(_ data: Data, to url: URL) throws(ClaudeHookEditError) {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw .writeFailed("could not create \(url.lastPathComponent) (errno \(errno))") }
        defer { close(descriptor) }
        let written = data.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        guard written == data.count, fsync(descriptor) == 0 else {
            unlink(url.path)
            throw .writeFailed("could not write \(url.lastPathComponent)")
        }
    }

    /// Writes a synced temp file beside `target` with the old file's mode (0600 for a new file).
    static func writeTemp(_ data: Data, beside target: URL, modeFrom existing: URL?) throws(ClaudeHookEditError) -> URL {
        let folder = target.deletingLastPathComponent()
        if existing == nil {
            do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
            catch { throw .writeFailed("could not create \(folder.lastPathComponent)") }
        }
        let temp = folder.appending(path: ".\(target.lastPathComponent).burn-\(UUID().uuidString)")
        try writeNew(data, to: temp)
        var info = stat()
        let mode = existing.flatMap { stat($0.path, &info) == 0 ? info.st_mode & 0o777 : nil } ?? 0o600
        guard chmod(temp.path, mode) == 0 else {
            unlink(temp.path)
            throw .writeFailed("could not set the mode of \(target.lastPathComponent)")
        }
        return temp
    }
}
