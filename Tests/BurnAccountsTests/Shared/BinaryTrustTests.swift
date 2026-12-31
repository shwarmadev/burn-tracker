import Darwin
import Foundation
import Testing
@testable import BurnAccounts

/// The one rule for a CLI Burn runs with a real login (BinaryTrust).
@Suite("CLI trust")
struct BinaryTrustTests {
    final class Scratch {
        let root: URL
        init() throws {
            // Real path: TMPDIR sits behind /var, a link.
            let base = FileManager.default.temporaryDirectory.appending(path: "binary-trust-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let real = try #require(realpath(base.path, nil))
            defer { free(real) }
            root = URL(fileURLWithPath: String(cString: real))
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        }
        deinit { try? FileManager.default.removeItem(at: root) }

        func folder(_ name: String, mode: Int = 0o755) throws -> URL {
            let url = root.appending(path: name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
            return url
        }

        func tool(_ folder: URL, _ name: String = "codex") throws -> URL {
            let url = folder.appending(path: name)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }

        func group(_ url: URL) -> gid_t {
            var info = stat()
            _ = lstat(url.path, &info)
            return info.st_gid
        }
    }

    @Test("a Homebrew-style folder, mode 775 with group admin, is trusted; the same with another group is not")
    func homebrewFolder() throws {
        let s = try Scratch()
        let bin = try s.folder("opt/homebrew/bin", mode: 0o775)
        let codex = try s.tool(bin)
        // The folder's own group stands in for admin: a test can't chgrp to a group it is not in.
        let admin = BinaryTrust(admins: [], adminGroup: s.group(bin))
        #expect(try admin.check(codex.path).get() == codex)
        let other = BinaryTrust(admins: [], adminGroup: s.group(bin) &+ 4242)
        #expect(throws: BinaryTrust.Refusal.self) { try other.check(codex.path).get() }
    }

    @Test("a world-writable folder is refused, even with group admin")
    func worldWritable() throws {
        let s = try Scratch()
        let bin = try s.folder("bin", mode: 0o777)
        let codex = try s.tool(bin)
        let trust = BinaryTrust(admins: [], adminGroup: s.group(bin))
        #expect(throws: BinaryTrust.Refusal.self) { try trust.check(codex.path).get() }
        // A world-writable grandparent too.
        let deep = try s.folder("open/inner/bin")
        try FileManager.default.setAttributes([.posixPermissions: 0o1777], ofItemAtPath: s.root.appending(path: "open").path)
        #expect(throws: BinaryTrust.Refusal.self) { try trust.check(s.tool(deep).path).get() }
    }

    @Test("a tool's PATH gains its own folder, so an npm script finds node, and loses folders others can change")
    func toolSearchPath() throws {
        let s = try Scratch()
        let bin = try s.folder("bin")
        let codex = try s.tool(bin)
        let open = try s.folder("open", mode: 0o777)
        let trust = BinaryTrust(admins: [], adminGroup: s.group(bin))
        let inherited = "/usr/bin:\(open.path):relative::/bin:/usr/bin:\(s.root.path)/missing"

        let path = trust.searchPath(for: codex, inherited: inherited).split(separator: ":").map(String.init)

        #expect(Array(path.prefix(3)) == ["/usr/bin", "/bin", bin.path])
        #expect(!path.contains(open.path) && !path.contains("relative") && !path.contains("\(s.root.path)/missing"))
        // The tool's own folder never brings back one that is not safe.
        #expect(try !trust.searchPath(for: s.tool(open), inherited: nil).contains(open.path))
        #expect(trust.searchPath(for: codex, inherited: nil).hasPrefix("/usr/bin:/bin:/usr/sbin:/sbin:\(bin.path)"))
    }

    @Test("a file owned by another user is refused unless that user is an admin")
    func wrongOwner() throws {
        let s = try Scratch()
        let codex = try s.tool(try s.folder("bin"))
        #expect(throws: BinaryTrust.Refusal.self) { try BinaryTrust(user: getuid() &+ 1, admins: []).check(codex.path).get() }
        #expect(try BinaryTrust(user: getuid() &+ 1, admins: [getuid()]).check(codex.path).get() == codex)
    }

    @Test("a link into a world-writable folder is refused; a good link passes and comes back as found, not resolved")
    func links() throws {
        let s = try Scratch()
        let open = try s.folder("open", mode: 0o777)
        let safe = try s.folder("safe")
        let links = try s.folder("links")
        let bad = links.appending(path: "codex-bad")
        try FileManager.default.createSymbolicLink(at: bad, withDestinationURL: try s.tool(open))
        let trust = BinaryTrust(admins: [])
        #expect(throws: BinaryTrust.Refusal.self) { try trust.check(bad.path).get() }
        let good = links.appending(path: "codex")
        try FileManager.default.createSymbolicLink(at: good, withDestinationURL: try s.tool(safe))
        #expect(try trust.check(good.path).get().path == good.path)
    }

    @Test("a relative PATH entry or CODEX_BIN is refused and named, never run from the current folder")
    func relative() throws {
        let s = try Scratch()
        let bin = try s.folder("bin")
        _ = try s.tool(bin)
        // Up to / and down again: the current folder belongs to every test in the process, so it stays as it is.
        let here = FileManager.default.currentDirectoryPath
        let relative = String(repeating: "../", count: here.split(separator: "/").count) + bin.path.dropFirst()
        #expect(access("\(relative)/codex", F_OK) == 0)
        let trust = BinaryTrust(admins: [])
        #expect(throws: BinaryTrust.Refusal.self) { try trust.check("\(relative)/codex").get() }

        let search = CLILocator.codex.search(
            home: s.root, environment: ["CODEX_BIN": "\(relative)/codex", "PATH": "\(relative)/.::\(bin.path)"], trust: trust)
        #expect(search.refused.map(\.path).contains("\(relative)/codex"))
        #expect(search.refused.map(\.path).contains("\(relative)/./codex"))
        // An empty entry names `codex` in the current folder, where there is none: not named.
        #expect(!search.refused.map(\.path).contains("codex"), "an empty PATH entry with no file")
        let literal = CLILocator.codex.search(home: s.root, environment: ["PATH": "~/.dotnet/tools"], trust: trust)
        #expect(!literal.refused.map(\.path).contains("~/.dotnet/tools/codex"), "a literal ~ entry with nothing there")
        #expect(search.found?.path == bin.appending(path: "codex").path)
    }

    @Test("a link in a world-writable folder is refused even when it points at a safe file")
    func linkInOpenFolder() throws {
        let s = try Scratch()
        let open = try s.folder("open", mode: 0o777)
        let link = open.appending(path: "codex")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: try s.tool(try s.folder("safe")))
        let refusal = try #require(BinaryTrust(admins: []).check(link.path).failure)
        // Our own folder, too open: chmod on that folder is the fix.
        #expect(refusal.fix == "chmod go-w '\(open.path)'")
    }

    @Test("a file others can change, by group or by world, in a safe folder is refused, with chmod on that file as the fix")
    func openFile() throws {
        let s = try Scratch()
        let codex = try s.tool(try s.folder("bin"))
        for mode in [0o775, 0o777] {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: codex.path)
            let refusal = try #require(BinaryTrust(admins: []).check(codex.path).failure)
            #expect(refusal.fix == "chmod go-w '\(codex.path)'")
        }
        // Someone else's file: no chmod to offer, only another path.
        let stranger = try #require(BinaryTrust(user: getuid() &+ 1, admins: []).check(codex.path).failure)
        #expect(stranger.fix == nil)
    }

    @Test("an unsafe candidate is skipped and the search goes on")
    func skipsUnsafe() throws {
        let s = try Scratch()
        let open = try s.folder("open", mode: 0o777)
        _ = try s.tool(open, "claude")
        let good = try s.tool(try s.folder("good"), "claude")
        let search = CLILocator.claude.search(home: s.root, environment: ["PATH": "\(open.path):\(good.deletingLastPathComponent().path)"], trust: BinaryTrust(admins: []))
        #expect(search.found == good)
        #expect(search.refused.map(\.path) == [open.appending(path: "claude").path])
        #expect(search.refused.first?.description.contains("can be changed by another user") == true)
    }
}

private extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
