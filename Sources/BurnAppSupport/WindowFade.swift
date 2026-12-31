import Foundation

/// Fades a window in and out. A window that is off screen always rests at `clear`, so whatever orders it in (Cmd+8,
/// the Dock, the menu bar) starts the entrance from nothing instead of flashing it solid first.
@MainActor
package final class WindowFade {
    package enum Mode: String { case full, compact, signin }

    /// Never 0: a fully clear window can count as covered, and would then never be told it is on screen.
    static let clear: CGFloat = 0.01

    let motion = Motion()
    private let mode: Mode
    private let apply: (CGFloat) -> Void
    private var alpha: CGFloat = 1 { didSet { apply(alpha) } }
    package private(set) var shown = false
    package private(set) var isHiding = false
    package var visibility: (Bool) -> Void = { _ in }

    package init(mode: Mode, apply: @escaping (CGFloat) -> Void) {
        self.mode = mode
        self.apply = apply
    }

    /// The window is on screen: an entrance if it was off screen, nothing more if it was only covered or minimised.
    package func show() {
        guard !shown, !isHiding else { return }
        shown = true
        visibility(true)
        if alpha < 1 { reveal() }
    }

    /// The window is covered or minimised, or off screen (`offScreen`), whether Burn or the system took it away.
    package func disappear(offScreen: Bool) {
        shown = false
        visibility(false)
        // The system took the main window during Burn's own dismissal: drop the app hide that would have followed.
        // The other windows still need their close to complete.
        if mode == .full && isHiding { motion.cancel() } else { motion.finish() }
        isHiding = false
        alpha = offScreen ? Self.clear : 1
    }

    private func reveal() {
        let start = alpha
        motion.run(mode == .compact ? 0.12 : 0.14) { [weak self] t in
            self?.alpha = start * (1 - t) + t
        }
    }

    /// Covered part way through a dismissal: nothing left to see, and frames may stop, so finish it now.
    package func finishHide() {
        if isHiding { motion.finish() }
    }

    package func cancelHide() {
        guard isHiding else { return }
        isHiding = false
        visibility(shown)
        reveal()
    }

    package func dismiss(_ completion: @escaping () -> Void) {
        guard !isHiding else { return }
        guard shown else { completion(); return }
        isHiding = true
        visibility(false)
        let start = alpha
        motion.run(mode == .compact ? 0.08 : 0.09) { [weak self] t in
            self?.alpha = start * (1 - t) + Self.clear * t
        } completion: {
            // Still hiding, and clear, until the window is really off screen (disappear): hiding the app takes a
            // moment, and turning solid first would flash it.
            completion()
        }
    }
}
