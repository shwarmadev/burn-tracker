// The reopen line: which apps still run Codex on the login from before the last switch, until their servers end.
@testable import BurnAccounts
import BurnCore
import Foundation
import Testing
@testable import BurnControl

private final class Processes: CodexProcessReading, @unchecked Sendable {
    var servers: [Int32: CodexServerCandidate] = [:]
    var parents: [Int32: CodexProcessParent] = [:]
    var scans = 0
    func candidatePIDs() -> [Int32] {
        scans += 1
        return servers.keys.sorted()
    }
    func candidate(_ pid: Int32) -> CodexServerCandidate? { servers[pid] }
    func parent(of pid: Int32) -> CodexProcessParent? { parents[pid] }
}

private final class Inner: CodexCredentialChangeRecording, @unchecked Sendable {
    var calls: [String] = []
    func prepareCredentialChange() async throws -> CodexCredentialChangeHandle { calls.append("prepare"); return CodexCredentialChangeHandle() }
    func commitCredentialChange(_ change: CodexCredentialChangeHandle) async { calls.append("commit") }
    func cancelCredentialChange(_ change: CodexCredentialChangeHandle) async throws { calls.append("cancel") }
}

struct CodexReopenStatusTests {
    @Test func clockStampsOnlyCommittedWritesAndPassesEveryCallOn() async throws {
        let clock = CodexSwitchClock(now: { Date(timeIntervalSince1970: 42) })
        let inner = Inner()
        let recorder = clock.recorder(wrapping: inner)
        let first = try await recorder.prepareCredentialChange()
        try await recorder.cancelCredentialChange(first)
        #expect(clock.lastSwitch == nil)
        await recorder.commitCredentialChange(try await recorder.prepareCredentialChange())
        #expect(clock.lastSwitch == Date(timeIntervalSince1970: 42))
        #expect(inner.calls == ["prepare", "cancel", "prepare", "commit"])
        // With nothing to wrap it still hands out handles and stamps.
        let bare = CodexSwitchClock()
        await bare.recorder(wrapping: nil).commitCredentialChange(try await bare.recorder(wrapping: nil).prepareCredentialChange())
        #expect(bare.lastSwitch != nil)
    }

    /// Codex under T3 Code and in an iTerm shell, both started an hour before `serviceStart`.
    private static func processes() -> Processes {
        let processes = Processes()
        for (pid, parent) in [(Int32(10), Int32(5)), (11, 6)] {
            processes.servers[pid] = CodexServerCandidate(
                pid: pid, ppid: parent, uid: getuid(), startedAt: after(-3_600),
                executablePath: "/opt/homebrew/bin/codex", arguments: ["/opt/homebrew/bin/codex", "app-server"],
                codexHome: nil)
        }
        processes.parents = [
            5: CodexProcessParent(ppid: 1, executablePath: "/fixture-apps/T3 Code.app/Contents/MacOS/T3 Code"),
            6: CodexProcessParent(ppid: 7, executablePath: "/bin/zsh", hasTerminal: true),
            7: CodexProcessParent(ppid: 1, executablePath: "/fixture-apps/iTerm.app/Contents/MacOS/iTerm2"),
        ]
        return processes
    }

    @Test func thePageNamesOldServersAfterASwitchUntilTheyEnd() async throws {
        let harness = Harness(), processes = Self.processes()
        harness.accounts.set(.codex, poll(reading("a", 10), active: "a"))
        let service = await harness.service(processes: processes)
        await service.pass(.codex)
        #expect(processes.scans == 0)
        #expect(harness.shown(.codex)?.reopen == [])
        let recorder = await service.logins.switches.recorder(wrapping: nil)
        await recorder.commitCredentialChange(try await recorder.prepareCredentialChange())
        await service.pass(.codex)
        #expect(harness.shown(.codex)?.reopen == ["T3 Code"])
        #expect(harness.shown(.codex)?.startAgain == ["iTerm"])
        // The person reopens them.
        processes.servers = [:]
        await service.pass(.codex)
        #expect(harness.shown(.codex)?.reopen == [])
        #expect(harness.shown(.codex)?.startAgain == [])
        // None runs on the old login any more and none can come back, so no more looks.
        let scans = processes.scans
        await service.pass(.codex)
        #expect(processes.scans == scans)
    }

    @Test func aHostTheExtensionRestartsIsLeftOutAndADayOnTheLineGoes() async throws {
        let harness = Harness(), processes = Self.processes()
        let logins = await harness.service(processes: processes).logins
        let recorder = logins.switches.recorder(wrapping: nil)
        await recorder.commitCredentialChange(try await recorder.prepareCredentialChange())
        let switched = try #require(logins.switches.lastSwitch)
        let shown = await logins.look(after: HostStatus(), restarts: [5], now: switched)
        #expect((shown.reopen.reopen, shown.reopen.startAgain) == ([], ["iTerm"]))
        let scans = processes.scans
        let later = await logins.look(after: shown, restarts: [5], now: switched + 86_401)
        #expect(later.reopen.isEmpty && processes.scans == scans)
    }
}
