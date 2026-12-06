import Foundation
import MomentsCore

extension Trip {
    /// How many of the trip's photos the app shows: screenshots imported
    /// before screenshots were skipped on import stay in the trip but are
    /// shown nowhere, so they are not counted.
    var shownItemCount: Int {
        items.reduce(into: 0) { (count: inout Int, item: MediaItem) in
            if !item.isScreenshot { count += 1 }
        }
    }

    /// The same photos, with the videos among them counted apart.
    var shownMedia: MediaCounts {
        var all = 0
        var videos = 0
        for item in items where !item.isScreenshot {
            all += 1
            if item.kind == .video { videos += 1 }
        }
        return MediaCounts(all: all, videos: videos)
    }
}
