import AppKit

@MainActor
protocol WindowHandle: AnyObject {
    var identifier: NSUserInterfaceItemIdentifier? { get }
    var title: String { get }
    var isMiniaturized: Bool { get }
    var isVisible: Bool { get }
    var collectionBehavior: NSWindow.CollectionBehavior { get set }
    func deminiaturize(_ sender: Any?)
    func makeKeyAndOrderFront(_ sender: Any?)
}

extension NSWindow: WindowHandle {}

/// Shows or hides Burn's window: hides the app when the window is already frontmost, else brings the window to the
/// current Space, opening it first when SwiftUI has not made it yet.
@MainActor
public final class WindowPresenter {
    /// The running app, or a test's.
    @MainActor
    struct App {
        var windows: @MainActor () -> [any WindowHandle] = { NSApp.windows }
        var isActive: @MainActor () -> Bool = { NSApp.isActive }
        var hide: @MainActor () -> Void = { NSApp.hide(nil) }
        var unhide: @MainActor () -> Void = { NSApp.unhide(nil) }
        var activate: @MainActor () -> Void = { NSApp.activate() }
        var soon: @MainActor (@escaping @MainActor () -> Void) -> Void = { action in
            Task { try? await Task.sleep(for: .milliseconds(100)); action() }
        }
    }

    /// The SwiftUI Window id; its NSWindow identifier starts with it.
    public static let windowID = "main"
    public static let title = "Burn Tracker"

    private let app: App
    private var openWindowAction: (@MainActor () -> Void)?
    private var isWaitingForWindow = false
    package weak var fade: WindowFade?

    public convenience init() { self.init(app: App()) }
    init(app: App) { self.app = app }

    /// SwiftUI's openWindow(id:), installed once the scene is up.
    public func installOpenWindowAction(_ action: @escaping @MainActor () -> Void) {
        openWindowAction = action
    }

    public func toggle() {
        if let window, app.isActive(), window.isVisible, !window.isMiniaturized, fade?.isHiding != true {
            guard let fade else { app.hide(); return }
            fade.dismiss { [app] in app.hide() }
            return
        }
        show()
    }

    public func show() {
        fade?.cancelHide()
        if let window {
            present(window)
            return
        }
        guard !isWaitingForWindow else { return }
        isWaitingForWindow = true
        openWindowAction?()
        if let window {
            isWaitingForWindow = false
            present(window)
            return
        }
        app.soon { [weak self] in
            guard let self else { return }
            self.isWaitingForWindow = false
            if let window = self.window { self.present(window) }
        }
    }

    private var window: (any WindowHandle)? {
        let windows = app.windows()
        return windows.first { window in
            let id = window.identifier?.rawValue
            return id == Self.windowID || id?.hasPrefix("\(Self.windowID)-") == true
        }
            ?? windows.first { $0.title == Self.title }
    }

    private func present(_ window: any WindowHandle) {
        app.unhide()
        app.activate()
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.collectionBehavior.formUnion([.moveToActiveSpace, .fullScreenAuxiliary])
        window.makeKeyAndOrderFront(nil)
    }
}
