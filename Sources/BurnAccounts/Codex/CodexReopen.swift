// After a Codex switch, finds the apps whose `codex app-server` still runs on the old login, so
// Burn can say "Reopen <app>". Detection only: it never signals or restarts anything.
import Darwin
import Foundation

/// A process Burn may name in the reopen line. From another process's environment only
/// CODEX_HOME is kept.
public struct CodexServerCandidate: Equatable, Sendable {
    public let pid: Int32
    public let ppid: Int32
    public let uid: uid_t
    /// Kernel start time, to the microsecond.
    public let startedAt: Date
    /// The kernel's exec path.
    public let executablePath: String
    public let arguments: [String]
    /// Nil when the variable is unset.
    public let codexHome: String?
    /// Has a controlling terminal: it was started from a shell, not by an app.
    public internal(set) var hasTerminal = false
}

/// One step up the parent chain.
public struct CodexProcessParent: Equatable, Sendable {
    public let ppid: Int32
    public let executablePath: String
    public internal(set) var hasTerminal = false
}

/// Where the old servers run. `reopen`: apps that started a server themselves, so reopening
/// them is safe. `startAgain`: apps (or "the terminal") where Codex was started from a shell;
/// closing those would close the person's other work, so they only start Codex again.
public struct CodexReopenApps: Equatable, Sendable {
    public var reopen: [String] = []
    public var startAgain: [String] = []

    public init(reopen: [String] = [], startAgain: [String] = []) {
        self.reopen = reopen
        self.startAgain = startAgain
    }

    public var isEmpty: Bool { reopen.isEmpty && startAgain.isEmpty }
}

/// What the reopen check reads about processes. Every read returns nil when the process is gone
/// or cannot be read; such a process is left out, never guessed.
public protocol CodexProcessReading: Sendable {
    /// Pids worth a full read. The live reader lists only those the kernel names `codex`.
    func candidatePIDs() -> [Int32]
    func candidate(_ pid: Int32) -> CodexServerCandidate?
    /// Any process, root-owned ones included.
    func parent(of pid: Int32) -> CodexProcessParent?
}

public enum CodexReopen {
    /// A shell run with no app above it, such as over SSH or in tmux.
    public static let terminal = "the terminal"
    static let shells: Set<String> = ["sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh", "nu", "login"]

    /// Owning app names, sorted, one per app, of the Codex servers this user runs with the live
    /// CODEX_HOME that started before `switchedAt`. `skipParents` are hosts whose servers another
    /// restart already handles (an extension's).
    public static func apps(
        reader: some CodexProcessReading,
        switchedAt: Date,
        uid: uid_t,
        codexHome: URL,
        home: URL,
        skipParents: Set<Int32> = []
    ) -> CodexReopenApps {
        let live = codexHome.standardizedFileURL.path
        let defaultHome = home.appending(path: ".codex").standardizedFileURL.path
        var reopen = Set<String>()
        var startAgain = Set<String>()
        for pid in reader.candidatePIDs() {
            guard let process = reader.candidate(pid),
                  process.pid == pid,
                  process.uid == uid,
                  process.startedAt < switchedAt,
                  isAppServer(process),
                  (process.codexHome.map { URL(filePath: $0).standardizedFileURL.path } ?? defaultHome) == live,
                  !skipParents.contains(process.ppid),
                  let owner = owningApp(of: process, reader: reader)
            else { continue }
            if owner.viaTerminal { startAgain.insert(owner.name) } else { reopen.insert(owner.name) }
        }
        return CodexReopenApps(reopen: reopen.sorted(), startAgain: startAgain.sorted())
    }

    /// The frozen rule: an executable named `codex` whose first argument is exactly `app-server`.
    static func isAppServer(_ process: CodexServerCandidate) -> Bool {
        URL(filePath: process.executablePath).lastPathComponent == "codex"
            && process.arguments.count >= 2
            && process.arguments[1] == "app-server"
    }

    /// Walks up the parents to the first one inside a .app bundle and names its outermost bundle,
    /// so nested helpers count as their app. A server with a tty, or a shell or tty on the way up,
    /// is a terminal run: a terminal app, an editor's built-in terminal, or with no app before
    /// launchd, "the terminal". Nil when a parent cannot be read.
    static func owningApp(of process: CodexServerCandidate, reader: some CodexProcessReading) -> (name: String, viaTerminal: Bool)? {
        var viaTerminal = process.hasTerminal
        var pid = process.ppid
        var seen = Set<Int32>()
        while pid > 1, seen.insert(pid).inserted {
            guard let parent = reader.parent(of: pid) else { return nil }
            if let bundle = outermostBundle(parent.executablePath) { return (displayName(of: bundle), viaTerminal) }
            viaTerminal = viaTerminal || parent.hasTerminal || shells.contains(URL(filePath: parent.executablePath).lastPathComponent)
            pid = parent.ppid
        }
        return pid <= 1 ? (terminal, true) : nil
    }

    static func outermostBundle(_ path: String) -> URL? {
        guard let range = path.range(of: ".app/") else { return nil }
        return URL(filePath: String(path[..<range.lowerBound]) + ".app", directoryHint: .isDirectory)
    }

    /// Bundles on network or removable volumes are never opened: a stalled mount would hang the
    /// scan. Those are named by their folder.
    static func mayRead(_ bundle: URL) -> Bool {
        let path = bundle.standardizedFileURL.path
        return !path.hasPrefix("/Volumes/") && !path.hasPrefix("/Network/")
    }

    static func displayName(of bundle: URL) -> String {
        let info = mayRead(bundle) ? Bundle(url: bundle)?.infoDictionary : nil
        let name = (info?["CFBundleDisplayName"] as? String) ?? (info?["CFBundleName"] as? String)
        return name.flatMap { $0.isEmpty ? nil : $0 } ?? bundle.deletingPathExtension().lastPathComponent
    }
}

/// The kernel's view, through proc_pidinfo and KERN_PROCARGS2.
public struct LiveCodexProcessReader: CodexProcessReading {
    public init() {}

    public func candidatePIDs() -> [Int32] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(count) + 64)
        let found = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.size))
        guard found > 0 else { return [] }
        return pids.prefix(Int(found)).filter { pid in
            guard pid > 1, let info = Self.bsdInfo(pid) else { return false }
            return withUnsafeBytes(of: info.pbi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } == "codex"
        }
    }

    public func candidate(_ pid: Int32) -> CodexServerCandidate? {
        // The same start time before and after the argument read: a pid reused in between fails.
        guard let before = Self.bsdInfo(pid),
              let args = ProcessArguments.read(pid),
              let after = Self.bsdInfo(pid),
              before.pbi_start_tvsec == after.pbi_start_tvsec,
              before.pbi_start_tvusec == after.pbi_start_tvusec
        else { return nil }
        return CodexServerCandidate(
            pid: pid,
            ppid: Int32(after.pbi_ppid),
            uid: after.pbi_uid,
            startedAt: Date(timeIntervalSince1970: TimeInterval(after.pbi_start_tvsec) + TimeInterval(after.pbi_start_tvusec) / 1_000_000),
            executablePath: args.executablePath,
            arguments: args.arguments,
            codexHome: args.codexHome,
            hasTerminal: after.e_tdev != UInt32.max  // NODEV
        )
    }

    /// kinfo_proc and proc_pidpath both answer for root-owned parents such as `login`.
    public func parent(of pid: Int32) -> CodexProcessParent? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        // A gone pid answers 0 with nothing written.
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.stride else { return nil }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        return CodexProcessParent(ppid: info.kp_eproc.e_ppid, executablePath: String(cString: path), hasTerminal: info.kp_eproc.e_tdev != -1)  // NODEV
    }

    public static func bsdInfo(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }
}

/// A KERN_PROCARGS2 buffer: argc, the exec path, padding, argc NUL-ended arguments, then the
/// environment up to an empty string. Extensions read it too.
public struct ProcessArguments: Equatable, Sendable {
    public let executablePath: String
    public let arguments: [String]
    /// The only environment value kept.
    public let codexHome: String?

    public static func parse(_ buffer: [UInt8]) -> ProcessArguments? {
        let argcSize = MemoryLayout<Int32>.size
        guard buffer.count > argcSize else { return nil }
        let argc = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard argc > 0 else { return nil }
        var index = argcSize
        let pathStart = index
        while index < buffer.count, buffer[index] != 0 { index += 1 }  // exec path
        let executablePath = String(decoding: buffer[pathStart..<index], as: UTF8.self)
        while index < buffer.count, buffer[index] == 0 { index += 1 }  // padding
        var arguments: [String] = []
        while arguments.count < argc {
            guard index < buffer.count, let end = buffer[index...].firstIndex(of: 0) else { return nil }
            arguments.append(String(decoding: buffer[index..<end], as: UTF8.self))
            index = end + 1
        }
        var codexHome: String?
        let key = Array("CODEX_HOME=".utf8)
        while index < buffer.count, buffer[index] != 0, let end = buffer[index...].firstIndex(of: 0) {
            // Empty is unset, as Codex takes it.
            if codexHome == nil, end - index > key.count, buffer[index..<end].starts(with: key) {
                codexHome = String(decoding: buffer[(index + key.count)..<end], as: UTF8.self)
            }
            index = end + 1
        }
        return ProcessArguments(executablePath: executablePath, arguments: arguments, codexHome: codexHome)
    }

    public static func read(_ pid: Int32) -> ProcessArguments? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return parse(Array(buffer.prefix(size)))
    }
}
