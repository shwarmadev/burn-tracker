import AppKit
import BurnAppSupport
import CoreImage
import WebKit

private final class SignInPanel: NSPanel {
    var requestClose: () -> Void = {}
    override func performClose(_ sender: Any?) { requestClose() }
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { performClose(nil) }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 53 || (event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "w") {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class SignInWindow: NSObject, NSWindowDelegate {
    private let panel = SignInPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 380),
                                    styleMask: [.borderless], backing: .buffered, defer: false)
    private let page = Page(mode: .signin)
    private let session: SignInSession
    private var closing = false
    private var targetHeight: CGFloat?
    private var qr: String?
    private let drawing = CIContext()
    var didClose: (Bool) -> Void = { _ in }

    init(accounts: [SignInAccount]) {
        session = SignInSession(accounts: accounts)
        super.init()
        panel.delegate = self
        panel.title = "Sign in to Burn"
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = .moveToActiveSpace
        panel.contentView = page.shell
        panel.requestClose = { [weak self] in self?.close() }
        panel.center()
        page.onClose = panel.requestClose
        page.onSize = { [weak self] size in
            guard let self, size.height > 0 else { return }
            let height = min(size.height, panel.screen?.visibleFrame.height ?? 800)
            guard !closing, height != targetHeight else { return }
            targetHeight = height
            let start = panel.frame.height
            page.shell.resize.run(0.15, visible: page.shell.shown) { [panel] t in
                let frame = Motion.pinnedFrame(panel.frame, height: start + (height - start) * t)
                panel.setFrame(frame, display: true)
            }
        }
        page.onAction = { [weak self] in self?.handle($0) }
        session.changed = { [weak self] in self?.render() }
        Task { await session.start() }
    }

    /// False when it is closing, as it does when asked for another account than the one it shows: `didClose` says when
    /// another can open.
    func show(for account: SignInAccount? = nil) -> Bool {
        if let account, !session.isFor(account) { close() }
        guard !closing else { return false }
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(page.view)
        return true
    }

    private func close() {
        guard !closing else { return }
        endSession()
        panel.ignoresMouseEvents = true
        page.shell.fade.dismiss { [panel] in panel.close() }
    }

    func windowWillClose(_ notification: Notification) { endSession() }

    private func endSession() {
        guard !closing else { return }
        closing = true
        page.shell.resize.finish()
        page.view.configuration.userContentController.removeScriptMessageHandler(forName: "burn")
        Task {
            await session.close()
            didClose(session.phase == .unsupported)
        }
    }

    private func handle(_ message: [String: Any]) {
        guard !closing else { return }
        if let code = message["code"] as? String { session.submit(code) }
        if message["paste"] != nil { session.submit(NSPasteboard.general.string(forType: .string) ?? "") }
        if message["launch"] != nil, let url = session.url { NSWorkspace.shared.open(url) }
        if message["copyLink"] != nil, let url = session.url { copy(url.absoluteString) }
        if message["copyDevice"] != nil, let code = session.userCode { copy(code) }
        if message["next"] != nil { Task { await session.advance() } }
        if message["retry"] != nil { Task { await session.start() } }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func render() {
        guard !closing else { return }
        if session.phase == .unsupported { close(); return }
        struct ViewState: Encodable {
            let current: SignInAccount
            let next: SignInAccount?
            let number, total: Int
            let phase: SignInPhase
            let qr, userCode, message: String?
        }
        if let url = session.url {
            if qr == nil { qr = qrImage(for: url) }
        } else {
            qr = nil
        }
        let state = ViewState(current: session.current, next: session.next, number: session.number,
                              total: session.total, phase: session.phase, qr: qr,
                              userCode: session.userCode, message: session.message)
        guard let json = try? JSONEncoder().encode(state) else { return }
        page.bridge.content("window.burn.signIn(\(String(decoding: json, as: UTF8.self)))")
    }

    private func qrImage(for url: URL) -> String? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(url.absoluteString.utf8), forKey: "inputMessage")
        filter.setValue("L", forKey: "inputCorrectionLevel")
        guard let image = filter.outputImage?.transformed(by: .init(scaleX: 4, y: 4)),
              let png = drawing.pngRepresentation(of: image, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        else { return nil }
        return "data:image/png;base64," + png.base64EncodedString()
    }
}
