// high-risk: sharing: when the page of a closed chapter leaves, and when its reader is told

/// The way out of a page whose chapter closed. The page leaves only from the
/// middle of the screen, and its reader is told only once it is gone: an
/// alert that comes while a page still moves goes away with it, unread.
public struct FriendClosedPage: Equatable, Sendable {
    public enum Place: Sendable {
        /// On its way in or out, or under another page.
        case moving
        /// It has arrived, and nothing moves.
        case open
        /// Off the screen, after it was on it.
        case gone
    }

    public enum Step: Sendable {
        case nothing
        case leave
        case tell
    }

    private var place: Place = .moving
    private var isClosed = false
    /// From `leave` until `tell`.
    public private(set) var isLeaving = false

    public init() {}

    public mutating func isNow(_ place: Place) -> Step {
        self.place = place
        return next()
    }

    /// iCloud says that the chapter isn't there for this person any more.
    public mutating func closed() -> Step {
        isClosed = true
        return next()
    }

    private mutating func next() -> Step {
        switch place {
        case .open where isClosed && !isLeaving:
            isLeaving = true
            return .leave
        case .gone where isLeaving:
            self = FriendClosedPage()
            return .tell
        case .moving, .open, .gone:
            return .nothing
        }
    }
}
