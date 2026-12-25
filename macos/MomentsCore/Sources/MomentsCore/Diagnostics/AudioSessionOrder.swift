import Foundation

/// Changes to the iPhone's one audio session, off the main thread and in the
/// order they were asked for. The system may take most of a second over one,
/// and a page that is being swiped stands still for as long as the main thread
/// waits.
///
/// Whoever switches the session on by itself calls `waitForEarlier()` first,
/// so that a video's late "off" never lands on a recording that just began.
public final class AudioSessionOrder: Sendable {
    public static let shared = AudioSessionOrder()

    private let queue = DispatchQueue(label: "moments.audio-session", qos: .userInitiated)

    public init() {}

    public func enqueue(_ change: @escaping @Sendable () -> Void) {
        queue.async(execute: change)
    }

    /// Returns when every change asked for so far is done.
    public func waitForEarlier() {
        queue.sync {}
    }
}
