import BurnCore
import Carbon
import Foundation

private let burnSignature: OSType = 0x4255_524E  // "BURN"

/// A shortcut in the numbers macOS registers.
enum HotKeyCode {
    static func modifiers(_ shortcut: Shortcut) -> UInt32 {
        shortcut.modifiers.reduce(0) { mask, modifier in
            switch modifier {
            case .ctrl: mask | UInt32(controlKey)
            case .opt: mask | UInt32(optionKey)
            case .shift: mask | UInt32(shiftKey)
            case .cmd: mask | UInt32(cmdKey)
            }
        }
    }

    /// Digits and named keys sit in one place on every keyboard. A letter or a sign is wherever this Mac's layout has it.
    @MainActor static func key(_ shortcut: Shortcut) -> UInt32? {
        if let fixed = places[shortcut.key] { return UInt32(fixed) }
        return (0..<UInt16(128)).first { typed(at: $0) == shortcut.key }.map(UInt32.init)
    }

    private static let places: [String: Int] = [
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4, "5": kVK_ANSI_5,
        "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "space": kVK_Space, "left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow,
        "return": kVK_Return, "tab": kVK_Tab, "delete": kVK_Delete,
        "forwarddelete": kVK_ForwardDelete, "escape": kVK_Escape, "home": kVK_Home, "end": kVK_End,
        "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
        "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6,
        "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
        "f13": kVK_F13, "f14": kVK_F14, "f15": kVK_F15, "f16": kVK_F16, "f17": kVK_F17, "f18": kVK_F18, "f19": kVK_F19,
        "f20": kVK_F20,
    ]

    /// What a key types on this Mac's Latin layout, so a layout with another script still finds one.
    @MainActor private static func typed(at code: UInt16) -> String? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let layout = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        var (dead, length, typed) = (UInt32(0), 0, [UniChar](repeating: 0, count: 4))
        let status = layout.withUnsafeBytes { bytes in
            UCKeyTranslate(
                bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress, code, UInt16(kUCKeyActionDown), 0,
                UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, typed.count, &length, &typed)
        }
        return status == noErr ? String(utf16CodeUnits: typed, count: length) : nil
    }
}

public enum HotKeyError: Error, Equatable {
    case eventHandler(OSStatus)
    case registration(OSStatus)
    case noSuchKey
}

/// The global shortcut: claimed for Burn alone, and fired on key release.
@MainActor
public final class HotKey {
    private var eventHandler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?
    private var activeID: UInt32?
    private var nextID: UInt32 = 1
    private var action: (@MainActor () -> Void)?

    public init() {}

    /// Replaces the shortcut it had, if any.
    public func register(_ shortcut: Shortcut, action: @escaping @MainActor () -> Void) throws {
        shutdown()
        guard let key = HotKeyCode.key(shortcut) else { throw HotKeyError.noSuchKey }
        try installEventHandler()
        let id = nextID
        nextID = nextID == .max ? 1 : nextID + 1
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(
            key, HotKeyCode.modifiers(shortcut), EventHotKeyID(signature: burnSignature, id: id),
            GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &reference)
        guard status == noErr, let reference else { throw HotKeyError.registration(status) }
        hotKey = reference
        activeID = id
        self.action = action
    }

    public func shutdown() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        activeID = nil
        action = nil
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }

    private func installEventHandler() throws {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        let context = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                var identifier = EventHotKeyID()
                let status = GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                    MemoryLayout<EventHotKeyID>.size, nil, &identifier)
                guard status == noErr, identifier.signature == burnSignature else {
                    return OSStatus(eventNotHandledErr)
                }
                let owner = Unmanaged<HotKey>.fromOpaque(context).takeUnretainedValue()
                Task { @MainActor in owner.receive(identifier) }
                return noErr
            }, 1, &eventType, context, &eventHandler)
        guard status == noErr else { throw HotKeyError.eventHandler(status) }
    }

    private func receive(_ identifier: EventHotKeyID) {
        // A late event from a shortcut that was swapped out is dropped.
        if identifier.id == activeID { action?() }
    }
}
