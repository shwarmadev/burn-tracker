import Darwin
import Foundation
import Testing
@testable import ProcessExit

/// A child whose exit Foundation never reports: `isRunning` stays true whatever happens, as
/// `waitUntilExit()` saw it on macOS 26. It was never launched, so its pid
/// is 0 and a real signal must never be sent.
private final class LostExit: Process, @unchecked Sendable {
    private let lock = NSLock()
    private var terminations = 0
    var terminated: Int { lock.withLock { terminations } }
    override var isRunning: Bool { true }
    override var processIdentifier: Int32 { 0 }
    override func terminate() { lock.withLock { terminations += 1 } }
}

/// A real child that ignores SIGTERM. It gives up on its own after 5 minutes, so a failed test
/// leaves nothing running for long.
private func stubborn() throws -> Process {
    let ready = FileManager.default.temporaryDirectory.appending(path: "stubborn-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: ready) }
    let process = Process()
    process.executableURL = URL(filePath: "/bin/sh")
    process.arguments = [
        "-c", "trap '' TERM; echo $$ > \"$1\"; i=0; while [ $i -lt 300 ]; do sleep 1; i=$((i+1)); done",
        "sh", ready.path,
    ]
    try process.run()
    // It writes its pid once the trap is in; no signal goes before that.
    let deadline = ContinuousClock.now + promptly
    while (try? Data(contentsOf: ready))?.isEmpty ?? true, ContinuousClock.now < deadline { usleep(10_000) }
    return process
}

/// True once nothing answers at the child's pid: it was killed and reaped, not abandoned.
private func gone(_ process: Process) -> Bool {
    kill(process.processIdentifier, 0) == -1 && errno == ESRCH
}

/// Runs blocking `work` on its own thread, so it never holds one of the few threads the tests run
/// on, and says how long it took.
private func blocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> (T, Duration) {
    try await withCheckedThrowingContinuation { done in
        Thread {
            let start = ContinuousClock.now
            done.resume(with: Result { (try work(), ContinuousClock.now - start) })
        }.start()
    }
}

private func timed<T>(_ work: () async throws -> T) async rethrows -> (T, Duration) {
    let start = ContinuousClock.now
    return (try await work(), ContinuousClock.now - start)
}

/// The most a wait of a few seconds may take. Other tests hold the threads for up to half a minute on a busy Mac, and
/// every child that hangs does it for 5 minutes, so this still tells a bounded wait from an unbounded one.
private let promptly = Duration.seconds(120)

@Suite("Bounded child-process waits")
struct ProcessExitTests {
    @Test("a child that exits is seen at once")
    func exitedChild() async throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/true")
        try process.run()
        let (seen, _) = try await blocking { process.exited(within: promptly) }
        #expect(seen)
        #expect(await process.exited(within: promptly))
        #expect(await process.stop())
        try await process.finish(within: promptly)
        #expect(process.terminationStatus == 0)
    }

    @Test("a lost exit gives up at the cap instead of waiting forever")
    func lostExitWait() async throws {
        let process = LostExit()
        let (blockingGone, blockingTook) = try await blocking { process.exited(within: .milliseconds(200)) }
        #expect(!blockingGone)
        #expect(blockingTook >= .milliseconds(200) && blockingTook < promptly)
        let (asyncGone, asyncTook) = await timed { await process.exited(within: .milliseconds(200)) }
        #expect(!asyncGone)
        #expect(asyncTook >= .milliseconds(200) && asyncTook < promptly)
    }

    @Test("stopping a lost exit returns after grace and reap, and never signals pid 0")
    func lostExitStop() async throws {
        let process = LostExit()
        // A SIGKILL to pid 0 would kill this test run, so finishing proves it was not sent.
        let (blockingGone, blockingTook) = try await blocking {
            process.stop(grace: .milliseconds(100), reap: .milliseconds(100))
        }
        #expect(!blockingGone)
        #expect(blockingTook < promptly)
        let (asyncGone, asyncTook) = await timed {
            await process.stop(grace: .milliseconds(100), reap: .milliseconds(100))
        }
        #expect(!asyncGone)
        #expect(asyncTook < promptly)
        #expect(process.terminated == 2)
    }

    @Test("finish on a lost exit throws timedOut after the cap and the default stop")
    func lostExitFinish() async throws {
        let process = LostExit()
        // The cap, then stop's 1 s grace and 5 s reap: about 6.2 s, and more while other tests hold the threads.
        let (_, took) = await timed {
            await #expect(throws: ProcessExitError.timedOut(.milliseconds(200))) {
                try await process.finish(within: .milliseconds(200))
            }
        }
        #expect(took < promptly)
        #expect(process.terminated == 1)
    }

    @Test("a child that ignores SIGTERM is killed after the grace period")
    func stubbornStop() async throws {
        let blockingChild = try stubborn()
        let (blockingGone, blockingTook) = try await blocking { blockingChild.stop(grace: .milliseconds(200)) }
        #expect(blockingGone)
        #expect(blockingTook < promptly)
        #expect(blockingChild.terminationReason == .uncaughtSignal)
        #expect(blockingChild.terminationStatus == SIGKILL)
        #expect(gone(blockingChild))

        let asyncChild = try stubborn()
        let (asyncGone, asyncTook) = await timed { await asyncChild.stop(grace: .milliseconds(200)) }
        #expect(asyncGone)
        #expect(asyncTook < promptly)
        #expect(asyncChild.terminationStatus == SIGKILL)
        #expect(gone(asyncChild))
    }

    @Test("finish stops a hung child and throws timedOut")
    func hungFinish() async throws {
        let child = try stubborn()
        await #expect(throws: ProcessExitError.timedOut(.milliseconds(100))) {
            try await child.finish(within: .milliseconds(100))
        }
        #expect(gone(child))
    }

    @Test("the async stop still waits out its grace in a cancelled task")
    func cancelledStop() async throws {
        let child = try stubborn()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await timed { await child.stop(grace: .milliseconds(300)) }
        }
        let (stopped, waited) = await task.value
        // Task.sleep would return at once here; the grace must still be given.
        #expect(stopped)
        #expect(waited >= .milliseconds(300))
        #expect(gone(child))
    }

    @Test("a child that was never launched is left alone")
    func neverLaunched() async {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/true")
        #expect(await process.stop())
        #expect(await process.exited(within: .zero))
    }
}

@Suite("Pipe drain")
struct PipeDrainTests {
    /// A shell running `script`, and a drain on what it prints.
    private func draining(_ script: String, keep: Int = .max) throws -> (Process, PipeDrain) {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", script]
        process.standardOutput = output
        try process.run()
        return (process, try PipeDrain(output, keep: keep))
    }

    @Test("reads a large answer to its end")
    func readsLargeOutput() async throws {
        let (process, drain) = try draining("head -c 1048576 /dev/zero")
        defer { drain.stop() }
        try await process.finish(within: promptly)
        #expect(try drain.read(within: promptly).count == 1_048_576)
        #expect(drain.stop().count == 1_048_576)
    }

    @Test("keeps only the first bytes asked for, and still reads the rest so the child never stalls")
    func keepsAPrefix() async throws {
        let (process, drain) = try draining("head -c 1048576 /dev/zero", keep: 100)
        defer { drain.stop() }
        try await process.finish(within: promptly)
        #expect(try drain.read(within: promptly).count == 100)
    }

    @Test("stops at the deadline while a grandchild holds the pipe, and its thread ends")
    func heldOpen() throws {
        let (process, drain) = try draining("echo early; sleep 5 &")
        // Blocking: an async wait could come back after the grandchild ended, when other tests hold the threads.
        #expect(process.exited(within: promptly))

        let start = ContinuousClock.now
        #expect(throws: PipeDrainError.stillOpen) { try drain.read(within: .milliseconds(300)) }
        // The deadline, then one poll for the thread to see the cancel; well under the grandchild's 5 s.
        #expect(ContinuousClock.now - start < .seconds(4))
        // Its thread has ended: no time left to wait, and it answers.
        #expect(try drain.read(within: .zero) == Data("early\n".utf8))
    }
}

@Suite("No unbounded child waits")
struct NoWaitUntilExitTests {
    /// The repository root, from this file's path.
    static let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// Every Swift file in `folders` with its lines that aren't comments. The public export has no Private folder.
    private static func code(in folders: [String]) throws -> [(file: URL, lines: [Substring])] {
        try folders.flatMap { folder -> [(URL, [Substring])] in
            let base = root.appending(path: folder)
            guard let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { return [] }
            return try files.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }.map { file in
                let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
                return (file, lines.filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") })
            }
        }
    }

    @Test("no Swift code calls waitUntilExit()")
    func noWaitUntilExit() throws {
        let call = "." + "waitUntilExit()"
        let offenders = try Self.code(in: ["Sources", "Tests", "Private/Sources", "Private/Tests"])
            .filter { $0.lines.contains { $0.contains(call) } }.map(\.file.path)
        // Use Process.finish(within:), exited(within:) or stop() from ProcessExit instead.
        #expect(offenders.isEmpty, "waitUntilExit() can hang forever: \(offenders)")
        #expect(FileManager.default.fileExists(atPath: Self.root.appending(path: "Sources/ProcessExit").path))
    }

    /// The older ways to wait on a child, each of which can block forever: a semaphore signalled by
    /// `terminationHandler` (lost exits), a blocking read to the pipe's end (a grandchild holds it),
    /// a blocking stdin write (the child never reads) and a hand-rolled SIGKILL (no `isRunning`
    /// recheck, maybe pid 0). Production code that starts a child uses `ProcessExit` and `PipeDrain`.
    @Test("production code that starts a child never waits on it unbounded")
    func noUnboundedRunner() throws {
        let starts = ["Process()", "Process.run("]
        let unbounded = ["terminationHandler", "readDataToEndOfFile()", "readToEnd()", ", SIGKILL)", "fileHandleForWriting.write("]
        let offenders = try Self.code(in: ["Sources", "Private/Sources"])
            .filter { file, lines in
                !file.path.contains("/Sources/ProcessExit/") && lines.contains { line in starts.contains { line.contains($0) } }
            }
            .flatMap { file, lines in
                lines.filter { line in unbounded.contains { line.contains($0) } }
                    .map { "\(file.lastPathComponent): \($0.trimmingCharacters(in: .whitespaces))" }
            }
        #expect(offenders.isEmpty, "unbounded child waits; use ProcessExit and PipeDrain: \(offenders)")
    }
}

@Suite("Group child")
struct GroupChildTests {
    /// The leader's pid is its group id: it must stay unreaped (a zombie) until finish() has sent
    /// the group KILL, or an unrelated group that reused the id could get the signal.
    @Test("exited() leaves the leader unreaped; finish() reaps it last and returns its code")
    func reapsOnlyAfterKill() async throws {
        let output = Pipe()
        let child = try GroupChild.spawn(
            executable: URL(filePath: "/bin/sh"), arguments: ["-c", "exit 7"], environment: [:], stdout: output
        )
        try? output.fileHandleForWriting.close()
        #expect(await child.exited(within: promptly))
        // Still waitable: nobody reaped it.
        var info = siginfo_t()
        #expect(waitid(P_PID, id_t(child.pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0)
        #expect(info.si_pid == child.pid)
        #expect(await child.finish() == 7)
        var raw: Int32 = 0
        #expect(waitpid(child.pid, &raw, WNOHANG) == -1 && errno == ECHILD)
    }

    @Test("finish() ends a TERM-ignoring leader with KILL after the grace")
    func killsStubbornLeader() async throws {
        let output = Pipe()
        let child = try GroupChild.spawn(
            executable: URL(filePath: "/bin/sh"),
            arguments: ["-c", "trap '' TERM; i=0; while [ $i -lt 300 ]; do sleep 1; i=$((i+1)); done"],
            environment: [:],
            stdout: output
        )
        try? output.fileHandleForWriting.close()
        #expect(await !child.exited(within: .milliseconds(300)))
        let started = ContinuousClock.now
        #expect(await child.finish(grace: .milliseconds(300)) == 128 + SIGKILL)
        // KILL, not its own exit.
        #expect(ContinuousClock.now - started < promptly)
        #expect(kill(child.pid, 0) == -1 && errno == ESRCH)
    }
}
