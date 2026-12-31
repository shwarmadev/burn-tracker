import Darwin
import Foundation

/// The one rule for a CLI Burn runs with a real login (Claude, Codex, Antigravity, searched or set
/// as `*_cli_path`). A path counts only when it is absolute and nobody but you or an admin can
/// change it: every folder above the path as found, the real file, and every folder above the real
/// file are owned by you, root or an admin, never world-writable, and group-writable only when the
/// group is admin or wheel. Homebrew's folders (mode 775, group admin) pass. An admin can take over
/// the Mac anyway, so trusting admins opens no hole.
public struct BinaryTrust: Sendable {
    public let user: uid_t
    /// Users in the admin group, and the admin group's ID. Injected by tests.
    public let admins: Set<uid_t>
    public let adminGroup: gid_t

    public init(user: uid_t = getuid(), admins: Set<uid_t> = BinaryTrust.systemAdmins, adminGroup: gid_t = BinaryTrust.systemAdminGroup) {
        self.user = user
        self.admins = admins
        self.adminGroup = adminGroup
    }

    public static let systemAdminGroup: gid_t = getgrnam("admin")?.pointee.gr_gid ?? 80

    public static let systemAdmins: Set<uid_t> = {
        guard let group = getgrnam("admin"), var member = group.pointee.gr_mem else { return [] }
        var names: [String] = []
        while let name = member.pointee {
            names.append(String(cString: name))
            member += 1
        }
        return Set(names.compactMap { getpwnam($0)?.pointee.pw_uid })
    }()

    /// Why a candidate was refused, for doctor.
    public struct Refusal: Error, Equatable, Sendable, CustomStringConvertible {
        public let path: String
        public let reason: String
        /// A file or folder of your own that is group- or world-writable (say an install made with
        /// umask 002): the refusal's whole cause, so `chmod go-w` on it fixes it.
        public var ownWritable: String? = nil
        public var description: String { "\(path) was refused: \(reason)" }
        /// The command that fixes it, when it is one of your own files.
        public var fix: String? {
            ownWritable.map { "chmod go-w '\($0.replacingOccurrences(of: "'", with: "'\\''"))'" }
        }
    }

    /// The path as found when it may run, never its resolved path: Claude Code updates itself by
    /// moving a link and deletes old versions, so a remembered real path would break.
    public func check(_ path: String) -> Result<URL, Refusal> {
        let refuse = { (reason: String) in Result<URL, Refusal>.failure(Refusal(path: path, reason: reason)) }
        // Yours and too open: chmod fixes it. Anyone else's: only another path does.
        let unsafe = { (item: String, info: stat, reason: String) in
            Result<URL, Refusal>.failure(Refusal(path: path, reason: reason, ownWritable: info.st_uid == user ? item : nil))
        }
        // A relative path is named only when a file is really there (PATH may hold a literal `~/...`).
        guard path.hasPrefix("/") else { return refuse(access(path, F_OK) == 0 ? "it is not an absolute path" : Self.missing) }
        guard let resolved = realpath(path, nil) else { return refuse(Self.missing) }
        let file = String(cString: resolved)
        free(resolved)
        var info = stat()
        guard stat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o111 != 0, access(file, X_OK) == 0 else {
            return refuse("it is not an executable file")
        }
        guard safe(info) else { return unsafe(file, info, "\(file) can be changed by another user") }
        for folder in Self.folders(above: path) + Self.folders(above: file) {
            var folderInfo = stat()
            guard lstat(folder, &folderInfo) == 0 else { return refuse("\(folder) cannot be read") }
            // A link's own mode means nothing: the folder holding it is checked, and so is the real path.
            if folderInfo.st_mode & S_IFMT == S_IFLNK { continue }
            guard folderInfo.st_mode & S_IFMT == S_IFDIR else { return refuse("\(folder) is not a folder") }
            guard safe(folderInfo) else { return unsafe(folder, folderInfo, "the folder \(folder) can be changed by another user") }
        }
        return .success(URL(fileURLWithPath: path))
    }

    /// Owned by you, root or an admin; never world-writable; group-writable only for admin or wheel.
    func safe(_ info: stat) -> Bool {
        (info.st_uid == user || info.st_uid == 0 || admins.contains(info.st_uid))
            && info.st_mode & S_IWOTH == 0
            && (info.st_mode & S_IWGRP == 0 || info.st_gid == adminGroup || info.st_gid == 0)
    }

    /// The PATH a tool Burn starts gets. npm installs a CLI as a script that looks for `node` on PATH, and
    /// launchd gives the service only the system folders, so the tool's own folder (where npm's `node` usually
    /// is) and Homebrew's follow the inherited ones. A folder another user can change is left out: it could
    /// hold a `node` of theirs, run with a real login.
    public func searchPath(for tool: URL, inherited: String?) -> String {
        let inherited = (inherited ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        var seen: Set<String> = []
        return (inherited + [tool.deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin"])
            .filter { seen.insert($0).inserted && trustsFolder($0) }
            .joined(separator: ":")
    }

    /// `check`'s folder rule for one folder: it, its real path and every folder above both are safe.
    private func trustsFolder(_ path: String) -> Bool {
        guard path.hasPrefix("/"), let resolved = realpath(path, nil) else { return false }
        defer { free(resolved) }
        let real = String(cString: resolved)
        return ([path, real] + Self.folders(above: path) + Self.folders(above: real)).allSatisfy { folder in
            var info = stat()
            guard lstat(folder, &info) == 0 else { return false }
            return info.st_mode & S_IFMT == S_IFLNK || (info.st_mode & S_IFMT == S_IFDIR && safe(info))
        }
    }

    /// Every folder above `path`, up to and including `/`, as written.
    static func folders(above path: String) -> [String] {
        var folders: [String] = []
        var folder = path
        repeat {
            folder = (folder as NSString).deletingLastPathComponent
            folders.append(folder)
        } while folder != "/" && !folder.isEmpty
        return folders
    }

    /// The first candidate path that passes, and every one refused on the way where a file really
    /// is (doctor names one, absolute first). Paths are plain strings: a URL would quietly make
    /// `./codex` absolute.
    public func first(_ candidates: [String]) -> (found: URL?, refused: [Refusal]) {
        var seen: Set<String> = []
        var refused: [Refusal] = []
        for path in candidates where seen.insert(path).inserted {
            switch check(path) {
            case .success(let url): return (url, refused)
            case .failure(let refusal):
                // A missing file is the usual case, not worth naming.
                if refusal.reason != Self.missing { refused.append(refusal) }
            }
        }
        return (nil, refused)
    }

    static let missing = "it does not exist"

    /// `name` in each PATH entry. An empty or relative entry gives a relative path: never run, and
    /// named as refused only when a file is there.
    public static func inPath(_ environment: [String: String], _ name: String) -> [String] {
        (environment["PATH"] ?? "").split(separator: ":", omittingEmptySubsequences: false).map {
            (String($0) as NSString).appendingPathComponent(name)
        }
    }
}
