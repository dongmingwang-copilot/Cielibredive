import AppKit
import Carbon.HIToolbox

/// `--self-test`: real capture, accessibility, mouse and keyboard on one window this app creates.
/// Nothing goes to the network. Of other apps only Finder is brought to the front.
@MainActor
final class SelfTest: NSObject {
    private let desktop = Desktop(allowOwnWindows: true)
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 360), styleMask: [.titled],
                                  backing: .buffered, defer: false)
    private let field = NSTextField(frame: NSRect(x: 20, y: 300, width: 300, height: 24))
    private let secret = NSSecureTextField(frame: NSRect(x: 20, y: 260, width: 300, height: 24))
    private let button = NSButton(title: "Next", target: nil, action: nil)
    private let risky = NSButton(title: "删除", target: nil, action: nil)
    private let list = NSScrollView(frame: NSRect(x: 20, y: 20, width: 300, height: 180))
    private var presses = 0
    private var ok = true

    private func check(_ name: String, _ passed: Bool) {
        print("\(passed ? "ok  " : "FAIL") \(name)")
        ok = ok && passed
    }

    func run() async -> Bool {
        guard Desktop.permitted else {
            print("FAIL permission: screen recording \(CGPreflightScreenCaptureAccess()), accessibility \(AXIsProcessTrusted())")
            return false
        }
        build()
        NSApp.activate(ignoringOtherApps: true)
        window.center()
        window.makeKeyAndOrderFront(nil)
        try? await Task.sleep(for: .milliseconds(600))
        do { try await steps() } catch { check("finished without an error (\(error))", false) }
        window.close()
        print("self-test \(ok ? "passed" : "failed")")
        return ok
    }

    private func build() {
        window.isReleasedWhenClosed = false
        window.title = "Cielibredive 自检"
        field.setAccessibilityLabel("Name")
        secret.setAccessibilityLabel("Password")
        button.frame = NSRect(x: 340, y: 296, width: 120, height: 32)
        button.target = self
        button.action = #selector(pressed)
        risky.frame = NSRect(x: 340, y: 256, width: 120, height: 32)
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 2000))
        text.string = (1...120).map { "line \($0)" }.joined(separator: "\n")
        text.isEditable = false
        list.documentView = text
        list.hasVerticalScroller = true
        [field, secret, button, risky, list].forEach { window.contentView?.addSubview($0) }
    }

    @objc private func pressed() { presses += 1 }

    private func find(_ role: String, _ name: String, _ seen: Observation) -> Action {
        Action(verb: "click", id: (seen.controls.firstIndex { $0.role == role && $0.name == name } ?? -1) + 1)
    }

    /// A click on a place in the window by pixels of the screenshot.
    private func pixel(_ place: CGPoint, _ seen: Observation) -> Action {
        let point = window.convertPoint(toScreen: place), scale = CGFloat(seen.shot.image?.width ?? 0) / seen.shot.bounds.width
        return Action(verb: "click", x: Int((point.x - seen.shot.bounds.minX) * scale),
                      y: Int(((NSScreen.screens.first?.frame.maxY ?? 0) - point.y - seen.shot.bounds.minY) * scale))
    }

    /// macOS runs the save panel in another process, so capture and typing need their own check.
    private func savePanel() async throws {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "old"
        panel.beginSheetModal(for: window) { _ in }
        try await Task.sleep(for: .milliseconds(900))
        var seen = try await desktop.observe(after: nil)
        check("sees the save panel", seen.controls.contains { $0.role == "AXTextField" && $0.state.contains("old") })
        _ = try await perform(Action(verb: "press", text: "cmd+a"), seen)
        seen = try await desktop.observe(after: seen)
        _ = try await perform(Action(verb: "type", text: "new name"), seen)
        try await Task.sleep(for: .milliseconds(300))
        check("types in the save panel", panel.nameFieldStringValue == "new name")
        // The panel speaks the user's language.
        let cancel = seen.controls.contains { $0.name == "取消" } ? "取消" : "Cancel"
        _ = try await perform(find("AXButton", cancel, seen), seen)
        try await Task.sleep(for: .milliseconds(700))
        check("Cancel closes the save panel", window.attachedSheet == nil)
        if window.attachedSheet != nil { panel.cancel(nil) }
    }

    /// Moves and scrolls on the empty edge of the desktop with Finder in front, as the system tells an app only about other apps' events.
    private func handsOnTheMouse() async throws {
        guard let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first else {
            return check("Finder runs", false)
        }
        NSApp.yieldActivation(to: finder)
        finder.activate()
        for _ in 0..<20 where NSApp.isActive { try await Task.sleep(for: .milliseconds(50)) }
        let hands = Hands(), edge = CGPoint(x: 2, y: CGDisplayBounds(CGMainDisplayID()).midY)
        var took = 0, posted = ContinuousClock.now, delay = 0
        hands.took = {
            took += 1
            delay = Metrics.milliseconds(since: posted)
        }
        hands.watch(true)
        defer { hands.watch(false) }
        func wiggle(as mark: Int64) async throws {
            for step in 0..<5 {
                let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: edge.x, y: edge.y + CGFloat(step) * 10), mouseButton: .left)
                event?.setIntegerValueField(.eventSourceUserData, value: mark)
                event?.setIntegerValueField(.mouseEventDeltaY, value: 10)
                event?.post(tap: .cghidEventTap)
                try await Task.sleep(for: .milliseconds(20))
            }
            let scroll = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0)
            scroll?.setIntegerValueField(.eventSourceUserData, value: mark)
            posted = .now
            scroll?.post(tap: .cghidEventTap)
            try await Task.sleep(for: .milliseconds(200))
        }
        try await wiggle(as: Input.mark)
        check("does not take its own mouse for the user's", !hands.moving && took == 0)
        try await wiggle(as: 0)
        check("notices a hand on the mouse, after \(delay) ms", hands.moving && took == 1 && delay < 50)
        try await hands.untilRest()
        check("goes on when the mouse rests", !hands.moving)
    }

    private func perform(_ action: Action, _ seen: Observation) async throws -> Outcome {
        let outcome = try await desktop.perform(action, on: seen)
        if outcome != .done, outcome.name != "proven" {
            let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "none"
            print("     \(action.verb) \(action.text ?? "") -> \(outcome), front app \(front), controls \(seen.controls.count)")
        }
        return outcome
    }

    private func steps() async throws {
        var marks: [Bool] = []
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .scrollWheel, .keyDown]) { event in
            marks.append(event.cgEvent?.getIntegerValueField(.eventSourceUserData) == Input.mark)
            return event
        }
        defer { monitor.map(NSEvent.removeMonitor) }

        var seen = try await desktop.observe(after: nil)
        check("captures the whole screen", seen.shot.image != nil && seen.shot.bounds == CGDisplayBounds(CGMainDisplayID()) && seen.window == window.title)
        check("sees windows of other apps", Set(seen.shot.windows.map(\.pid)).count > 1)
        check("lists the controls", find("AXButton", "Next", seen).id != 0 && find("AXTextField", "Name", seen).id != 0)

        let icons = seen.controls.enumerated().filter { ["AXDockItem", "AXMenuBarItem"].contains($0.element.role) && $0.element.pid != getpid() }
        check("numbers the \(icons.count) icons of the menu bar and the Dock, and can reach them", !icons.isEmpty && icons.allSatisfy {
            desktop.reaches(CGPoint(x: $0.element.frame.midX, y: $0.element.frame.midY), Action(verb: "click", id: $0.offset + 1), seen)
        })

        check("clicks a control by number", try await perform(find("AXButton", "Next", seen), seen) == .done)
        seen = try await desktop.observe(after: seen)
        check("one click arrives once", presses == 1)

        let clicks = presses
        check("clicks the same control by pixel", try await perform(pixel(CGPoint(x: button.frame.midX, y: button.frame.midY), seen), seen) == .done)
        _ = try await desktop.observe(after: seen)
        check("pixel click lands", presses == clicks + 1)

        _ = try await perform(find("AXTextField", "Name", seen), seen)
        seen = try await desktop.observe(after: seen)
        let sample = "Hello 你好 👩‍🚀 café"
        let typed = try await perform(Action(verb: "type", text: sample), seen)
        if case .proven = typed { check("types and reads it back", true) } else { check("types and reads it back", false) }
        seen = try await desktop.observe(after: seen)
        check("text arrives intact", field.stringValue == sample || field.currentEditor()?.string == sample)
        check("sees that the screen changed", seen.changed)

        _ = try await perform(Action(verb: "press", text: "tab"), seen)
        let looked = try? await desktop.observe(after: nil), wrote = try? await perform(Action(verb: "type", text: "x"), seen)
        check("neither looks at a password field nor types into it", looked == nil && wrote == nil && secret.stringValue.isEmpty)
        window.makeFirstResponder(list.documentView)
        seen = try await desktop.observe(after: nil)

        let before = list.contentView.bounds.minY
        var scroll = pixel(CGPoint(x: list.frame.midX, y: list.frame.midY), seen)
        (scroll.verb, scroll.text) = ("scroll", "down")
        _ = try await perform(scroll, seen)
        seen = try await desktop.observe(after: seen)
        check("scrolls down", list.contentView.bounds.minY > before)

        var drag = pixel(CGPoint(x: list.frame.minX + 10, y: list.frame.midY + 40), seen)
        let end = pixel(CGPoint(x: list.frame.minX + 60, y: list.frame.midY - 40), seen)
        (drag.verb, drag.x2, drag.y2) = ("drag", end.x, end.y)
        _ = try await perform(drag, seen)
        check("drags", ((list.documentView as? NSTextView)?.selectedRange().length ?? 0) > 5)

        window.makeFirstResponder(field)
        seen = try await desktop.observe(after: nil)
        let same = try await desktop.observe(after: nil).agrees(with: seen)
        field.stringValue = "something else"
        let other = try await desktop.observe(after: nil).agrees(with: seen)
        check("sees that a text changed before it is sent", same && !other && seen.draft == sample)
        seen = try await desktop.observe(after: nil)

        check("asks before a consequential click", await desktop.approval(for: find("AXButton", "删除", seen), on: seen) != nil)
        // The window has a delete button, but Return would not press it.
        window.defaultButtonCell = button.cell as? NSButtonCell
        window.makeFirstResponder(field)
        check("Return counts only for the button it presses", await desktop.approval(for: Action(verb: "press", text: "return"), on: seen) == nil)
        window.defaultButtonCell = risky.cell as? NSButtonCell
        check("asks before Return on a consequential button", await desktop.approval(for: Action(verb: "press", text: "return"), on: seen) != nil)
        window.defaultButtonCell = nil
        check("does not ask for a routine click", await desktop.approval(for: find("AXButton", "Next", seen), on: seen) == nil)

        // Chinese names are only found if Info.plist lists the language, so no unit test can see this.
        check("finds apps by their Chinese names", Desktop.installed("备忘录") != nil || Locale.preferredLanguages.first?.hasPrefix("zh") != true)

        // macOS asks for this once. Without it no folder can be opened by name.
        check("reads the names on the Desktop", (try? FileManager.default.contentsOfDirectory(atPath: URL.desktopDirectory.path)) != nil)

        seen = try await desktop.observe(after: nil)
        let shown = NSApp.windows.filter(\.isVisible).count
        let label = Action(verb: "label", labels: [Label(text: "讲解", id: find("AXButton", "Next", seen).id)])
        check("writes an explanation on the screen", try await perform(label, seen) == .done && NSApp.windows.filter(\.isVisible).count == shown + 1)
        desktop.tidy()
        check("puts it away", NSApp.windows.filter(\.isVisible).count == shown)

        // Otherwise the closing note would make the key stale, and the check would pass without one.
        seen = try await desktop.observe(after: seen)
        var stops = 0
        let stop = Hotkey(kVK_Escape) { stops += 1 }
        let escaped = try await perform(Action(verb: "press", text: "escape"), seen)
        try await Task.sleep(for: .milliseconds(200))
        check("its own Esc does not press the stop key", escaped == .done && stop != nil && stops == 0)
        withExtendedLifetime(stop) {}

        // Otherwise it would take its own clicks for the user's and pause itself.
        check("its own clicks, scrolls and keys carry its mark", marks.count > 5 && !marks.contains(false))

        try await savePanel()

        seen = try await desktop.observe(after: nil)
        let count = presses
        let old = find("AXButton", "Next", seen), pixel = self.pixel(CGPoint(x: button.frame.midX, y: button.frame.midY), seen)
        window.setFrameOrigin(NSPoint(x: window.frame.minX + 60, y: window.frame.minY - 40))
        try await Task.sleep(for: .milliseconds(300))
        check("rejects a control that moved", try await perform(old, seen) == .stale)
        check("rejects a pixel on a moved window", try await perform(pixel, seen) == .stale)
        check("rejected clicks send nothing", presses == count)

        seen = try await desktop.observe(after: nil)
        let running = Task { try await self.perform(self.find("AXButton", "Next", seen), seen) }
        running.cancel()
        _ = try? await running.value
        check("a cancelled click sends nothing", presses == count)

        try await handsOnTheMouse()
    }
}
