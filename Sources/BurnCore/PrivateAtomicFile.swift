import Darwin
import Foundation

/// A small private file: 0600, written beside its name and renamed over it, so a reader sees the old one or the
/// new one, never half of either, whatever happens to the power.
public enum PrivateAtomicFile {
    /// `replace`, making a missing folder at 0700; an existing one is made 0700 too when it is Burn's own.
    public static func write(_ data: Data, to path: URL, ownFolder: Bool = true) throws {
        let directory = path.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        if ownFolder {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        try replace(path, with: data)
    }

    /// Throws when the folder is missing.
    public static func replace(_ path: URL, with data: Data) throws {
        let temporary = path.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).tmp")
        try create(data, at: temporary)
        guard rename(temporary.path, path.path) == 0 else {
            let error = errno
            try? FileManager.default.removeItem(at: temporary)
            throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
        }
    }

    /// Writes `data` to a new file that is 0600 from its first moment, so no byte is ever readable by others.
    /// Refuses a path that already exists or is a link (O_EXCL | O_NOFOLLOW). Leaves nothing behind when it throws.
    public static func create(_ data: Data, at path: URL) throws {
        let descriptor = open(path.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            // Exactly 0600 whatever the umask.
            guard fchmod(descriptor, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try handle.write(contentsOf: data)
            // On the disk itself before the rename: it may be the only copy of a login. Not every disk knows the first.
            guard fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try handle.close()
        } catch {
            try? FileManager.default.removeItem(at: path)
            throw error
        }
    }
}
