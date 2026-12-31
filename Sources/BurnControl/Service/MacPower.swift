import BurnAccounts
import BurnProfile
import Foundation
import IOKit
import IOKit.pwr_mgt
import os

/// Tells a `SleepHold` when macOS puts this Mac to sleep and when it is fully awake again. Of a dark wake, the seconds a
/// sleeping Mac takes for mail and upkeep, macOS says nothing here, so the hold stays shut through it. A Mac whose
/// display alone is off is fully awake.
final class MacPower {
    /// IOMessage.h's, which Swift can't import.
    private enum Message {
        static let canSleep: UInt32 = 0xe000_0270, willSleep: UInt32 = 0xe000_0280, hasPoweredOn: UInt32 = 0xe000_0300
    }

    private let hold = SleepHold(isAwakeNow: { MacPower.isFullyAwake })
    /// Set before the first message can come.
    private var port: io_connect_t = 0

    private init() {}

    /// A hold this Mac's sleep waits for, for the life of the process.
    static func hold() -> SleepHold {
        let power = MacPower()
        var messages: IONotificationPortRef?, notifier: io_object_t = 0
        power.port = IORegisterForSystemPower(Unmanaged.passRetained(power).toOpaque(), &messages, { power, _, message, id in
            guard let power else { return }
            Unmanaged<MacPower>.fromOpaque(power).takeUnretainedValue().heard(message, id: Int(bitPattern: id))
        }, &notifier)
        guard power.port != 0, let messages else {
            Logger(subsystem: BuildProfile.loggerSubsystem, category: "power")
                .error("macOS won't say when this Mac sleeps, so a sleep may cut off a login's renewal")
            return power.hold
        }
        IONotificationPortSetDispatchQueue(messages, DispatchQueue(label: "burn.power"))
        return power.hold
    }

    private func heard(_ message: UInt32, id: Int) {
        switch message {
        case Message.canSleep: IOAllowPowerChange(port, id)
        case Message.willSleep: hold.willSleep { [port] in IOAllowPowerChange(port, id) }
        case Message.hasPoweredOn: hold.woke()
        default: break
        }
    }

    /// Whether the Mac has its graphics up, which a dark wake leaves off. True when macOS doesn't say.
    private static var isFullyAwake: Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        defer { IOObjectRelease(root) }
        let value = IORegistryEntryCreateCFProperty(root, "System Capabilities" as CFString, nil, 0)?.takeRetainedValue()
        return (value as? Int).map { $0 & Int(kIOPMSystemCapabilityGraphics) != 0 } ?? true
    }
}
