import BurnAppSupport
import Foundation
import Testing

@MainActor
struct PageBridgeTests {
    @Test func onlyTheFullWindowOffersTheGuideUntilDismissed() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let full = PageBridge(mode: .full, defaults: defaults) { _ in }
        for mode in [WindowFade.Mode.compact, .signin] {
            let other = PageBridge(mode: mode, defaults: defaults) { _ in }
            #expect(other.baseURL?.query == "view=\(mode.rawValue)")
        }
        #expect(full.baseURL?.query == "view=full&guide")
        full.loaded()
        full.reload()
        #expect(full.baseURL?.query == "view=full&guide")
        full.guideSeen()
        #expect(full.baseURL?.query == "view=full")
        let reopened = PageBridge(mode: .full, defaults: defaults) { _ in }
        #expect(reopened.baseURL?.query == "view=full")
    }

    @Test func signalsNeverDisplaceTheLatestContent() async {
        var sent = [String]()
        let page = PageBridge(mode: .full) { sent.append($0) }
        page.content("old")
        page.content("report")
        page.setVisible(true)
        await PageBridge.refresh([page]) {}
        #expect(sent.isEmpty)
        page.loaded()
        page.setVisible(false)
        page.setVisible(false)
        #expect(sent == ["window.burn.visible(true)", "report", "window.burn.visible(false)"])
        page.reload()
        sent.removeAll()
        await PageBridge.refresh([page]) { page.loaded() }
        #expect(sent == ["window.burn.visible(false)", "report", "window.burn.refreshing(true)", "window.burn.refreshing(false)"])
    }

    @Test func aRefreshShowsBothPagesBusyThenReleasesThem() async {
        var sent = [String]()
        let pages = (0..<2).map { index in PageBridge(mode: .full) { sent.append("\(index) \($0)") } }
        for page in pages { page.loaded() }
        sent.removeAll()
        await PageBridge.refresh(pages) {}
        #expect(sent == [
            "0 window.burn.refreshing(true)", "1 window.burn.refreshing(true)",
            "0 window.burn.refreshing(false)", "1 window.burn.refreshing(false)",
        ])
    }
}
