import AppKit
import Carbon.HIToolbox
import ScreenCaptureKit
import VideoToolbox

/// One replaceable slot. No link to the planner or encoder.
@MainActor
final class LiveScreen {
    private var stream: SCStream?
    private var sink: ScreenSink?
    private var loop: Task<Void, Never>?
    private(set) var epoch = 0
    private(set) var version = 0
    private(set) var latest: CGImage?
    private var wake: AsyncStream<Void>.Continuation?
    private var fingerprint = [UInt8]()
    private var target: Target?
    private var lastFrame = ContinuousClock.now
    var status: (String) -> Void = { _ in }
    var active: Bool { loop != nil }
    private struct Target: Equatable {
        let display: CGDirectDisplayID
        let bounds: CGRect
        let pid: pid_t
        let window: CGWindowID?
        let excluded: Set<pid_t>
    }

    static func safe(_ pid: pid_t) -> Bool {
        !IsSecureEventInputEnabled() && !Accessibility.secureFocus(pid: pid)
    }

    func start() {
        guard !active else { return }
        status("按需截图")
        let session = epoch
        loop = Task {
            guard UserDefaults.standard.string(forKey: "CaptureMode") != "snapshot" else { return }
            while !Task.isCancelled && epoch == session {
                do {
                    try await refresh(session)
                    try await Task.sleep(for: .milliseconds(500))
                } catch {
                    guard epoch == session else { return }
                    releaseStream()
                    status("按需截图")
                    try? await Task.sleep(for: .seconds(5))
                }
            }
        }
    }

    func stop() {
        epoch += 1
        loop?.cancel()
        loop = nil
        releaseStream()
        status("采集已停")
    }

    private func releaseStream() {
        if let stream {
            if let sink { try? stream.removeStreamOutput(sink, type: .screen) }
            stream.stopCapture { _ in }
        }
        wake?.finish()
        wake = nil
        stream = nil
        sink = nil
        target = nil
        latest = nil
        fingerprint = []
    }

    /// Outside the main actor, because making a stream takes long enough to stop an animation.
    nonisolated private static func stream(of display: CGDirectDisplayID, hiding excluded: Set<pid_t>, to output: ScreenSink) async throws -> sending SCStream {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let screen = content.displays.first(where: { $0.displayID == display }) else { throw Failure("unstable") }
        let hidden = content.applications.filter { excluded.contains($0.processID) || Policy.blocked.contains($0.bundleIdentifier) }
        let config = SCStreamConfiguration()
        let scale = min(1, 1600 / max(screen.frame.width, screen.frame.height))
        config.width = Int(screen.frame.width * scale)
        config.height = Int(screen.frame.height * scale)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 2)
        config.showsCursor = false
        config.queueDepth = 3
        let source = SCStream(filter: SCContentFilter(display: screen, excludingApplications: hidden, exceptingWindows: []),
                              configuration: config, delegate: output)
        try source.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
        return source
    }

    private func refresh(_ session: Int) async throws {
        guard Desktop.permitted, let front = NSWorkspace.shared.frontmostApplication,
              !Policy.blocked.contains(front.bundleIdentifier ?? ""), Self.safe(front.processIdentifier) else {
            releaseStream()
            status("采集受限")
            return
        }
        let pid = front.processIdentifier
        let windows = Window.list()
        let main = windows.filter { $0.pid == pid && $0.layer >= 0 }.max {
            $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
        }
        func area(_ id: CGDirectDisplayID) -> CGFloat {
            let rect = CGDisplayBounds(id).intersection(main?.frame ?? CGDisplayBounds(CGMainDisplayID()))
            return rect.isNull ? 0 : rect.width * rect.height
        }
        let ids = NSScreen.screens.compactMap { $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 }
        guard let display = ids.max(by: { area($0) < area($1) }) else { throw Failure("unstable") }
        let excluded = Set(NSWorkspace.shared.runningApplications.filter {
            Policy.blocked.contains($0.bundleIdentifier ?? "") || $0.processIdentifier == getpid()
        }.map(\.processIdentifier))
        let next = Target(display: display, bounds: CGDisplayBounds(display), pid: pid, window: main?.id, excluded: excluded)
        if next == target {
            // On static screens SCK can send only idle samples. Retain the last
            // complete image locally, never authorize a command from it.
            if latest == nil && ContinuousClock.now - lastFrame > .seconds(5) { throw Failure("unstable") }
            return
        }
        releaseStream()
        status("采集启动中")
        let output = ScreenSink(owner: self)
        let source = try await Self.stream(of: display, hiding: excluded, to: output)
        guard epoch == session else { throw Failure("unstable") }
        (target, sink, stream) = (next, output, source)
        lastFrame = .now
        try await source.startCapture()
        if epoch != session { try? await source.stopCapture() }
    }

    fileprivate func receive(_ image: CGImage?, from output: ScreenSink, at time: ContinuousClock.Instant) {
        guard sink === output else { return }
        guard let image else {
            releaseStream()
            status("按需截图")
            return
        }
        guard let target, NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid,
              !IsSecureEventInputEnabled(), ContinuousClock.now - time < .seconds(1) else { latest = nil; return }
        lastFrame = time
        accept(image)
        status("本地采集中")
    }

    func accept(_ image: CGImage) {
        latest = image
        let pixels = Desktop.thumbnail(image)
        if fingerprint != pixels {
            fingerprint = pixels
            version += 1
            wake?.finish()
        }
    }

    @discardableResult
    func wait(after revision: Int, seconds: Int) async throws -> Bool {
        try Task.checkCancellation()
        guard version == revision else { return true }
        let (changes, signal) = AsyncStream<Void>.makeStream()
        wake?.finish()
        wake = signal
        defer { signal.finish() }
        let signaled = try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask { for await _ in changes {} ; return true }
            group.addTask { try await Task.sleep(for: .seconds(seconds)); return false }
            defer { group.cancelAll() }
            return try await group.next() ?? false
        }
        try Task.checkCancellation()
        return signaled && version != revision
    }
}

private final class ScreenSink: NSObject, SCStreamOutput, SCStreamDelegate {
    let queue = DispatchQueue(label: "local.screen", qos: .utility)
    private let available = DispatchSemaphore(value: 1)
    weak var owner: LiveScreen?
    init(owner: LiveScreen) { self.owner = owner }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in owner?.receive(nil, from: self, at: .now) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let code = info[.status] as? Int, code == SCFrameStatus.complete.rawValue,
              let buffer = sample.imageBuffer, available.wait(timeout: .now()) == .success else { return }
        let time = ContinuousClock.now
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image)
        // Backpressure keeps the main queue from retaining a backlog of images.
        Task { @MainActor in
            defer { available.signal() }
            owner?.receive(image, from: self, at: time)
        }
    }
}

extension LiveScreen {
    // Headless fixture. Never starts SCStream, NSApplication, the microphone or the planner.
    static func fixture() -> Bool {
        let cache = LiveScreen()
        guard let context = CGContext(data: nil, width: 1600, height: 900, bitsPerComponent: 8, bytesPerRow: 6400,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return false }
        let bounds = CGRect(x: 0, y: 0, width: 1600, height: 900)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(bounds)
        guard let white = context.makeImage() else { return false }
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 780, y: 430, width: 40, height: 40))
        guard let button = context.makeImage() else { return false }
        cache.accept(white)
        cache.accept(white)
        guard cache.version == 1 else { return false }
        let start = ContinuousClock.now
        for i in 0..<200 {
            autoreleasepool { cache.accept(i.isMultiple(of: 2) ? button : white) }
        }
        print("200 synthetic 1600x900 updates:", ContinuousClock.now - start)
        guard cache.version == 201, cache.latest === white else { return false }
        let old = Shot(pid: 1, app: "", bundle: "", windows: [], bounds: bounds, display: 1, sequence: 1, image: white)
        var new = Shot(pid: 1, app: "", bundle: "", windows: [], bounds: bounds, display: 1, sequence: 2, image: button)
        let quiet = CGPoint(x: 100, y: 100)
        guard old.permits(new, at: quiet), !old.permits(new, at: CGPoint(x: 800, y: 450)),
              !old.permits(old, at: quiet) else { return false }
        new.display = 2
        guard !old.permits(new, at: quiet) else { return false }
        new.display = 1
        var stale = old
        stale.captured -= .seconds(16)
        guard !stale.permits(new, at: quiet) else { return false }
        cache.stop()
        new.epoch = cache.epoch
        return cache.latest == nil && !cache.active && !old.permits(new, at: quiet)
    }
}
