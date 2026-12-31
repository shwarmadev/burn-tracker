import AppKit
import BurnCore
import BurnLogic

extension MenuLabel {
    package static let startup = MenuLabel(items: [], style: .numbers)

    /// A sleeping or disconnected screen can stop delivering frames. Always
    /// publish the actual label, even if the next report has the same reading.
    @MainActor
    package func crossfade(from previous: MenuLabel, using motion: Motion, publish: @escaping (NSImage?) -> Void) {
        motion.run(0.10, finishAfter: .milliseconds(200)) { progress in
            publish(progress == 1 ? image : image(from: previous, progress: progress))
        }
    }

    /// Both labels end at the right edge, where macOS holds the item still as its width changes. Accessibility changes
    /// at frame zero.
    package func image(from previous: MenuLabel, progress: CGFloat) -> NSImage {
        let widths = [image, previous.image].map { $0?.size.width ?? CGFloat(Self.slot - 1) }
        let result = NSImage(size: NSSize(width: widths.max()!, height: Self.height), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            previous.draw(in: rect, opacity: 1 - progress)
            draw(in: rect, opacity: progress)
            context.endTransparencyLayer()
            return true
        }
        result.cacheMode = .never
        result.accessibilityDescription = accessibilityLabel
        return result
    }

    private static let height: CGFloat = 19
    /// A mark and its dial or wait to a slot. Kept narrow: macOS hides an item that doesn't fit beside the notch.
    private static let slot = 40

    private func draw(in rect: NSRect, opacity: CGFloat) {
        guard opacity > 0 else { return }
        if let image {
            image.draw(at: NSPoint(x: rect.maxX - image.size.width, y: 0),
                       from: .zero, operation: .plusLighter, fraction: opacity)
        } else {
            let name = NSAttributedString(string: "Burn", attributes: [
                .font: NSFont.menuBarFont(ofSize: 0), .foregroundColor: NSColor.labelColor.withAlphaComponent(opacity),
            ])
            name.draw(at: NSPoint(x: rect.maxX - name.size().width, y: rect.midY - name.size().height / 2))
        }
    }

    /// MenuBarExtra accepts a single image. Resolve colors when the status button draws it,
    /// since the menu bar can have a different appearance from the app.
    public var image: NSImage? {
        guard !items.isEmpty else { return nil }
        let width = style == .dials ? CGFloat(items.count * Self.slot - 1) : numbersWidth
        let image = NSImage(size: NSSize(width: width, height: Self.height), flipped: false) { _ in
            let dark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            style == .dials ? drawDials(ink: dark ? .white : NSColor(0x161613), dark: dark) : drawNumbers(dark: dark)
            return true
        }
        image.cacheMode = .never
        image.accessibilityDescription = accessibilityLabel
        return image
    }

    private func drawDials(ink: NSColor, dark: Bool) {
        for (index, item) in items.enumerated() {
            let x = CGFloat(index * Self.slot)
            item.tool.mark(dark: dark)?.draw(in: NSRect(x: x, y: 3, width: 13, height: 13))
            item.value.draw(center: x + 25.25, ink: ink, dark: dark)
        }
    }
}

private extension MenuLabel.Value {
    func draw(center: CGFloat, ink: NSColor, dark: Bool) {
        switch self {
        case .signedOut:
            Level.wayOver.zone(dark: dark).set()
            let shackle = NSBezierPath(roundedRect: NSRect(x: center - 2.75, y: 8, width: 5.5, height: 7),
                                       xRadius: 2.75, yRadius: 2.75)
            shackle.lineWidth = 1.5
            shackle.stroke()
            NSBezierPath(roundedRect: NSRect(x: center - 4.5, y: 3.5, width: 9, height: 7.5),
                         xRadius: 1.5, yRadius: 1.5).fill()
        case .missing, .learning:
            ink.withAlphaComponent(0.68).setFill()
            for offset in [-5, 0, 5] {
                NSBezierPath(ovalIn: NSRect(x: center + CGFloat(offset) - 1.25, y: 7.25, width: 2.5, height: 2.5)).fill()
            }
        case .returns, .anyMinute:
            let wait = if case .returns(let wait) = self { wait } else { "soon" }
            let text = NSAttributedString(string: wait, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium),
                .foregroundColor: ink.withAlphaComponent(0.68),
            ])
            text.draw(at: NSPoint(x: center + 1.25 - text.size().width / 2, y: 3.5))
        case .burning(let level, _):
            level?.draw(center: NSPoint(x: center, y: 7), ink: ink, dark: dark)
        }
    }
}

/// A speed dial: a rail, the lit zone for the level and a needle. Idle is a grey rail with no needle.
/// The page draws the same one (`Dial` in web/page/Dial.tsx).
extension Level {
    fileprivate func draw(center: NSPoint, ink: NSColor, dark: Bool) {
        // Degrees clockwise from the top, on a dial that runs from -120 to 120.
        func arc(_ from: CGFloat, _ to: CGFloat, _ color: NSColor) {
            let path = NSBezierPath()
            path.appendArc(withCenter: center, radius: 7.65, startAngle: 90 - from, endAngle: 90 - to, clockwise: true)
            (path.lineWidth, path.lineCapStyle) = (2.5, .round)
            color.setStroke()
            path.stroke()
        }
        guard self != .idle else { return arc(-120, 120, zone(dark: dark)) }
        let angle = CGFloat(Self.allCases.firstIndex(of: self)! - 3) * 45
        arc(-120, 120, NSColor(dark ? 0x73726e : 0xb0aea9))
        arc(self == .low ? -120 : angle - 22, self == .wayOver ? 120 : angle + 22, zone(dark: dark))
        let needle = NSBezierPath()
        needle.move(to: NSPoint(x: -1.3, y: 0))
        needle.line(to: NSPoint(x: -0.8, y: 4.6))
        needle.curve(to: NSPoint(x: 0.8, y: 4.6), controlPoint1: NSPoint(x: -0.6, y: 5.4), controlPoint2: NSPoint(x: 0.6, y: 5.4))
        needle.line(to: NSPoint(x: 1.3, y: 0))
        needle.close()
        needle.transform(using: AffineTransform(rotationByDegrees: -angle))
        needle.transform(using: AffineTransform(translationByX: center.x, byY: center.y))
        ink.setFill()
        needle.fill()
        // Filled on its own: in one path with the needle, the part they share would cancel out.
        NSBezierPath(ovalIn: NSRect(x: center.x - 1.8, y: center.y - 1.8, width: 3.6, height: 3.6)).fill()
    }

    func zone(dark: Bool) -> NSColor {
        let hex = switch self {
        case .idle, .low: dark ? 0xaeadab : 0x696761
        case .medium: dark ? 0xe9b55a : 0x895712
        case .ideal: dark ? 0x5ad4a0 : 0x147552
        case .over: dark ? 0xffa257 : 0xae4100
        case .wayOver: dark ? 0xff706f : 0xb22536
        }
        return NSColor(hex)
    }
}

extension NSColor {
    convenience init(_ hex: Int) {
        self.init(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
}
