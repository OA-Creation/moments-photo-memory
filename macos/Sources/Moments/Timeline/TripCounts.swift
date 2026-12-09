import Foundation
import MomentsCore

extension Trip {
    /// How many of the trip's photos the app shows: screenshots imported
    /// before screenshots were skipped on import stay in the trip but are
    /// shown nowhere, and photos in Recently Deleted keep their trip but
    /// leave its card and page, so neither is counted.
    var shownItemCount: Int {
        items.reduce(into: 0) { (count: inout Int, item: MediaItem) in
            if Self.isShown(item) { count += 1 }
        }
    }

    /// The same photos, with the videos among them counted apart.
    var shownMedia: MediaCounts {
        var all = 0
        var videos = 0
        for item in items where Self.isShown(item) {
            all += 1
            if item.kind == .video { videos += 1 }
        }
        return MediaCounts(all: all, videos: videos)
    }

    /// Whether the chapter's card and page show `item`.
    static func isShown(_ item: MediaItem) -> Bool {
        !item.isScreenshot && item.deletedAt == nil
    }
}
