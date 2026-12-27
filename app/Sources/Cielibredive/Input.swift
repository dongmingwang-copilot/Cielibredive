import AppKit
import AudioToolbox
import Carbon.HIToolbox
import IOKit.hidsystem

/// Synthetic mouse and keyboard events. A pressed button or key is always released, even when the task is cancelled.
@MainActor
enum Input {
    /// On every event posted here, so that `Hands` can tell them from the user's.
    static let mark: Int64 = 0x4349_454C

    struct Chord: Equatable {
        let code: CGKeyCode
        let flags: CGEventFlags
    }

    private static let named: [String: Int] = [
        "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space, "delete": kVK_Delete,
        "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete, "escape": kVK_Escape, "esc": kVK_Escape,
        "left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow,
        "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
    ]
    private static let modifiers: [String: CGEventFlags] = [
        "cmd": .maskCommand, "shift": .maskShift, "ctrl": .maskControl, "opt": .maskAlternate,
    ]
    private static let aliases = ["command": "cmd", "control": "ctrl", "option": "opt", "alt": "opt"]

    /// "Command+Shift+T" becomes "cmd+shift+t", so the policy and the keyboard read the same spelling.
    static func normalize(_ keys: String) -> String {
        keys.lowercased().split(separator: "+", omittingEmptySubsequences: false)
            .map { aliases[String($0)] ?? String($0) }.joined(separator: "+")
    }

    static func chord(_ keys: String) -> Chord? {
        var parts = normalize(keys).split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard let key = parts.popLast(), let code = named[key].map({ CGKeyCode($0) }) ?? layoutCode(key) else { return nil }
        var flags: CGEventFlags = []
        for part in parts {
            guard let flag = modifiers[part], !flags.contains(flag) else { return nil }
            flags.insert(flag)
        }
        return Chord(code: code, flags: flags)
    }

    /// Ask the active layout which key prints a character, so shortcuts are right on any keyboard.
    private static func layoutCode(_ key: String) -> CGKeyCode? {
        guard key.count == 1, let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return data.withUnsafeBytes { bytes in
            guard let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
            for code in UInt16(0)..<128 {
                var dead: UInt32 = 0, length = 0, units = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                            OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, 4, &length, &units)
                if status == noErr, String(utf16CodeUnits: units, count: length) == key { return CGKeyCode(code) }
            }
            return nil
        }
    }

    /// Keys that act on the Mac and not on the app in front.
    static let system: [String: Int32] = [
        "volume-up": NX_KEYTYPE_SOUND_UP, "volume-down": NX_KEYTYPE_SOUND_DOWN, "mute": NX_KEYTYPE_MUTE,
        "brightness-up": NX_KEYTYPE_BRIGHTNESS_UP, "brightness-down": NX_KEYTYPE_BRIGHTNESS_DOWN, "play-pause": NX_KEYTYPE_PLAY,
    ]

    static func press(system key: Int32) async throws {
        func post(_ state: Int) {
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: .init(rawValue: UInt(state) << 8), timestamp: 0,
                               windowNumber: 0, context: nil, subtype: Int16(NX_SUBTYPE_AUX_CONTROL_BUTTONS),
                               data1: Int(key) << 16 | state << 8, data2: -1)?.cgEvent?.post(tap: .cghidEventTap)
        }
        try Task.checkCancellation()
        post(Int(NX_KEYDOWN))
        defer { post(Int(NX_KEYUP)) }
        try await Task.sleep(for: .milliseconds(20))
    }

    private static func mouse(_ type: CGEventType, _ point: CGPoint, _ button: CGMouseButton = .left, count: Int = 1) {
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        event?.flags = []
        event?.setIntegerValueField(.mouseEventClickState, value: Int64(count))
        event?.setIntegerValueField(.eventSourceUserData, value: mark)
        event?.post(tap: .cghidEventTap)
    }

    static func click(_ point: CGPoint, right: Bool, count: Int) async throws {
        let (down, up, button): (CGEventType, CGEventType, CGMouseButton) =
            right ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)
        for index in 1...count {
            try Task.checkCancellation()
            mouse(down, point, button, count: index)
            defer { mouse(up, point, button, count: index) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    static func move(_ point: CGPoint) { mouse(.mouseMoved, point) }

    /// Returns false when `allowed` turned false on the way. Whatever ends it early, the thing goes back to where it was.
    static func drag(_ from: CGPoint, _ to: CGPoint, while allowed: () -> Bool) async throws -> Bool {
        try Task.checkCancellation()
        var arrived = false
        mouse(.leftMouseDown, from)
        defer {
            if !arrived { mouse(.leftMouseDragged, from) }
            mouse(.leftMouseUp, arrived ? to : from)
        }
        for step in 1...20 {
            try await Task.sleep(for: .milliseconds(12))
            guard allowed() else { return false }
            let t = CGFloat(step) / 20
            mouse(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))
        }
        try await Task.sleep(for: .milliseconds(60))
        arrived = allowed()
        return arrived
    }

    static func scroll(_ distance: Int32) {
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: distance, wheel2: 0, wheel3: 0)
        event?.setIntegerValueField(.eventSourceUserData, value: mark)
        event?.post(tap: .cghidEventTap)
    }

    /// Keys sent to a process cannot reach another app, a system shortcut or this app's own Esc hotkey.
    /// Without one they take the system route, like a real keyboard.
    private static func key(_ code: CGKeyCode, _ flags: CGEventFlags, text: [UniChar] = [], to pid: pid_t?) async throws {
        func event(_ down: Bool) -> CGEvent? {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            event?.flags = flags
            event?.setIntegerValueField(.eventSourceUserData, value: mark)
            if !text.isEmpty { event?.keyboardSetUnicodeString(stringLength: text.count, unicodeString: text) }
            return event
        }
        guard let down = event(true), let up = event(false) else { return }
        try Task.checkCancellation()
        func post(_ event: CGEvent) {
            if let pid { event.postToPid(pid) } else { event.post(tap: .cghidEventTap) }
        }
        post(down)
        defer { post(up) }
        try await Task.sleep(for: .milliseconds(8))
    }

    /// The sound of the default output, or nothing for one that has no volume of its own, such as some displays.
    static var sound: String {
        func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ value: T) -> T? {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            var value = value, size = UInt32(MemoryLayout<T>.size)
            return withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) } == noErr ? value : nil
        }
        guard let device = read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, AudioObjectID(0)),
              let volume = read(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput, Float32(0)) else { return "" }
        let muted = read(device, kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput, UInt32(0)) == 1
        return "the sound is now \(muted ? "muted" : "on"), volume \(Int((volume * 100).rounded()))%"
    }

    static func press(_ chord: Chord, to pid: pid_t?) async throws { try await key(chord.code, chord.flags, to: pid) }

    /// CGEvent carries at most 20 UTF-16 units. Splitting on scalars keeps surrogate pairs whole. Apps that take keys, such as
    /// the Calculator, read only the first character of an event, so short text goes one by one.
    static func chunks(_ text: String) -> [[UniChar]] {
        let limit = text.unicodeScalars.count > 32 ? 16 : 1
        return text.unicodeScalars.reduce(into: [[UniChar]]()) { result, scalar in
            let units = Array(String(scalar).utf16)
            if let last = result.last, last.count + units.count <= limit { result[result.count - 1] += units } else { result.append(units) }
        }
    }

    /// Returns false when `allowed` turned false part way. An input method such as Pinyin would swallow
    /// synthetic letters as a composition, so typing happens on the plain layout.
    static func type(_ text: String, to pid: pid_t?, while allowed: () -> Bool) async throws -> Bool {
        let original = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
        let plain = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
        // Other characters pass through, and a switch shows a sign that covers the text below.
        let switching = original != plain && text.unicodeScalars.contains(where: \.isASCII)
        if switching, let plain {
            TISSelectInputSource(plain)
            try? await Task.sleep(for: .milliseconds(80))
        }
        defer { if switching, let original { TISSelectInputSource(original) } }
        for chunk in chunks(text) {
            guard allowed() else { return false }
            try await key(0, [], text: chunk, to: pid)
            try await Task.sleep(for: .milliseconds(6))
        }
        // The app reads its queue after the last event is posted. Restoring earlier would race with it.
        if switching { try? await Task.sleep(for: .milliseconds(120)) }
        return true
    }
}
