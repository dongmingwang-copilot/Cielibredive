import AppKit
import Testing
@testable import Cielibredive

@MainActor
struct LiveScreenTests {
    @Test func updatesAndInvalidation() { #expect(LiveScreen.fixture()) }

    @Test func cancellation() async {
        let screen = LiveScreen()
        let task = Task { try await screen.wait(after: 0, seconds: 10) }
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("uncancelled wait")
        } catch { #expect(error is CancellationError) }
        screen.stop()
        screen.stop()
        #expect(!screen.active && screen.latest == nil)
    }
}

extension LiveScreenTests {
    @Test func windowAndCover() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
        func window(_ id: UInt32, _ pid: pid_t, _ width: CGFloat = 100) throws -> Window {
            try #require(Window([kCGWindowNumber: id, kCGWindowOwnerPID: pid, kCGWindowLayer: 0,
                                 kCGWindowBounds: CGRect(x: 0, y: 0, width: width, height: 100).dictionaryRepresentation]))
        }
        let base = try window(1, 1)
        let image = try #require(CGContext(data: nil, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 400,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        func shot(_ stack: [Window], _ seq: Int) -> Shot {
            Shot(pid: 1, app: "", bundle: "", windows: stack, bounds: bounds, sequence: seq, image: image)
        }
        let old = shot([base], 1), point = CGPoint(x: 50, y: 50)
        let switched = try window(2, 1), cover = try window(3, 2)
        #expect(old.permits(shot([base], 2), at: point))
        #expect(!old.permits(shot([switched], 2), at: point))
        #expect(!old.permits(shot([cover, base], 2), at: point))
        // A video in the front app keeps no key from it, nor does a window that grows or a tooltip. Another window does.
        let tooltip = try window(4, 1, 48)
        #expect(shot([base], 1).permitsKeys(among: [tooltip, cover, try window(1, 1, 120)], epoch: 0))
        // A click is only for what lies under it, and there a tooltip counts.
        #expect(shot([base], 1).permits(shot([tooltip, base], 2), at: CGPoint(x: 80, y: 50)) && !old.permits(shot([tooltip, base], 2), at: CGPoint(x: 40, y: 50)))
        #expect(!shot([base], 1).permitsKeys(among: [switched, base], epoch: 0) && !shot([base], 1).permitsKeys(among: [base], epoch: 1))
        // Explanations need the page they were made for.
        func playing(_ stack: [Window], _ seq: Int, _ gray: UInt8, age: Duration = .zero) -> Shot {
            Shot(pid: 1, app: "", bundle: "", windows: stack, bounds: bounds, captured: .now - age, sequence: seq, image: image, front: bounds, frontThumbnail: [gray])
        }
        #expect(!playing([base], 1, 0, age: .seconds(20)).permitsKeys(among: [base], epoch: 0))
        #expect(playing([base], 1, 0, age: .seconds(60)).explains(playing([base], 2, 9)))
        #expect(!playing([base], 1, 0).explains(playing([base], 2, 200)))
        let screen = LiveScreen()
        let waiting = Task { try await screen.wait(after: 0, seconds: 20) }
        try await Task.sleep(for: .milliseconds(20))
        screen.accept(image)
        let changed = try await waiting.value
        #expect(changed)
        let timeout = try await screen.wait(after: screen.version, seconds: 0)
        #expect(!timeout)
    }
}

extension LiveScreenTests {
    @Test func speechGate() {
        #expect(!Agent.screenRequest("天气好像不错"))
        #expect(!Agent.screenRequest("不要打开屏幕"))
        #expect(Agent.screenRequest("帮我看看这是什么"))
        #expect(Agent.screenRequest("Please summarize this"))
    }
}

extension LiveScreenTests {
    @Test func scopeIsExplicit() {
        #expect(!Agent.requestsDisplay("请总结前台文稿"))
        #expect(!Agent.requestsDisplay("不要查看整个屏幕"))
        #expect(Agent.requestsDisplay("请讲解整个屏幕"))
        #expect(Agent.requestsDisplay("Show the Dock"))
    }
}
