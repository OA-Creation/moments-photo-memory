import Foundation
import MomentsCore
import Observation
import SwiftData
import SwiftUI
import UIKit

/// Read-only people projection for iPhone pages (Recent avatar strip,
/// Chapters / Moments / ChapterRead people filter sheets, and Settings partner
/// avatar), backed by synced `Person`, `FaceObservation`, `LocalDecision`
/// relations and `PersonAvatarFiles`. Pages read only plain entries from the
/// environment and never touch SwiftData directly.
@MainActor
@Observable
final class PhonePeople {
    struct Entry: Identifiable, Equatable, Hashable, Sendable {
        let id: String
        let name: String
        let photoCount: Int
        let relation: PersonRelation?
        let avatarFileURL: URL?

        var recentItem: RecentPersonItem {
            RecentPersonItem(
                id: id,
                name: name,
                photoCount: photoCount,
                avatarFileURL: avatarFileURL
            )
        }
    }

    /// Visible named people sorted by photo count descending, then name, then ID.
    private(set) var people: [Entry] = []
    /// Photo ID -> set of visible person IDs appearing in that photo.
    private(set) var personIDsByPhoto: [String: Set<String>] = [:]
    /// Bumped whenever `refresh()` reloads people or avatars.
    private(set) var revision = 0

    /// People mapped for `RecentPage`'s `.environment(\.recentPeople, ...)` slot.
    var recentPeople: [RecentPersonItem] {
        people.map(\.recentItem)
    }

    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private let avatars: PersonAvatarFiles?
    @ObservationIgnored private let authorNamesDefaults: UserDefaults?
    @ObservationIgnored private let avatarCache = NSCache<NSString, UIImage>()

    init(
        store: LibraryStore,
        context: ModelContext,
        avatars: PersonAvatarFiles? = PersonAvatarFiles.standard,
        authorNamesDefaults: UserDefaults? = .standard
    ) {
        self.store = store
        self.context = context
        self.avatars = avatars
        self.authorNamesDefaults = authorNamesDefaults
        avatarCache.countLimit = 128
    }

    /// Moves whenever synced people, faces, or decisions may have changed.
    var buildKey: Int {
        var hasher = Hasher()
        hasher.combine(store.serial)
        hasher.combine(store.photoFaceRevision)
        hasher.combine(store.keyFaceRevision)
        hasher.combine(store.relationRevision)
        hasher.combine(store.writtenTextRevision)
        return hasher.finalize()
    }

    /// Visible person IDs appearing in `photoID`.
    func personIDs(forPhoto photoID: String) -> Set<String> {
        personIDsByPhoto[photoID] ?? []
    }

    /// Decoded `UIImage` for `personID`'s synced avatar file, cached in memory.
    func avatarImage(for personID: String) -> UIImage? {
        guard let url = people.first(where: { $0.id == personID })?.avatarFileURL else {
            return nil
        }
        return Self.loadAvatarImage(from: url, cache: avatarCache)
    }

    /// SwiftUI `Image` for `personID`'s synced avatar file, if present on disk.
    func avatarSwiftUIImage(for personID: String) -> Image? {
        avatarImage(for: personID).map(Image.init(uiImage:))
    }

    /// SwiftUI `Image` for the person marked with relation `.kind(.partner)`, if
    /// they have a synced avatar on disk.
    func partnerAvatarImage() -> Image? {
        guard let partner = people.first(where: { $0.relation?.role == .partner }) else {
            return nil
        }
        return avatarSwiftUIImage(for: partner.id)
    }

    /// Reloads visible people, relations, per-photo face memberships, and
    /// on-disk avatar URLs from SwiftData and `PersonAvatarFiles`.
    func refresh() {
        let fetchedPeople: [Person] = (try? context.fetch(FetchDescriptor<Person>())) ?? []
        let relations: PersonRelations = (try? SyncModelCoding.relations(in: context)) ?? PeopleRelationStore.relations()

        let storeIndex: [String: Set<String>] = store.personIDsByPhoto()
        let rawByPhoto: [String: Set<String>]
        if !storeIndex.isEmpty {
            rawByPhoto = storeIndex
        } else {
            let faces: [FaceObservation] = (try? context.fetch(FetchDescriptor<FaceObservation>())) ?? []
            var fallback: [String: Set<String>] = [:]
            for face in faces {
                guard let personID = face.personID, !personID.isEmpty, !face.mediaID.isEmpty else { continue }
                fallback[face.mediaID, default: []].insert(personID)
            }
            rawByPhoto = fallback
        }

        var visibleIDs = Set<String>()
        var photoCounts: [String: Int] = [:]
        for person in fetchedPeople where !person.hidden {
            let trimmed: String = (person.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            visibleIDs.insert(person.id)
        }

        var filteredByPhoto: [String: Set<String>] = [:]
        for (mediaID, ids) in rawByPhoto {
            let kept = ids.intersection(visibleIDs)
            guard !kept.isEmpty else { continue }
            filteredByPhoto[mediaID] = kept
            for personID in kept {
                photoCounts[personID, default: 0] += 1
            }
        }

        let fileManager = FileManager.default
        let entries: [Entry] = fetchedPeople.compactMap { (person: Person) -> Entry? in
            guard visibleIDs.contains(person.id) else { return nil }
            let trimmed: String = (person.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let avatarURL: URL? = avatars.flatMap { files in
                let candidate = files.url(personID: person.id)
                return fileManager.fileExists(atPath: candidate.path) ? candidate : nil
            }
            return Entry(
                id: person.id,
                name: trimmed,
                photoCount: photoCounts[person.id] ?? 0,
                relation: relations.relation(of: person.id),
                avatarFileURL: avatarURL
            )
        }.sorted { (lhs: Entry, rhs: Entry) -> Bool in
            if lhs.photoCount != rhs.photoCount { return lhs.photoCount > rhs.photoCount }
            let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.id < rhs.id
        }

        if let authorNamesDefaults {
            AuthorNamesFollowPeople.apply(people: fetchedPeople, relations: relations, defaults: authorNamesDefaults)
        }

        avatarCache.removeAllObjects()
        people = entries
        personIDsByPhoto = filteredByPhoto
        revision &+= 1
    }

    private static func loadAvatarImage(from url: URL, cache: NSCache<NSString, UIImage>) -> UIImage? {
        let key = url.path as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        guard let cgImage = ImageDecoding.thumbnail(at: url, maxPixelSize: PersonAvatarFiles.maxPixelSize) else {
            return nil
        }
        let image = UIImage(cgImage: cgImage)
        cache.setObject(image, forKey: key)
        return image
    }
}
