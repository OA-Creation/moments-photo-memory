#if DEBUG
import Foundation
import UIKit

/// What the recognizers decide about each pull on a full-screen photo, for
/// finding out on a real iPhone why a pull does not close the photo. Debug
/// builds only, and only when launched with `-MomentsPhotoPullLog`.
///
/// The first finger on the photo starts a numbered pull; the lines after it say who
/// was asked, with what numbers, and the answer. A pull with a `touch` line
/// and no `ask` line never reached the recognizers. The lines hold numbers
/// only: no photo, name or text.
///
/// They go only to `Library/Caches/photo-pull.log` in the app's container,
/// never to the system log or a diagnostics report; it starts empty at launch.
@MainActor
final class PhotoPullLog {
    static let argument = "-MomentsPhotoPullLog"
    static let shared: PhotoPullLog? = ProcessInfo.processInfo.arguments.contains(argument)
        ? PhotoPullLog(file: URL.cachesDirectory.appending(path: "photo-pull.log"))
        : nil

    private let file: URL?
    private(set) var lines: [String] = []
    private var pull = 0
    private var touchDown = CGPoint.zero
    private var touchDownTime: TimeInterval = 0
    private var changes = 0
    private weak var firstFinger: UITouch?

    init(file: URL?) {
        self.file = file
        if let file { try? Data().write(to: file) }
    }

    /// UIKit reports each finger by itself. One that lands while the first is
    /// still down belongs to the same pull.
    func touch(_ touch: UITouch) {
        let isFurther: Bool = firstFinger.map { (first: UITouch) -> Bool in
            first !== touch && first.phase != .ended && first.phase != .cancelled
        } ?? false
        if !isFurther { firstFinger = touch }
        self.touch(at: touch.location(in: nil), isFurtherFinger: isFurther)
    }

    func touch(at point: CGPoint, isFurtherFinger: Bool = false, time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard !isFurtherFinger else {
            write("further finger at=\(Self.text(point))", time: time)
            return
        }
        pull += 1
        touchDown = point
        touchDownTime = time
        changes = 0
        write("touch at=\(Self.text(point))", time: time)
    }

    /// `who` is about to begin. `moved` is how far the finger is from where it
    /// touched down, which the recognizer's own `translation` need not equal.
    func ask(
        _ who: String,
        pan: UIPanGestureRecognizer,
        begins: Bool,
        time: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        let location: CGPoint = pan.location(in: nil)
        let moved = CGPoint(x: location.x - touchDown.x, y: location.y - touchDown.y)
        write("ask \(who) begins=\(begins) moved=\(Self.text(moved)) \(Self.numbers(of: pan))", time: time)
    }

    /// What else can turn a pull down on a photo opened from a chapter.
    func blocks(multiTouch: Bool, zoomed: Bool, pinching: Bool, sheet: Bool) {
        write("blocks multiTouch=\(multiTouch) zoomed=\(zoomed) pinching=\(pinching) sheet=\(sheet)")
    }

    /// The close pan's action: its first call, a cancel by the page, its end.
    func action(pan: UIPanGestureRecognizer, cancelledByPage: Bool = false) {
        changes += 1
        let isMoving: Bool = pan.state == .began || pan.state == .changed
        guard changes == 1 || cancelledByPage || !isMoving else { return }
        write("close state=\(Self.name(pan.state)) calls=\(changes) cancelledByPage=\(cancelledByPage) \(Self.numbers(of: pan))")
    }

    func ended(closes: Bool, wasDragging: Bool, cancelled: Bool) {
        write("result closes=\(closes) wasDragging=\(wasDragging) cancelled=\(cancelled)")
    }

    private func write(_ text: String, time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let line = "PULL \(pull) +\(Int(((time - touchDownTime) * 1000).rounded()))ms \(text)"
        lines.append(line)
        guard let file, let handle = try? FileHandle(forWritingTo: file) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data((line + "\n").utf8))
    }

    private static func numbers(of pan: UIPanGestureRecognizer) -> String {
        "translation=\(text(pan.translation(in: nil))) velocity=\(text(pan.velocity(in: nil))) touches=\(pan.numberOfTouches)"
    }

    private static func text(_ point: CGPoint) -> String {
        String(format: "%.2f,%.2f", Double(point.x), Double(point.y))
    }

    private static func name(_ state: UIGestureRecognizer.State) -> String {
        switch state {
        case .possible: "possible"
        case .began: "began"
        case .changed: "changed"
        case .ended: "ended"
        case .cancelled: "cancelled"
        case .failed: "failed"
        @unknown default: "unknown"
        }
    }
}
#endif
