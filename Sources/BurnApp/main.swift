// Burn draws the local service's report in the menu bar, the drop-down and the window.
// When enabled, Cmd+8 shows or hides the window.
import AppKit
import BurnAppSupport
import BurnCore
import BurnProfile
import SwiftUI
import WebKit

/// One web view on the bundled page. It never navigates away; the page's messages (web/app/main.tsx: "open the
/// window", "close it", a press on its title bar, the drop-down's size) come back through the "burn" handler.
@MainActor
final class Page: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let view: WKWebView
    let shell: PageShell
    let bridge: PageBridge
    var onOpen: () -> Void = {}
    var onSignIn: (String?, String?) -> Void = { _, _ in }
    var onAction: ([String: Any]) -> Void = { _ in }
    var onClose: () -> Void = {}
    /// The page is up and drawing the report, or has gone (its content process ended).
    var onReady: (Bool) -> Void = { _ in }
    var onSize: (CGSize) -> Void = { _ in }
    /// Light, dark, or as the Mac is.
    var onTheme: (ColorScheme?) -> Void = { _ in }
    private let html: String

    init(mode: PageShell.Mode) {
        let config = WKWebViewConfiguration()
        // Nothing on disk: Burn writes only its own folder.
        config.websiteDataStore = .nonPersistent()
        view = WKWebView(frame: .zero, configuration: config)
        shell = PageShell(mode, web: view)
        bridge = PageBridge(mode: mode) { [weak view] in view?.evaluateJavaScript($0) }
        shell.fade.visibility = bridge.setVisible
        html = Bundle.main.url(forResource: "index", withExtension: "html")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            ?? "<p>Burn is missing Resources/index.html; build with scripts/build-app.sh.</p>"
        super.init()
        config.userContentController.add(self, name: "burn")
        view.navigationDelegate = self
        view.setValue(false, forKey: "drawsBackground")
        view.loadHTMLString(html, baseURL: bridge.baseURL)
    }

    /// Hands the page the latest report, held until the page says it is ready.
    func push(_ json: String) {
        bridge.content("window.burn.push(\(json))")
    }

    // React may commit after "ready", especially when sign-in is waiting for
    // its first state. Wait for a populated root and one visible paint interval.
    private static let firstPaint = """
    (() => {
      const root = document.getElementById("root") ?? document.body;
      let frame;
      function wait() {
        cancelAnimationFrame(frame);
        if (document.hidden || document.documentElement.hasAttribute("data-occluded") || !root.firstElementChild) return;
        observer.disconnect();
        frame = requestAnimationFrame(() => {
          frame = requestAnimationFrame(() => {
            document.removeEventListener("burn-visibility", wait);
            document.removeEventListener("visibilitychange", wait);
            window.webkit.messageHandlers.burn.postMessage({ painted: true });
          });
        });
      }
      const observer = new MutationObserver(wait);
      observer.observe(root, { childList: true });
      document.addEventListener("burn-visibility", wait);
      document.addEventListener("visibilitychange", wait);
      wait();
    })()
    """

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // The missing-resource fallback has no bridge and never posts ready.
        webView.evaluateJavaScript(Self.firstPaint)
    }

    /// A crashed page (macOS kills web content under memory pressure) loads again, and says it is ready again.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        bridge.reload()
        onReady(false)
        shell.loading()
        webView.loadHTMLString(html, baseURL: bridge.baseURL)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.navigationType == .other ? .allow : .cancel)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return }
        if body["ready"] != nil { bridge.loaded(); onReady(true) }
        if body["guideSeen"] != nil { bridge.guideSeen() }
        if body["painted"] != nil { shell.painted() }
        if body["open"] != nil { onOpen() }
        if body["signIn"] != nil { onSignIn(body["tool"] as? String, body["id"] as? String) }
        onAction(body)
        if body["close"] != nil { onClose() }
        if let theme = body["theme"] as? String { onTheme(["light": .light, "dark": .dark][theme]) }
        if let clicks = body["titleBar"] as? Int { shell.titleBarPressed(clicks: clicks) }
        if let w = body["width"] as? Double, let h = body["height"] as? Double { onSize(CGSize(width: w, height: h)) }
    }
}

@MainActor
final class Model: ObservableObject {
    @Published var menuImage: NSImage?
    private var menu = MenuLabel.startup
    private let labelFade = Motion()
    /// The shortcut that works right now.
    @Published private(set) var shortcut: Shortcut?
    var applyShortcut: (Shortcut?) -> Bool = { _ in false }
    /// The web view owns every notice; the native footer speaks only while it has nothing up.
    @Published private(set) var pageShows = false
    /// The drop-down's web view fits its rows; this is its size until the page reports it.
    @Published var compactSize = CGSize(width: 360, height: 80)
    /// The window's look: what the page asks for, or the Mac's. SwiftUI undoes one set on its window directly, and leaves
    /// the page in the old one when it is asked for none, so it is always asked for one.
    var look: ColorScheme { theme ?? mac }
    @Published private var theme: ColorScheme?
    @Published private var mac = ColorScheme.light
    private var macLook: NSKeyValueObservation?
    let compact = Page(mode: .compact)
    let page = Page(mode: .full)
    private var signIns: [SignInAccount] = []
    private var signInWindow: SignInWindow?
    /// Asked for while the last window was closing.
    private var signInAfterClose: (tool: String?, id: String?)?
    /// Posts the service's alerts while this app runs; the service falls back to osascript otherwise.
    let notifications = AppNotifications(file: paths.appAlerts)

    func showSignIn(tool: String?, id: String?) {
        compact.shell.orderOut()
        let queue = SignInAccount.queue(signIns, tool: tool, id: id)
        if let signInWindow, id == nil || !queue.isEmpty {
            // One sign-in at a time: a closing window's is cancelled first.
            if !signInWindow.show(for: id == nil ? nil : queue.first) { signInAfterClose = (tool, id) }
            return
        }
        guard !queue.isEmpty else { compact.onOpen(); return }
        let window = SignInWindow(accounts: queue)
        signInWindow = window
        window.didClose = { [weak self] fallback in
            guard let self else { return }
            let next = signInAfterClose
            (signInWindow, signInAfterClose) = (nil, nil)
            if fallback { compact.onOpen(); return }
            Task {
                await self.fetch()
                if let next { self.showSignIn(tool: next.tool, id: next.id) }
            }
        }
        _ = window.show()
    }

    /// A clicked alert: the sign-in window for the account it names, or Burn's window.
    func openAlert(tool: String?, id: String?) {
        guard id != nil else { compact.onOpen(); return }
        showSignIn(tool: tool, id: id)
    }

    private var timer: Timer?
    private var fetching = false

    func start() {
        guard timer == nil else { return }
        compact.onSize = { [weak self] size in
            guard let self, size.height > 0, size != compactSize else { return }
            compactSize = size
        }
        macLook = NSApp.observe(\.effectiveAppearance, options: .initial) { [weak self] app, _ in
            MainActor.assumeIsolated {
                self?.mac = app.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
            }
        }
        page.onTheme = { [weak self] in self?.theme = $0 }
        page.onClose = { [weak self] in self?.page.shell.orderOut() }
        compact.onReady = { [weak self] ready in self?.pageShows = ready }
        notifications.onSignIn = { [weak self] tool, id in
            Task { await self?.fetch(); self?.openAlert(tool: tool, id: id) }
        }
        Task { await fetch() }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.fetch() }
        }
    }

    /// The service's latest report into both pages and the menu bar.
    func fetch() async {
        guard !fetching else { return }
        fetching = true
        defer { fetching = false }
        await PageBridge.refresh([compact.bridge, page.bridge]) { await readReport() }
    }

    /// The report is the one thing the menu and both pages draw. A refused or unreadable one shows "waiting for Burn".
    private func readReport() async {
        let report = await Task.detached { try? Report.read(paths.report) }.value
        // A failed read keeps the last one. One another app holds is tried again at each read.
        if let report, report.shortcut != shortcut { shortcut = applyShortcut(report.shortcut) ? report.shortcut : nil }
        signIns = SignInAccount.needed(in: report)
        // The guide names only keys that work.
        var shown = report
        shown?.shortcut = shortcut
        let json = shown.flatMap { try? Report.encoder.encode($0) }.map { String(decoding: $0, as: UTF8.self) } ?? "null"
        for view in [compact, page] { view.push(json) }
        // On its own: macOS answers its question about notifications only when the person does, and the numbers never wait for that.
        Task { await notifications.poster.deliver(report) }
        let label = MenuLabel(report, now: Date())
        guard label != menu else { return }
        let previous = menu
        menu = label
        label.crossfade(from: previous, using: labelFade) { [weak self] in self?.menuImage = $0 }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let presenter = WindowPresenter()
    private let hotKey = HotKey()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The build profile markers this app was built with. Reading them here also keeps them in the binary, which
        // build-app.sh checks.
        NSLog("Burn: \(BuildProfile.profileDigest)")
    }

    /// The one last logged as taken, so each is logged once however often it is tried.
    private var shortcutTaken: Shortcut?

    /// Swaps the shortcut for another, or for none. False when it does not work.
    func applyShortcut(_ shortcut: Shortcut?) -> Bool {
        guard let shortcut else {
            hotKey.shutdown()
            shortcutTaken = nil
            return false
        }
        do {
            try hotKey.register(shortcut) { [presenter] in presenter.toggle() }
            shortcutTaken = nil
            return true
        } catch {
            if shortcutTaken != shortcut { NSLog("Burn: \(shortcut.text) is taken (\(error))") }
            shortcutTaken = shortcut
            return false
        }
    }

    /// Opening Burn again (Finder, Spotlight, `open`) shows the window, as the shortcut does.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        presenter.show()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotKey.shutdown()
    }
}

/// Puts a Page's web view in SwiftUI. The view is the Page's own, so it keeps its state across openings.
struct WebHost: NSViewRepresentable {
    let page: Page
    func makeNSView(context: Context) -> PageShell { page.shell }
    func updateNSView(_ view: PageShell, context: Context) {}
}

/// The menu-bar title. It is the only view up at launch, so it starts the model and installs openWindow: without
/// that, Cmd+8 would do nothing until the drop-down had been opened once.
struct MenuTitle: View {
    @ObservedObject var model: Model
    let delegate: AppDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if let image = model.menuImage {
                Image(nsImage: image).renderingMode(.original)
                    .accessibilityLabel(image.accessibilityDescription ?? "Burn")
            } else {
                Text("Burn")
            }
        }.onAppear {
            let presenter = delegate.presenter
            presenter.fade = model.page.shell.fade
            model.applyShortcut = delegate.applyShortcut
            presenter.installOpenWindowAction { openWindow(id: WindowPresenter.windowID) }
            model.compact.onOpen = { [weak model, presenter] in
                model?.compact.shell.orderOut()
                presenter.show()
            }
            model.compact.onSignIn = { [weak model] tool, id in model?.showSignIn(tool: tool, id: id) }
            model.page.onSignIn = model.compact.onSignIn
            model.start()
        }
    }
}

/// Keep Open and Quit available even if WebKit cannot load the page.
struct Dropdown: View {
    @ObservedObject var model: Model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var height: CGFloat?

    var body: some View {
        VStack(spacing: 0) {
            WebHost(page: model.compact).frame(width: model.compactSize.width, height: model.compactSize.height)
            if !model.pageShows {
                Text("Waiting for Burn").font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 16).padding(.bottom, 8)
                    .frame(maxWidth: .infinity, alignment: .leading).transition(.opacity)
            }
            HStack {
                Button(model.shortcut.map { "Open  \($0.label)" } ?? "Open") { model.compact.onOpen() }
                    .contentTransition(.opacity)
                Spacer()
                Button("Quit Burn") { NSApp.terminate(nil) }
            }
            .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
            .padding(.horizontal, 16).padding(.bottom, 12)
        }
        .frame(width: model.compactSize.width)
        .fixedSize(horizontal: false, vertical: true)
        .animation(footerAnimation, value: model.pageShows)
        .animation(footerAnimation, value: model.shortcut)
        // Measure the final layout once, including native notes. Only the
        // outer clip changes, so WebKit cannot feed back intermediate sizes.
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { target in
            let shell = model.compact.shell
            let start = height ?? target
            shell.pinMenuTop()
            shell.resize.run(0.15, visible: shell.shown && start != target) { t in
                height = start + (target - start) * t
            }
        }
        .frame(height: height, alignment: .top)
        .clipped()
        .onExitCommand { model.compact.shell.orderOut() }
    }

    private var footerAnimation: Animation? {
        reduceMotion || !model.compact.shell.shown ? nil : .easeOut(duration: 0.12)
    }
}

struct BurnApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = Model()

    var body: some Scene {
        MenuBarExtra {
            Dropdown(model: model)
        } label: {
            MenuTitle(model: model, delegate: delegate)
        }
        .menuBarExtraStyle(.window)
        Window(WindowPresenter.title, id: WindowPresenter.windowID) {
            WebHost(page: model.page)
                .frame(minWidth: 1100, idealWidth: 1456, minHeight: 700, idealHeight: 900)
                .ignoresSafeArea()
                .preferredColorScheme(model.look)
        }
        // The page draws the title bar's row, so its own header is the only one.
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1456, height: 900)
    }
}

let paths = BurnPaths(home: FileManager.default.homeDirectoryForCurrentUser)
// Before SwiftUI starts, so the menu item is there from the first moment (MenuAppStartup).
let startup = MenuAppStartup()
do {
    guard try startup.acquire(paths.menuLock, activateExisting: {
        guard let id = Bundle.main.bundleIdentifier else { return }
        NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .first { !$0.isTerminated && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }?
            .activate(options: [])
    }) else { exit(0) }
} catch {
    NSLog("Burn: could not acquire the menu app lock.")
    exit(1)
}
BurnApp.main()
