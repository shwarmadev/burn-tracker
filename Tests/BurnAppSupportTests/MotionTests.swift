import AppKit
@testable import BurnAppSupport
import Testing

@MainActor
struct MotionTests {
    @Test func reducedOrHiddenMotionSettlesSynchronouslyAndOnlyOnce() {
        let motion = Motion()
        for (visible, reduce) in [(true, true), (false, false), (false, true)] {
            var values: [CGFloat] = []
            var completions = 0
            motion.run(0.14, visible: visible, reduceMotion: reduce) { values.append($0) } completion: {
                completions += 1
            }
            #expect(values == [1])
            #expect(completions == 1)
            motion.finish()
            #expect(completions == 1)
        }
    }

    @Test func replacingAnAnimationDiscardsTheOldCompletion() {
        let motion = Motion()
        motion.startFrames = { _, _ in true }
        var events = [String]()
        motion.run(0.09, reduceMotion: false) { _ in } completion: { events.append("hide") }
        motion.run(0.14, reduceMotion: false) { _ in } completion: { events.append("show") }
        motion.finish()
        motion.finish()
        #expect(events == ["show"])
    }

    @Test func resizeKeepsTheTopAndHorizontalPositionEvenWhenReversed() {
        let original = CGRect(x: -700, y: 440, width: 520, height: 380)
        var frame = original
        for height: CGFloat in [360, 300, 448, 481, 380] {
            frame = Motion.pinnedFrame(frame, height: height)
            #expect(frame.maxY == original.maxY)
            #expect(frame.minX == original.minX)
            #expect(frame.width == original.width)
            #expect(frame.height == height)
        }
    }
}
