import SwiftUI

@MainActor
final class BarMode: ObservableObject {
    /// Closed, the bar is away on the icon in the Dock. In between it is a dot with the mark.
    enum Stage { case away, mark, open }
    @Published var stage = Stage.away
    @Published var capture = "采集已停"
    @Published var typing = false
}

/// What the bar can ask the app to do.
@MainActor
struct BarActions {
    let resized: (CGFloat) -> Void
    let type: () -> Void
    let listen: () -> Void
    let mute: () -> Void
    let pause: () -> Void
    let close: () -> Void
}

/// A small pill that listens. It grows only for words, a text field or a card with something to read.
struct Bar: View {
    static let width: CGFloat = 274
    /// The empty edge of the window, the height of the pill and the width of the mark.
    static let edge: CGFloat = 8, thick: CGFloat = 32, mark: CGFloat = 23
    private static let picture = Mark.image(width: mark)
    static let motion = Animation.smooth(duration: 0.3)
    /// How long the bar takes to become a dot, so that the mark leaves from its middle.
    static let folding = Duration.milliseconds(210)

    private static func motion(to stage: BarMode.Stage) -> Animation {
        switch stage {
        case .away: .easeIn(duration: 0.14)
        case .mark: .smooth(duration: 0.19)
        case .open: .spring(duration: 0.36, bounce: 0.16)
        }
    }

    @ObservedObject var agent: Agent
    @ObservedObject var ear: Ear
    @ObservedObject var mode: BarMode
    let actions: BarActions
    @State private var draft = ""
    @State private var textHeight: CGFloat = 0
    @State private var dismissedMessage = false
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 6) {
            pill
            if open && !agent.message.isEmpty && (!dismissedMessage || agent.phase == .confirming) {
                card.transition(.opacity.combined(with: .offset(y: -8)))
            }
        }
        .padding(Self.edge)
        .frame(width: Self.width, alignment: .top)
        .fixedSize(horizontal: false, vertical: true)
        .modifier(Height(report: actions.resized))
        .frame(maxHeight: .infinity, alignment: .top)
        .onChange(of: mode.typing, initial: true) { _, typing in focused = typing }
        .onChange(of: agent.busy) { _, busy in if !busy { focused = mode.typing } }
        .onChange(of: agent.message) { _, _ in dismissedMessage = false }
        .onChange(of: agent.phase) { _, _ in dismissedMessage = false }
        .animation(reduceMotion ? nil : Self.motion(to: mode.stage), value: mode.stage)
        // One curve for everything, so the pill, its buttons and the card move as one.
        .animation(reduceMotion ? nil : Self.motion, value: look)
        .contextMenu {
            Button("编辑长期记忆") { Memory.memory.edit() }
            Button("编辑常用词") { Memory.words.edit() }
            Button("关闭（⌃⌥空格）", action: actions.close)
            Button("退出 Cielibredive") { NSApp.terminate(nil) }
        }
    }

    /// Nothing runs and nothing listens. The pause button and its shortcut both go by this.
    static func paused(_ agent: Agent, _ ear: Ear) -> Bool { agent.phase == .paused || !agent.busy && !ear.listening }

    private var paused: Bool { Self.paused(agent, ear) }

    private var open: Bool { mode.stage == .open }

    /// Everything that changes the shape of the bar.
    private var look: [AnyHashable] { [agent.phase, agent.message, label, paused, ear.listening, mode.typing, dismissedMessage] }

    private var label: String {
        if agent.busy { return agent.phase == .confirming ? "等你确认" : agent.note }
        if !ear.words.isEmpty { return ear.words }
        return paused ? "已暂停" : "正在听"
    }

    private var tint: Color {
        switch agent.phase {
        case .idle, .working: return Color(red: 0.33, green: 0.56, blue: 0.92)
        case .confirming, .paused, .asking, .unverified: return .orange
        case .done: return .green
        case .failed: return .red
        }
    }

    private var pill: some View {
        HStack(spacing: 5) {
            // The mark turns into the wave where it is, while the pill opens around it.
            ZStack {
                Image(nsImage: Self.picture).opacity(mode.stage == .mark ? 1 : 0).scaleEffect(open ? 0.7 : 1).accessibilityHidden(true)
                    // It leaves at once, because from then on it flies on its own.
                    .animation(reduceMotion || mode.stage == .away ? nil : Self.motion(to: mode.stage), value: mode.stage)
                microphone.opacity(open ? 1 : 0).scaleEffect(open ? 1 : 0.7)
            }
            .frame(width: 22, height: 22)
            // The words wait until the mark has made way.
            if open {
                controls.transition(.asymmetric(insertion: .opacity.animation(Self.motion.delay(0.08)), removal: .opacity.animation(.easeOut(duration: 0.1))))
            }
        }
        .font(.system(size: 12.5, weight: .medium))
        .padding(.leading, open ? 9 : 5).padding(.trailing, open ? 7 : 5)
        .frame(height: Self.thick)
        .clipShape(Capsule())
        .modifier(Surface(shape: Capsule()))
        .scaleEffect(mode.stage == .away ? 0.4 : 1)
        .opacity(mode.stage == .away ? 0 : 1)
        .allowsHitTesting(open)
    }

    private var microphone: some View {
        Button(action: ear.listening ? actions.mute : actions.listen) {
            if ear.listening {
                Wave(level: ear.level, color: tint, thinking: agent.phase == .working && !reduceMotion)
            } else {
                Image(systemName: "mic.slash.fill").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
            }
        }
        .buttonStyle(.plain).contentShape(Rectangle())
        .help(ear.listening ? "关闭麦克风" : "打开麦克风").accessibilityLabel(ear.listening ? "关闭麦克风" : "打开麦克风")
    }

    private var controls: some View {
        HStack(spacing: 5) {
            Circle().fill(mode.capture == "本地采集中" ? Color.green : Color.secondary.opacity(0.6))
                .frame(width: 5, height: 5).help(mode.capture).accessibilityLabel(mode.capture)
            if mode.typing, !agent.busy {
                TextField(agent.phase == .asking ? "回复" : agent.phase == .paused ? "补充要求并继续" : "要做什么？", text: $draft)
                    .textFieldStyle(.plain).focused($focused).onSubmit(submit).accessibilityLabel("指令").frame(minWidth: 95, maxWidth: .infinity)
                    .transition(.opacity)
            } else {
                Text(label)
                    .foregroundStyle(ear.words.isEmpty && !agent.busy ? .secondary : .primary)
                    .lineLimit(1).truncationMode(ear.words.isEmpty ? .tail : .head)
                    .contentTransition(.opacity).transition(.opacity)
                if !ear.words.isEmpty && !agent.busy {
                    small("xmark.circle.fill", "关闭转写文字") { ear.dismissWords() }
                }
            }
            if agent.busy || agent.phase == .paused || !mode.typing {
                small(paused ? "play.fill" : "pause.fill", paused ? "继续（⌃⌥P）" : "暂停操作和收听（⌃⌥P）", action: actions.pause)
            }
            if agent.busy {
                small("stop.fill", "停止（Esc，或说“停”）") { agent.stop() }
            } else {
                small(mode.typing ? "mic.fill" : "keyboard", mode.typing ? "改用语音" : "打字", action: mode.typing ? actions.listen : actions.type)
                small("xmark", "关闭（⌃⌥空格）", action: actions.close)
            }
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 8) {
            if agent.phase != .confirming {
                HStack { Spacer(); small("xmark", "关闭输出") { dismissedMessage = true; ear.dismissWords() } }
            }
            ScrollView { text.modifier(Height { textHeight = $0 }) }
                .frame(height: min(textHeight, 220))
            if agent.phase == .confirming {
                let id = agent.approvalID
                HStack(spacing: 8) {
                    Spacer()
                    choice("不允许", primary: false) { agent.decide(false) }
                    choice("允许 ⌘↩", primary: true) { agent.decide(true, id: id) }
                }
            }
        }
        .padding(12)
        .modifier(Surface(shape: RoundedRectangle(cornerRadius: 16, style: .continuous)))
    }

    private var text: some View {
        Text(agent.message)
            .font(.system(size: 12.5)).lineSpacing(3).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func submit() {
        agent.submit(draft)
        draft = ""
    }

    private func small(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).contentTransition(.symbolEffect(.replace)).font(.system(size: 11, weight: .semibold)).foregroundStyle(.primary.opacity(0.7))
                .frame(width: 20, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(help).accessibilityLabel(help)
        .transition(.opacity.combined(with: .scale(scale: 0.6)))
    }

    private func choice(_ title: String, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(primary ? Color(nsColor: .windowBackgroundColor) : .primary)
                .padding(.horizontal, 12).frame(height: 26)
                .background(Capsule().fill(.primary.opacity(primary ? 1 : 0.08)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct Height: ViewModifier {
    let report: (CGFloat) -> Void

    func body(content: Content) -> some View {
        content.background(GeometryReader { box in
            Color.clear.onChange(of: box.size.height, initial: true) { _, height in report(height) }
        })
    }
}

/// Follows the voice while listening and breathes while the agent works.
private struct Wave: View {
    let level: Float
    let color: Color
    let thinking: Bool

    var body: some View {
        TimelineView(.animation(paused: !thinking)) { timeline in
            HStack(spacing: 2) {
                ForEach(0..<4, id: \.self) { bar in
                    let shape: [CGFloat] = [0.55, 1, 0.8, 0.45]
                    let breath = (sin(timeline.date.timeIntervalSinceReferenceDate * 5 + Double(bar)) + 1) / 2
                    let size = thinking ? CGFloat(breath) * 0.6 : CGFloat(level) * shape[bar]
                    Capsule().fill(color).frame(width: 2.5, height: 4 + 12 * size)
                }
            }
        }
        .frame(width: 22, height: 22)
        .animation(.easeOut(duration: 0.1), value: level)
    }
}

struct Surface<S: InsettableShape>: ViewModifier {
    let shape: S

    func body(content: Content) -> some View {
        content
            .background(Color(nsColor: .windowBackgroundColor).opacity(0.62), in: shape)
            .background(.regularMaterial, in: shape)
            .overlay(shape.strokeBorder(.primary.opacity(0.10)))
            .shadow(color: .black.opacity(0.16), radius: 9, y: 3)
    }
}
