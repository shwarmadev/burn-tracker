import AppKit
@testable import BurnAppSupport
import Testing

@MainActor
@Suite("Main window presentation")
struct WindowPresenterTests {
    @Test("reopen during a hide reverses it even while the window is still visible")
    func rapidReopen() {
        let app = FakeApp()
        app.isActive = true
        let window = FakeWindow(isVisible: false)
        app.windows = [window]
        let presenter = app.presenter
        var alpha: CGFloat = 1
        let fade = WindowFade(mode: .full) { alpha = $0 }
        fade.motion.startFrames = { _, _ in true }
        presenter.fade = fade
        presenter.toggle()
        window.isVisible = true
        fade.show()
        fade.motion.finish()
        presenter.toggle()
        #expect(fade.isHiding)
        presenter.toggle()
        fade.motion.finish()
        #expect(app.hideCount == 0)
        #expect(window.makeKeyAndOrderFrontCount == 2)

        // The same cancellation applies to Escape followed by Finder reopen.
        var orderedOut = false
        fade.dismiss { orderedOut = true }
        fade.motion.advance(elapsed: 0.045)
        let halfway = alpha
        #expect(halfway > 0 && halfway < 1)
        presenter.show()
        #expect(alpha == halfway)
        fade.motion.finish()
        #expect(alpha == 1)
        #expect(!fade.isHiding)
        #expect(!orderedOut)
        presenter.toggle()
        fade.motion.finish()
        #expect(app.hideCount == 1)
    }

    @Test("the window is never solid while it leaves or before its entrance")
    func neverFlashes() {
        var alphas: [CGFloat] = []
        let fade = WindowFade(mode: .full) { alphas.append($0) }
        fade.motion.startFrames = { _, _ in true }
        // Off screen from the start, so even the first opening starts clear.
        fade.disappear(offScreen: true)
        #expect(alphas.last == WindowFade.clear)
        fade.show()
        #expect(alphas.last == WindowFade.clear)
        fade.motion.finish()
        #expect(alphas.last == 1)

        // The app takes a moment to hide after the fade: nothing turns the window solid in between.
        alphas = []
        var hidden = false
        fade.dismiss { hidden = true }
        fade.motion.advance(elapsed: 0.045)
        fade.motion.finish()
        #expect(hidden && fade.isHiding)
        fade.show()
        fade.disappear(offScreen: true)
        #expect(alphas == alphas.sorted(by: >) && alphas.last == WindowFade.clear)
        fade.show()
        #expect(alphas.last == WindowFade.clear)
        fade.motion.finish()
        #expect(alphas.last == 1 && fade.shown && !fade.isHiding)
    }

    @Test("a dismissal always ends: with no window, when covered, and when the system never takes the window away")
    func dismissalEnds() {
        var alpha: CGFloat = 0
        let fade = WindowFade(mode: .full) { alpha = $0 }
        fade.motion.startFrames = { _, _ in true }
        var done = 0
        fade.dismiss { done += 1 }
        #expect(done == 1 && !fade.isHiding)

        fade.disappear(offScreen: true)
        fade.show()
        fade.motion.finish()
        fade.dismiss { done += 1 }
        fade.finishHide()
        #expect(done == 2 && fade.isHiding && alpha == WindowFade.clear)
        fade.cancelHide()
        fade.motion.finish()
        #expect(alpha == 1 && !fade.isHiding)
    }

    @Test("minimising or closing during Cmd+8 cancels the pending app hide", arguments: [true, false])
    func systemDismissal(minimise: Bool) {
        let app = FakeApp()
        app.isActive = true
        let window = FakeWindow()
        app.windows = [window]
        let presenter = app.presenter
        var alpha: CGFloat = 1
        var visibility: [Bool] = []
        let fade = WindowFade(mode: .full) { alpha = $0 }
        fade.motion.startFrames = { _, _ in true }
        fade.visibility = { visibility.append($0) }
        presenter.fade = fade
        fade.show()
        presenter.toggle()
        fade.motion.advance(elapsed: 0.04)
        #expect(fade.isHiding && alpha < 1)
        window.isMiniaturized = minimise
        window.isVisible = minimise
        fade.disappear(offScreen: !minimise)
        fade.motion.finish()
        #expect(app.hideCount == 0)
        #expect(!fade.isHiding && !fade.shown)
        #expect(alpha == (minimise ? 1 : WindowFade.clear))
        presenter.show()
        fade.show()
        if minimise { #expect(alpha == 1) }
        fade.motion.finish()
        #expect(fade.shown && alpha == 1)
        #expect(visibility.last == true)
        #expect(app.hideCount == 0)
    }

    @Test("covering the sign-in panel still completes its close exactly once")
    func coveredPanelCloses() {
        var closed = 0
        let fade = WindowFade(mode: .signin) { _ in }
        fade.motion.startFrames = { _, _ in true }
        fade.show()
        fade.dismiss { closed += 1 }
        fade.disappear(offScreen: false)
        fade.motion.finish()
        #expect(closed == 1)
        #expect(!fade.shown && !fade.isHiding)
    }

    @Test("an active app with an auxiliary window still toggles out")
    func hidesWhileAuxiliaryWindowIsPresent() {
        let app = FakeApp()
        app.isActive = true
        let auxiliaryWindow = FakeWindow(identifier: "burn-auxiliary", title: "Confirmation")
        let mainWindow = FakeWindow()
        app.windows = [auxiliaryWindow, mainWindow]
        var openCount = 0
        let presenter = app.presenter
        presenter.installOpenWindowAction { openCount += 1 }

        presenter.toggle()

        #expect(app.hideCount == 1)
        #expect(openCount == 0)
        #expect(app.unhideCount == 0)
        #expect(app.activateCount == 0)
        #expect(auxiliaryWindow.makeKeyAndOrderFrontCount == 0)
        #expect(mainWindow.makeKeyAndOrderFrontCount == 0)
        #expect(mainWindow.deminiaturizeCount == 0)
    }

    @Test("a window behind, minimized or ordered out toggles to the front instead of hiding", arguments: [
        (active: false, minimized: false, visible: true), (true, true, true), (true, false, false),
    ])
    func togglesToTheFront(active: Bool, minimized: Bool, visible: Bool) {
        let app = FakeApp()
        app.isActive = active
        let window = FakeWindow(isMiniaturized: minimized, isVisible: visible)
        app.windows = [window]

        app.presenter.toggle()

        #expect(app.hideCount == 0)
        #expect(app.unhideCount == 1)
        #expect(app.activateCount == 1)
        #expect(window.deminiaturizeCount == (minimized ? 1 : 0))
        #expect(window.makeKeyAndOrderFrontCount == 1)
    }

    @Test("an existing minimized window is restored immediately without changing its other behavior")
    func restoresExistingWindow() {
        let app = FakeApp()
        let window = FakeWindow(title: "Different localized title", isMiniaturized: true)
        app.windows = [window]
        var openCount = 0
        let presenter = app.presenter
        presenter.installOpenWindowAction { openCount += 1 }

        presenter.show()

        #expect(openCount == 0)
        #expect(app.unhideCount == 1)
        #expect(app.activateCount == 1)
        #expect(window.deminiaturizeCount == 1)
        #expect(window.makeKeyAndOrderFrontCount == 1)
        #expect(window.collectionBehavior.contains(.managed))
        #expect(window.collectionBehavior.contains(.moveToActiveSpace))
        #expect(window.collectionBehavior.contains(.fullScreenAuxiliary))
    }

    @Test("a closed window is opened once and presented after one bounded retry")
    func opensClosedWindow() {
        let app = FakeApp()
        var openCount = 0
        let presenter = app.presenter
        presenter.installOpenWindowAction { openCount += 1 }

        presenter.toggle()
        presenter.show()

        #expect(openCount == 1)
        #expect(app.retries.count == 1)
        let recreated = FakeWindow(identifier: nil)
        app.windows = [recreated]
        app.runRetry()

        #expect(recreated.makeKeyAndOrderFrontCount == 1)
        #expect(app.activateCount == 1)
        #expect(app.retries.isEmpty)
    }
}

@MainActor
private final class FakeApp {
    var windows: [any WindowHandle] = []
    var isActive = false
    private(set) var unhideCount = 0
    private(set) var activateCount = 0
    private(set) var hideCount = 0
    private(set) var retries: [@MainActor () -> Void] = []

    var presenter: WindowPresenter {
        WindowPresenter(app: .init(windows: { self.windows }, isActive: { self.isActive }, hide: { self.hideCount += 1 },
                                   unhide: { self.unhideCount += 1 }, activate: { self.activateCount += 1 },
                                   soon: { self.retries.append($0) }))
    }

    func runRetry() { retries.removeFirst()() }
}

@MainActor
private final class FakeWindow: WindowHandle {
    let identifier: NSUserInterfaceItemIdentifier?
    let title: String
    var isMiniaturized: Bool
    var isVisible: Bool
    var collectionBehavior: NSWindow.CollectionBehavior = .managed
    private(set) var deminiaturizeCount = 0
    private(set) var makeKeyAndOrderFrontCount = 0

    init(identifier: String? = WindowPresenter.windowID, title: String = WindowPresenter.title, isMiniaturized: Bool = false,
         isVisible: Bool = true) {
        self.identifier = identifier.map { NSUserInterfaceItemIdentifier($0) }
        self.title = title
        self.isMiniaturized = isMiniaturized
        self.isVisible = isVisible
    }

    func deminiaturize(_ sender: Any?) {
        isMiniaturized = false
        deminiaturizeCount += 1
    }

    func makeKeyAndOrderFront(_ sender: Any?) {
        makeKeyAndOrderFrontCount += 1
    }
}
