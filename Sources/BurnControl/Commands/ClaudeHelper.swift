import BurnAccounts
import Darwin
import BurnProfile
import Foundation

/// `burn-claude`: the same binary as burn-control under the helper's name (scripts/build-app.sh), so Claude Code's
/// hook entries keep the path and marker they already use.
enum ClaudeHelper {
    private struct Answer: Encodable {
        var schema_version = 1
        let success: Bool
        let code: String
    }

    /// `burn-claude note-limit`, the `StopFailure` hook: append one block note and get out of the way. No
    /// configuration, no vault, no Keychain, no lock, no network: it runs inside a Claude session, and it always
    /// exits 0 so a hook failure never surfaces in Claude's UI.
    static func run() -> Never {
        guard Array(CommandLine.arguments.dropFirst()) == [ClaudeHookInstallation.argumentMarker] else {
            FileHandle.standardError.write(Data("usage: burn-claude \(ClaudeHookInstallation.argumentMarker)\n".utf8))
            exit(2)
        }
        let code = noteLimit()
        if let line = try? JSONEncoder().encode(Answer(success: code == ClaudeBlockNoteOutcome.noted.rawValue, code: code)) {
            FileHandle.standardOutput.write(line + Data([0x0A]))
        }
        exit(0)
    }

    /// Creates nothing: a refused or missing account folder stops it.
    private static func noteLimit() -> String {
        let paths = AppPaths()
        guard let folder = paths.accountFolder.url, FileManager.default.fileExists(atPath: folder.path) else {
            return "account_folder"
        }
        let recorder = ClaudeBlockNoteRecorder(
            notes: ClaudeBlockNotesFile(path: paths.claudeBlockNotes),
            switchLog: ClaudeSwitchLog(path: paths.claudeSwitchLog),
            unfinishedMarker: paths.claudeSwitchJournal,
            statePath: paths.claudeState,
            cachePath: paths.nativeClaudeCache
        )
        return recorder.record(payload: readStandardInput(), transcriptReader: { ClaudeStopFailureHook.tail(of: $0) },
                               now: Date()).rawValue
    }

    /// A hook must never hang a Claude session: read what is ready and stop at the deadline.
    private static func readStandardInput(deadline: TimeInterval = 2, cap: Int = 1 << 20) -> Data {
        let fd = FileHandle.standardInput.fileDescriptor
        // stdin can be shared with whatever spawned the hook, so the flags go back as found.
        let originalFlags = fcntl(fd, F_GETFL)
        if originalFlags >= 0 {
            _ = fcntl(fd, F_SETFL, originalFlags | O_NONBLOCK)
        }
        defer {
            if originalFlags >= 0 {
                _ = fcntl(fd, F_SETFL, originalFlags)
            }
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 << 10)
        let end = Date().addingTimeInterval(deadline)
        while data.count < cap {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                data.append(contentsOf: buffer[0..<count])
                continue
            }
            if count == 0 { break } // EOF: the caller closed stdin.
            guard errno == EAGAIN || errno == EINTR else { break }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let remaining = Int32(max(0, end.timeIntervalSinceNow * 1_000))
            if remaining == 0 || poll(&descriptor, 1, remaining) <= 0 { break }
        }
        return data
    }
}
