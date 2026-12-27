import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

/// Takes keys only while the user types a goal, and then without activating the app, so theirs stays in front.
private final class Panel: NSPanel {
    var takesKeys = false
    override var canBecomeKey: Bool { takesKeys }
    override var canBecomeMain: Bool { false }
}

/// A panel that is not key would otherwise spend the first click on focusing itself.
private final class Host: NSHostingView<Bar> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@main
@MainActor
final class App: NSObject, NSApplicationDelegate {
    private static let silence = Duration.seconds(180)

    private let desktop = Desktop()
    /// <project>/app/build/Cielibredive.app
    private let root = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private lazy var transcriber = Transcriber(root: root)
    private lazy var ear = Ear(refine: { [transcriber] in await transcriber.text(for: $0) })
    private let mode = BarMode()
    private var planner: Planner!
    private var agent: Agent!
    private var panel: Panel!
    private var status: NSStatusItem!
    private var summon: Hotkey?
    private var stopKey: Hotkey?
    private var allowKey: Hotkey?
    private var pauseKey: Hotkey?
    private var watching: Set<AnyCancellable> = []
    private var idle: Task<Void, Never>?
    private var shrink: Task<Void, Never>?
    private let flight = Flight()
    private var scene: Task<Void, Never>?
    private var isOpen = false

    static func main() {
        if CommandLine.arguments.dropFirst().first == "--screen-test" {
            guard LiveScreen.fixture() else { exit(1) }
            print("screen-test passed")
            exit(0)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        if CommandLine.arguments.dropFirst().first == "--self-test" {
            Task { exit(await SelfTest().run() ? 0 : 1) }
            app.run()
        }
        let delegate = App()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let planner = Planner(root: root, offline: false)
        self.planner = planner
        agent = Agent(desk: desktop, interrupt: { planner.close() }, record: { Metrics.add($0) }, think: { try await planner.plan($0) })
        desktop.hands.took = { [weak self] in
            self?.desktop.live.stop()
            self?.agent.pause("你接手了，所以先暂停。说“继续”或按 ⌃⌥P 接着做。")
        }
        NSApp.mainMenu = Self.menu()
        desktop.live.status = { [weak self] text in
            if self?.mode.capture != text { self?.mode.capture = text }
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(locked(_:)),
            name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        for name in [NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(locked(_:)), name: name, object: nil)
        }
        buildPanel()
        buildStatusItem()
        _ = Mark.awayIcon
        summon = Hotkey(kVK_Space, controlKey | optionKey) { [weak self] in self?.toggle() }
        agent.$phase.removeDuplicates().sink { [weak self] in self?.enter($0) }.store(in: &watching)
        ear.$words.removeDuplicates().sink { [weak self] _ in self?.stayAwake() }.store(in: &watching)
        ear.heard = { [weak self] event in
            guard let self, isOpen else { return }
            agent.hear(event)
        }
        ear.failed = { [weak self] in
            self?.agent.report($0)
            self?.type()
        }
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        if !AXIsProcessTrusted() {
            AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
        }
        open()
    }

    /// The bar works on the app in front, so this one hands that place back to the app with the topmost window.
    func applicationDidBecomeActive(_ notification: Notification) {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]]
        let owner = windows?.first { $0[kCGWindowLayer] as? Int == 0 && $0[kCGWindowOwnerPID] as? pid_t != getpid() }
        guard let other = (owner?[kCGWindowOwnerPID] as? pid_t).flatMap(NSRunningApplication.init(processIdentifier:))
                ?? NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first else { return }
        NSApp.yieldActivation(to: other)
        other.activate()
    }

    /// A click on the icon in the Dock opens the bar, and the next one closes it.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        toggle()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        close(animated: false)
        planner.close()
    }

    // MARK: Open and close. An open bar listens, a closed one does not.

    private func open() {
        if !isOpen {
            isOpen = true
            agent.clear()
            unfold()
        }
        panel.orderFrontRegardless()
        pauseKey = pauseKey ?? Hotkey(kVK_ANSI_P, controlKey | optionKey) { [weak self] in self?.pause() }
        listen()
    }

    @objc private func locked(_ note: Notification) { close(animated: false) }

    private func close(animated: Bool = true) {
        let wasOpen = isOpen
        isOpen = false
        desktop.live.stop()
        mute()
        agent.stop()
        desktop.tidy()
        pauseKey = nil
        setTyping(false)
        if !animated { rest() } else if wasOpen { fold() }
    }

    /// The mark leaves the icon in the Dock, lands as a dot and opens into the bar. Nothing waits for it.
    private func unfold() {
        scene?.cancel()
        // A bar that was just closing may still be a dot. Then it only opens again.
        let flies = mode.stage == .away && moves
        scene = Task {
            if flies, let dock = await Flight.dock() {
                guard !Task.isCancelled else { return }
                let start = ContinuousClock.now
                flight.fly(from: dock, to: place)
                NSApp.applicationIconImage = Mark.awayIcon
                guard await reached(start + Flight.time * 0.7) else { return }
                mode.stage = .mark
                guard await reached(start + Flight.time) else { return }
            }
            guard !Task.isCancelled else { return }
            flight.land()
            mode.stage = .open
        }
    }

    /// The same way back.
    private func fold() {
        scene?.cancel()
        guard moves else { return rest() }
        let dotted = ContinuousClock.now + (mode.stage == .away ? .zero : Bar.folding)
        if mode.stage != .away { mode.stage = .mark }
        scene = Task {
            let dock = await Flight.dock()
            guard await reached(dotted) else { return }
            guard let dock else { return rest() }
            let start = ContinuousClock.now
            flight.fly(from: place, to: dock)
            mode.stage = .away
            guard await reached(start + Flight.time) else { return }
            NSApp.applicationIconImage = nil
            // The mark lies where the letters of the icon will be until the Dock surely shows them.
            guard await reached(start + Flight.time + .milliseconds(80)) else { return }
            rest()
        }
    }

    private var moves: Bool { !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// False if something else began meanwhile. Without the tolerance macOS lets a background app wait longer.
    private func reached(_ moment: ContinuousClock.Instant) async -> Bool {
        (try? await Task.sleep(until: moment, tolerance: .zero, clock: .continuous)) != nil
    }

    /// Closed, with nothing in the air.
    private func rest() {
        scene?.cancel()
        flight.land()
        mode.stage = .away
        panel.orderOut(nil)
        NSApp.applicationIconImage = nil
    }

    /// Where the mark sits in the bar while the bar is a dot.
    private var place: CGRect {
        let height = Bar.mark / Mark.ratio
        return CGRect(x: panel.frame.midX - Bar.mark / 2, y: panel.frame.maxY - Bar.edge - Bar.thick / 2 - height / 2, width: Bar.mark, height: height)
    }

    private func listen() {
        if agent.phase != .paused { desktop.live.start() }
        setTyping(false)
        transcriber.start()
        ear.start()
        stayAwake()
    }

    private func type() {
        if agent.phase != .paused { desktop.live.start() }
        mute()
        setTyping(true)
    }

    private func suspendListening() {
        mute()
        if !agent.busy { desktop.live.stop() }
    }

    private func mute() {
        ear.stop()
        transcriber.stop()
        agent.discardDraft()
    }

    /// Pauses the task and the microphone together, or goes on with both.
    private func pause() {
        if Bar.paused(agent, ear) {
            if !mode.typing { listen() }
            agent.resume()
        } else {
            desktop.live.stop()
            agent.pause()
            mute()
        }
    }

    private func setTyping(_ typing: Bool) {
        mode.typing = typing
        updateKeys()
    }

    private func updateKeys(focus: Bool = true) {
        let wanted = mode.typing && !agent.busy
        panel.takesKeys = wanted
        if wanted {
            if focus { panel.makeKeyAndOrderFront(nil) }
        } else if panel.isKeyWindow {
            // Ordering out hands the keyboard back to the front app's window.
            panel.orderOut(nil)
            panel.orderFrontRegardless()
        }
    }

    /// A forgotten microphone closes by itself.
    private func stayAwake() {
        idle?.cancel()
        idle = Task { [weak self] in
            while (try? await Task.sleep(for: Self.silence)) != nil {
                guard let self, agent.busy else { break }
            }
            if !Task.isCancelled, self?.mode.typing == false { self?.suspendListening() }
        }
    }

    private func enter(_ phase: Agent.Phase) {
        let running = phase == .working || phase == .confirming
        if phase == .paused || (!running && !mode.typing && !ear.listening && phase != .asking) {
            desktop.live.stop()
        }
        if running && isOpen { desktop.live.start() }
        stopKey = running ? stopKey ?? Hotkey(kVK_Escape) { [weak self] in self?.agent.stop() } : nil
        let id = agent.approvalID
        allowKey = phase == .confirming ? Hotkey(kVK_Return, cmdKey) { [weak self] in self?.agent.decide(true, id: id) } : nil
        desktop.hands.watch(phase == .working)
        if !running { planner.warm() }
        // The published value changes after this returns.
        // A pause leaves the keyboard with the app the user is turning to.
        Task { updateKeys(focus: phase != .paused) }
    }

    private func buildPanel() {
        panel = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        // Otherwise macOS adds a slow fade of its own at the end.
        panel.animationBehavior = .none
        let area = NSScreen.main?.visibleFrame ?? .zero
        panel.setFrame(NSRect(x: area.midX - Bar.width / 2, y: area.maxY - Bar.edge, width: Bar.width, height: 0), display: false)
        let actions = BarActions(
            resized: { [weak self] in self?.resize(to: $0) },
            type: { [weak self] in self?.type() }, listen: { [weak self] in self?.listen() },
            mute: { [weak self] in self?.suspendListening() }, pause: { [weak self] in self?.pause() }, close: { [weak self] in self?.close() })
        let host = Host(rootView: Bar(agent: agent, ear: ear, mode: mode, actions: actions))
        host.sizingOptions = []
        panel.contentView = host
        desktop.bar = panel
    }

    /// The top edge stays where the user put it and the card grows downwards. The window makes room before the
    /// animation and gives it back afterwards, so nothing is cut off on the way.
    private func resize(to height: CGFloat) {
        shrink?.cancel()
        shrink = Task {
            if height < panel.frame.height, (try? await Task.sleep(for: .milliseconds(350))) == nil { return }
            let frame = panel.frame
            panel.setFrame(NSRect(x: frame.minX, y: frame.maxY - height, width: Bar.width, height: height), display: true)
        }
    }

    private func buildStatusItem() {
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.image = NSImage(systemSymbolName: "circle.hexagongrid.fill", accessibilityDescription: "Cielibredive")
        let menu = NSMenu()
        let show = menu.addItem(withTitle: "打开或关闭（⌃⌥空格）", action: #selector(toggle), keyEquivalent: "")
        show.target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 Cielibredive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        status.menu = menu
    }

    @objc private func toggle() {
        if isOpen { close() } else { open() }
    }

    /// The menu bar is rarely seen, but the bar finds ⌘Q, ⌘C and ⌘V here.
    private static func menu() -> NSMenu {
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let main = NSMenu()
        main.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let menu = NSMenu()
        for submenu in [main, edit] {
            let item = NSMenuItem()
            item.submenu = submenu
            menu.addItem(item)
        }
        return menu
    }
}
