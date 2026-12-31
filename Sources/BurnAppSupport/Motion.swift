import AppKit

/// A short, cancellable transition. MenuBarExtra only accepts one image, so
/// it needs real intermediate values rather than a SwiftUI view transition.
@MainActor
package final class Motion: NSObject {
    private var link: CADisplayLink?
    private var started: CFTimeInterval = 0
    private var duration: TimeInterval = 0
    private var update: ((CGFloat) -> Void)?
    private var completion: (() -> Void)?
    private(set) var deadline: Task<Void, Never>?

    // Tests can pause the display without pausing the transition's deadline.
    var startFrames: (Motion, Bool) -> Bool = { motion, reduceMotion in
        guard !reduceMotion, let screen = NSScreen.main else { return false }
        motion.link = screen.displayLink(target: motion, selector: #selector(tick))
        motion.link?.add(to: .main, forMode: .common)
        return true
    }

    package func run(_ seconds: TimeInterval, visible: Bool = true,
                     reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
                     finishAfter: Duration? = nil,
                     update: @escaping (CGFloat) -> Void, completion: @escaping () -> Void = {}) {
        cancel()
        guard visible, seconds > 0, startFrames(self, reduceMotion) else {
            update(1)
            completion()
            return
        }
        self.update = update
        self.completion = completion
        duration = seconds
        started = CACurrentMediaTime()
        if let finishAfter {
            deadline = Task { [weak self] in
                try? await Task.sleep(for: finishAfter)
                if !Task.isCancelled { self?.finish() }
            }
        }
        update(0)
    }

    @objc private func tick(_ sender: CADisplayLink) {
        guard sender === link else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { finish(); return }
        advance(elapsed: CACurrentMediaTime() - started)
    }

    func advance(elapsed: TimeInterval) {
        let t = min(1, max(0, elapsed / duration))
        if t >= 1 {
            finish()
        } else {
            update?(1 - (1 - t) * (1 - t) * (1 - t))
        }
    }

    package func cancel() {
        deadline?.cancel()
        deadline = nil
        link?.invalidate()
        link = nil
        update = nil
        completion = nil
    }

    package func finish() {
        let last = update
        let done = completion
        cancel()
        last?(1)
        done?()
    }

    package static func pinnedFrame(_ frame: CGRect, height: CGFloat) -> CGRect {
        CGRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height)
    }
}
