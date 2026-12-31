import BurnAccounts
import BurnCore
import Foundation
import Testing
@testable import BurnControl

/// Notes every hook the service calls.
@MainActor
final class SpyExtension: ControlExtension {
    private(set) var starts: [Bool] = []
    private(set) var changes: [Bool] = []
    private(set) var polled: [Tool] = []
    var codexRestartHosts: Set<Int32> = []
    /// Runs each time the service builds status.json.
    var onStatus: @MainActor () -> Void = {}
    var codexSessions: String? {
        onStatus()
        return nil
    }
    private(set) var rechecks = 0
    var recheckCodexSessions: (@Sendable () async -> Void)? { { await self.recheck() } }
    private func recheck() { rechecks += 1 }
    var credentialChanges: (any CodexCredentialChangeRecording)? { nil }
    var codexSwitchHeld: @Sendable () -> Bool { { false } }

    func start(usageOnly: Bool) {
        #expect(polled.isEmpty, "start comes before any pass")
        starts.append(usageOnly)
    }
    func didPoll(_ tool: Tool, _ report: Report, _ read: LastRead) async { polled.append(tool) }
    func usageOnlyChanged(_ usageOnly: Bool) async { changes.append(usageOnly) }
    nonisolated func cancelTasks() {}
}

@MainActor
struct ControlExtensionTests {
    let harness = Harness(), spy = SpyExtension()

    @Test func itStartsOnceBeforeAnyPassAndHearsOfEachPollTaken() async throws {
        let service = await harness.service(ops: spy)
        let running = Task { try? await service.run() }
        await harness.until { Set(spy.polled) == Set(Tool.allCases) }
        #expect(spy.starts == [false])
        #expect(spy.polled.count == Tool.allCases.count)
        await service.stop()
        running.cancel()
        await running.value
    }

    @Test func aChangeMadeByHandIsHeardOnce() async throws {
        let service = await harness.service(ops: spy)
        await service.pass(.claude)
        harness.write(config: #"{"usage_only": true}"#)
        await service.pass(.claude)
        await service.pass(.codex)
        #expect(spy.changes == [false, true])
    }
}
