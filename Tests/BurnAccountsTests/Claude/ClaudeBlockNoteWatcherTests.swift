import BurnCore
import Foundation
import Testing
@testable import BurnAccounts

@Suite("Claude block note watcher")
struct ClaudeBlockNoteWatcherTests {
    @Test("does not fire at start when there is no file")
    func doesNotFireAtStartWithNoFile() async throws {
        let probe = ReactionProbe()
        let watcher = watcher(path: try temporaryDirectory().appending(path: "missing.jsonl"), probe: probe)
        await watcher.start()

        try await Task.sleep(for: .milliseconds(200))

        #expect(await probe.count == 0)
    }

    @Test("fires once at start when notes are already on disk")
    func firesOnceAtStartWithAnExistingFile() async throws {
        // A block written while the app was down must still be honoured on the next launch.
        let path = try temporaryDirectory().appending(path: "notes.jsonl")
        try Data("one\n".utf8).write(to: path)
        let probe = ReactionProbe()
        let watcher = watcher(path: path, probe: probe)
        await watcher.start()

        try await probe.wait(for: 1)
        try await Task.sleep(for: .milliseconds(200))

        #expect(await probe.count == 1)
    }

    @Test("stops when nothing holds the watcher any more")
    func stopsWhenTheOwnerIsGone() async throws {
        let path = try temporaryDirectory().appending(path: "notes.jsonl")
        try Data("one\n".utf8).write(to: path)
        let probe = ReactionProbe()
        var watcher: ClaudeBlockNoteWatcher? = watcher(path: path, probe: probe)
        await watcher?.start()

        try await probe.wait(for: 1)
        watcher = nil
        try await Task.sleep(for: .milliseconds(100))
        let frozen = await probe.count
        try Data("one\ntwo\n".utf8).write(to: path)
        try await Task.sleep(for: .milliseconds(200))

        #expect(await probe.count == frozen)
    }

    @Test("fires when a note appears after launch, in the file or waiting beside it", arguments: [false, true])
    func firesWhenANoteAppearsAfterLaunch(waiting: Bool) async throws {
        let path = try temporaryDirectory().appending(path: "notes.jsonl")
        let probe = ReactionProbe()
        let watcher = watcher(path: path, probe: probe)
        await watcher.start()

        try await Task.sleep(for: .milliseconds(60))
        let note = waiting ? ClaudeBlockNotesFile(path: path).waiting.appending(path: "one.jsonl") : path
        try PrivateAtomicFile.write(Data("one\n".utf8), to: note)

        try await probe.wait(for: 1)
    }

    @Test("fires when the file grows or shrinks", arguments: [("one\n", "one\ntwo\n"), ("one\ntwo\n", "x\n")])
    func firesWhenTheFileChanges(before: String, after: String) async throws {
        let path = try temporaryDirectory().appending(path: "notes.jsonl")
        try Data(before.utf8).write(to: path)
        let probe = ReactionProbe()
        let watcher = watcher(path: path, probe: probe)
        await watcher.start()

        try await probe.wait(for: 1)
        try Data(after.utf8).write(to: path)

        try await probe.wait(for: 2)
    }

    private func watcher(path: URL, probe: ReactionProbe) -> ClaudeBlockNoteWatcher {
        ClaudeBlockNoteWatcher(path: path, interval: .milliseconds(20)) {
            await probe.react()
        }
    }
}

private actor ReactionProbe {
    private(set) var count = 0

    func react() { count += 1 }

    /// The deadline only stops a stalled watcher hanging the run. It sits far above any
    /// real tick because a loaded parallel run can starve the loop for seconds.
    func wait(for target: Int, timeout: Duration = .seconds(60)) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while count < target {
            guard ContinuousClock.now < deadline else {
                Issue.record("watcher reached \(count) reactions, expected \(target)")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
