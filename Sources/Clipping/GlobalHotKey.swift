import Carbon
import Foundation

enum HotKeyChoice: String, CaseIterable, Identifiable {
    case controlOptionC
    case controlShiftC
    case commandShiftC
    case controlOptionS

    var id: String { rawValue }

    var title: String {
        switch self {
        case .controlOptionC: "⌃⌥C"
        case .controlShiftC: "⌃⇧C"
        case .commandShiftC: "⌘⇧C"
        case .controlOptionS: "⌃⌥S"
        }
    }

    fileprivate var keyCode: UInt32 {
        switch self {
        case .controlOptionC, .controlShiftC, .commandShiftC: UInt32(kVK_ANSI_C)
        case .controlOptionS: UInt32(kVK_ANSI_S)
        }
    }

    fileprivate var modifiers: UInt32 {
        switch self {
        case .controlOptionC, .controlOptionS: UInt32(controlKey | optionKey)
        case .controlShiftC: UInt32(controlKey | shiftKey)
        case .commandShiftC: UInt32(cmdKey | shiftKey)
        }
    }
}

final class GlobalHotKeyManager {
    var onPressed: (() -> Void)?
    private var hotKey: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?

    init() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, context in
                guard let context else { return OSStatus(eventNotHandledErr) }
                let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(context).takeUnretainedValue()
                DispatchQueue.main.async { manager.onPressed?() }
                return noErr
            },
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &eventHandler
        )
    }

    deinit {
        unregister()
        if let eventHandler { RemoveEventHandler(eventHandler) }
    }

    @discardableResult
    func register(_ choice: HotKeyChoice) -> Bool {
        unregister()
        var reference: EventHotKeyRef?
        let identifier = EventHotKeyID(signature: 0x434C4950, id: 1) // "CLIP"
        let status = RegisterEventHotKey(
            choice.keyCode,
            choice.modifiers,
            identifier,
            GetApplicationEventTarget(),
            0,
            &reference
        )
        hotKey = reference
        return status == noErr
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
    }
}
