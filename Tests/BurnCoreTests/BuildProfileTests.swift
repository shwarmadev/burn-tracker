import BurnProfile
import CryptoKit
import Foundation
import ProcessExit
import Testing

/// The checked-in Swift values are the public profile's, scripts/profile-swift.sh writes a
/// profile's values (and nothing it cannot quote) for the scripted builds, and
/// scripts/check-burn-profile.sh refuses a binary built from another profile.
@Suite("build profile")
struct BuildProfileTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private static func publicProfile() throws -> [String: Any] {
        let data = try Data(contentsOf: root.appending(path: "profile/public.json"))
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static func sha256(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    /// Runs a script in scripts/ with `arguments` and returns its exit code.
    private static func run(_ script: String, _ arguments: [String]) async throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [root.appending(path: "scripts/\(script)").path] + arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        // The scripts take well under a second; past a minute one is stuck, and fails the test.
        try await process.finish(within: .seconds(60))
        return process.terminationStatus
    }

    /// Runs profile-swift.sh on `profile` into a temp file: its exit code and what it wrote.
    private static func generate(_ profile: URL) async throws -> (status: Int32, swift: String?) {
        let out = FileManager.default.temporaryDirectory.appending(path: "Generated-\(UUID().uuidString).swift")
        defer { try? FileManager.default.removeItem(at: out) }
        let status = try await run("profile-swift.sh", [profile.path, out.path])
        return (status, try? String(contentsOf: out, encoding: .utf8))
    }

    @Test("plain builds compile the public profile's values")
    func publicValues() throws {
        let profile = try Self.publicProfile()
        #expect(BuildProfile.loggerSubsystem == profile["loggerSubsystem"] as? String)
        #expect(BuildProfile.bundleIdentifier == profile["bundleIdentifier"] as? String)
        // A plain build carries no profile's markers, so no install accepts it.
        #expect(BuildProfile.profileDigest == "burn-profile-swift-sha256:none")
    }

    @Test("the generator writes the profile's values behind the build flag")
    func generatesValues() async throws {
        let (status, swift) = try await Self.generate(Self.root.appending(path: "profile/public.json"))
        let profile = try Self.publicProfile()
        #expect(status == 0)
        let text = try #require(swift)
        #expect(text.contains("#if BURN_PROFILE_GENERATED\n"))
        let logger = try #require(profile["loggerSubsystem"] as? String)
        let id = try #require(profile["bundleIdentifier"] as? String)
        let digest = try Self.sha256(Self.root.appending(path: "profile/public.json"))
        // One literal, marker first, so a binary that reads any value carries the marker.
        let record = "burn-profile-swift-sha256:\(digest)\\n\(logger)\\n\(id)"
        #expect(text.contains("static let record = \"\(record)\"\n"))
    }

    @Test("an install accepts only a binary carrying its profile's marker", arguments: [true, false])
    func checksBinaryProfile(marked: Bool) async throws {
        let profile = Self.root.appending(path: "profile/public.json")
        let digest = marked ? try Self.sha256(profile) : String(repeating: "0", count: 64)
        let binary = FileManager.default.temporaryDirectory.appending(path: "burn-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: binary) }
        // The marker between binary bytes, as a linker lays out C strings.
        try (Data([0xCF, 0xFA, 0xED, 0xFE, 0]) + Data("burn-profile-swift-sha256:\(digest)".utf8) + Data([0])).write(to: binary)
        let status = try await Self.run("check-burn-profile.sh", [binary.path, profile.path])
        #expect(status == (marked ? 0 : 1))
    }

    @Test("the generator refuses a value it cannot write as a plain name", arguments: [
        // "name\n": a trailing newline is refused, not trimmed (the plutil `printf x` guard).
        #"evil"; let x = ""#, "-flag", "has space", "back\\slash", "name\n", "",
    ])
    func refusesUnsafeValue(_ name: String) async throws {
        var profile = try Self.publicProfile()
        profile["loggerSubsystem"] = name
        let url = FileManager.default.temporaryDirectory.appending(path: "profile-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try JSONSerialization.data(withJSONObject: profile).write(to: url)
        let (status, swift) = try await Self.generate(url)
        #expect(status != 0)
        #expect(swift == nil)
    }
}
