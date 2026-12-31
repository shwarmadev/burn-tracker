@testable import BurnAppSupport
import AppKit
import BurnCore
import BurnLogic
import Testing

@Suite struct MenuLabelTests {
    private let report = {
        var report = try! Report.read(URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../web/samples/report.json").standardized)
        report.menuBar = .dials
        return report
    }()
    private var now: Date { report.writtenAt }

    private var golden: MenuLabel.Value { .burning(report.tools[0].level!) }

    @Test func eachToolSaysItsLevel() {
        var report = report
        for (index, level) in [Level.idle, .ideal, .wayOver].enumerated() { report.tools[index].level = level }
        let menu = MenuLabel(report, now: now)
        #expect(menu.items.map(\.value) == [.burning(.idle), .burning(.ideal), .burning(.wayOver)])
        #expect(menu.accessibilityLabel == "Claude idle, Codex ideal, Antigravity way over")
    }

    /// In both appearances: a level nobody can tell from the next one is no level.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua]) func everyLevelDrawsItsOwnDial(_ name: NSAppearance.Name) throws {
        var seen: [Data] = []
        for level in Level.allCases {
            let image = try #require(MenuLabel(items: [.init(tool: .claude, value: .burning(level))], style: .dials).image)
            var drawn: Data?
            NSAppearance(named: name)!.performAsCurrentDrawingAppearance { drawn = image.tiffRepresentation }
            let data = try #require(drawn)
            #expect(!seen.contains(data), "\(level)")
            seen.append(data)
        }
    }

    /// The needle and its hub overlap, and the part they share is solid too.
    @Test(arguments: Level.allCases.filter { $0 != .idle }) func theNeedleHasNoHole(_ level: Level) throws {
        let image = try #require(MenuLabel(items: [.init(tool: .claude, value: .burning(level))], style: .dials).image)
        let map = try #require(drawn(image, scale: 8))
        for (x, y) in [(25.25, 7.0), (25.25 - 0.9, 7.0), (25.25 + 0.9, 7.0), (25.25, 7.9), (25.25, 6.1)] {
            #expect(map.colorAt(x: Int(x * 8), y: Int((image.size.height - y) * 8))?.alphaComponent == 1, "\(x), \(y)")
        }
    }

    /// The image as the menu bar draws it, from `x` on.
    private func drawn(_ image: NSImage, from x: CGFloat = 0, scale: Int = 2, in name: NSAppearance.Name = .aqua) -> NSBitmapImageRep? {
        guard let map = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(image.size.width - x) * scale, pixelsHigh: Int(image.size.height) * scale,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: map)
        let place = NSRect(x: -x * CGFloat(scale), y: 0, width: image.size.width * CGFloat(scale), height: CGFloat(map.pixelsHigh))
        NSAppearance(named: name)!.performAsCurrentDrawingAppearance { image.draw(in: place) }
        return map
    }

    /// How much of a drawing is solid, by column.
    private func ink(_ map: NSBitmapImageRep) -> [CGFloat] {
        (0..<map.pixelsWide).map { x in (0..<map.pixelsHigh).reduce(0) { $0 + (map.colorAt(x: x, y: $1)?.alphaComponent ?? 0) } }
    }

    @Test func nothingLeftShowsWhenRoomReturns() {
        var report = report
        report.tools[0].level = nil
        report.tools[0].roomReturns = now.addingTimeInterval(3 * 3600 - 60)
        report.tools[1].level = nil
        report.tools[1].roomReturns = now.addingTimeInterval(20 * 60)
        report.tools[2].level = nil
        let menu = MenuLabel(report, now: now)
        #expect(menu.items.map(\.value) == [.returns("3h"), .returns("20m"), .missing])
        #expect(menu.accessibilityLabel == "Claude room returns in 3h, Codex room returns in 20m, Antigravity no reading")
    }

    /// No plan has room, so no level: the rate alone, on grey. A dial has nothing to point at.
    @Test func paidUseShowsItsRate() {
        var report = report
        report.menuBar = .numbers
        (report.tools[0].level, report.tools[0].pace) = (nil, 4.52)
        report.tools[0].forecast?.paid = [.init(from: now, to: nil)]
        #expect(MenuLabel(report, now: now).items[0].value == .burning(nil, rate: "4.5"))
        #expect(MenuLabel(report, now: now).items[0].value.text == "4.5%/h")
        report.tools[0].forecast?.paid = [.init(from: now.addingTimeInterval(3600), to: nil)]
        #expect(MenuLabel(report, now: now).items[0].value == .missing, "paid use ahead is not paid use now")
        report.tools[0].forecast?.paid = [.init(from: now, to: now.addingTimeInterval(60))]
        #expect(MenuLabel(report, now: now.addingTimeInterval(59)).items[0].value == .burning(nil, rate: "4.5"))
        #expect(MenuLabel(report, now: now.addingTimeInterval(60)).items[0].value == .missing, "a plan has room again")
        report.tools[0].forecast?.paid = [.init(from: now, to: nil)]
        report.tools[0].covers = 0
        #expect(MenuLabel(report, now: now).items[0].value == .missing, "nothing measured yet")
        (report.menuBar, report.tools[0].covers) = (.dials, nil)
        #expect(MenuLabel(report, now: now).items[0].value == .missing)
    }

    @Test func aReturnAlreadyPastReadsAnyMinuteByTheClockAtDrawing() {
        var report = report
        report.tools[0].level = nil
        report.tools[0].roomReturns = now.addingTimeInterval(120)
        #expect(MenuLabel(report, now: now.addingTimeInterval(60)).items[0].value == .returns("1m"))
        #expect(MenuLabel(report, now: now.addingTimeInterval(121)).items[0].value == .anyMinute)
        #expect(MenuLabel(report, now: now.addingTimeInterval(121)).items[0].value.text == "room returns any minute")
    }

    @Test func eachToolGoesStaleByItsOwnLastReading() {
        var report = report
        report.tools[1].readAt = now.addingTimeInterval(-Report.ToolReport.freshFor - 1)
        report.tools[2].readAt = nil
        #expect(MenuLabel(report, now: now).items.map(\.value) == [golden, .missing, .missing])
    }

    @Test func signOutWinsOverAnOldReport() {
        var report = report
        for index in report.tools[1].accounts.indices { report.tools[1].accounts[index].signIn = .signIn }
        let menu = MenuLabel(report, now: now.addingTimeInterval(Report.ToolReport.freshFor + 1))
        #expect(menu.items.map(\.value) == [.missing, .signedOut, .missing])
    }

    @Test func oneSignedOutAccountKeepsTheLevel() {
        var report = report
        report.tools[0].accounts[0].signIn = .signIn
        #expect(MenuLabel(report, now: now).items[0].value == golden)
    }

    @Test func aWaitNoClockCouldReachStillPrints() {
        #expect(MenuLabel.shortWait(1e22) == "99d")
    }

    @Test func noReportShowsTheName() {
        #expect(MenuLabel(nil, now: now).accessibilityLabel == "Burn")
    }

    @Test func reservesTheSameSpaceForADialMissingAndSignedOut() {
        for value in [MenuLabel.Value.burning(.idle), .burning(.wayOver), .missing, .signedOut, .returns("3h")] {
            let item = MenuLabel.Item(tool: .claude, value: value)
            for (count, width) in [(1, 39), (2, 79), (3, 119)] {
                let menu = MenuLabel(items: Array(repeating: item, count: count), style: .dials)
                #expect(menu.image?.size.width == CGFloat(width))
                #expect(menu.image?.accessibilityDescription == menu.accessibilityLabel)
            }
        }
    }

    // MARK: Numbers

    /// The three tools at these paces, at levels idle, medium and way over.
    private func numbers(_ paces: [Double] = [0, 1.04, 7.4], style: MenuBarStyle? = nil) -> MenuLabel {
        var report = report
        report.menuBar = style
        for (index, level) in [Level.idle, .medium, .wayOver].enumerated() {
            (report.tools[index].pace, report.tools[index].level) = (paces[index], level)
        }
        return MenuLabel(report, now: now)
    }

    @Test(arguments: [nil, .numbers] as [MenuBarStyle?]) func numbersSayEachToolsBurnUnlessDialsAreAskedFor(_ style: MenuBarStyle?) {
        let menu = numbers(style: style)
        #expect(menu.items.map(\.value) == [.burning(.idle, rate: "<0.1"), .burning(.medium, rate: "1.0"), .burning(.wayOver, rate: "7.4")])
        #expect(menu.accessibilityLabel == "Claude idle, Codex 1.0%/h medium, Antigravity 7.4%/h way over")
        #expect(menu.image?.accessibilityDescription == menu.accessibilityLabel)
    }

    @Test(arguments: [(0.01, "<0.1"), (0.05, "0.1"), (0.74, "0.7"), (9.94, "9.9"), (9.96, "10"), (42.4, "42")])
    func aRateFitsInThreeLetters(pace: Double, text: String) {
        #expect(MenuLabel.rate(pace) == text)
    }

    /// A new number of the same length moves nothing, and a digit is as wide as any other.
    @Test func aNumberOfTheSameLengthKeepsTheWidth() {
        #expect(numbers([0, 1.1, 7.4]).image?.size == numbers([0, 8.8, 4.0]).image?.size)
        #expect(numbers().image!.size.width < 175)
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua]) func theDecimalIsDrawn(_ name: NSAppearance.Name) throws {
        let images = try ["1.1", "1.8"].map { rate in
            let label = MenuLabel(items: [.init(tool: .codex, value: .burning(.medium, rate: rate))], style: .numbers)
            return try #require(drawn(label.image!, from: 14, in: name))
        }
        #expect(images[0].size == images[1].size && images[0].tiffRepresentation != images[1].tiffRepresentation)
    }

    @Test func oneWordStandsForEveryToolUntilThereIsAPace() {
        var report = report
        report.menuBar = .numbers
        for index in report.tools.indices {
            (report.tools[index].level, report.tools[index].roomReturns) = (nil, nil)
            (report.tools[index].covers, report.tools[index].day) = (0, nil)
        }
        let learning = MenuLabel(report, now: now)
        #expect(learning.isLearning && learning.items.map(\.value) == [.learning, .learning, .learning])
        #expect(learning.accessibilityLabel == "Claude learning, Codex learning, Antigravity learning")
        report.menuBar = .dials
        #expect(MenuLabel(report, now: now).accessibilityLabel == "Claude no reading, Codex no reading, Antigravity no reading")
        // A Mac that wakes has a day to go by: it waits for a reading, and learns nothing.
        (report.menuBar, report.tools[0].day) = (.numbers, 1)
        let woken = MenuLabel(report, now: now)
        #expect(!woken.isLearning && woken.items[0].value == .missing)
    }

    /// White words on a solid background read on any menu bar: green when the pace is about right, red when it is too
    /// fast or signed out, and grey for the rest.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua]) func wordsAreWhiteOnGreenRedOrGrey(_ name: NSAppearance.Name) throws {
        let green = 0x0a8f45, red = 0xe0162b, grey = 0x5f5f64
        let cases: [(MenuLabel.Value, Int)] = [
            (.burning(.idle, rate: "<0.1"), grey), (.burning(.low, rate: "1.0"), grey), (.burning(.medium, rate: "1.0"), grey),
            (.burning(.ideal, rate: "1.0"), green), (.burning(.over, rate: "1.0"), red), (.burning(.wayOver, rate: "1.0"), red),
            (.burning(nil, rate: "4.5"), grey),
            (.signedOut, red), (.missing, grey), (.returns("3h"), grey), (.anyMinute, grey), (.learning, grey),
        ]
        for (value, back) in cases {
            let menu = MenuLabel(items: [.init(tool: .codex, value: value)], style: .numbers)
            let map = try #require(drawn(menu.image!, from: menu.isLearning ? 0 : 14, scale: 8, in: name))
            #expect(hex(map.colorAt(x: 8, y: map.pixelsHigh / 2)!) == back, "\(value)")
            #expect(solid(map).contains(0xffffff), "\(value)")
            // The background ends at the item's edge, and leaves the bar showing above and below it.
            #expect(hex(map.colorAt(x: map.pixelsWide - 9, y: map.pixelsHigh / 2)!) == back, "\(value)")
            #expect([0, map.pixelsHigh - 1].allSatisfy { map.colorAt(x: 24, y: $0)!.alphaComponent == 0 }, "\(value)")
        }
    }

    /// Both styles draw each logo in its company's colour.
    @Test(arguments: [MenuBarStyle.numbers, .dials], [NSAppearance.Name.aqua, .darkAqua])
    func eachLogoIsItsCompanysColour(_ style: MenuBarStyle, _ name: NSAppearance.Name) throws {
        let dark = name == .darkAqua
        for (tool, hex) in [(Tool.claude, dark ? 0xd97757 : 0xb64f2c), (.codex, dark ? 0xffffff : 0x161613), (.antigravity, dark ? 0x4285f4 : 0x3367d6)] {
            let image = MenuLabel(items: [.init(tool: tool, value: .missing)], style: style).image!
            let logo = NSImage(size: NSSize(width: 13, height: image.size.height), flipped: false) { _ in image.draw(at: .zero, from: .zero, operation: .copy, fraction: 1); return true }
            #expect(solid(try #require(drawn(logo, scale: 8, in: name))) == [hex], "\(tool)")
        }
    }

    /// The colours of the pixels a drawing covers whole.
    private func solid(_ map: NSBitmapImageRep) -> Set<Int> {
        var seen: Set<Int> = []
        for x in 0..<map.pixelsWide {
            for y in 0..<map.pixelsHigh {
                guard let color = map.colorAt(x: x, y: y), color.alphaComponent == 1 else { continue }
                seen.insert(hex(color))
            }
        }
        return seen
    }

    private func hex(_ color: NSColor) -> Int {
        [color.redComponent, color.greenComponent, color.blueComponent].reduce(0) { $0 << 8 | Int(($1 * 255).rounded()) }
    }

    /// Red is not the only sign: too fast is wider by its "!" and its weight.
    @Test func tooFastShowsWithoutItsColour() {
        func width(_ level: Level) -> CGFloat {
            MenuLabel(items: [.init(tool: .claude, value: .burning(level, rate: "4.0"))], style: .numbers).image!.size.width
        }
        #expect(width(.low) == width(.ideal) && width(.over) > width(.ideal) + 2 && width(.over) == width(.wayOver))
    }

    /// Every state draws its words after the logo, the same in both appearances.
    @Test(arguments: [MenuLabel.Value.signedOut, .missing, .learning, .returns("3h"), .anyMinute, .burning(.idle, rate: "<0.1"),
                      .burning(.ideal, rate: "4.0"), .burning(.over, rate: "4.0"), .burning(.wayOver, rate: "4.0")])
    func everyStateDrawsInBothAppearances(_ value: MenuLabel.Value) throws {
        // Alone, a tool that is learning is the whole item's one word, with no logo before it.
        let menu = MenuLabel(items: [.init(tool: .claude, value: value)], style: .numbers), logo: CGFloat = menu.isLearning ? 0 : 14
        let light = try #require(drawn(menu.image!, from: logo)), dark = try #require(drawn(menu.image!, from: logo, in: .darkAqua))
        #expect(ink(light).reduce(0, +) > 10 && ink(dark).reduce(0, +) > 10)
        #expect(light.tiffRepresentation == dark.tiffRepresentation)
    }

    /// A label fades into a wider or narrower one with both held at the right edge, and both show halfway.
    @Test(arguments: [MenuBarStyle.numbers, .dials]) func aFadeHoldsBothLabelsAtTheRightEdge(_ style: MenuBarStyle) throws {
        let startup = MenuLabel.startup, wide = numbers([0, 1.1, 42]), other = numbers([0, 1.1, 7.4], style: style)
        for (old, new) in [(wide, other), (other, wide), (startup, other)] {
            func fade(_ progress: CGFloat) throws -> [CGFloat] {
                let image = new.image(from: old, progress: progress)
                #expect(image.size.width == max(old.image?.size.width ?? 0, new.image!.size.width))
                return ink(try #require(drawn(image)))
            }
            func alone(_ label: MenuLabel) throws -> [CGFloat] { try label.image.map { ink(try #require(drawn($0))) } ?? [] }
            func matches(_ one: [CGFloat], _ two: [CGFloat]) -> Bool { zip(one.reversed(), two.reversed()).allSatisfy { abs($0 - $1) < 0.5 } }
            let (first, half, last) = (try fade(0), try fade(0.5), try fade(1)), (before, after) = (try alone(old), try alone(new))
            #expect(matches(first, before) && matches(last, after))
            // Halfway, each column holds half of what either end does. The drawing rounds each pixel.
            #expect(first.contains { $0 > 0 } && zip(half, zip(first, last)).allSatisfy { abs($0 - ($1.0 + $1.1) / 2) < 0.5 })
        }
        // "Burn" ends where the other labels do.
        #expect(try ink(#require(drawn(other.image(from: startup, progress: 0)))).suffix(6).contains { $0 > 0 })
    }

    @Test func crossfadeKeepsSlotsAndAnnouncesTheNewLabelImmediately() {
        let current = MenuLabel(items: [.init(tool: .claude, value: .missing), .init(tool: .codex, value: .signedOut)], style: .dials)
        let old = MenuLabel(items: [.init(tool: .claude, value: .burning(.ideal)), .init(tool: .codex, value: .burning(.over))], style: .dials)
        for previous in [MenuLabel.startup, old] {
            for progress: CGFloat in [0, 0.25, 0.5, 0.75, 1] {
                let image = current.image(from: previous, progress: progress)
                #expect(image.size == current.image?.size)
                #expect(image.accessibilityDescription == "Claude no reading, Codex signed out")
            }
        }
    }

    @MainActor
    @Test func stoppedDisplayStillPublishesTheFinalReading() async throws {
        let old = MenuLabel(items: [.init(tool: .claude, value: .burning(.ideal)), .init(tool: .codex, value: .missing)], style: .dials)
        let current = MenuLabel(items: [.init(tool: .claude, value: .burning(.over))], style: .dials)
        let motion = Motion()
        motion.startFrames = { _, _ in true }
        var frame: NSImage?
        current.crossfade(from: old, using: motion) { frame = $0 }
        motion.advance(elapsed: 0.05)
        // The intermediate composite still has two slots. Only the final image has one.
        #expect(frame?.size == old.image?.size)
        let deadline = try #require(motion.deadline)
        await deadline.value
        #expect(frame?.size == current.image?.size)
        #expect(frame?.accessibilityDescription == "Claude over")
        #expect(motion.deadline == nil)
        let final = frame
        motion.finish()
        #expect(frame === final)
    }
}
