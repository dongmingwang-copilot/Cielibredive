import AppKit
import ApplicationServices

struct Control: @unchecked Sendable {
    let element: AXUIElement
    let role: String
    let name: String
    let state: String
    let frame: CGRect
    /// All that is written in a text field. The model reads only its beginning and what a step changed.
    var text = ""
    var isSelected = false

    /// The process that draws it. The Dock and the icons at the right of the menu bar have their own.
    var pid: pid_t {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        return pid
    }

    /// What the model reads.
    var line: String {
        let kind = role == "AXImage" ? "file" : role.replacingOccurrences(of: "AX", with: "").lowercased()
        return "\(kind) \"\(name)\"" + (state.isEmpty ? "" : " \(state)")
    }

    var presses: Bool { !["AXRow", "AXImage", "AXTextField", "AXTextArea", "AXComboBox", "AXSlider"].contains(role) }
}

/// Read-only access to another app's accessibility tree. Every call has a short timeout, so a stuck app costs
/// controls from the list, not the run. Call from a background thread except for single lookups.
enum Accessibility {
    private static let names = [
        kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXPositionAttribute,
        kAXSizeAttribute, kAXEnabledAttribute, kAXSubroleAttribute, kAXPlaceholderValueAttribute, kAXSelectedAttribute,
        kAXChildrenAttribute, kAXFilenameAttribute,
    ]
    private static let useful: Set<String> = [
        "AXButton", "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXRadioButton", "AXTextField", "AXTextArea",
        "AXComboBox", "AXLink", "AXMenuItem", "AXMenuBarItem", "AXSlider", "AXRow", "AXDisclosureTriangle", "AXIncrementor",
    ]

    private struct Node {
        let role, subrole, title, value, name: String
        /// What the name of a menu bar icon says besides the name, such as "3 bars". It changes all the time.
        let extra: String
        let frame: CGRect
        let enabled, selected: Bool
        /// Whether it is the icon of a file.
        let isFile: Bool
        let children: [AXUIElement]

        init(_ element: AXUIElement) {
            var raw: CFArray?
            AXUIElementCopyMultipleAttributeValues(element, Accessibility.names as CFArray, [], &raw)
            let values = raw as? [AnyObject] ?? []
            func value<T>(_ index: Int) -> T? { index < values.count ? values[index] as? T : nil }
            func text(_ index: Int) -> String { (value(index) ?? "").replacingOccurrences(of: "\n", with: " ") }
            role = text(0)
            subrole = text(7)
            title = text(1)
            let full = String([title, text(2), text(8)].first { !$0.isEmpty }?.prefix(80) ?? "")
            let end = subrole == "AXMenuExtra" ? full.firstIndex { "，,".contains($0) } ?? full.endIndex : full.endIndex
            name = String(full[..<end])
            extra = String(full[end...].drop { "，, ".contains($0) })
            self.value = (value(3) as NSNumber?).map(\.stringValue) ?? text(3)
            var origin = CGPoint.zero, size = CGSize.zero
            for index in [4, 5] where index < values.count && CFGetTypeID(values[index]) == AXValueGetTypeID() {
                let boxed = values[index] as! AXValue
                if index == 4 { AXValueGetValue(boxed, .cgPoint, &origin) } else { AXValueGetValue(boxed, .cgSize, &size) }
            }
            frame = CGRect(origin: origin, size: size)
            enabled = value(6) ?? true
            selected = value(9) ?? false
            children = value(10) ?? []
            isFile = role == "AXImage" && !text(11).isEmpty
        }

        /// What is written in a text field, unless it is a password.
        var text: String {
            ["AXTextField", "AXTextArea", "AXComboBox"].contains(role) && subrole != kAXSecureTextFieldSubrole as String ? value : ""
        }

        var state: String {
            var parts: [String] = []
            switch role {
            case "AXCheckBox", "AXRadioButton": parts.append(value == "0" ? "off" : "on")
            case "AXTextField", "AXTextArea", "AXComboBox", "AXPopUpButton", "AXSlider":
                if subrole != kAXSecureTextFieldSubrole as String, !value.isEmpty { parts.append("= \"\(value.prefix(60))\"") }
            default: break
            }
            if !extra.isEmpty { parts.append("= \"\(extra)\"") }
            if selected { parts.append("selected") }
            if !enabled { parts.append("disabled") }
            return parts.joined(separator: " ")
        }
    }

    static func application(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        return app
    }

    static func attribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success, let raw,
              CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }

    /// The visible controls of the focused window, its open menus and the menu bar.
    static func scan(pid: pid_t, within bounds: CGRect) -> (window: String, focus: String, selected: String, draft: String, controls: [Control], document: URL?) {
        let app = application(pid)
        // Electron builds its tree only after this is set. Other apps ignore it.
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let window = attribute(app, kAXFocusedWindowAttribute)
        let menus = Node(app).children.filter { Node($0).role == "AXMenu" }
        var queue = (menus + [window].compactMap { $0 }).map { (element: $0, clip: bounds, row: Int?.none) }
        if let bar = attribute(app, kAXMenuBarAttribute) { queue.append((bar, .infinite, nil)) }

        var found: [Control] = [], next = 0
        let deadline = Date().addingTimeInterval(0.6)
        while next < queue.count, next < 2500, found.count < 150, Date() < deadline {
            let (element, clip, row) = queue[next]
            next += 1
            let node = Node(element)
            let area = node.frame.intersection(clip)
            // Containers often report no size, so only sized elements are clipped away.
            if !node.frame.isEmpty, area.isEmpty { continue }
            var parent = row
            if useful.contains(node.role) || node.isFile, area.width >= 4, area.height >= 4 {
                if node.role == "AXRow" { parent = found.count }
                found.append(Control(element: element, role: node.role, name: node.name, state: node.state, frame: area, text: node.text, isSelected: node.selected))
            } else if let row, node.role == "AXStaticText", found[row].name.count < 60 {
                let old = found[row], text = [old.name, String(node.value.prefix(60))].filter { !$0.isEmpty }
                found[row] = Control(element: old.element, role: old.role, name: text.joined(separator: " "),
                                     state: old.state, frame: old.frame, isSelected: old.isSelected)
            }
            // A closed menu still lists its items, without a place on screen.
            if node.role == "AXMenuBarItem", !node.selected { continue }
            let inner = node.role == "AXScrollArea" ? area : clip
            queue += node.children.map { ($0, inner, parent) }
        }
        let focused = attribute(app, kAXFocusedUIElementAttribute), focus = focused.map(Node.init)
        var selected: CFTypeRef?
        if let focused, focus?.subrole != kAXSecureTextFieldSubrole as String {
            AXUIElementCopyAttributeValue(focused, kAXSelectedTextAttribute as CFString, &selected)
        }
        var document: CFTypeRef?
        if let window { AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &document) }
        return (window.map { Node($0).title } ?? "", name(of: focus),
                String((selected as? String ?? "").prefix(4000)), rawText(focused), found, (document as? String).flatMap(URL.init(string:)))
    }

    /// The icons in the Dock and at the right of the menu bar, by the names macOS gives them. A hidden Dock is outside the screen.
    static func icons(within bounds: CGRect, dockOnly: Bool = false) -> [Control] {
        func children(_ element: AXUIElement?) -> [AXUIElement] { element.map { Node($0).children } ?? [] }
        func process(_ bundle: String) -> AXUIElement? {
            NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first.map { application($0.processIdentifier) }
        }
        let dock = children(process("com.apple.dock")).flatMap(children)
        // Each icon is alone in a group.
        let extras = dockOnly ? [] : process("com.apple.MenuBarAgent").map { attribute($0, kAXExtrasMenuBarAttribute) }.map(children) ?? []
        return (dock + extras.flatMap(children)).compactMap { element in
            let node = Node(element), area = node.frame.intersection(bounds)
            guard node.role == "AXDockItem" || node.subrole == "AXMenuExtra", !node.name.isEmpty, area.width >= 4, area.height >= 4 else { return nil }
            return Control(element: element, role: node.role, name: node.name, state: node.state, frame: area)
        }
    }

    /// Presses it as assistive apps do, without the pointer. An app that opens a menu may answer late although it was pressed.
    static func press(_ control: Control) -> Outcome {
        AXUIElementSetMessagingTimeout(control.element, 1)
        return receipt(AXUIElementPerformAction(control.element, kAXPressAction as CFString))
    }

    static func receipt(_ result: AXError) -> Outcome {
        switch result {
        case .success: return .done
        case .cannotComplete: return .doubtful("AX did not confirm delivery; do not retry")
        default: return .refused("it cannot be pressed")
        }
    }

    /// All of the text in the field with the focus. Empty if there is none or the app does not tell.
    static func text(pid: pid_t) -> String {
        rawText(attribute(application(pid), kAXFocusedUIElementAttribute))
    }

    /// What has the focus, as the model reads it.
    static func focus(pid: pid_t) -> String { name(of: attribute(application(pid), kAXFocusedUIElementAttribute).map(Node.init)) }

    private static func name(of focus: Node?) -> String { focus.map { "\($0.role) \"\($0.name)\"" } ?? "" }

    private static func rawText(_ element: AXUIElement?) -> String {
        guard let element, !Node(element).text.isEmpty else { return "" }
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value)
        return value as? String ?? ""
    }

    /// The title of the window with the focus, and the address of its document if the app tells it.
    static func window(pid: pid_t) -> (title: String, document: String?) {
        guard let window = attribute(application(pid), kAXFocusedWindowAttribute) else { return ("", nil) }
        var document: CFTypeRef?
        AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &document)
        return (Node(window).title, document as? String)
    }

    /// Where a control is now, or nil if it is gone or has become something else.
    static func current(_ control: Control) -> CGRect? {
        let node = Node(control.element)
        guard node.role == control.role, node.enabled, !node.frame.isEmpty,
              control.role == "AXRow" || node.name == control.name else { return nil }
        // The listed frame is already clipped to its scroll area.
        return node.frame.intersection(control.frame)
    }

    /// The name of the pressable control at a point, looking a few levels up from the deepest element. Without a process it
    /// takes whatever is on top there.
    static func name(pid: pid_t?, at point: CGPoint) -> String {
        var hit: AXUIElement?
        AXUIElementCopyElementAtPosition(pid.map(application) ?? AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit)
        var names: [String] = []
        for _ in 0..<4 {
            guard let element = hit else { break }
            let node = Node(element)
            names.append(node.name.isEmpty && node.role == "AXStaticText" ? node.value : node.name)
            if useful.contains(node.role) { break }
            hit = attribute(element, kAXParentAttribute)
        }
        return names.first { !$0.isEmpty } ?? ""
    }

    /// The name of the button that a key would press: the one with the focus or, for Return, the default one. Nil if unknown.
    static func button(pid: pid_t, forReturn: Bool) -> String? {
        let app = application(pid)
        if let focus = attribute(app, kAXFocusedUIElementAttribute).map(Node.init), focus.role == "AXButton" { return focus.name }
        guard forReturn, let window = attribute(app, kAXFocusedWindowAttribute) else { return nil }
        return attribute(window, kAXDefaultButtonAttribute).map { Node($0).name }
    }

    /// macOS draws open and save panels from another process, which keys sent to the app never reach.
    static func inFilePanel(pid: pid_t) -> Bool {
        var identifier: CFTypeRef?
        guard let window = attribute(application(pid), kAXFocusedWindowAttribute) else { return false }
        AXUIElementCopyAttributeValue(window, kAXIdentifierAttribute as CFString, &identifier)
        return ["open-panel", "save-panel"].contains(identifier as? String)
    }

    /// A list takes typed letters as the name of an item and selects that one.
    static func focusIsList(pid: pid_t) -> Bool {
        attribute(application(pid), kAXFocusedUIElementAttribute).map { ["AXList", "AXOutline", "AXBrowser"].contains(Node($0).role) } ?? false
    }

    static func secureFocus(pid: pid_t) -> Bool {
        attribute(application(pid), kAXFocusedUIElementAttribute).map { Node($0).subrole == kAXSecureTextFieldSubrole as String } ?? false
    }
}
