import Carbon.HIToolbox

/// A system-wide key that needs no permission and does not reach the front app. Released with the object.
final class Hotkey {
    private static var actions: [UInt32: () -> Void] = [:]
    private static var last: UInt32 = 0
    private static let installed: Bool = {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        return InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            Hotkey.actions[id.id]?()
            return noErr
        }, 1, &type, nil, nil) == noErr
    }()

    private let id: UInt32
    private var reference: EventHotKeyRef?

    init?(_ key: Int, _ modifiers: Int = 0, action: @escaping () -> Void) {
        guard Self.installed else { return nil }
        Self.last += 1
        id = Self.last
        let name = EventHotKeyID(signature: OSType(0x4349_454C), id: id)
        guard RegisterEventHotKey(UInt32(key), UInt32(modifiers), name, GetApplicationEventTarget(), 0, &reference) == noErr
        else { return nil }
        Self.actions[id] = action
    }

    deinit {
        Self.actions[id] = nil
        if let reference { UnregisterEventHotKey(reference) }
    }
}
