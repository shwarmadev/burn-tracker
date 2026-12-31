// scripts/public-scan.sh run on a scratch folder. Each sample is built at run time, so this file
// itself passes the scan.
import Foundation
import ProcessExit
import Testing

struct PublicScanTests {
    static let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func letters(_ count: Int) -> String { String(repeating: "Ab3x", count: count / 4 + 1).prefix(count).description }

    static let samples: [(rule: String, value: String)] = [
        ("anthropic-key", "sk-" + "ant-" + "api03-" + letters(40)),
        ("openai-key", "sk-" + "proj-" + letters(40)),
        ("openai-key", "sk-" + letters(48)),
        ("jwt", "ey" + "J" + letters(20) + ".ey" + "J" + letters(20) + "." + letters(20)),
        ("github-token", "gh" + "p_" + letters(36)),
        ("github-token", "gh" + "s_" + letters(36)),
        ("github-pat", "github" + "_pat_" + letters(60)),
        ("google-key", "AI" + "za" + letters(35)),
        ("private-key", "-----BEGIN " + "PRIVATE KEY-----"),
        ("private-key", "-----BEGIN " + "RSA PRIVATE KEY-----"),
    ]

    func scan(_ text: String, in name: String = "sample.swift") async throws -> (status: Int32, output: String) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "burn-scan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("let value = \"\(text)\"\n".utf8).write(to: folder.appending(path: name))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [Self.repo.appending(path: "scripts/public-scan.sh").path, "--root", folder.path]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        try await process.finish(within: .seconds(30))
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    @Test(arguments: samples.indices) func eachLoginShapeIsFoundAndNeverPrinted(_ index: Int) async throws {
        let sample = Self.samples[index]
        let result = try await scan(sample.value)
        #expect(result.status == 1, "\(sample.rule): \(result.output.count) bytes of output")
        #expect(result.output.contains(sample.rule))
        #expect(!result.output.contains(sample.value), "the matched value is never printed")
        #expect(!result.output.contains(String(sample.value.dropFirst(4).prefix(16))))
    }

    @Test("only a picture's own ending skips a file, not that ending and a newline") func aNewlineAfterAPictureNameIsStillScanned() async throws {
        let value = Self.samples[0].value
        #expect(try await scan(value, in: "sample.png").status == 0)
        let odd = try await scan(value, in: "sample.png\n")
        #expect(odd.status == 1)
        #expect(odd.output.contains(" path-sha256:"), "a name with a newline would split its finding in two")
    }

    @Test func plainTextAndNearMissesPass() async throws {
        for text in ["task-" + Self.letters(30), "disk-" + Self.letters(30), "sk-short", "eyJhbGciOi", "-----BEGIN PUBLIC KEY-----"] {
            let result = try await scan(text)
            #expect(result.status == 0, "\(text.prefix(6)): \(result.output)")
        }
    }
}
