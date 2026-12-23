// high-risk: privacy: says which photos other people have a copy of in Daily
import Foundation
import MomentsCore
import SwiftData

/// Which library photos this person has sent to Daily, for the line that says
/// "only you can see this". A post says which photo it came from only on the
/// device that sent it, and a post's row goes when its circle is left, while
/// others can keep what they saw. So this device remembers every own post it
/// has seen, withdrawn ones too, and one post it cannot trace to a photo
/// makes the whole answer "not known".
@MainActor
struct DailySentPhotos {
    /// Post ID to the photo it came from; empty when this device cannot tell.
    /// Kept on this device only.
    static let seenPostsKey = "moments.daily.seenOwnPosts"

    let defaults: UserDefaults

    /// The library photos with a copy in Daily, or nil when that is not known.
    func photoIDs(in context: ModelContext) -> Set<String>? {
        // Every own post, also a withdrawn one; the feed leaves those out.
        guard let posts = try? context.fetch(FetchDescriptor<DailyMoment>()) else { return nil }
        let before: [String: String] = defaults.dictionary(forKey: Self.seenPostsKey) as? [String: String] ?? [:]
        var seen: [String: String] = before
        for post in posts where DailyPromotionService.isOwnMoment(post) {
            let source: String = post.photosLocalIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !source.isEmpty || seen[post.id] == nil { seen[post.id] = source }
        }
        if seen != before { defaults.set(seen, forKey: Self.seenPostsKey) }

        let sources = Set(seen.values)
        guard !sources.contains("") else { return nil }
        var found: Set<String> = []
        for source in sources {
            guard let ids = Self.libraryPhotoIDs(from: source, in: context), !ids.isEmpty else { return nil }
            found.formUnion(ids)
        }
        return found
    }

    /// A photo sent from the library is named by its library ID, one sent
    /// from Recent by its ID in Apple Photos. The copy that keeping a post
    /// in a chapter made does not count: the photo itself can be in the
    /// library as well, unrecognized.
    private static func libraryPhotoIDs(from source: String, in context: ModelContext) -> [String]? {
        let byID = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == source })
        guard let direct = try? context.fetch(byID) else { return nil }
        if !direct.isEmpty { return direct.map(\.id) }
        let byPhotosID = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.photosLocalIdentifier == source })
        guard let matches = try? context.fetch(byPhotosID) else { return nil }
        return matches.filter { $0.dailySourceJSON == nil }.map(\.id)
    }
}
