import Darwin
import Foundation

/// Codex's own lock on its login (codex-rs/login/src/auth/storage_commit.rs at rust-v0.180.0):
/// an flock on `CODEX_HOME/auth.lock`, then one on `auth.json.lock` beside the resolved auth.json,
/// both created 0600 and never removed. Burn takes both, in that order, around its compare and
/// rename of the live auth.json, so a Codex 0.180+ refresh can't land between them. Waits at most
/// `timeout`, then refuses (`liveLoginBusy`). Older Codex takes no lock, so for it the race stays
/// as narrow as the compare and rename.
enum CodexAuthLock {
    static func withLock<T>(home: URL, timeout: Duration = .seconds(3), _ body: () throws -> T) throws -> T {
        let held = try acquire(home: home, timeout: timeout)
        defer { held.forEach { close($0) } }
        return try body()
    }

    /// `withLock` for a body that awaits (say, a vault save): the flocks stay held across it.
    static func whileHeld<T>(home: URL, _ body: () async throws -> T) async throws -> T {
        let held = try acquire(home: home, timeout: .seconds(3))
        defer { held.forEach { close($0) } }
        return try await body()
    }

    /// Both flocks, in Codex's order; the first is let go again when the second can't be had.
    private static func acquire(home: URL, timeout: Duration) throws -> [Int32] {
        // Codex may not have made its home yet (Codex added in Burn first). Made 0700 like Codex's;
        // an existing folder is left as it is.
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let deadline = ContinuousClock.now + timeout
        let writer = try take(home.appending(path: "auth.lock"), until: deadline)
        do {
            return [writer, try take(try sidecarPath(home), until: deadline)]
        } catch {
            close(writer)
            throw error
        }
    }

    /// Codex's `resolve_auth_file(auth.json).with_extension("json.lock")`: follow the final link
    /// (up to 40, a relative target joined to the link's folder), then replace the extension.
    static func sidecarPath(_ home: URL) throws -> URL {
        var path = home.appending(path: "auth.json").path
        for _ in 0..<40 {
            var info = stat()
            if lstat(path, &info) != 0 {
                guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                return URL(filePath: withJSONLockExtension(path))
            }
            guard info.st_mode & S_IFMT == S_IFLNK else { return URL(filePath: withJSONLockExtension(path)) }
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: path)
            path = target.hasPrefix("/") ? target : (path as NSString).deletingLastPathComponent + "/" + target
        }
        throw POSIXError(.ELOOP)
    }

    /// Rust's `Path::with_extension("json.lock")`: the text after the last dot is the extension,
    /// unless that dot leads the name.
    private static func withJSONLockExtension(_ path: String) -> String {
        let folder = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let stem = name.lastIndex(of: ".").flatMap { $0 == name.startIndex ? nil : String(name[..<$0]) } ?? name
        return folder + "/" + stem + ".json.lock"
    }

    private static func take(_ url: URL, until deadline: ContinuousClock.Instant) throws -> Int32 {
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, ContinuousClock.now < deadline else {
                close(descriptor)
                throw CodexAccountServiceError.liveLoginBusy
            }
            usleep(10_000)
        }
        return descriptor
    }
}
