import UIKit
import XCTest

/// Plays touches the way fingers make them, for the gestures XCUITest's
/// own calls cannot make: a second finger that lands a moment after the
/// first, or a one-finger flick with no pause before it moves. It drives
/// the simulator through XCTest's own event synthesizer (the classes behind
/// `XCUIElement.pinch(withScale:velocity:)`), so it works only in a UI test.
enum PhoneTouchSynth {
    private static let pathClassName = "XCPointerEventPath"
    private static let recordClassName = "XCSynthesizedEventRecord"

    /// Whether this Xcode's XCTest has the event synthesizer.
    static var isAvailable: Bool {
        NSClassFromString(pathClassName) != nil && NSClassFromString(recordClassName) != nil
    }

    /// Plays one path per finger, in window points. A finger touches down
    /// at its first point after `starts[i]` seconds (0 when missing), moves
    /// through the rest one `step` apart, and lifts after its last point.
    /// Returns once every finger has lifted.
    static func playFingers(_ fingers: [[CGPoint]], starts: [TimeInterval], step: TimeInterval) throws {
        guard let pathClass: AnyClass = NSClassFromString(pathClassName),
              let recordClass: AnyClass = NSClassFromString(recordClassName) else {
            throw NSError(
                domain: "PhoneTouchSynth",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "XCTest has no event synthesizer"]
            )
        }
        // The classes are XCTest's own; these protocols only name the
        // selectors they answer, so the calls go straight to them.
        let paths = unsafeBitCast(pathClass, to: PhoneTouchSynthPath.Type.self)
        let records = unsafeBitCast(recordClass, to: PhoneTouchSynthRecord.Type.self)
        let record: PhoneTouchSynthRecord = records.init(name: "PhoneTouchSynth", interfaceOrientation: .portrait)
        for (index, points) in fingers.enumerated() {
            guard let first = points.first else { continue }
            let start: TimeInterval = index < starts.count ? starts[index] : 0
            let path: PhoneTouchSynthPath = paths.init(forTouchAt: first, offset: start)
            for (moveIndex, point) in points.enumerated().dropFirst() {
                path.move(to: point, atOffset: start + Double(moveIndex) * step)
            }
            path.liftUp(atOffset: start + Double(points.count) * step)
            record.addPointerEventPath(path)
        }
        try record.synthesize()
    }
}

/// `XCPointerEventPath`: one finger's touch-down, moves and lift.
@objc private protocol PhoneTouchSynthPath: NSObjectProtocol {
    @objc(initForTouchAtPoint:offset:)
    init(forTouchAt point: CGPoint, offset: TimeInterval)
    @objc(moveToPoint:atOffset:)
    func move(to point: CGPoint, atOffset offset: TimeInterval)
    @objc(liftUpAtOffset:)
    func liftUp(atOffset offset: TimeInterval)
}

/// `XCSynthesizedEventRecord`: the fingers played together.
@objc private protocol PhoneTouchSynthRecord: NSObjectProtocol {
    @objc(initWithName:interfaceOrientation:)
    init(name: String, interfaceOrientation: UIInterfaceOrientation)
    @objc(addPointerEventPath:)
    func addPointerEventPath(_ path: PhoneTouchSynthPath)
    @objc(synthesizeWithError:)
    func synthesize() throws
}
