import AppKit
import BurnAppSupport
import WebKit

/// The web view lives longer than its SwiftUI host. Watch the current window,
/// including occlusion while it is still attached and ordered in.
final class PageShell: NSView {
    typealias Mode = WindowFade.Mode

    private let mode: Mode
    private let cover: LoadingCover
    lazy var fade = WindowFade(mode: mode) { [weak self] alpha in
        self?.window?.alphaValue = alpha
    }
    private let handoff = Motion()
    let resize = Motion()
    private var order: NSKeyValueObservation?
    private var menuTop: CGFloat?
    var shown: Bool { fade.shown }

    init(_ mode: Mode, web: WKWebView) {
        self.mode = mode
        cover = LoadingCover(mode: mode)
        super.init(frame: .zero)
        wantsLayer = true
        for child in [web, cover] {
            child.frame = bounds
            child.autoresizingMask = [.width, .height]
            addSubview(child)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func loading() {
        handoff.cancel()
        cover.alphaValue = 1
        cover.isHidden = false
    }

    func painted() {
        handoff.run(0.10, visible: shown) { [cover] t in
            cover.alphaValue = 1 - t
        } completion: { [cover] in cover.isHidden = true }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        order = nil
        if let window {
            NotificationCenter.default.removeObserver(self, name: nil, object: window)
            disappear(offScreen: true)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        if mode == .full {
            // An empty toolbar makes the title bar 40 points tall with the traffic lights centred, as the page's header is.
            window.toolbar = NSToolbar()
            window.toolbarStyle = .unifiedCompact
        }
        var events: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification,
            NSWindow.willMiniaturizeNotification, NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification,
        ]
        if mode == .compact {
            events += [NSWindow.didResizeNotification, NSWindow.didResignKeyNotification]
        }
        for event in events {
            NotificationCenter.default.addObserver(self, selector: #selector(windowChanged), name: event, object: window)
        }
        order = window.observe(\.isVisible) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.sync() }
        }
        sync()
    }

    override func viewDidHide() { super.viewDidHide(); disappear(offScreen: true) }
    override func viewDidUnhide() { super.viewDidUnhide(); sync() }

    func pinMenuTop() {
        if shown { menuTop = window?.frame.maxY }
    }

    @objc private func windowChanged(_ note: Notification) {
        switch note.name {
        case NSWindow.didResizeNotification:
            guard let window, let menuTop, abs(window.frame.maxY - menuTop) > 0.5 else { return }
            window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: menuTop))
        case NSWindow.willMiniaturizeNotification:
            disappear(offScreen: false)
        case NSWindow.willCloseNotification:
            disappear(offScreen: true)
        case NSWindow.didResignKeyNotification:
            if shown { orderOut() }
        default:
            // Back in use before it went, or the system never took it away. A sign-in window that is closing stays closing.
            if note.name == NSWindow.didBecomeKeyNotification, mode != .signin { fade.cancelHide() }
            sync(covered: note.name == NSWindow.didChangeOcclusionStateNotification
                && window?.occlusionState.contains(.visible) == false)
        }
    }

    /// `covered` comes only from an occlusion event: a window just ordered in reads as covered until the first one, and
    /// waiting for it would leave the window solid for a moment before its entrance.
    private func sync(covered: Bool = false) {
        guard let window else { return }
        if covered, window.isVisible, fade.isHiding {
            fade.finishHide()
        } else if window.isMiniaturized || (covered && window.isVisible) {
            disappear(offScreen: false)
        } else if window.isVisible, !isHiddenOrHasHiddenAncestor {
            fade.show()
        } else {
            disappear(offScreen: true)
        }
    }

    private func disappear(offScreen: Bool) {
        menuTop = nil
        fade.disappear(offScreen: offScreen)
        handoff.finish()
        resize.finish()
    }

    /// The page covers the title bar and takes its clicks, so it hands back the ones that move or zoom the window.
    func titleBarPressed(clicks: Int) {
        if clicks == 2 {
            window?.performZoom(nil)
        } else if let event = NSApp.currentEvent {
            window?.performDrag(with: event)
        }
    }

    func orderOut() {
        fade.dismiss { [weak window] in window?.orderOut(nil) }
    }
}

/// Leave focus, clicks and accessibility with WebKit throughout the handoff.
private final class LoadingCover: NSView {
    private let mode: PageShell.Mode

    init(mode: PageShell.Mode) {
        self.mode = mode
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let background: NSColor = switch mode {
        case _ where !dark: .init(srgbRed: 252/255, green: 252/255, blue: 251/255, alpha: 1)
        case .full: .init(srgbRed: 24/255, green: 24/255, blue: 23/255, alpha: 1)
        case .compact: .init(srgbRed: 40/255, green: 39/255, blue: 37/255, alpha: 1)
        case .signin: .init(srgbRed: 22/255, green: 22/255, blue: 21/255, alpha: 1)
        }
        background.setFill()
        let radius: CGFloat = mode == .signin ? 14 : 0
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        let label = NSAttributedString(string: "Loading…", attributes: [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.secondaryLabelColor,
        ])
        // Under the title bar, clear of the traffic lights.
        let top: CGFloat = mode == .full ? 56 : 16
        label.draw(at: NSPoint(x: 16, y: bounds.maxY - top - label.size().height))
    }
}
