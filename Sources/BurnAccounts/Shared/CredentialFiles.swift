import BurnCore
import Darwin
import Foundation

/// Saved logins at rest, shared by the Claude and Codex vaults: one 0600 file per account in a
/// 0700 folder, written atomically (a temp file renamed into place), never through a symbolic
/// link. Callers validate names and contents; this only does the file handling.
package struct CredentialFiles: Sendable {
    let directory: URL

    init(directory: URL) {
        self.directory = directory.standardizedFileURL
    }

    func path(_ name: String) -> URL {
        directory.appending(path: name)
    }

    /// The file's bytes, or nil only when there is none. A file that can't be looked up (say, a
    /// folder without search permission) throws: it may exist, so it is never "missing".
    func read(_ name: String) throws -> Data? {
        try Self.readPlain(path(name))
    }

    /// The one reader of the small files in these folders: `path`'s bytes, nil only when nothing is there. Throws
    /// `unsafePath` for anything but one plain file (a link, a FIFO, a folder), and never waits on one;
    /// `CredentialFileUnreadable` for one that is there but can't be read; a `POSIXError` when the folder doesn't say.
    private static func readPlain(_ path: URL) throws -> Data? {
        var information = stat()
        guard lstat(path.path, &information) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard information.st_mode & S_IFMT == S_IFREG, information.st_nlink == 1 else {
            throw CredentialVaultError.unsafePath
        }
        guard information.st_size <= 1 << 20 else { throw CredentialFileUnreadable() }
        guard let data = readPlainFile(path.path) else { throw CredentialFileUnreadable() }
        return data
    }

    /// Writes `data` as `name`, in one step.
    func write(_ data: Data, as name: String) throws {
        try prepare(path(name))
        try PrivateAtomicFile.replace(path(name), with: data)
    }

    /// Moves `name` into `set-aside/` (0700) beside the slots, as `<name>-<unix time>-<random>.json`, and
    /// returns its full path, or nil when there is none. It may be another account's only copy, so it is never
    /// deleted, read or changed: a link, a folder or a damaged file moves as it is, into a folder only its owner can open.
    func setAside(_ name: String, now: Date = Date()) throws -> String? {
        try checkSetAside()
        let folder = directory.appending(path: Self.setAsideFolder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let stem = (name as NSString).deletingPathExtension
        // The random part keeps two set-asides in one second (or IDs differing only by case) apart.
        let relative = "\(Self.setAsideFolder)/\(stem)-\(Int(now.timeIntervalSince1970))-\(UUID().uuidString.prefix(8).lowercased()).json"
        let target = directory.appending(path: relative)
        guard rename(path(name).path, target.path) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return target.path
    }

    static let setAsideFolder = "set-aside"

    /// Throws `SetAsideRefused` naming the first folder that is there but not a real folder (a
    /// symbolic link, a plain file): the vault's parent, the vault, then `set-aside`. Any of them
    /// could make the move leave the vault or fail halfway. Absent is fine. Asked before a removal
    /// changes anything.
    func checkSetAside() throws {
        let parent = directory.deletingLastPathComponent(), setAside = directory.appending(path: Self.setAsideFolder)
        for folder in [parent, directory, setAside] {
            var information = stat()
            if lstat(folder.path, &information) == 0, information.st_mode & S_IFMT != S_IFDIR {
                throw SetAsideRefused(folder: folder.path)
            }
        }
    }

    /// Does everything `write` does except putting the file in place, so it throws what a write
    /// would throw now. The probe is larger than any login, to notice a full disk.
    func checkWrite(_ name: String) throws {
        let path = path(name)
        try prepare(path)
        // One locked in Finder can be read but not replaced.
        var existing = stat()
        if lstat(path.path, &existing) == 0, existing.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND) != 0 {
            throw POSIXError(.EPERM)
        }
        let probe = directory.appending(path: ".\(UUID().uuidString).tmp")
        try PrivateAtomicFile.create(Data(count: 64 * 1024), at: probe)
        try FileManager.default.removeItem(at: probe)
    }

    /// Makes the folder 0700, then refuses a `path` that holds anything but a regular file, such as a symbolic link
    /// or a folder. In that order: a folder that can't be searched would hide the link.
    private func prepare(_ path: URL) throws {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        var existing = stat()
        if lstat(path.path, &existing) == 0, existing.st_mode & S_IFMT != S_IFREG {
            throw CredentialVaultError.unsafePath
        }
    }

    /// Copies `source` to a new 0600 `destination` only when it is a plain file: a symbolic link is never followed,
    /// so a linked file can't be read through, nor its target's mode changed. False when there is nothing to copy.
    @discardableResult
    static func copyPlainFile(_ source: URL, to destination: URL) throws -> Bool {
        do {
            guard let data = try readPlain(source) else { return false }
            try PrivateAtomicFile.create(data, at: destination)
            return true
        } catch CredentialVaultError.unsafePath {
            return false
        }
    }

    /// Throws `unsafePath` when the folder or the one holding it is a symbolic link, so logins
    /// can't be redirected into, say, a synced folder.
    func refuseLinkedFolders() throws {
        if Self.isSymbolicLink(directory) || Self.isSymbolicLink(directory.deletingLastPathComponent()) {
            throw CredentialVaultError.unsafePath
        }
    }

    package static func isSymbolicLink(_ path: URL) -> Bool {
        var information = stat()
        guard lstat(path.path, &information) == 0 else {
            return false
        }
        return information.st_mode & S_IFMT == S_IFLNK
    }
}

/// A saved login's file is there, but not readable or far too big for one. Its folder works, so it can be moved aside.
struct CredentialFileUnreadable: Error {}

/// A saved login can't be moved aside safely: `folder` is a symbolic link (or, for `set-aside`,
/// not a real folder), so the move could take the login out of Burn's vault. Nothing was moved.
public struct SetAsideRefused: Error, Equatable, Sendable {
    public let folder: String

    public init(folder: String) { self.folder = folder }
}
