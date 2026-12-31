import Foundation
import Testing
@testable import BurnControl

@Suite("Where Codex keeps its files")
struct AppPathsTests {
    /// As Codex reads it: set to nothing is not set.
    @Test(arguments: [(nil, "/Users/example/.codex"), ("", "/Users/example/.codex"), ("/opt/codex", "/opt/codex")] as [(String?, String)])
    func codexHomeFollowsItsVariable(set: String?, path: String) {
        let environment = set.map { ["CODEX_HOME": $0] } ?? [:]
        #expect(AppPaths.codexHome(in: URL(filePath: "/Users/example"), environment: environment).path == path)
    }
}
