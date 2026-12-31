// The built burn-control answering with no service, in a scratch home (CFFIXED_USER_HOME, which
// Foundation's home follows): every command's `--json` answer is one JSON object on the last
// line of stdout, and with no service the exit is 3 at once. Nothing of this Mac's is read.
import Foundation
import ProcessExit
import Testing
@testable import BurnControl

@Suite(.serialized) struct ControlBinaryAnswerTests {
    struct Run { let status: Int32; let stdout: String; let stderr: String }

    private final class Marker {}

    /// From the same build folder as these tests.
    static var binary: URL? {
        let url = Bundle(for: Marker.self).bundleURL.deletingLastPathComponent().appending(path: "burn-control")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    func run(_ arguments: [String], home: URL, binary: URL) async throws -> Run {
        let process = Process()
        process.executableURL = binary
        process.arguments = arguments
        process.environment = ["CFFIXED_USER_HOME": home.path, "HOME": home.path, "PATH": "/usr/bin:/bin"]
        let out = Pipe(), err = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = err
        try process.run()
        guard await process.exited(within: .seconds(20)) else {
            _ = await process.stop()
            Issue.record("\(arguments) did not finish")
            return Run(status: -1, stdout: "", stderr: "")
        }
        return Run(
            status: process.terminationStatus,
            stdout: String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
            stderr: String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        )
    }

    static func lastObject(_ stdout: String) throws -> [String: Any] {
        let last = try #require(stdout.split(separator: "\n").last.map(String.init), "no output")
        return try #require(try JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any])
    }

    @Test func `every command answers JSON on the last line, and exit 3 with no service`() async throws {
        let binary = try #require(Self.binary, "build burn-control first (swift build)")
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "burn-answer-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        // `doctor` runs the real launchctl and codesign, so it is tested in process (ControlDoctorTests).
        for entry in ControlCommandList.all where entry.name != "doctor" {
            let arguments = [entry.name] + (ControlCommandTests.sampleArguments[entry.name] ?? []) + ["--json"]
            let result = try await run(arguments, home: home, binary: binary)
            let object = try Self.lastObject(result.stdout)
            #expect(object["ok"] is Bool, "\(arguments)")
            #expect(object["code"] is String, "\(arguments)")
            #expect(object["message"] is String, "\(arguments)")
            if object["ok"] as? Bool == false { #expect(object["fix"] is String, "\(arguments)") }
            #expect(result.stderr.isEmpty, "\(arguments): JSON mode prints nothing else")
            switch ControlCommand.invocation(from: arguments) {
            case .command(.request, _):
                #expect(result.status == 3, "\(arguments)")
                #expect(object["code"] as? String == "not_running", "\(arguments)")
            default:
                // status: no service, exit 3. `code` with nothing waiting answers not_waiting, exit 1. uninstall: not
                // installed. `setup`: not a build. `hook` outside Burn.app has no helper to point at: exit 2, nothing
                // written.
                let expected: [String: Int32] = ["status": 3, "code": 1, "hook": 2, "setup": 1, "uninstall": 1]
                #expect(result.status == expected[entry.name, default: 0], "\(arguments)")
            }
        }
        // No request was left behind for a service that starts later.
        let requests = home.appending(path: "Library/Application Support/Burn/control/requests")
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: requests.path)) ?? []).isEmpty)
    }

    @Test func `bad usage and plain text keep their old streams`() async throws {
        let binary = try #require(Self.binary, "build burn-control first (swift build)")
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "burn-answer-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let bad = try await run(["bogus", "--json"], home: home, binary: binary)
        #expect(bad.status == 2)
        #expect(try Self.lastObject(bad.stdout)["code"] as? String == "bad_usage")

        let badText = try await run(["bogus"], home: home, binary: binary)
        #expect(badText.status == 2)
        #expect(badText.stdout.isEmpty)
        #expect(badText.stderr.contains("usage: burn <"))

        let status = try await run(["status"], home: home, binary: binary)
        #expect(status.status == 3)
        #expect(status.stdout.isEmpty)
        #expect(status.stderr.contains("not running"))

        let help = try await run(["help"], home: home, binary: binary)
        #expect(help.status == 0)
        #expect(help.stdout.contains("burn status [--json]"))
    }
}
