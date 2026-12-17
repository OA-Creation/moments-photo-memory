import Foundation
import MomentsCore
import Observation
import SwiftData
import SwiftUI
import UIKit

/// Builds a `TranslationGlossary` from visible library people and configured
/// `AuthorNames` (`myName` / `partnerName`), excluding generic fallback labels
/// so personal names and nicknames stay protected during Apple offline and
/// Cloud AI translation.
enum PhoneTranslationGlossary {
    static func make(
        people: [PhonePeople.Entry],
        myName: String,
        partnerName: String
    ) -> TranslationGlossary {
        let personNames: [String] = people.map(\.name)
        let fallbacks: Set<String> = [
            "me", "partner",
            String(localized: "Me").trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            String(localized: "Partner").trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
        ]
        var nicknames: [String] = []
        for raw in [myName, partnerName] {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !fallbacks.contains(trimmed.lowercased()) {
                nicknames.append(trimmed)
            }
        }
        return TranslationGlossary(personNames: personNames, nicknames: nicknames)
    }
}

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

    /// Protected person names and configured nicknames for translation calls.
    func translationGlossary(myName: String, partnerName: String) -> TranslationGlossary {
        PhoneTranslationGlossary.make(people: people, myName: myName, partnerName: partnerName)
    }

    /// Optional sink for pushing visible `Person` names into
    /// `TranslationSyncBridge` (injected in tests; defaults to
    /// `TranslationSyncBridge.shared` outside test hosts).
    @ObservationIgnored var onProtectedGlossaryChanged: ((TranslationGlossary) -> Void)?

    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private let avatars: PersonAvatarFiles?
    @ObservationIgnored private let authorNamesDefaults: UserDefaults?
    @ObservationIgnored private let avatarCache = NSCache<NSString, UIImage>()
    @ObservationIgnored private var avatarFileStamps: [String: AvatarFileStamp] = [:]
    @ObservationIgnored private var avatarPrewarmTask: Task<Void, Never>?
    @ObservationIgnored private var builtKey: Int?

    private struct AvatarFileStamp: Equatable, Sendable {
        let path: String
        let modified: Date?
        let size: Int?
    }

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

    /// Moves whenever synced people, faces, relations, or initial hydration state
    /// may have changed. Uses `store.personRevision` instead of `writtenTextRevision`
    /// so synced `Person` edits refresh immediately while typing or auto-saving
    /// memories never invalidates people or avatar caches.
    var buildKey: Int {
        var hasher = Hasher()
        hasher.combine(store.serial)
        hasher.combine(store.isInitialLoadInProgress)
        hasher.combine(store.personRevision)
        hasher.combine(store.photoFaceRevision)
        hasher.combine(store.keyFaceRevision)
        hasher.combine(store.relationRevision)
        return hasher.finalize()
    }

    /// Runs `refresh()` only when `buildKey` has moved since the last refresh,
    /// avoiding duplicate cold-launch reloads between `PhoneSession.openOwn`
    /// and `PhoneRootView`'s `.task(id:)`.
    func refreshIfNeeded() {
        let key: Int = buildKey
        guard builtKey != key else { return }
        refresh()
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

    /// Pure selection of the person marked as `.me` (Product #4 top-left
    /// Settings avatar button).
    nonisolated static func selfEntry(in entries: [Entry]) -> Entry? {
        entries.first(where: { $0.relation?.role == .me })
    }

    /// Presentation choice for the top-left Settings toolbar button: the
    /// user's own synced face avatar when present, or the `person.crop.circle`
    /// fallback symbol otherwise.
    enum SettingsAvatarPresentation: Equatable, Sendable {
        case avatar(personID: String, url: URL)
        case fallbackSymbol(String)

        static let fallbackSymbolName = "person.crop.circle"
    }

    nonisolated static func settingsAvatarPresentation(in entries: [Entry]) -> SettingsAvatarPresentation {
        if let me = selfEntry(in: entries), let url = me.avatarFileURL {
            return .avatar(personID: me.id, url: url)
        }
        return .fallbackSymbol(SettingsAvatarPresentation.fallbackSymbolName)
    }

    /// SwiftUI `Image` for the person marked with relation `.kind(.me)`, if
    /// they have a synced avatar on disk.
    func selfAvatarImage() -> Image? {
        guard case .avatar(let personID, _) = Self.settingsAvatarPresentation(in: people) else {
            return nil
        }
        return avatarSwiftUIImage(for: personID)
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
        } else if store.isInitialLoadInProgress {
            // Never bypass LibraryStore's asynchronous hydration with a
            // main-thread whole-table FaceObservation fetch during cold launch.
            // `buildKey` includes `store.isInitialLoadInProgress`, so once
            // hydration completes `refreshIfNeeded()` reloads from `storeIndex`.
            rawByPhoto = [:]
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

        // Retain cached avatar UIImages whose backing file is unchanged;
        // evict only removed or modified files and prewarm missing ones off-main.
        var nextStamps: [String: AvatarFileStamp] = [:]
        var urlsToPrewarm: [URL] = []
        for entry in entries {
            guard let url = entry.avatarFileURL else { continue }
            let stamp = Self.fileStamp(for: url, fileManager: fileManager)
            nextStamps[entry.id] = stamp
            let key = url.path as NSString
            if avatarFileStamps[entry.id] != stamp {
                avatarCache.removeObject(forKey: key)
            }
            if avatarCache.object(forKey: key) == nil {
                urlsToPrewarm.append(url)
            }
        }
        for (oldID, oldStamp) in avatarFileStamps where nextStamps[oldID] == nil {
            avatarCache.removeObject(forKey: oldStamp.path as NSString)
        }
        avatarFileStamps = nextStamps

        people = entries
        personIDsByPhoto = filteredByPhoto
        builtKey = buildKey
        revision &+= 1
        let protectedGlossary = TranslationGlossary(personNames: entries.map(\.name))
        if let onProtectedGlossaryChanged {
            onProtectedGlossaryChanged(protectedGlossary)
        } else if !TranslationSearchFeeder.skipsSharedCacheInTests {
            TranslationSyncBridge.shared.updateProtectedGlossary(protectedGlossary)
        }
        prewarmAvatars(urlsToPrewarm)
    }

    private func prewarmAvatars(_ urls: [URL]) {
        avatarPrewarmTask?.cancel()
        guard !urls.isEmpty else {
            avatarPrewarmTask = nil
            return
        }
        let maxPixelSize: Int = PersonAvatarFiles.maxPixelSize
        avatarPrewarmTask = Task { @MainActor [weak self] in
            let decoded: [(path: String, image: UIImage)] = await Task.detached(priority: .utility) { () -> [(path: String, image: UIImage)] in
                var results: [(path: String, image: UIImage)] = []
                results.reserveCapacity(urls.count)
                for url in urls {
                    if Task.isCancelled { break }
                    guard let cgImage = ImageDecoding.thumbnail(at: url, maxPixelSize: maxPixelSize) else { continue }
                    results.append((url.path, UIImage(cgImage: cgImage)))
                }
                return results
            }.value
            guard let self, !Task.isCancelled, !decoded.isEmpty else { return }
            var addedNew = false
            for item in decoded {
                let key = item.path as NSString
                if self.avatarCache.object(forKey: key) == nil {
                    self.avatarCache.setObject(item.image, forKey: key)
                    addedNew = true
                }
            }
            if addedNew {
                self.revision &+= 1
            }
        }
    }

    private static func fileStamp(for url: URL, fileManager: FileManager) -> AvatarFileStamp {
        let attributes = try? fileManager.attributesOfItem(atPath: url.path)
        return AvatarFileStamp(
            path: url.path,
            modified: attributes?[.modificationDate] as? Date,
            size: attributes?[.size] as? Int
        )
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
