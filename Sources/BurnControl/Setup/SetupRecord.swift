// What setup keeps on disk and reads back: which build a bundle is, setup.json and its plan, and the one
// presence test every path goes through.
import Darwin
import Foundation

/// Which build a Burn.app is, from its Info.plist: its version, and what the build stamped before signing.
public struct Build: Codable, Equatable, Sendable {
    public let identifier: String
    public let release: String
    public let revision: String
    /// `brew`, `source`, or `owner`: one its person signed themselves, which only another such build replaces.
    public let channel: String

    /// Nil when `app` is not a bundle. A Burn bundle with no stamp is an old `owner` one.
    static func read(_ app: URL) -> Build? {
        guard let data = FileManager.default.contents(atPath: app.appending(path: "Contents/Info.plist").path),
              let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let identifier = values["CFBundleIdentifier"] as? String else { return nil }
        guard let revision = values["BurnRevision"] as? String else {
            return Build(identifier: identifier, release: "", revision: "", channel: "owner")
        }
        return Build(identifier: identifier, release: values["CFBundleShortVersionString"] as? String ?? "", revision: revision,
                     channel: values["BurnChannel"] as? String ?? "")
    }

    var stamped: Bool { !revision.isEmpty }
    var owner: Bool { channel == "owner" }
}

/// Whether anything is at `file`. Only ENOENT is absent; any other error is "can't tell", which refuses.
func present(_ file: URL) throws -> Bool { try kind(file) != nil }

/// The file type at `file` itself, never following a link. Nil only when absent.
func kind(_ file: URL) throws -> mode_t? {
    var info = stat()
    if lstat(file.path, &info) == 0 { return info.st_mode & S_IFMT }
    if errno == ENOENT { return nil }
    throw Refusals.cantTell(file, POSIXError(.init(rawValue: errno) ?? .EIO))
}

/// The deepest folder on `url`'s path that exists, and its stat: where a file made there would go.
func nearest(_ url: URL) -> (url: URL, info: stat) {
    var url = url, info = stat()
    while stat(url.path, &info) != 0, url.path != "/" { url = url.deletingLastPathComponent() }
    return (url, info)
}

/// `setup.json`: the last build that failed, where brew keeps its copy, and what an unfinished run was doing. Which
/// build is installed is the app's own to say. Every change is one atomic write.
struct SetupRecord: Codable, Equatable {
    var failed: Build?
    /// Nil when the person chose another build over brew's.
    var brewCopy: String?
    /// A first install has begun and has not yet added every login found. Nil once it has.
    var adding: Bool?
    var pending: Pending?

    static func read(_ file: URL) throws -> SetupRecord {
        guard try present(file) else { return SetupRecord() }
        let data = FileManager.default.contents(atPath: file.path) ?? Data()
        guard let record = try? JSONDecoder().decode(Self.self, from: data) else { throw Refusals.recordUnreadable(file) }
        return record
    }
}

/// The plan, saved before the first job stops: what to start again and what to put back.
struct Pending: Codable, Equatable {
    var build: Build
    var hadApp: Bool
    /// The jobs that had a file.
    var files: [String]
    var loaded: [String]
    var menuOpen: Bool
}
