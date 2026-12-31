// What the public burn-control entry runs with (main.swift passes ControlComposition.public):
// no ops, and which commands it routes where. The service is never run.
import Foundation
import Testing
@testable import BurnControl

@MainActor
@Suite struct ControlCompositionTests {
    @Test func publicEntrySelectsNoOps() {
        let composition = ControlComposition.public
        let home = FileManager.default.temporaryDirectory.appending(path: "burn-composition-\(UUID().uuidString)")
        #expect(composition.controlExtension(AppPaths(home: home)) is NoControlExtension)
    }

    /// `setup` and `uninstall` belong to every entry point, as the commands `help` lists. The service is not started.
    @Test func publicEntryRoutesEveryCommand() async {
        var set: [[String]] = []
        for arguments in [["setup", "--json"], ["uninstall"]] {
            let code = await ControlCommand.main(["/tmp/burn-control"] + arguments, composition: .public) { arguments, _ in
                set.append(arguments)
                return ControlAnswer(ok: false, code: "seen", message: "", exitCode: 77)
            }
            #expect(code == 77)
        }
        #expect(set == [["setup", "--json"], ["uninstall"]])
        for name in ["help", "--help", "-h", "--version"] {
            #expect(await ControlCommand.main(["/tmp/burn-control", name], composition: .public) == 0)
        }
        guard case .run = ControlCommand.invocation(from: ["run"]) else { Issue.record("run is not the service"); return }
    }
}
