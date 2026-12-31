// Where accounts, settings and saved logins live: `Burn/accounts`. The service, the app, burn-claude and any
// `ControlExtension` all take the folder from here, so they cannot disagree.
import Darwin
import Foundation
import os

public enum AccountFolder: Equatable, Sendable {
    /// The folder to use. It may not exist yet on a new install; only the service creates it (`create`).
    case ready(URL)
    /// A link, a file in the way, or one that could not be checked: nothing reads or writes it.
    case refused(String)

    /// For the real home. A ready folder is kept for the life of the process; a refusal is never kept, so every
    /// call looks again until the folder is fixed.
    public static var current: AccountFolder {
        readyFolder.get { resolve(home: FileManager.default.homeDirectoryForCurrentUser) }
    }

    private static let readyFolder = ReadyFolderCache()

    public static func folder(home: URL) -> URL {
        home.appending(path: "Library/Application Support/Burn/accounts", directoryHint: .isDirectory)
    }

    /// Reads only: never creates, moves or repairs anything.
    public static func resolve(home: URL) -> AccountFolder {
        let url = folder(home: home)
        let parent = url.deletingLastPathComponent()
        switch kind(url) {
        case .unreadable: return .refused("The account folder could not be checked: \(url.path).")
        case .link: return .refused("The account folder must not be a link: \(url.path).")
        case .other: return .refused("The account folder is not a folder: \(url.path).")
        case .folder, .absent: break
        }
        if kind(parent) == .link {
            return .refused("The Burn folder must not be a link: \(parent.path).")
        }
        var info = stat()
        if lstat(url.path, &info) == 0, info.st_uid != getuid() {
            return .refused("The account folder belongs to another user: \(url.path).")
        }
        return .ready(url)
    }

    /// Nil on a refusal: a refused folder is never read.
    public var url: URL? {
        if case .ready(let url) = self { url } else { nil }
    }

    public var refusal: String? {
        if case .refused(let message) = self { message } else { nil }
    }

    /// The service's first step: creates a missing folder with mode 0700 from the start. A refusal throws its message.
    /// Looks again right before and right after mkdir: if a link or anything else appeared, or the folder is not this
    /// user's own, it refuses and writes nothing into it.
    public static func create(home: URL) throws -> URL {
        func check() throws -> URL {
            switch resolve(home: home) {
            case .ready(let url): return url
            case .refused(let message): throw AccountFolderRefused(message: message)
            }
        }
        let url = try check()
        if isOwnFolder(url) { return url }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // EEXIST included: something appeared since the look above.
        guard mkdir(url.path, 0o700) == 0 else {
            throw AccountFolderRefused(message: "The account folder could not be created: \(url.path).")
        }
        guard try isOwnFolder(check()) else {
            throw AccountFolderRefused(message: "The account folder changed while Burn was starting. Start it again.")
        }
        return url
    }

    /// A real folder (not a link) owned by this user.
    public static func isOwnFolder(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid()
    }

    private enum Kind { case absent, folder, link, other, unreadable }

    /// What is at `url` itself, without following a link. Only "no such file" is absent; any other error (a
    /// permission or disk error, or a file where a parent folder should be) is unreadable, never absent.
    private static func kind(_ url: URL) -> Kind {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return errno == ENOENT ? .absent : .unreadable }
        switch info.st_mode & S_IFMT {
        case S_IFDIR: return .folder
        case S_IFLNK: return .link
        default: return .other
        }
    }
}

/// Keeps the first ready answer whose folder exists; never keeps a refusal, nor "no folder yet" (a new install before
/// the service creates it).
final class ReadyFolderCache: Sendable {
    private let ready = OSAllocatedUnfairLock<URL?>(initialState: nil)

    func get(_ resolve: () -> AccountFolder) -> AccountFolder {
        ready.withLockUnchecked { cached in
            if let cached { return .ready(cached) }
            let found = resolve()
            if case .ready(let url) = found, AccountFolder.isOwnFolder(url) { cached = url }
            return found
        }
    }
}

public struct AccountFolderRefused: Error, CustomStringConvertible {
    public let message: String
    public init(message: String) { self.message = message }
    public var description: String { message }
}
