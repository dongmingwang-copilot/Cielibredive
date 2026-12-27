import AppKit
import SwiftUI

/// "Cie", written in one stroke. The app's icon, the flight from the Dock and the bar all draw it from here.
enum Mark {
    /// Width to height.
    static let ratio = bounds.width / bounds.height
    /// How much of the icon's side it takes.
    static let share: CGFloat = 660 / 1024

    private static let colors: [UInt32] = [0x2f6df0, 0x7a5cf0, 0xf0628f, 0xffa14e]
    private static let bounds = line.boundingBoxOfPath.union(dot.boundingBoxOfPath)
    private static let dot = CGPath(ellipseIn: CGRect(x: 44.5, y: 51.5, width: 13, height: 13), transform: nil)
    private static let line: CGPath = {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 37, y: 58))
        // Each curve as its two control points and its end.
        for c: [CGFloat] in [
            [37, 68, 32, 74, 23, 74], [11, 74, 3, 57, 3, 38], [3, 18, 10, 4, 22, 4], [36, 4, 46, 22, 49, 41], // C
            [45, 22, 46, 4, 57, 4], [68, 4, 86, 17, 86, 31], // i
            [86, 37, 82, 41, 77, 41], [70, 41, 65, 33, 65, 22], [65, 11, 70, 4, 80, 4], [89, 4, 95, 10, 99, 17], // e
        ] {
            path.addCurve(to: CGPoint(x: c[4], y: c[5]), control1: CGPoint(x: c[0], y: c[1]), control2: CGPoint(x: c[2], y: c[3]))
        }
        return path.copy(strokingWithWidth: 10.5, lineCap: .round, lineJoin: .round, miterLimit: 1)
    }()

    static func draw(in box: CGRect, _ context: CGContext) {
        let colors = colors.map(color)
        context.saveGState()
        context.translateBy(x: box.minX, y: box.minY)
        context.scaleBy(x: box.width / bounds.width, y: box.height / bounds.height)
        context.translateBy(x: -bounds.minX, y: -bounds.minY)
        context.addPath(dot)
        context.setFillColor(colors[1])
        context.fillPath()
        context.addPath(line)
        context.clip()
        context.drawLinearGradient(CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: nil)!,
                                   start: CGPoint(x: bounds.minX, y: 0), end: CGPoint(x: bounds.maxX, y: 0), options: [])
        context.restoreGState()
    }

    static func image(width: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: width, height: width / ratio), flipped: false) { box in
            NSGraphicsContext.current.map { draw(in: box, $0.cgContext) } != nil
        }
    }

    /// Drawn once and as large as the Dock shows it, because drawing the shadow anew would hold up the start.
    static let awayIcon: NSImage = {
        var box = CGRect(x: 0, y: 0, width: 256, height: 256)
        return icon(away: true).cgImage(forProposedRect: &box, context: nil, hints: nil).map { NSImage(cgImage: $0, size: box.size) } ?? icon(away: true)
    }()

    /// The icon of the app. While the bar is open its letters are away and leave only a trace.
    static func icon(away: Bool) -> NSImage {
        NSImage(size: NSSize(width: 1024, height: 1024), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let plate = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 186, cornerHeight: 186, transform: nil)
            context.saveGState()
            // A shadow does not follow the scale and direction of the picture by itself.
            let scale = context.userSpaceToDeviceSpaceTransform.d
            context.setShadow(offset: CGSize(width: 0, height: -12 * scale), blur: 26 * abs(scale), color: CGColor(gray: 0, alpha: 0.3))
            context.addPath(plate)
            context.setFillColor(.white)
            context.fillPath()
            context.restoreGState()
            context.saveGState()
            context.addPath(plate)
            context.clip()
            context.drawLinearGradient(CGGradient(colorsSpace: nil, colors: [color(0xffffff), color(0xeef2fa)] as CFArray, locations: nil)!,
                                       start: CGPoint(x: 0, y: 924), end: CGPoint(x: 0, y: 100), options: [])
            context.restoreGState()
            let width = 1024 * share, height = width / ratio
            context.setAlpha(away ? 0.14 : 1)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            draw(in: CGRect(x: 512 - width / 2, y: 512 - height / 2, width: width, height: height), context)
            context.endTransparencyLayer()
            return true
        }
    }

    private static func color(_ hex: UInt32) -> CGColor {
        CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
}

/// Carries the mark between the Dock and the bar. Core Animation plays it outside this app, so it stays smooth while the
/// microphone starts.
@MainActor
final class Flight {
    static let time = Duration.milliseconds(420)

    private var window: NSWindow?
    private var mark: CALayer?

    /// Both places are the mark's own box on the screen. A mark that is still in the air turns around where it is.
    func fly(from start: CGRect, to end: CGRect) {
        let start = inAir ?? start
        land()
        let area = start.union(end).insetBy(dx: -80, dy: -80)
        let window = NSPanel(contentRect: area, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        let view = NSView(), mark = CALayer(), wide = max(start.width, end.width) * 1.15
        view.wantsLayer = true
        window.contentView = view
        mark.contentsScale = window.screen?.backingScaleFactor ?? 2
        mark.contents = Mark.image(width: wide).layerContents(forContentsScale: mark.contentsScale)
        mark.bounds = CGRect(x: 0, y: 0, width: wide, height: wide / Mark.ratio)
        (mark.shadowOpacity, mark.shadowRadius, mark.shadowOffset) = (0.2, 6, CGSize(width: 0, height: -3))
        func center(_ box: CGRect) -> CGPoint { CGPoint(x: box.midX - area.minX, y: box.midY - area.minY) }
        let (a, b) = (center(start), center(end))
        // It leaves and arrives upright, so the way bends in the middle.
        let way = CGMutablePath()
        way.move(to: a)
        way.addCurve(to: b, control1: CGPoint(x: a.x, y: a.y + (b.y - a.y) * 0.55), control2: CGPoint(x: b.x, y: b.y - (b.y - a.y) * 0.35))
        let move = CAKeyframeAnimation(keyPath: "position"), scale = CAKeyframeAnimation(keyPath: "transform.scale")
        move.path = way
        // Without this the speed would depend on the bend.
        move.calculationMode = .paced
        let small = [start.width / wide, end.width / wide]
        scale.values = [small[0], (small[0] + small[1]) * 0.55, small[1]]
        let both = CAAnimationGroup()
        both.animations = [move, scale]
        both.duration = Self.time / .seconds(1)
        // It arrives with some speed left, which the bar or the icon takes over. Coming to rest first would look like a halt.
        both.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0, 0.3, 0.94)
        mark.position = b
        mark.setAffineTransform(CGAffineTransform(scaleX: small[1], y: small[1]))
        view.layer?.addSublayer(mark)
        mark.add(both, forKey: nil)
        window.orderFrontRegardless()
        CATransaction.flush()
        (self.window, self.mark) = (window, mark)
    }

    private var inAir: CGRect? {
        guard let window, let box = mark?.presentation()?.frame else { return nil }
        return box.offsetBy(dx: window.frame.minX, dy: window.frame.minY)
    }

    func land() {
        window?.orderOut(nil)
        (window, mark) = (nil, nil)
    }

    /// Where the mark is on this app's icon in the Dock. A Dock that is hidden still tells its place, beyond the edge.
    static func dock() async -> CGRect? {
        let name = NSRunningApplication.current.localizedName
        let icons = await Task.detached { Accessibility.icons(within: .infinite, dockOnly: true) }.value
        guard let icon = icons.first(where: { $0.name == name })?.frame, let screen = NSScreen.screens.first else { return nil }
        // The picture is in the middle of its place in the Dock and a little smaller.
        let width = icon.width * 0.94 * Mark.share, height = width / Mark.ratio
        return CGRect(x: icon.midX - width / 2, y: screen.frame.maxY - icon.midY - height / 2, width: width, height: height)
    }
}
