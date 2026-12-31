import Foundation
import Testing
@testable import BurnControl

/// The osascript poster, run against stand-ins: nothing is posted for real.
struct ControlNotificationTests {
    @Test("a poster that never exits is stopped at the limit and logged")
    func stuckPosterIsStopped() async {
        #expect(await ControlNotification.run(URL(filePath: "/bin/sleep"), arguments: ["60"], limit: .milliseconds(300))
            == "notification failed: osascript timed out after 0.3 seconds")
    }

    @Test("a poster that exits is not stopped")
    func quickPoster() async {
        #expect(await ControlNotification.run(URL(filePath: "/usr/bin/true"), arguments: [], limit: .seconds(10)) == nil)
        #expect(await ControlNotification.run(URL(filePath: "/usr/bin/false"), arguments: [], limit: .seconds(10))
            == "notification failed: osascript exited 1")
    }
}
