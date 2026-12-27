import SwiftUI

/// Short explanations written on the screen, beside what they explain. A click puts one away.
@MainActor
final class Notes {
    private var panels: [NSPanel] = []

    /// Points, `subject` and `taken` are global, with the origin at the top left of the main display.
    func show(_ notes: [(label: Label, point: CGPoint)], about subject: CGRect? = nil, avoiding taken: [CGRect] = []) {
        clear()
        guard let main = NSScreen.screens.first else { return }
        func flip(_ rect: CGRect) -> CGRect { CGRect(x: rect.minX, y: main.frame.maxY - rect.maxY, width: rect.width, height: rect.height) }
        var taken = taken, delay = Duration.zero
        for note in notes {
            let screen = NSScreen.screens.first { flip($0.frame).contains(note.point) } ?? main
            let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            let host = NoteHost(rootView: NoteView(label: note.label, delay: delay, close: { [weak panel] in panel?.orderOut(nil) }, closeAll: { [weak self] in self?.clear() }))
            let size = host.fittingSize
            let place = Self.place(size, beside: note.point, about: subject, in: flip(screen.visibleFrame), avoiding: taken)
            taken.append(place)
            delay += NoteView.pace * min(NoteView.steps, note.label.text.count)
            panel.contentView = host
            panel.level = .floating
            panel.collectionBehavior = [.fullScreenAuxiliary]
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.isMovableByWindowBackground = true
            panel.setFrame(flip(place), display: true)
            panel.orderFrontRegardless()
            panels.append(panel)
        }
    }

    func clear() {
        panels.forEach { $0.orderOut(nil) }
        panels = []
    }

    /// The first free place outside the subject, or around the point if there is none. When all are taken, below everything
    /// that is in the way.
    static func place(_ size: CGSize, beside point: CGPoint, about subject: CGRect? = nil, in area: CGRect, avoiding taken: [CGRect]) -> CGRect {
        func fit(_ x: CGFloat, _ y: CGFloat) -> CGRect {
            CGRect(x: max(area.minX, min(x, area.maxX - size.width)), y: max(area.minY, min(y, area.maxY - size.height)),
                   width: size.width, height: size.height)
        }
        func free(_ rect: CGRect) -> Bool { !taken.contains { $0.intersects(rect) } }
        func past(_ start: CGRect, up: Bool = false) -> CGRect {
            var place = start
            for other in taken.sorted(by: { up ? $0.maxY > $1.maxY : $0.minY < $1.minY }) where other.intersects(place) {
                place = fit(place.minX, up ? other.minY - size.height : other.maxY)
            }
            return place
        }
        if let subject {
            let middle = point.x - size.width / 2
            let left = past(fit(subject.minX - size.width, point.y)), right = past(fit(subject.maxX, point.y))
            let sides = (point.x < subject.midX ? [left, right] : [right, left]) + [
                         past(fit(middle, subject.maxY)), past(fit(middle, subject.minY - size.height), up: true)]
            if let place = sides.first(where: { free($0) && !$0.intersects(subject) }) { return place }
        }
        let right = point.x + 6, left = point.x - 6 - size.width, below = point.y + 4, above = point.y - 4 - size.height
        let around = [(right, below), (left, below), (right, above), (left, above)].map(fit)
        return around.first { free($0) && !$0.contains(point) } ?? around.first(where: free) ?? past(around[0])
    }
}

private final class NoteHost: NSHostingView<NoteView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct NoteView: View {
    private static let font = NSFont.systemFont(ofSize: 14)
    private static let widest: CGFloat = 230
    /// One note is written after the other, each in at most this many steps.
    static let steps = 40, pace = Duration.milliseconds(16)

    let label: Label
    let delay: Duration
    let close: () -> Void
    let closeAll: () -> Void
    @State private var written = 0
    @State private var started = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var text: String { label.text }

    /// The first line is a title if more follows or if it has a meaning of its own.
    private var title: (length: Int, color: Color) {
        let first = text.prefix { $0 != "\n" }.count
        switch label.kind {
        case "good": return (first, .green)
        case "warn": return (first, .orange)
        default: return first < text.count ? (first, .cyan) : (0, .primary)
        }
    }

    private var width: CGFloat {
        let room = CGSize(width: Self.widest, height: .greatestFiniteMagnitude)
        return (text as NSString).boundingRect(with: room, options: .usesLineFragmentOrigin, attributes: [.font: Self.font]).width.rounded(.up) + 2
    }

    /// The rest is there but clear, so lines do not move while the text is being written.
    private var writing: AttributedString {
        let title = title
        var head = AttributedString(text.prefix(min(written, title.length)))
        var body = AttributedString(text.prefix(written).dropFirst(title.length)), rest = AttributedString(text.dropFirst(written))
        head.foregroundColor = title.color
        body.foregroundColor = .primary
        rest.foregroundColor = .clear
        return head + body + rest
    }

    var body: some View {
        Text(writing)
            .font(Font(Self.font)).lineSpacing(3)
            .frame(width: width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12).padding(.vertical, 9)
            .modifier(Surface(shape: RoundedRectangle(cornerRadius: 12, style: .continuous)))
            .padding(12)
            .opacity(started ? 1 : 0)
            .contentShape(Rectangle())
            .onTapGesture(perform: close)
            .help("点一下关闭，拖动可移开")
            .accessibilityLabel(text)
            .contextMenu {
                Button("拷贝") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                Button("全部关闭", action: closeAll)
            }
            .task {
                guard (try? await Task.sleep(for: reduceMotion ? .zero : delay)) != nil else { return }
                withAnimation(.easeOut(duration: 0.15)) { started = true }
                let step = reduceMotion ? text.count : max(1, (text.count + Self.steps - 1) / Self.steps)
                while written < text.count {
                    written = min(text.count, written + step)
                    guard (try? await Task.sleep(for: Self.pace)) != nil else { return }
                }
            }
    }
}
