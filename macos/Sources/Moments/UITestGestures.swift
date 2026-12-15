#if DEBUG
import AppKit

/// Interface tests only, enabled by `-MomentsUITestGestures`: trackpad pinches
/// and two-finger scrolls that XCUITest cannot make on the Mac (and that a
/// headless VM drops when they are posted from outside). The test sends a
/// distributed notification; the app builds the same events the window server
/// would deliver and hands them to its key window. Never in a release build.
///
/// Commands (the notification's object):
/// - `pinch <total> <steps> <x> <y>`: magnify by `total` in `steps` events at
///   x, y (screen points from the top left, as XCUITest reports frames).
/// - `scroll <x> <y> <steps> <dx> <dy> <momentum 0|1>`: two fingers moving,
///   then for a flick the momentum after they lift.
/// - `click <x> <y>` / `doubleClick <x> <y>`: real left-mouse events delivered
///   directly via `NSApp.sendEvent`, avoiding XCUITest's post-click idle-wait
///   accessibility tree walk during animated frame-time measurements.
@MainActor
enum UITestGestures {
    static let notification = Notification.Name("moments.uitest.gesture")
    private static var observer: NSObjectProtocol?
    private typealias SetWindowLocation = @convention(c) (CGEvent, CGPoint) -> Void
    /// NSEvent takes `locationInWindow` from the event's window location, which
    /// only this CoreGraphics function sets (top-left origin, in points).
    private static let setWindowLocation: SetWindowLocation? = dlsym(dlopen(nil, RTLD_NOW), "CGEventSetWindowLocation")
        .map { unsafeBitCast($0, to: SetWindowLocation.self) }

    static func startIfRequested() {
        guard observer == nil, ProcessInfo.processInfo.arguments.contains("-MomentsUITestGestures") else { return }
        observer = DistributedNotificationCenter.default().addObserver(forName: notification, object: nil, queue: .main) { note in
            let words = (note.object as? String ?? "").split(separator: " ").map(String.init)
            MainActor.assumeIsolated { run(words) }
        }
    }

    private static func run(_ words: [String]) {
        let numbers = words.dropFirst().compactMap(Double.init)
        switch words.first {
        case "pinch" where numbers.count == 4:
            Task { await pinch(total: numbers[0], steps: Int(numbers[1]), at: CGPoint(x: numbers[2], y: numbers[3])) }
        case "scroll" where numbers.count == 6:
            Task {
                await scroll(at: CGPoint(x: numbers[0], y: numbers[1]), steps: Int(numbers[2]),
                             dx: numbers[3], dy: numbers[4], momentum: numbers[5] == 1)
            }
        case "click" where numbers.count == 2:
            Task { await postClick(at: CGPoint(x: numbers[0], y: numbers[1]), count: 1) }
        case "doubleClick" where numbers.count == 2:
            Task { await postClick(at: CGPoint(x: numbers[0], y: numbers[1]), count: 2) }
        case "pinch-click" where numbers.count == 7:
            Task {
                await pinch(total: numbers[0], steps: Int(numbers[1]), at: CGPoint(x: numbers[2], y: numbers[3]))
                try? await Task.sleep(for: .milliseconds(Int(numbers[4])))
                await sendClick(at: CGPoint(x: numbers[5], y: numbers[6]))
            }
        case "toggle-sidebar":
            NSApp.sendAction(#selector(NSSplitViewController.toggleSidebar(_:)), to: nil, from: nil)
        default:
            break
        }
    }

    /// Ties a CoreGraphics event to `window` at `point`. Field 51 is the
    /// window the event belongs to: with it, NSEvent(cgEvent:) has a window.
    private static func place(_ event: CGEvent, at point: CGPoint, in window: NSWindow) {
        event.location = point
        event.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        event.setIntegerValueField(CGEventField(rawValue: 51)!, value: Int64(window.windowNumber))
        let screenHeight = NSScreen.screens.first?.frame.height ?? 0
        let local = CGPoint(x: point.x - window.frame.minX, y: point.y - (screenHeight - window.frame.maxY))
        setWindowLocation?(event, local)
    }

    /// A magnify gesture as the trackpad sends it: event type 29 (gesture)
    /// with field 110 its kind (8 magnify, 61 begin, 62 end), 113 the
    /// magnification and 132 the phase (1 began, 2 changed, 4 ended).
    private static func pinch(total: Double, steps: Int, at point: CGPoint) async {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow, steps > 0 else { return }
        func send(_ kind: Int64, _ magnification: Double, _ phase: Int64) {
            guard let event = CGEvent(source: nil) else { return }
            event.type = CGEventType(rawValue: 29)!
            place(event, at: point, in: window)
            event.setIntegerValueField(CGEventField(rawValue: 55)!, value: 29)
            event.setIntegerValueField(CGEventField(rawValue: 110)!, value: kind)
            if kind == 8 {
                event.setDoubleValueField(CGEventField(rawValue: 113)!, value: magnification)
                event.setIntegerValueField(CGEventField(rawValue: 132)!, value: phase)
            }
            if let nsEvent = NSEvent(cgEvent: event) { window.sendEvent(nsEvent) }
        }
        send(61, 0, 0)
        for step in 0..<steps {
            send(8, total / Double(steps), step == 0 ? 1 : 2)
            try? await Task.sleep(for: .milliseconds(16))
        }
        send(8, 0, 4)
        send(62, 0, 0)
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("moments.uitest.gesture.ended"),
            object: "pinch",
            userInfo: nil,
            deliverImmediately: true
        )
    }

    /// Posts a real mouseDown + mouseUp pair through `NSApp.sendEvent` so local
    /// event monitors (such as the post-pinch settle interrupt) receive it at
    /// the exact requested moment without XCUITest's animation-quiescence wait.
    private static func sendClick(at point: CGPoint) async {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        func post(_ type: CGEventType) {
            guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else { return }
            place(event, at: point, in: window)
            if let nsEvent = NSEvent(cgEvent: event) { NSApp.sendEvent(nsEvent) }
        }
        post(.leftMouseDown)
        try? await Task.sleep(for: .milliseconds(16))
        post(.leftMouseUp)
    }

    /// Through NSApp.sendEvent, so the viewer's local event monitor sees them.
    private static func scroll(at point: CGPoint, steps: Int, dx: Double, dy: Double, momentum: Bool) async {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow, steps > 0 else { return }
        func send(_ dx: Double, _ dy: Double, phase: Int64, momentum: Int64) {
            guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                      wheel1: Int32(dy.rounded()), wheel2: Int32(dx.rounded()), wheel3: 0) else { return }
            place(event, at: point, in: window)
            event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: dy)
            event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: dx)
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: dy)
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: dx)
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
            if let nsEvent = NSEvent(cgEvent: event) { NSApp.sendEvent(nsEvent) }
        }
        send(0, 0, phase: 128, momentum: 0)
        for step in 0..<steps {
            send(dx, dy, phase: step == 0 ? 1 : 2, momentum: 0)
            try? await Task.sleep(for: .milliseconds(16))
        }
        send(0, 0, phase: 4, momentum: 0)
        guard momentum else { return }
        for step in 0..<40 {
            let decay = pow(0.9, Double(step))
            send(dx * decay, dy * decay, phase: 0, momentum: step == 0 ? 1 : 2)
            try? await Task.sleep(for: .milliseconds(16))
        }
        send(0, 0, phase: 0, momentum: 3)
    }

    /// Delivers left-mouse click(s) through AppKit's event queue at top-left
    /// screen coordinates `point` (matching XCUITest element frames). Posting
    /// each down/up pair together lets SwiftUI `Button`'s modal `mouseDown`
    /// tracking loop immediately dequeue the matching `leftMouseUp`.
    private static func postClick(at point: CGPoint, count: Int) async {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        let screenHeight = NSScreen.screens.first?.frame.height ?? 0
        let winPoint = NSPoint(
            x: point.x - window.frame.minX,
            y: (screenHeight - point.y) - window.frame.minY
        )
        for tap in 1...max(1, count) {
            let now = ProcessInfo.processInfo.systemUptime
            if let down = NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: winPoint,
                modifierFlags: [],
                timestamp: now,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: tap * 2 - 1,
                clickCount: tap,
                pressure: 1
            ), let up = NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: winPoint,
                modifierFlags: [],
                timestamp: now + 0.015,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: tap * 2,
                clickCount: tap,
                pressure: 0
            ) {
                NSApp.postEvent(down, atStart: false)
                NSApp.postEvent(up, atStart: false)
            }
            if tap < count {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }
}
#endif
