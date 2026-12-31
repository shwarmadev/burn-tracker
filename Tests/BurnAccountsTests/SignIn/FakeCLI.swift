import Darwin
import Foundation

/// The most a stop that takes a second or two may take. Other tests hold the threads for up to half a minute on a busy
/// Mac, and every stand-in that hangs does it for 5 minutes, so this still tells a stop from a wait.
let promptly = Duration.seconds(120)

/// A shell script standing in for a provider's CLI, in a folder of its own. It writes its pid and what it saw to `$FAKE_RECORD`.
struct FakeCLI {
    let directory: URL
    let script: URL
    let recordFile: URL
    let environment: [String: String]

    init(name: String, source: String, environment: [String: String]) throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "fake-\(name)-\(UUID().uuidString)")
        script = directory.appending(path: name)
        recordFile = directory.appending(path: "record")
        self.environment = environment.merging(["FAKE_RECORD": recordFile.path]) { $1 }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try source.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    }

    func record() throws -> String { try String(contentsOf: recordFile, encoding: .utf8) }

    /// It ran, and every run has exited and been reaped.
    var isGone: Bool {
        let pids = ((try? record()) ?? "").split(separator: "\n").filter { $0.hasPrefix("pid: ") }.compactMap { pid_t($0.dropFirst(5)) }
        return !pids.isEmpty && pids.allSatisfy { kill($0, 0) == -1 && errno == ESRCH }
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}
