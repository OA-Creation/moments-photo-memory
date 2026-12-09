import Foundation

/// Why the large viewer shows a photo only small, or a video not at all: the
/// one line it puts on the photo, and whether trying again can help.
public enum OriginalProblem: String, CaseIterable, Equatable, Sendable {
    /// The file is on a disk that isn't connected. It loads by itself when a
    /// disk is connected.
    case diskNotConnected
    /// The file was deleted or moved, or Photos no longer has the photo.
    case gone
    /// The original is in iCloud and macOS says this Mac is offline. It loads
    /// by itself when the Mac is online again.
    case needsNetwork
    /// Moments may not read the Photos library, or not this photo.
    case noPhotosAccess
    /// The original is there but didn't come, for no reason this Mac can
    /// name: a file that didn't open, or Photos not sending a photo while the
    /// Mac is online (owner, 2026-12-07: say so rather than nothing).
    case couldNotOpen

    /// Whether the line offers "Try Again". A disk that comes back loads by
    /// itself and a file that is gone stays gone, so those two lines keep
    /// their look without a button.
    public var offersRetry: Bool {
        switch self {
        case .needsNetwork, .noPhotosAccess, .couldNotOpen:
            return true
        case .diskNotConnected, .gone:
            return false
        }
    }

    /// What the viewer says once a load came back without the original.
    /// `isOnline` is what macOS says about the network. nil only when there
    /// is no original on this Mac to say anything about: a photo from the
    /// other person's Mac (its preview is all there is) or made-up test data.
    public static func diagnose(_ whereabouts: OriginalWhereabouts, isOnline: Bool) -> OriginalProblem? {
        switch whereabouts {
        case .nowhere:
            return nil
        case .file(.diskNotConnected):
            return .diskNotConnected
        case .file(.missing):
            return .gone
        case .file(.present):
            return .couldNotOpen
        case .photos(let access, let exists):
            switch access {
            case .notAllowed:
                return .noPhotosAccess
            case .limited where exists != true:
                // Outside the photos the person let Moments read.
                return .noPhotosAccess
            case .full where exists == false:
                return .gone
            case .full, .limited:
                // Photos has it: what didn't come is the download.
                return isOnline ? .couldNotOpen : .needsNetwork
            }
        }
    }
}

/// Where a photo's or video's original is, as far as this Mac can tell.
public enum OriginalWhereabouts: Equatable, Sendable {
    /// No original here or in Photos: a photo from the partner's Mac (only
    /// its preview) or made-up test data.
    case nowhere
    /// A file a bookmark points to.
    case file(FileState)
    /// A photo or video in the Photos library. `exists` is nil when Moments
    /// can't tell.
    case photos(access: PhotosAccess, exists: Bool?)

    public enum FileState: Equatable, Sendable {
        case diskNotConnected
        case missing
        /// There, but it didn't open.
        case present
    }

    public enum PhotosAccess: Equatable, Sendable {
        case full
        /// Only the photos the person picked.
        case limited
        /// Not allowed, or not asked yet.
        case notAllowed
    }
}
