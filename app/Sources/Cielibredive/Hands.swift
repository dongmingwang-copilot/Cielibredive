import AppKit

/// Notices the user's own mouse and keyboard while the agent works, because they always come first.
/// Only the kind of event counts. Which key was pressed is never read.
@MainActor
final class Hands {
    /// The user clicked, scrolled or typed. Moving the mouse alone only makes the agent wait.
    var took: () -> Void = {}
    private static let rest = Duration.milliseconds(800)
    private var monitor: Any?
    private var travel: CGFloat = 0, last: ContinuousClock.Instant?

    /// This app's own windows are left out by the system, so its bar can be used at any time.
    func watch(_ on: Bool) {
        if on, monitor == nil {
            monitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown]) { [weak self] event in
                MainActor.assumeIsolated { self?.saw(event) }
            }
        } else if !on, let old = monitor {
            NSEvent.removeMonitor(old)
            (monitor, travel, last) = (nil, 0, nil)
        }
    }

    func saw(_ event: NSEvent) {
        // The agent's own events carry a mark. A scroll that is still rolling on began earlier.
        guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Input.mark,
              event.type != .scrollWheel || event.momentumPhase.isEmpty else { return }
        // While the agent drags, the user's hand on the mouse arrives as a drag too.
        guard event.type == .mouseMoved || event.type == .leftMouseDragged else { return took() }
        if !recent { travel = 0 }
        travel += hypot(event.deltaX, event.deltaY)
        last = .now
    }

    private var recent: Bool { last.map { .now - $0 < Self.rest } ?? false }

    /// A nudge of the table is not a hand on the mouse.
    var moving: Bool { recent && travel > 12 }

    /// The same without watching, for the time before a task runs. It counts every event, so it must not be asked after the agent's own.
    static var active: Bool {
        [CGEventType.mouseMoved, .leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown].contains {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) < 0.8
        }
    }

    func untilRest() async throws {
        while moving { try await Task.sleep(for: .milliseconds(50)) }
    }
}
