import AppKit
import Carbon.HIToolbox
import IOKit.hidsystem
import ScreenCaptureKit
import UniformTypeIdentifiers

/// A window on the screen. The Dock, the menu bar and the desktop with its icons are windows too.
struct Window: Equatable {
    let id: CGWindowID
    let pid: pid_t
    let layer: Int
    /// Global points, origin at the top left of the main display.
    let frame: CGRect
    /// macOS sometimes draws the pointer as a window of its own. It covers nothing.
    var isPointer: Bool { layer == Int(CGWindowLevelForKey(.cursorWindow)) }
    /// Tooltips, the mark on a found word and the hints of an input method come and go by themselves. No dialog is this small.
    var isHint: Bool { frame.width < 100 || frame.height < 50 }

    init?(_ info: [CFString: Any]) {
        guard let id = info[kCGWindowNumber] as? CGWindowID, let pid = info[kCGWindowOwnerPID] as? pid_t,
              let layer = info[kCGWindowLayer] as? Int, let raw = info[kCGWindowBounds] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: raw) else { return nil }
        (self.id, self.pid, self.layer, self.frame) = (id, pid, layer, frame.integral)
    }

    /// From front to back.
    static func list(_ option: CGWindowListOption = .optionOnScreenOnly, _ id: CGWindowID = kCGNullWindowID) -> [Window] {
        (CGWindowListCopyWindowInfo(option, id) as? [[CFString: Any]] ?? []).compactMap(Window.init)
    }
}

/// One picture of the screen with the front app on it. Apps in `Policy.blocked` and this app are left out of it.
struct Shot {
    /// The front app.
    let pid: pid_t
    let app: String
    let bundle: String
    /// Everything on the screen from front to back.
    let windows: [Window]
    /// The screen in global points, origin at the top left of the main display.
    let bounds: CGRect
    var display: CGDirectDisplayID = 0
    var captured = ContinuousClock.now
    var epoch = 0, revision = 0, sequence = 0
    let image: CGImage?
    /// The same with every pixel of the display, for cutting out a part. Models shrink a whole screen of this size.
    var sharp: CGImage?
    /// The part with the front app's windows.
    var front = CGRect.zero
    var frontThumbnail: [UInt8] = [], thumbnail: [UInt8] = []

    /// Whether the front app looks the same. Another window may be playing a video.
    func settled(_ other: Shot) -> Bool {
        pid == other.pid && front == other.front && Self.alike(frontThumbnail, other.frontThumbnail)
    }

    func matches(_ other: Shot) -> Bool { settled(other) && bounds == other.bounds && Self.alike(thumbnail, other.thumbnail) }

    /// Whether keys still get where they were meant to. They go to the front app, so only its windows count, not what they show.
    /// Their size does not count either: a search bar opens slowly.
    func permitsKeys(among now: [Window], epoch: Int) -> Bool {
        epoch == self.epoch && ContinuousClock.now - captured < .seconds(15) && Set(own(windows).map(\.id)) == Set(own(now).map(\.id))
    }

    private func own(_ windows: [Window]) -> [Window] { windows.filter { $0.pid == pid && !$0.isHint } }

    /// Whether the front app still has the same windows in the same places on a newer picture.
    private func precedes(_ fresh: Shot, within age: Duration) -> Bool {
        epoch == fresh.epoch && sequence < fresh.sequence && revision <= fresh.revision
            && captured <= fresh.captured && ContinuousClock.now - captured < age
            && ContinuousClock.now - fresh.captured < .seconds(2)
            && display == fresh.display && bounds == fresh.bounds && pid == fresh.pid
            && own(windows) == own(fresh.windows)
    }

    /// Whether a click planned on this picture still gets what it shows at this point.
    func permits(_ fresh: Shot, at point: CGPoint) -> Bool {
        guard precedes(fresh, within: .seconds(15)) else { return false }
        let roi = CGRect(x: point.x - 24, y: point.y - 24, width: 48, height: 48).intersection(bounds)
        guard !roi.isEmpty, windows.filter({ $0.frame.intersects(roi) }) == fresh.windows.filter({ $0.frame.intersects(roi) }),
              let before = part(roi, margin: 0), let after = fresh.part(roi, margin: 0) else { return false }
        return Self.alike(Desktop.thumbnail(before), Desktop.thumbnail(after))
    }

    /// Whether explanations still lie on what they explain. Reading closely may take the model a minute.
    func explains(_ fresh: Shot) -> Bool { precedes(fresh, within: .seconds(90)) && settled(fresh) }

    private static func alike(_ one: [UInt8], _ other: [UInt8]) -> Bool {
        one.count == other.count && !zip(one, other).contains { abs(Int($0) - Int($1)) > 24 }
    }

    /// Where an action's rectangle is on the screen.
    func rect(_ action: Action) -> CGRect? {
        guard let x = action.x, let y = action.y, let x2 = action.x2, let y2 = action.y2,
              let from = point(x, y), let to = point(x2, y2) else { return nil }
        return CGRect(x: from.x, y: from.y, width: to.x - from.x, height: to.y - from.y)
    }

    /// The picture of one place on the screen, with a little around it.
    func part(_ place: CGRect, margin: CGFloat = 0.05) -> CGImage? {
        guard let image = sharp ?? image, bounds.width > 0 else { return nil }
        let scale = CGFloat(image.width) / bounds.width
        return image.cropping(to: place.insetBy(dx: -place.width * margin, dy: -place.height * margin)
            .offsetBy(dx: -bounds.minX, dy: -bounds.minY).applying(.init(scaleX: scale, y: scale)).integral)
    }

    func point(_ x: Int, _ y: Int) -> CGPoint? {
        guard let image, x >= 0, y >= 0, x < image.width, y < image.height else { return nil }
        return CGPoint(x: bounds.minX + (CGFloat(x) + 0.5) * bounds.width / CGFloat(image.width),
                       y: bounds.minY + (CGFloat(y) + 0.5) * bounds.height / CGFloat(image.height))
    }
}

struct Observation {
    let shot: Shot
    let window: String
    let focus: String
    var selected = ""
    /// All of the text in the field with the focus. It stays on this Mac.
    var draft = ""
    let controls: [Control]
    let changed: Bool
    /// The place on the screen that is being explained.
    var reading: CGRect?

    var document: URL?
    var approved = false
    var recipient: String? {
        let rows = controls.filter { $0.role == "AXRow" && $0.isSelected }
        guard rows.count == 1, rows[0].name == window, !window.isEmpty, window != shot.app,
              !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return window
    }

    func sameTarget(_ action: Action, as other: Observation) -> Bool {
        guard document == other.document, recipient == other.recipient, shot.bundle == other.shot.bundle,
              shot.windows.filter({ $0.pid == shot.pid }) == other.shot.windows.filter({ $0.pid == other.shot.pid }),
              shot.matches(other.shot), selected == other.selected else { return false }
        guard action.id != nil else { return true }
        guard let a = control(action), let b = other.control(action) else { return false }
        return CFEqual(a.element, b.element) && a.name == b.name && a.role == b.role && a.frame == b.frame && a.state == b.state
    }

    func control(_ action: Action) -> Control? {
        action.id.flatMap { controls.indices.contains($0 - 1) ? controls[$0 - 1] : nil }
    }

    /// What became different since then, in words. A picture alone does not tell where the last action started.
    func difference(from old: Observation) -> String {
        func quoted(_ text: String) -> String { "\"\(text.prefix(60).replacingOccurrences(of: "\"", with: "'"))\"" }
        var parts: [String] = []
        if shot.pid != old.shot.pid { parts.append("\(shot.app) is now in front") }
        // While a file name is being edited, the Finder says that no window has the focus.
        if window != old.window, !window.isEmpty, !old.window.isEmpty { parts.append("the window changed from \(quoted(old.window)) to \(quoted(window))") }
        if focus != old.focus || selected != old.selected, !focus.isEmpty {
            parts.append("the focus is on \(focus)" + (draft.isEmpty ? "" : " = \(quoted(draft))") + (selected.isEmpty ? "" : ", selected \(quoted(selected))"))
        }
        for now in controls where ["AXTextField", "AXTextArea", "AXComboBox"].contains(now.role) {
            guard let before = old.controls.first(where: { CFEqual($0.element, now.element) }), before.text != now.text else { continue }
            let (from, to) = Self.edit(before.text, now.text)
            parts.append("the text \(quoted(from)) became \(quoted(to))")
        }
        return parts.joined(separator: ", ")
    }

    /// The part that differs, with a little of the text around it.
    static func edit(_ old: String, _ new: String) -> (String, String) {
        let old = Array(old), new = Array(new), shorter = min(old.count, new.count)
        let head = zip(old, new).prefix { $0 == $1 }.count
        let tail = zip(old.reversed(), new.reversed()).prefix(shorter - head).prefix { $0 == $1 }.count
        func part(_ text: [Character]) -> String { String(text[max(0, head - 8)..<min(text.count, text.count - tail + 8)]) }
        return (part(old), part(new))
    }

    /// Whether the same text would still go to the same place. If the app does not tell its text, its picture must be the same.
    func agrees(with other: Observation) -> Bool {
        func chosen(_ seen: Observation) -> [String] { seen.controls.filter { $0.state.contains("selected") }.map(\.name) }
        return shot.pid == other.shot.pid && window == other.window && focus == other.focus && draft == other.draft
            && chosen(self) == chosen(other) && (!draft.isEmpty || shot.settled(other.shot))
    }
}

enum Outcome: Equatable {
    /// Sent. Whether it had the effect is not known.
    case done
    /// Done, and the app itself or the file on the disk shows it.
    case proven(String)
    case written(URL)
    /// Sent, but what can be read does not show the effect.
    case doubtful(String)
    /// Done, but it changed the Mac and not the app in front, so no screenshot shows it. With what the Mac says, if anything.
    case unseen(String = "")
    /// Nothing was sent because the target moved, vanished or is covered.
    case stale
    /// Nothing more was sent because another app came to the front.
    case switched(String)
    case refused(String)
    /// Nothing has the name that was to be opened. These have others.
    case missing([String])
    /// Only the user knows which of these is meant.
    case several([String])

    static let saved = "the file was written"
    /// What a step says about its effect.
    var evidence: String {
        switch self {
        case .written(let file): " -> \(Self.saved): \"\(file.lastPathComponent)\""
        case .proven(let text), .doubtful(let text): " -> " + text
        default: ""
        }
    }

    /// For the timing records, without the names.
    var name: String {
        switch self {
        case .done: "done"
        case .proven, .written: "proven"
        case .doubtful: "doubtful"
        case .unseen: "unseen"
        case .stale: "stale"
        case .switched: "switched"
        case .refused: "refused"
        case .missing: "missing"
        case .several: "several"
        }
    }
}

enum Kind { case app, item }

struct Question: Equatable {
    let text: String
    let risks: Set<Policy.Risk>

    init?(_ text: String, _ risks: Set<Policy.Risk>) {
        if risks.isEmpty { return nil }
        (self.text, self.risks) = (text, risks)
    }
}

@MainActor
protocol Desk: AnyObject {
    /// `closely` gives a picture sharp enough for small print.
    func observe(after previous: Observation?, closely: Bool) async throws -> Observation
    /// What may need the user's approval, or nil for a routine action.
    func approval(for action: Action, on seen: Observation) async -> Question?
    func perform(_ action: Action, on seen: Observation) async throws -> Outcome
    /// Other names of the same thing, from the user's word list.
    func names(of name: String) -> [String]
    /// Whether exactly this name can be opened, and as what.
    func kind(of name: String) -> Kind?
    /// The files and folders whose names are in these words.
    func mentioned(in said: String) -> [String]
    /// Whether `heard` sounds like the start of a longer name.
    func goesOn(after heard: String) -> Bool
    func open(_ name: String) async throws -> Outcome
    /// Whether the document in front was written to the disk since then, in whatever way.
    func wroteDocument(since start: Date) -> Bool
    /// Whether the user is using the mouse or the keyboard right now.
    var userIsActive: Bool { get }
    /// Takes the explanations off the screen.
    func tidy()
}

@MainActor
final class Desktop: Desk {
    private static let longestEdge: CGFloat = 1600
    private let allowOwnWindows: Bool
    /// Lets clicks reach what is underneath the bar.
    var bar: NSWindow?
    private let notes = Notes()
    let hands = Hands()
    let live = LiveScreen()
    // The local stream is never encoded for a request. Task snapshots default to the front application.
    var includeOtherApps = false
    private var sequence = 0

    init(allowOwnWindows: Bool = false) { self.allowOwnWindows = allowOwnWindows }

    static var permitted: Bool { CGPreflightScreenCaptureAccess() && AXIsProcessTrusted() }

    // MARK: Observe

    /// Windows come and go, such as the panel of an input method, so a look that a change disturbed is worth another.
    func observe(after previous: Observation?, closely: Bool = false) async throws -> Observation {
        for _ in 0..<4 {
            do { return try await look(after: previous, closely: closely) } catch let failure as Failure where failure.code == "unstable" {
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        return try await look(after: previous, closely: closely)
    }

    private func look(after previous: Observation?, closely: Bool) async throws -> Observation {
        var shot = try await capture(closely)
        if previous != nil {
            // Wait for two equal pictures in a row, at most about 1.5 s for pages that never rest.
            for _ in 0..<10 {
                try await Task.sleep(for: .milliseconds(100))
                let next = try await capture(closely)
                let settled = next.settled(shot)
                shot = next
                if settled { break }
            }
        }
        let (pid, bounds) = (shot.pid, shot.bounds)
        let includeIcons = includeOtherApps || allowOwnWindows
        async let icons = Task.detached { includeIcons ? Accessibility.icons(within: bounds) : [] }.value
        let scan = await Task.detached { Accessibility.scan(pid: pid, within: bounds) }.value
        let iconsNow = await icons
        try Task.checkCancellation()
        guard front()?.processIdentifier == pid, LiveScreen.safe(pid), shot.epoch == live.epoch,
              shot.windows == visible() else { throw Failure("unstable") }
        // Icons on the desktop are listed even if windows of other apps cover them.
        let controls = scan.controls.filter { control in
            let center = CGPoint(x: control.frame.midX, y: control.frame.midY)
            return control.role != "AXImage" || shot.windows.first { $0.layer <= 0 && $0.frame.contains(center) }?.pid == pid
        }
        return Observation(shot: shot, window: scan.window, focus: scan.focus, selected: scan.selected, draft: scan.draft, controls: controls + iconsNow,
                           changed: previous.map { !$0.shot.matches(shot) } ?? true, document: scan.document)
    }

    private func front() -> NSRunningApplication? { NSWorkspace.shared.frontmostApplication }

    private func capture(_ closely: Bool) async throws -> Shot {
        guard Self.permitted else { throw Failure("permission") }
        guard let app = front(), allowOwnWindows || app.processIdentifier != getpid() else { throw Failure("no_app") }
        let bundle = app.bundleIdentifier ?? "", name = app.localizedName ?? bundle, pid = app.processIdentifier
        let epoch = live.epoch
        guard (allowOwnWindows || live.active), LiveScreen.safe(pid), !Policy.blocked.contains(bundle) else { throw Failure("blocked") }

        let windows = visible(), owned = windows.filter { $0.pid == pid && $0.layer >= 0 && $0.frame.width >= 10 && $0.frame.height >= 10 }
        func area(_ rect: CGRect) -> CGFloat { rect.isNull ? 0 : rect.width * rect.height }
        let main = owned.max { area($0.frame) < area($1.frame) }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        // Without a window the front app is on the screen with the menu bar.
        guard let display = main.flatMap({ main in content.displays.max { area($0.frame.intersection(main.frame)) < area($1.frame.intersection(main.frame)) } })
                ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else { throw Failure("unstable") }
        let bounds = display.frame
        let hidden = content.applications.filter {
            Policy.blocked.contains($0.bundleIdentifier) || $0.processID == getpid() && !allowOwnWindows
        }
        let filter: SCContentFilter
        if includeOtherApps || allowOwnWindows {
            filter = SCContentFilter(display: display, excludingApplications: hidden, exceptingWindows: [])
        } else {
            guard let owner = content.applications.first(where: { $0.processID == pid }) else { throw Failure("unstable") }
            filter = SCContentFilter(display: display, including: [owner], exceptingWindows: [])
        }
        func picture(_ scale: CGFloat) async throws -> CGImage {
            let configuration = SCStreamConfiguration()
            configuration.width = Int(bounds.width * scale)
            configuration.height = Int(bounds.height * scale)
            configuration.showsCursor = false
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        }
        let time = ContinuousClock.now
        let image = try await picture(min(1, Self.longestEdge / max(bounds.width, bounds.height)))
        try Task.checkCancellation()
        var shot = Shot(pid: pid, app: name, bundle: bundle, windows: windows, bounds: bounds, image: image, thumbnail: Self.thumbnail(image))
        shot.front = owned.reduce(CGRect.null) { $0.union($1.frame) }.intersection(bounds)
        if !shot.front.isEmpty { shot.frontThumbnail = shot.part(shot.front, margin: 0).map(Self.thumbnail) ?? [] }
        if closely { shot.sharp = try await picture(CGFloat(filter.pointPixelScale)) }
        try Task.checkCancellation()
        guard epoch == live.epoch, front()?.processIdentifier == pid, LiveScreen.safe(pid),
              windows == visible(), ContinuousClock.now - time < .seconds(2) else { throw Failure("unstable") }
        sequence += 1
        (shot.display, shot.captured, shot.epoch, shot.revision, shot.sequence) = (display.displayID, time, epoch, live.version, sequence)
        return shot
    }

    /// The windows that can be in the way of a click. The bar lets clicks through.
    private func visible() -> [Window] { Window.list().filter { !$0.isPointer && (allowOwnWindows || $0.pid != getpid()) } }

    /// The window that gets a click there. The window server decides, because the Dock and others are mostly see-through.
    private func window(at point: CGPoint) -> Window? {
        guard let main = NSScreen.screens.first else { return nil }
        var below = 0
        for _ in 0..<8 {
            let number = NSWindow.windowNumber(at: CGPoint(x: point.x, y: main.frame.maxY - point.y), belowWindowWithWindowNumber: below)
            guard number > 0, let window = Window.list(.optionIncludingWindow, CGWindowID(number)).first else { return nil }
            if !window.isPointer, allowOwnWindows || window.pid != getpid() { return window }
            below = number
        }
        return nil
    }

    nonisolated static func thumbnail(_ image: CGImage) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: 96 * 60)
        pixels.withUnsafeMutableBytes {
            let context = CGContext(data: $0.baseAddress, width: 96, height: 60, bitsPerComponent: 8, bytesPerRow: 96,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            context?.interpolationQuality = .medium
            context?.draw(image, in: CGRect(x: 0, y: 0, width: 96, height: 60))
        }
        return pixels
    }

    static func jpeg(_ image: CGImage) -> Data? {
        NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }

    // MARK: Approve

    func approval(for action: Action, on seen: Observation) async -> Question? {
        switch action.verb {
        case "press":
            let keys = Input.normalize(action.text ?? ""), pid = seen.shot.pid
            let button = await Task.detached { Accessibility.button(pid: pid, forReturn: keys != "space") }.value
            // Web pages do not tell which button Return presses, so there it could be any.
            let buttons = button.map { [$0] } ?? seen.controls.filter { $0.role == "AXButton" }.map(\.name)
            return Question("在 \(seen.shot.app) 按下 \(keys)", Policy.risks(keys: keys, bundle: seen.shot.bundle, buttons: buttons))
        case "click", "double":
            if let control = seen.control(action) {
                let place = control.role == "AXDockItem" ? "程序坞" : control.role == "AXMenuBarItem" ? "菜单栏" : seen.shot.app
                let risks = Policy.risks(control.name, role: control.role, beside: seen.controls.map(\.name))
                return control.presses ? Question("在 \(place) 点击“\(control.name)”", risks) : nil
            }
            guard let point = target(action, seen), let window = window(at: point) else { return nil }
            // The window server draws the menu bar for many apps, so it has no names itself.
            let owner = NSRunningApplication(processIdentifier: window.pid), pid = owner?.processIdentifier
            let app = owner?.localizedName ?? "菜单栏"
            let name = await Task.detached { Accessibility.name(pid: pid, at: point) }.value
            guard name.isEmpty else { return Question("在 \(app) 点击“\(name)”", Policy.risks(name)) }
            let bundle = owner?.bundleIdentifier ?? ""
            return Question("在 \(app) 点击一个无法识别的位置", Policy.chats.contains(bundle) ? [.send] : Policy.consoles.contains(bundle) ? [.run] : [])
        case "drag":
            // On the desktop and in Finder windows a drag moves files, whichever app is in front.
            let ends = [target(action, seen), action.x2.flatMap { x in action.y2.flatMap { seen.shot.point(x, $0) } }]
            let owners = ends.compactMap { $0.flatMap(window) }.compactMap { NSRunningApplication(processIdentifier: $0.pid)?.bundleIdentifier }
            return owners.contains("com.apple.finder") || owners.contains("com.apple.dock") ? Question("拖动文件或图标", [.move]) : nil
        default:
            return nil
        }
    }

    // MARK: Act

    func perform(_ action: Action, on seen: Observation) async throws -> Outcome {
        try Task.checkCancellation()
        if action.verb == "remember" { return Memory.memory.add(action.text ?? "") ? .done : .refused("the memory is full") }
        guard Self.permitted else { throw Failure("permission") }
        // The user's hand comes first.
        try await hands.untilRest()
        func intruder() -> Outcome? {
            let app = front()
            return app?.processIdentifier == seen.shot.pid ? nil : .switched(app?.localizedName ?? "")
        }
        try Task.checkCancellation()
        func approvalCurrent() async throws -> Bool {
            guard seen.approved else { return true }
            let fresh = await Task.detached { Accessibility.scan(pid: seen.shot.pid, within: seen.shot.bounds) }.value
            try Task.checkCancellation()
            let now = Observation(shot: seen.shot, window: fresh.window, focus: fresh.focus,
                                  selected: fresh.selected, draft: fresh.draft, controls: fresh.controls, changed: false, document: fresh.document)
            return now.agrees(with: seen) && now.sameTarget(action, as: seen) && intruder() == nil
        }
        if let outcome = intruder() { return outcome }
        guard allowOwnWindows || live.active, LiveScreen.safe(seen.shot.pid) else { throw Failure("blocked") }
        guard !hands.moving else { return .stale }
        switch action.verb {
        case "click", "double", "right", "scroll", "drag", "label":
            let fresh: Shot
            // A window that opens at this moment is a reason to look again, not to give up.
            do { fresh = try await capture(false) } catch let failure as Failure where failure.code == "unstable" { return .stale }
            try Task.checkCancellation()
            if action.verb == "label" { return seen.shot.explains(fresh) ? label(action.labels ?? [], on: seen) : .stale }
            guard let place = target(action, seen), seen.shot.permits(fresh, at: place), reaches(place, action, seen) else { return .stale }
            if action.verb == "drag", let x = action.x2, let y = action.y2 {
                guard let end = seen.shot.point(x, y), seen.shot.permits(fresh, at: end) else { return .stale }
            }
        case "press", "type":
            guard seen.shot.permitsKeys(among: visible(), epoch: live.epoch) else { return .stale }
        // Names, addresses and the Mac's own keys need nothing from the screen.
        default: break
        }
        // What the explanations point at is about to change.
        tidy()
        let pid = seen.shot.pid, start = Date()
        var keyboard: pid_t? { Accessibility.inFilePanel(pid: pid) ? nil : pid }
        let saves = saves(action, on: seen)
        let original = saves ? seen.document : nil
        if saves, original != Accessibility.window(pid: pid).document.flatMap(URL.init(string:)) { return .stale }
        let modified = original.flatMap { $0.isFileURL ? Self.modified($0) : nil }

        switch action.verb {
        case "open": return try await open(action.text ?? "")
        case "url":
            guard let url = Policy.webURL(action.text ?? "") else { return .refused("only http and https addresses") }
            guard let browser = NSWorkspace.shared.urlForApplication(toOpen: url) else { return .refused("no browser") }
            return try await launch(browser, opening: [url])
        case "press":
            guard let chord = Input.chord(action.text ?? "") else { return .refused("unknown key") }
            if action.text?.count == 1, secure(seen) { return Self.password }
            let route = keyboard
            // On the system route Esc would press this app's own stop key.
            if route == nil, chord == Input.chord("escape") { return .refused("click Cancel to close this panel") }
            guard try await approvalCurrent(), intruder() == nil else { return .stale }
            try await Input.press(chord, to: route)
        case "system":
            guard let key = Input.system[action.text ?? ""] else { return .refused("unknown key") }
            // Mute and play-pause only toggle, so a second press would undo the first.
            let times = key == NX_KEYTYPE_MUTE || key == NX_KEYTYPE_PLAY ? 1 : min(16, max(1, action.times ?? 1))
            for _ in 0..<times { try await Input.press(system: key) }
            guard key == NX_KEYTYPE_MUTE || key == NX_KEYTYPE_SOUND_UP || key == NX_KEYTYPE_SOUND_DOWN else { return .unseen() }
            try await Task.sleep(for: .milliseconds(200))
            return .unseen(Input.sound)
        case "type":
            if secure(seen) { return Self.password }
            if Accessibility.focusIsList(pid: pid) { return .refused("the focus is on a list, not in a text field") }
            var text = action.text ?? ""
            // On the same kind of thread as the scan: macOS answers questions about this app's own panels differently on the main one.
            let (old, focus) = await Task.detached { (Accessibility.text(pid: pid), Accessibility.focus(pid: pid)) }.value
            // Two empty fields differ only in their names.
            guard old == seen.draft, focus == seen.focus else { return .stale }
            // What was selected is replaced.
            let chosen = old.range(of: seen.selected.replacingOccurrences(of: "\n", with: " "))
            let before = chosen.map { old.replacingCharacters(in: $0, with: "") } ?? old
            // The Finder selects a file's name without its extension, so that must not come twice.
            if seen.shot.bundle == "com.apple.finder", let end = chosen.map({ String(old[$0.upperBound...]) }), end.hasPrefix("."),
               text.hasSuffix(end), text.count > end.count { text.removeLast(end.count) }
            guard try await Input.type(text, to: keyboard, while: { intruder() == nil }) else {
                return intruder() ?? .stale
            }
            return try await written(text, after: before, pid: pid)
        case "click" where seen.control(action).map { isIcon($0, seen) } == true:
            // The menu bar loses some clicks of the mouse, and the pointer stays with the user this way.
            guard let icon = seen.control(action), target(action, seen) != nil else { return .stale }
            try Task.checkCancellation()
            guard try await approvalCurrent() else { return .stale }
            return Accessibility.press(icon)
        case "click", "double", "right", "scroll", "drag":
            if action.verb == "click", let button = seen.control(action), !(try await goToMatch(for: button, on: seen)) {
                return .refused("the text has no match for what the search field says")
            }
            bar?.ignoresMouseEvents = true
            defer { bar?.ignoresMouseEvents = false }
            guard let point = target(action, seen) else { return .stale }
            Input.move(point)
            // The window server needs a moment to apply both the pass-through and the pointer move.
            try await Task.sleep(for: .milliseconds(40))
            if let outcome = intruder() { return outcome }
            guard try await approvalCurrent(), !hands.moving, reaches(point, action, seen) else { return .stale }
            switch action.verb {
            case "scroll":
                let distance = Int32(max(120, min(900, (window(at: point)?.frame.height ?? 0) * 0.6)))
                Input.scroll(action.text == "up" ? distance : -distance)
            case "drag":
                guard let x = action.x2, let y = action.y2, let end = seen.shot.point(x, y),
                      reaches(end, action, seen) else { return .stale }
                guard try await Input.drag(point, end, while: { !hands.moving }) else { return .stale }
            default:
                try await Input.click(point, right: action.verb == "right", count: action.verb == "double" ? 2 : 1)
            }
        default: return .refused("unknown action")
        }
        return saves ? try await stored(since: start, pid: pid, original: original, modified: modified) : .done
    }

    /// "Replace" changes the current match, and without one it types at the caret. The app does not tell which it is, so this goes
    /// to the match before and back: a current match stays the same, and otherwise it is the first one after the caret.
    /// False if the text has no match at all.
    private func goToMatch(for button: Control, on seen: Observation) async throws -> Bool {
        guard button.role == "AXButton", Policy.risks(button.name, role: button.role, beside: seen.controls.map(\.name)).contains(.edit),
              let next = seen.controls.first(where: { Policy.findsNext($0.name) }), let previous = seen.controls.first(where: { Policy.findsPrevious($0.name) }),
              let text = seen.controls.first(where: { $0.role == "AXTextArea" })?.text,
              let wanted = seen.controls.first(where: { $0.role == "AXTextField" && !$0.text.isEmpty })?.text else { return true }
        guard text.localizedCaseInsensitiveContains(wanted) else { return false }
        for step in [previous, next] {
            try Task.checkCancellation()
            guard Accessibility.press(step) == .done else { throw Failure("unconfirmed") }
            try await Task.sleep(for: .milliseconds(150))
        }
        return true
    }

    // MARK: Verify

    /// Whether the typed text is in the field. Many apps do not tell what is in theirs.
    private func written(_ text: String, after before: String, pid: pid_t) async throws -> Outcome {
        var now = ""
        for _ in 0..<10 {
            now = await Task.detached { Accessibility.text(pid: pid) }.value
            try Task.checkCancellation()
            if front()?.processIdentifier == pid, Self.gained(text, from: before, to: now) { return .proven("the field contains it") }
            try await Task.sleep(for: .milliseconds(50))
        }
        return now.isEmpty ? .doubtful("sent, but this app does not tell what its field holds. The screen shows it: do not type it again") : .doubtful("the field does not contain exactly this, it reads \"\(now.prefix(80))\"")
    }

    /// Whether the text is there once more than before. Apps make quotes and dashes prettier by themselves.
    static func gained(_ text: String, from before: String, to now: String) -> Bool {
        func plain(_ text: String) -> String {
            [("[“”„]", "\""), ("[‘’]", "'"), ("[–—]|--", "-"), ("…", "..."), ("\\s+", " ")].reduce(text) {
                $0.replacingOccurrences(of: $1.0, with: $1.1, options: .regularExpression)
            }
        }
        func count(_ all: String) -> Int { plain(all).components(separatedBy: plain(text)).count }
        return !text.isEmpty && count(now) > count(before)
    }

    private func saves(_ action: Action, on seen: Observation) -> Bool {
        switch action.verb {
        case "click": return seen.control(action).map { Policy.saves($0.name) } ?? false
        case "press":
            let keys = Input.normalize(action.text ?? "")
            return Policy.saves(keys: keys)
                || keys == "return" && Accessibility.button(pid: seen.shot.pid, forReturn: true).map { Policy.saves($0) } == true
        default: return false
        }
    }

    /// Whether the document in front was written since then. An app that does not name its file leaves this open.
    private func stored(since start: Date, pid: pid_t, original: URL?, modified: Date?) async throws -> Outcome {
        var file: URL?
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(100))
            // It asks for a name or a place first.
            if Accessibility.inFilePanel(pid: pid) { return .done }
            let window = await Task.detached { Accessibility.window(pid: pid) }.value
            file = window.document.flatMap(URL.init(string:)).flatMap { $0.isFileURL ? $0 : nil }
            if let file, file == original, let modified, front()?.processIdentifier == pid {
                let date = Self.modified(file)
                if date > modified, date >= start { return .written(file) }
            }
        }
        return file.map { .doubtful("\"\($0.lastPathComponent)\" was not written now") } ?? .done
    }

    func wroteDocument(since start: Date) -> Bool {
        guard let pid = front()?.processIdentifier, let file = Accessibility.window(pid: pid).document.flatMap(URL.init(string:)),
              file.isFileURL else { return false }
        return Self.modified(file) >= start
    }

    private static func modified(_ file: URL) -> Date {
        (try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date) ?? .distantPast
    }

    func tidy() { notes.clear() }

    private func label(_ labels: [Label], on seen: Observation) -> Outcome {
        let placed = labels.compactMap { label -> (label: Label, point: CGPoint)? in
            let control = label.id.flatMap { seen.controls.indices.contains($0 - 1) ? seen.controls[$0 - 1].frame : nil }
            let point = control.map { CGPoint(x: $0.midX, y: $0.maxY) } ?? label.x.flatMap { x in label.y.flatMap { seen.shot.point(x, $0) } }
            return point.map { (label, $0) }
        }
        guard !placed.isEmpty, placed.count == labels.count else { return .stale }
        var taken: [CGRect] = []
        if let bar, bar.isVisible, let main = NSScreen.screens.first {
            taken = [CGRect(x: bar.frame.minX, y: main.frame.maxY - bar.frame.maxY, width: bar.frame.width, height: bar.frame.height)]
        }
        notes.show(placed, about: seen.reading, avoiding: taken)
        return .done
    }

    private static let password = Outcome.refused("password field, ask the user to fill it in")

    private func secure(_ seen: Observation) -> Bool {
        IsSecureEventInputEnabled() || Accessibility.secureFocus(pid: seen.shot.pid)
    }

    /// In the Dock or at the right of the menu bar.
    private func isIcon(_ control: Control, _ seen: Observation) -> Bool {
        control.role == "AXDockItem" || control.role == "AXMenuBarItem" && control.pid != seen.shot.pid
    }

    private func target(_ action: Action, _ seen: Observation) -> CGPoint? {
        if let control = seen.control(action) {
            guard let frame = Accessibility.current(control), frame.width >= 4, frame.height >= 4 else { return nil }
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        guard let x = action.x, let y = action.y else { return nil }
        return seen.shot.point(x, y)
    }

    /// Whether a click there gets what the screenshot shows: the same windows still lie on top of each other at this point.
    /// Otherwise a window that moved away would leave the click to the one beneath it.
    func reaches(_ point: CGPoint, _ action: Action, _ seen: Observation) -> Bool {
        func stack(_ windows: [Window]) -> [Window] { windows.filter { $0.frame.contains(point) } }
        guard let window = window(at: point), stack(visible()) == stack(seen.shot.windows),
              !Policy.blocked.contains(NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier ?? "") else { return false }
        guard let control = seen.control(action) else { return true }
        switch control.role {
        case "AXDockItem": return window.pid == control.pid
        case "AXMenuBarItem": return window.pid == control.pid || window.layer == Int(CGWindowLevelForKey(.mainMenuWindow))
        default: return window.pid == seen.shot.pid
        }
    }

    // MARK: Open

    func names(of name: String) -> [String] { Memory.words.names(of: name) }

    func kind(of name: String) -> Kind? {
        switch Self.find(name, in: Self.items()) {
        case .app: .app
        case .items: .item
        case nil: nil
        }
    }

    func mentioned(in said: String) -> [String] { Self.mentioned(in: said, among: Self.items()) }

    static func mentioned(in said: String, among items: [URL]) -> [String] {
        let words = Ear.Phrase.plain(said)
        return items.filter { titles(of: $0).map(Ear.Phrase.plain).contains { $0.count > 2 && words.contains($0) } }.prefix(3).map(\.lastPathComponent)
    }

    var userIsActive: Bool { Hands.active }

    func goesOn(after heard: String) -> Bool { Memory.words.goesOn(after: heard) }

    /// The name in "信息的文件夹" or "Paper folder". Nil if the name does not say that it is a folder.
    static func folder(_ name: String) -> String? {
        name.firstMatch(of: #/(?i)^(.+?)(?:的?文件夹|\s+folder)$/#).map { String($0.1) }
    }

    func open(_ name: String) async throws -> Outcome {
        try Task.checkCancellation()
        tidy()
        let items = Self.items()
        switch Self.find(name, in: items) {
        case nil: return .missing(items.prefix(80).map(\.lastPathComponent))
        case .app(let app):
            let result = try await launch(app, opening: [])
            // launch waits for a frontmost bundle match before returning.
            return result == .done ? .proven("the requested app is frontmost") : result
        case .items(let found):
            guard found.count == 1 else { return .several(found.map(Self.place)) }
            guard let app = NSWorkspace.shared.urlForApplication(toOpen: found[0]) else { return .refused("no app opens this file") }
            let outcome = try await launch(app, opening: found)
            guard outcome == .done else { return outcome }
            guard let current = front(), current.bundleIdentifier == Bundle(url: app)?.bundleIdentifier else { return .doubtful("front app changed") }
            // Finder never tells the address of a folder. In other apps a title alone proves nothing.
            let pid = current.processIdentifier, byTitle = current.bundleIdentifier == "com.apple.finder"
            for _ in 0..<30 {
                let window = await Task.detached { Accessibility.window(pid: pid) }.value
                if front()?.processIdentifier == pid, byTitle || window.document.flatMap(URL.init(string:))?.isFileURL == true, Self.shows(window.title, window.document, found[0]) { return .proven("its window is open") }
                try await Task.sleep(for: .milliseconds(100))
            }
            return .doubtful("its app came to the front, but no window tells that this is open: check the screen")
        }
    }

    /// Whether a window with this title and document address belongs to the item. Finder and some others tell only the title.
    static func shows(_ title: String, _ document: String?, _ item: URL) -> Bool {
        if let url = document.flatMap(URL.init(string:)), url.isFileURL {
            return url.resolvingSymlinksInPath().path == item.resolvingSymlinksInPath().path
        }
        // "Paper 2" is not "Paper", but "Paper - Saved" is.
        return titles(of: item).contains { name in title == name || [" - ", " – ", " — "].contains { title.hasPrefix(name + $0) } }
    }

    private func launch(_ app: URL, opening urls: [URL]) async throws -> Outcome {
        guard let bundle = Bundle(url: app)?.bundleIdentifier, !Policy.blocked.contains(bundle) else {
            return .refused("this app is off limits")
        }
        try Task.checkCancellation()
        let configuration = NSWorkspace.OpenConfiguration()
        do {
            if urls.isEmpty {
                try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
            } else {
                try await NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: configuration)
            }
        } catch { return .refused("macOS could not open it") }
        for _ in 0..<50 {
            if front()?.bundleIdentifier == bundle { return .done }
            try await Task.sleep(for: .milliseconds(100))
        }
        return .refused("it did not come to the front")
    }

    /// The folders and documents on the Desktop and the folders in the home folder. Nothing that would run when opened.
    static func items(desktop: URL = .desktopDirectory, home: URL = .homeDirectory) -> [URL] {
        func list(_ folder: URL, _ wanted: (UTType) -> Bool) -> [URL] {
            let found = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentTypeKey], options: .skipsHiddenFiles)
            return (found ?? []).filter { (try? $0.resourceValues(forKeys: [.contentTypeKey]).contentType).map(wanted) ?? false }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        }
        let documents: [UTType] = [.compositeContent, .presentation, .spreadsheet, .image, .audiovisualContent, .plainText]
        return list(desktop) { type in
            type == .folder || documents.contains(where: type.conforms) && !type.conforms(to: .script) && !type.conforms(to: .executable)
        } + list(home) { $0 == .folder }
    }

    enum Found: Equatable { case app(URL), items([URL]) }

    /// What the name means: first by its own name, then by another name of the same thing. If an app and an item share a name,
    /// it is the app, unless the user says that it is a folder.
    static func find(_ name: String, in items: [URL], others: (String) -> [String] = { Memory.words.names(of: $0) }) -> Found? {
        if let item = items.first(where: { place($0) == name }) { return .items([item]) }
        let bare = folder(name) ?? name, onlyFolders = folder(name) != nil
        let candidates = onlyFolders ? items.filter(isFolder) : items
        for names in [[name], [bare], others(bare)] {
            if !onlyFolders, let app = names.lazy.compactMap(installed).first { return .app(app) }
            let wanted = Set(names.map(Ear.Phrase.plain)).subtracting([""])
            let found = candidates.filter { !wanted.isDisjoint(with: titles(of: $0).map(Ear.Phrase.plain)) }
            if !found.isEmpty { return .items(found) }
        }
        return nil
    }

    private static func titles(of item: URL) -> [String] {
        [item.lastPathComponent, FileManager.default.displayName(atPath: item.path), item.deletingPathExtension().lastPathComponent]
    }

    private static func isFolder(_ item: URL) -> Bool {
        (try? item.resourceValues(forKeys: [.contentTypeKey]).contentType) == .folder
    }

    /// A name that only one item has.
    static func place(_ item: URL) -> String {
        (item.deletingLastPathComponent().lastPathComponent == "Desktop" ? "桌面/" : "个人目录/") + item.lastPathComponent
    }

    /// Matches both the file name and the localized name, so 备忘录 and Notes find the same app.
    static func installed(_ name: String) -> URL? {
        let wanted = name.lowercased().replacingOccurrences(of: ".app", with: "")
        let files = FileManager.default
        let folders = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
                       NSHomeDirectory() + "/Applications", "/System/Volumes/Preboot/Cryptexes/App/System/Applications",
                       "/System/Library/CoreServices"]
        for folder in folders {
            for file in (try? files.contentsOfDirectory(atPath: folder)) ?? [] where file.hasSuffix(".app") {
                let url = URL(fileURLWithPath: folder).appendingPathComponent(file)
                let shown = files.displayName(atPath: url.path).lowercased().replacingOccurrences(of: ".app", with: "")
                if file.dropLast(4).lowercased() == wanted || shown == wanted { return url }
            }
        }
        return nil
    }
}
