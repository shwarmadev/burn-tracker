import Foundation

/// Only content is replayable. Visibility and refresh are current state.
@MainActor
package final class PageBridge {
    private let mode: WindowFade.Mode
    private let defaults: UserDefaults
    private static let seenKey = "quickGuideSeen"
    private let evaluate: (String) -> Void
    private var ready = false
    private var latest: String?
    private var visible = false
    private var refreshing = false

    package init(mode: WindowFade.Mode, defaults: UserDefaults = .standard, evaluate: @escaping (String) -> Void) {
        self.mode = mode
        self.defaults = defaults
        self.evaluate = evaluate
    }

    // Decide before React paints, including when WebKit restarts the document.
    package var baseURL: URL? {
        let guide = mode == .full && !defaults.bool(forKey: Self.seenKey)
        return URL(string: "https://burn.local/?view=" + mode.rawValue + (guide ? "&guide" : ""))
    }

    package func guideSeen() {
        if mode == .full { defaults.set(true, forKey: Self.seenKey) }
    }

    package func reload() { ready = false }

    package func loaded() {
        ready = true
        evaluate("window.burn.visible(\(visible))")
        if let latest { evaluate(latest) }
        // A push clears busy, even when replaying an older report during a fetch.
        if refreshing { evaluate("window.burn.refreshing(true)") }
    }

    package func content(_ script: String) {
        latest = script
        if ready { evaluate(script) }
    }

    package func setVisible(_ shown: Bool) {
        guard visible != shown else { return }
        visible = shown
        if ready { evaluate("window.burn.visible(\(shown))") }
    }

    private func setRefreshing(_ busy: Bool) {
        refreshing = busy
        if ready { evaluate("window.burn.refreshing(\(busy))") }
    }

    package static func refresh(_ pages: [PageBridge], operation: () async -> Void) async {
        for page in pages { page.setRefreshing(true) }
        await operation()
        for page in pages { page.setRefreshing(false) }
    }
}
