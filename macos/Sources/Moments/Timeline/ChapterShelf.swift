import CoreGraphics
import CryptoKit
import Foundation
import MomentsCore
import Observation
import SwiftData

/// One chapter as its card shows it, worked out from the built chapter
/// (`TimelineTrip`), so every page that lists chapters says the same.
struct ChapterCard: Identifiable, Equatable, Sendable {
    let id: String
    private(set) var name: String
    private(set) var realName: String
    var isAliased: Bool { name != realName }
    let startDate: Date?
    let endDate: Date?
    /// Its days on the calendar, as every page counts them: a day without
    /// photos inside the chapter counts too (`TimelineTrip.chapterDays`).
    let dayCount: Int
    /// Cities in the order they were first visited.
    let cityNames: [String]
    /// Photos and videos, counted apart, as every page counts them.
    let photoCount: Int
    let videoCount: Int
    /// Memories with words in them, by whose they are.
    let ownMemoryCount: Int
    let partnerMemoryCount: Int
    /// Up to three photos for the stacked prints, first one on top.
    private(set) var coverPhotoIDs: [String]
    /// Shown with the "Shared" mark.
    private(set) var isShared: Bool

    init(chapter: TimelineTrip, isShared: Bool, coverPhotoIDsOverride: [String]? = nil, realName: String? = nil) {
        id = chapter.id
        name = chapter.name
        self.realName = realName ?? chapter.name
        startDate = chapter.startDate
        endDate = chapter.endDate
        dayCount = chapter.chapterDays()?.count ?? 0
        cityNames = chapter.cityNames
        let media: MediaCounts = chapter.media
        photoCount = media.photos
        videoCount = media.videos
        let written: [TimelineMemorySnippet] = chapter.orderedItems.flatMap(\.memories).filter { (memory: TimelineMemorySnippet) -> Bool in
            !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        ownMemoryCount = written.filter(\.isOwn).count
        partnerMemoryCount = written.count - ownMemoryCount
        if let coverPhotoIDsOverride, !coverPhotoIDsOverride.isEmpty {
            coverPhotoIDs = Array(coverPhotoIDsOverride.prefix(3))
        } else {
            coverPhotoIDs = chapter.covers.map(\.id)
        }
        self.isShared = isShared
    }

    /// The same card with what can change while its photos stay: names, mark
    /// and covers (empty covers keep the card's own). Reads no photo, so the
    /// main thread can do it for every chapter, whatever the library's size.
    func showing(name: String, realName: String, isShared: Bool, coverPhotoIDs covers: [String] = []) -> ChapterCard {
        var card = self
        card.name = name
        card.realName = realName
        card.isShared = isShared
        if !covers.isEmpty { card.coverPhotoIDs = Array(covers.prefix(3)) }
        return card
    }
}

/// One visible photo slot in a chapter day after burst-stack grouping.
/// Standalone photos carry `count == 1`; collapsed bursts carry their
/// representative `photoID`, `stackID`, and all collapsed `memberIDs`.
struct ChapterDaySlot: Identifiable, Equatable, Sendable {
    let photoID: String
    let stackID: String?
    let memberIDs: [String]

    var id: String { stackID ?? photoID }
    var count: Int { memberIDs.count }
    var isCollapsedStack: Bool { stackID != nil && memberIDs.count > 1 }
}

/// Groups a day's ordered photo IDs into standalone tiles and collapsed burst
/// stacks while keeping any photo with an authored memory or favorite unpacked,
/// and respecting stacks the reader expanded inline.
enum ChapterBurstGrouping {
    static func group(
        orderedIDs: [String],
        stackIndex: PhotoStackIndex,
        unpackedPhotoIDs: Set<String>,
        expandedStackIDs: Set<String> = []
    ) -> [ChapterDaySlot] {
        guard !orderedIDs.isEmpty else { return [] }
        guard !stackIndex.isEmpty else {
            return orderedIDs.map { ChapterDaySlot(photoID: $0, stackID: nil, memberIDs: [$0]) }
        }

        // Collect packable (non-unpacked) members per stack in day order.
        var packableByStack: [String: [String]] = [:]
        for id in orderedIDs {
            guard !unpackedPhotoIDs.contains(id),
                  let stackID = stackIndex.stackIDByMember[id],
                  !expandedStackIDs.contains(stackID) else { continue }
            packableByStack[stackID, default: []].append(id)
        }

        var emittedStacks = Set<String>()
        var slots: [ChapterDaySlot] = []
        slots.reserveCapacity(orderedIDs.count)

        for id in orderedIDs {
            if unpackedPhotoIDs.contains(id) {
                slots.append(ChapterDaySlot(photoID: id, stackID: nil, memberIDs: [id]))
                continue
            }
            guard let stackID = stackIndex.stackIDByMember[id],
                  !expandedStackIDs.contains(stackID),
                  let packable = packableByStack[stackID],
                  packable.count > 1 else {
                slots.append(ChapterDaySlot(photoID: id, stackID: nil, memberIDs: [id]))
                continue
            }
            guard emittedStacks.insert(stackID).inserted else { continue }
            let coverID: String? = stackIndex.stacks[stackID]?.coverID
            let representative: String = coverID.flatMap { packable.contains($0) ? $0 : nil } ?? packable[0]
            slots.append(ChapterDaySlot(photoID: representative, stackID: stackID, memberIDs: packable))
        }
        return slots
    }

    /// Sensible natural aspect ratio for a trailing single photo in a 2-column
    /// chapter day grid: avoids awkward half-empty holes while capping extreme
    /// panoramas and tall portraits.
    static func clampedSingleAspectRatio(width: Double?, height: Double?) -> Double {
        guard let width, let height, width > 0, height > 0, width.isFinite, height.isFinite else {
            return 4.0 / 3.0
        }
        let ratio = width / height
        return min(1.65, max(0.85, ratio))
    }
}

/// Plain-value searchable document for one chapter on the iPhone Chapters tab.
struct ChapterSearchDocument: Sendable {
    let chapterID: String
    let title: String
    var alternateTitles: [String] = []
    let placeNames: [String]
    let peopleNames: [String]
    let relationExactWords: [String]
    let memoryTexts: [String]
    let dayKeys: [String]
    let startDate: Date?
    let endDate: Date?
    var translatedTermsBySourceHash: [String: [String]] = [:]

    func matches(query: String, calendar: Calendar = .autoupdatingCurrent, now: Date = .now) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }

        let parsed = NaturalSearchQueryParser.parse(
            trimmed,
            referenceDay: NaturalSearchQueryParser.CalendarDay.today(calendar: calendar, now: now)
        )

        // Check structured date filters (e.g. "2026", "Nov 2026", "last winter", "11月").
        let packedDays: [Int32] = {
            var days = dayKeys.map { SearchDateFilter.pack(dayKey: $0) }.filter { $0 > 0 }
            if days.isEmpty {
                for date in [startDate, endDate].compactMap({ $0 }) {
                    let comps = calendar.dateComponents([.year, .month, .day], from: date)
                    if let y = comps.year, let m = comps.month, let d = comps.day {
                        days.append(Int32(y * 10_000 + m * 100 + d))
                    }
                }
            }
            return days
        }()

        var foldedStrings: [String] = []
        var exactTokens = Set<String>()

        func appendStructured(_ raw: String) {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return }
            foldedStrings.append(SearchFolding.fold(clean))
            if let expansion = SearchPinyin.expand(clean) {
                foldedStrings.append(expansion.full)
                if let initials = expansion.initials {
                    exactTokens.insert(initials)
                }
            }
        }

        appendStructured(title)
        for alt in alternateTitles { appendStructured(alt) }
        for place in placeNames { appendStructured(place) }
        for person in peopleNames { appendStructured(person) }
        for word in relationExactWords {
            let folded = SearchFolding.fold(word)
            if !folded.isEmpty { exactTokens.insert(folded) }
        }
        for memory in memoryTexts {
            let clean = memory.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { foldedStrings.append(SearchFolding.fold(clean)) }
        }
        if !translatedTermsBySourceHash.isEmpty {
            var sourceTexts: [String] = memoryTexts
            if !title.isEmpty { sourceTexts.append(title) }
            for alt in alternateTitles where !alt.isEmpty { sourceTexts.append(alt) }
            for translated in TranslationSearchFeeder.translatedTerms(for: sourceTexts, in: translatedTermsBySourceHash) {
                let clean = translated.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { foldedStrings.append(SearchFolding.fold(clean)) }
            }
        }
        for key in dayKeys {
            foldedStrings.append(key)
        }
        if let start = startDate {
            foldedStrings.append(String(calendar.component(.year, from: start)))
        }
        if let end = endDate {
            foldedStrings.append(String(calendar.component(.year, from: end)))
        }

        func tokenMatches(_ token: String) -> Bool {
            if exactTokens.contains(token) { return true }
            return foldedStrings.contains { $0.contains(token) }
        }

        for dateFilter in parsed.dateFilters {
            let matchesDate = packedDays.contains { dateFilter.matches(packedDay: $0) }
            if !matchesDate {
                if let fallback = dateFilter.fallbackText, tokenMatches(SearchFolding.fold(fallback)) {
                    continue
                }
                return false
            }
        }

        for term in parsed.terms {
            let matchedTerm = term.alternatives.contains { alternative in
                !alternative.isEmpty && alternative.allSatisfy(tokenMatches)
            }
            if !matchedTerm { return false }
        }

        // If the query had only stopwords/facets (no terms/dateFilters), fall back to folded word match.
        if parsed.terms.isEmpty && parsed.dateFilters.isEmpty {
            let words = SearchFolding.words(of: trimmed)
            return words.allSatisfy(tokenMatches)
        }
        return true
    }
}

/// Synced metadata for a Chapter Film available for on-demand playback on iPhone.
/// Stored in `LocalDecision` under `"moments.film.available.<chapterID>"`.
struct ChapterFilmMetadata: Codable, Equatable, Sendable {
    var url: String?
    var versionID: String?
    var style: String?
    var modelLabel: String?
    var seconds: Double?
    var sha256: String?
    /// Base64-encoded 256-bit symmetric key when the remote `.mp4` payload is AES-GCM encrypted.
    var encryptionKeyBase64: String?

    init(
        url: String? = nil,
        versionID: String? = nil,
        style: String? = nil,
        modelLabel: String? = nil,
        seconds: Double? = nil,
        sha256: String? = nil,
        encryptionKeyBase64: String? = nil
    ) {
        self.url = url
        self.versionID = versionID
        self.style = style
        self.modelLabel = modelLabel
        self.seconds = seconds
        self.sha256 = sha256
        self.encryptionKeyBase64 = encryptionKeyBase64
    }

    static func decisionKey(forChapter chapterID: String) -> String {
        "moments.film.available.\(chapterID)"
    }

    static func decode(from stored: String?) -> ChapterFilmMetadata? {
        guard let raw = stored?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if raw.hasPrefix("{"), let data = raw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(ChapterFilmMetadata.self, from: data) {
            return decoded
        }
        if raw.hasPrefix("https://") || raw.hasPrefix("file://") {
            return ChapterFilmMetadata(url: raw)
        }
        return nil
    }
}

/// Availability of a Chapter Film for one chapter.
enum ChapterFilmAvailability: Equatable, Sendable {
    case local(URL)
    case remote(ChapterFilmMetadata)
}

/// Bounded on-demand disk cache (`Caches/ChapterFilms/`, excluded from backup)
/// for iPhone Chapter Film playback. Never auto-downloads films in the
/// background; fetches only when the user explicitly taps Play.
struct ChapterFilmCache: Sendable {
    let directory: URL
    let maxBytes: Int64
    let maxFiles: Int

    enum CacheError: Error, Equatable {
        case invalidURL
        case insecureURL
        case badResponse
        case invalidEncryptionKey
        case decryptionFailed
        case checksumMismatch
    }

    static let defaultMaxBytes: Int64 = 250 * 1024 * 1024
    static let defaultMaxFiles: Int = 5

    static func `default`() -> ChapterFilmCache {
        #if DEBUG
        if TestDataIsolationGuard.isTestProcess {
            return ChapterFilmCache(
                directory: TestDataIsolationGuard.testTempURL("MomentsTestChapterFilms"),
                maxBytes: defaultMaxBytes,
                maxFiles: defaultMaxFiles
            )
        }
        #endif
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return ChapterFilmCache(
            directory: caches.appending(path: "ChapterFilms", directoryHint: .isDirectory),
            maxBytes: defaultMaxBytes,
            maxFiles: defaultMaxFiles
        )
    }

    init(directory: URL, maxBytes: Int64 = defaultMaxBytes, maxFiles: Int = defaultMaxFiles) {
        self.directory = directory
        self.maxBytes = maxBytes
        self.maxFiles = maxFiles
    }

    func cachedFileURL(forChapter chapterID: String) -> URL? {
        let url = fileURL(forChapter: chapterID)
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber,
              size.int64Value > 0 else { return nil }
        return url
    }

    func fileURL(forChapter chapterID: String) -> URL {
        let safe = chapterID.map { ($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")) ? $0 : "_" }
        return directory.appending(path: "\(String(safe)).mp4", directoryHint: .notDirectory)
    }

    /// Ensures the cache directory exists and is excluded from iCloud/iTunes backups.
    func prepareDirectory() throws {
        TestDataIsolationGuard.assertSafeFileURL(directory, purpose: "ChapterFilmCache")
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var target = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
    }

    /// Fetches (and decrypts, if `encryptionKeyBase64` is supplied) the film
    /// on demand into the bounded cache, returning the local `.mp4` URL.
    func fetch(
        chapterID: String,
        availability: ChapterFilmAvailability,
        transport: @escaping @Sendable (URL) async throws -> (Data, URLResponse) = { url in
            try await URLSession.shared.data(from: url)
        }
    ) async throws -> URL {
        switch availability {
        case .local(let url):
            touch(url)
            return url
        case .remote(let meta):
            if let existing = cachedFileURL(forChapter: chapterID) {
                touch(existing)
                return existing
            }
            guard let rawURL = meta.url, let url = URL(string: rawURL) else {
                throw CacheError.invalidURL
            }
            if url.isFileURL {
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw CacheError.badResponse
                }
                return url
            }
            guard url.scheme?.lowercased() == "https" else {
                throw CacheError.insecureURL
            }
            let (rawData, response) = try await transport(url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw CacheError.badResponse
            }
            let plaintext: Data
            if let keyBase64 = meta.encryptionKeyBase64, !keyBase64.isEmpty {
                guard let keyData = Data(base64Encoded: keyBase64), keyData.count == 32 else {
                    throw CacheError.invalidEncryptionKey
                }
                do {
                    let sealed = try AES.GCM.SealedBox(combined: rawData)
                    plaintext = try AES.GCM.open(sealed, using: SymmetricKey(data: keyData))
                } catch {
                    throw CacheError.decryptionFailed
                }
            } else {
                plaintext = rawData
            }
            if let expectedHash = meta.sha256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !expectedHash.isEmpty {
                let actual = SHA256.hash(data: plaintext).map { String(format: "%02x", $0) }.joined()
                guard actual == expectedHash else {
                    throw CacheError.checksumMismatch
                }
            }
            try store(plaintext, forChapter: chapterID)
            return fileURL(forChapter: chapterID)
        }
    }

    func store(_ data: Data, forChapter chapterID: String) throws {
        try prepareDirectory()
        let destination = fileURL(forChapter: chapterID)
        let staging = directory.appending(path: ".\(UUID().uuidString).tmp", directoryHint: .notDirectory)
        try data.write(to: staging, options: .atomic)
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: staging, to: destination)
        var fileTarget = destination
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? fileTarget.setResourceValues(values)
        pruneIfNeeded(keeping: destination)
    }

    func pruneIfNeeded(keeping protectedURL: URL? = nil) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        struct Entry {
            let url: URL
            let size: Int64
            let modified: Date
        }

        var entries: [Entry] = urls.compactMap { url in
            guard url.pathExtension.lowercased() == "mp4",
                  let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
            return Entry(
                url: url,
                size: Int64(values.fileSize ?? 0),
                modified: values.contentModificationDate ?? .distantPast
            )
        }
        // Oldest first so LRU entries are evicted first.
        entries.sort { $0.modified < $1.modified }
        var totalBytes = entries.reduce(Int64(0)) { $0 + $1.size }
        var remainingCount = entries.count

        for entry in entries {
            guard totalBytes > maxBytes || remainingCount > maxFiles else { break }
            if let protectedURL, entry.url.standardizedFileURL == protectedURL.standardizedFileURL {
                continue
            }
            if (try? fm.removeItem(at: entry.url)) != nil {
                totalBytes -= entry.size
                remainingCount -= 1
            }
        }
    }

    private func touch(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }
}

/// The chapters a page lists, newest first, built from the same shared
/// pieces as the Mac's Chapters page: the photos and their memories from the
/// photo replica's records (`ChaptersPhotoSource`), the chapters from its
/// table of trips, grouped by `TimelineBuilder` off the main thread. A page
/// reads `cards` and `chapter(id:)` and never the store.
///
/// The iPhone shows it in stage 1, where its library holds only shared
/// chapters, all of them trips. It needs the photo replica, which is on by
/// default there; while the replica cannot answer, the last build stays.
@MainActor
@Observable
final class ChapterShelf {
    /// Every chapter with photos, newest first.
    private(set) var cards: [ChapterCard] = []
    /// False until the first build is in.
    private(set) var isBuilt = false
    /// Incremented on every completed shelf rebuild so views calling
    /// `chapter(id:)` or `photo(id:)` stay reactive even while `chapters` and
    /// `photos` remain `@ObservationIgnored`.
    private(set) var revision = 0
    /// Incremented when cover choices, cover focus, or film metadata change.
    private(set) var decisionRevision = 0
    /// Incremented when a day or chapter `CollectionMemory` is saved locally.
    private(set) var collectionMemoriesRevision = 0

    /// Whether the library may hold chapters: true until the first build
    /// says otherwise, so a page never flashes its empty state at launch.
    var mayHoldChapters: Bool { !isBuilt || !cards.isEmpty }

    /// Which chapters carry the "Shared" mark; nil marks every chapter
    /// (the iPhone's library holds shared chapters only).
    var sharedChapterIDs: Set<String>? {
        didSet { if oldValue != sharedChapterIDs { reapplyPrivateChapterNames() } }
    }

    /// Partner-only private chapter alias bridge backed by `SharingController` (PS-6a).
    struct PrivateChapterNameBridge {
        var canSetAlias: @MainActor (String) -> Bool
        var ledger: @MainActor () -> PrivateChapterNameLedger
        var setAlias: @MainActor (String?, String, String?) -> Bool

        static func live(_ sharing: SharingController) -> PrivateChapterNameBridge {
            PrivateChapterNameBridge(
                canSetAlias: { [weak sharing] in sharing?.canSetPrivateChapterName(for: $0) ?? false },
                ledger: { [weak sharing] in sharing?.privateChapterNameLedger() ?? PrivateChapterNameLedger() },
                setAlias: { [weak sharing] in sharing?.setPrivateChapterName($0, for: $1, realName: $2) ?? false }
            )
        }
    }
    /// Set by the iPhone session and tests; nil falls back to `SharingController.current` (the Mac).
    @ObservationIgnored var privateChapterNames: PrivateChapterNameBridge?
    private var aliasBridge: PrivateChapterNameBridge? {
        if let privateChapterNames { return privateChapterNames }
        return SharingController.current.map(PrivateChapterNameBridge.live)
    }

    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private let decisions: any DecisionStore
    @ObservationIgnored private let filmCache: ChapterFilmCache
    @ObservationIgnored private let filmFolder: FilmFolder?
    @ObservationIgnored private var rawChapters: [String: TimelineTrip] = [:]
    @ObservationIgnored private var chapters: [String: TimelineTrip] = [:]
    /// Each photo on the shelf, with the chapter it is in.
    @ObservationIgnored private var photos: [String: (chapterID: String, photo: TimelineItemSnapshot)] = [:]
    /// Natural `width / height` ratio per photo ID, read off-main from `PhotoRecord`.
    @ObservationIgnored private var aspectRatios: [String: Double] = [:]
    /// Face-safe `CoverFocus` derived from `FaceRecord` boxes off-main.
    @ObservationIgnored private var faceFocusByPhoto: [String: CoverFocus] = [:]
    /// Lazily computed Vision focus per photo when no stored or face focus exists.
    @ObservationIgnored private var computedFocusByPhoto: [String: CoverFocus] = [:]
    /// In-flight Vision focus tasks keyed by photo ID to deduplicate concurrent requests.
    @ObservationIgnored private var inFlightFocus: [String: Task<CoverFocus, Never>] = [:]
    /// Cached `TripCoverChoice` dictionary keyed by raw stored string.
    @ObservationIgnored private var cachedManualCovers: (raw: String, choices: [String: String])?
    /// Cached `NearestPlaceIndex` reused across rebuilds when places did not move.
    @ObservationIgnored private var cachedPlaceIndex: (serial: Int, placeRevision: Int, index: NearestPlaceIndex)?
    /// Structural store revisions at the last completed full build.
    @ObservationIgnored private var lastBuiltStructureKey: ShelfStructureKey?
    /// Whether the last completed build read a current `ReplicaSnapshot`.
    @ObservationIgnored private var lastBuiltWasCurrent = false
    /// Counts full timeline builds completed (used by unit tests to verify
    /// lightweight paths skip redundant full rebuilds).
    @ObservationIgnored private(set) var fullBuildCount = 0
    /// Burst stack index computed off-main from `PhotoRecord`s during shelf build.
    @ObservationIgnored private var stackIndex: PhotoStackIndex = .empty
    /// Cross-partner duplicate resolution across chapters on the shelf.
    @ObservationIgnored private var duplicateResolution: CrossPartnerDuplicateResolution = .empty
    /// Maps each memory ID to its true owning `MediaItem.id` (for folded edit routing).
    @ObservationIgnored private var memoryOwnerByID: [String: String] = [:]
    /// Primary photo IDs whose folded group (primary or counterpart) is favorited.
    @ObservationIgnored private var mergedFavoriteIDs: Set<String> = []
    /// Offline trilingual place & country names per chapter ID for search.
    @ObservationIgnored private var offlinePlacesByChapterID: [String: [String]] = [:]
    @ObservationIgnored private var decisionObserver: NSObjectProtocol?
    @ObservationIgnored private var builtKey: Int?
    /// Counts the builds begun, so one that ends after a newer one began
    /// never overwrites it.
    @ObservationIgnored private var buildsBegun = 0
    @ObservationIgnored private let calendar: Calendar

    init(
        store: LibraryStore,
        calendar: Calendar = .autoupdatingCurrent,
        decisions: any DecisionStore = TripAssignmentLocks.store,
        filmCache: ChapterFilmCache = .default(),
        filmFolder: FilmFolder? = nil
    ) {
        self.store = store
        self.calendar = calendar
        self.decisions = decisions
        self.filmCache = filmCache
        self.filmFolder = filmFolder
        decisionObserver = NotificationCenter.default.addObserver(
            forName: .libraryDecisionChanged,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let key = notification.object as? String
            Task { @MainActor [weak self] in
                guard let self else { return }
                if key == nil
                    || key == TripCoverChoice.defaultsKey
                    || key == TripCoverFocusChoice.defaultsKey
                    || key == ChapterCoverStore.key
                    || key == CrossDeviceSyncKeys.privateChapterNamesKey
                    || (key?.hasPrefix("moments.film.available.") == true) {
                    self.reloadDecisionViews()
                }
            }
        }
    }

    deinit {
        if let decisionObserver {
            NotificationCenter.default.removeObserver(decisionObserver)
        }
    }

    /// Moves whenever a build could come out different: a save to the
    /// photos, places, chapters or memories, or the replica reading them.
    /// A driver runs `refresh()` each time it moves.
    var buildKey: Int {
        var hasher = Hasher()
        hasher.combine(store.serial)
        hasher.combine(store.photoPlaceRevision)
        hasher.combine(store.chapterSourcesRevision)
        hasher.combine(store.photoFaceRevision)
        hasher.combine(store.photoReplica.isReady)
        hasher.combine(store.photoReplica.generation)
        return hasher.finalize()
    }

    /// One built chapter, for the page that opens it.
    func chapter(id: String) -> TimelineTrip? {
        _ = revision
        return chapters[id]
    }

    /// The chapter a photo is in, if any (resolving folded counterparts).
    func chapterID(containingPhoto photoID: String) -> String? {
        _ = revision
        if let direct = photos[photoID]?.chapterID { return direct }
        return photos[duplicateResolution.primaryID(for: photoID)]?.chapterID
    }

    /// One photo on the shelf, with its merged memories, for the page that opens it.
    func photo(id: String) -> TimelineItemSnapshot? {
        _ = revision
        if let direct = photos[id]?.photo { return direct }
        return photos[duplicateResolution.primaryID(for: id)]?.photo
    }

    /// Canonical display photo ID when `photoID` was folded as a cross-partner
    /// duplicate counterpart; otherwise returns `photoID` unchanged.
    func primaryPhotoID(for photoID: String) -> String {
        _ = revision
        return duplicateResolution.primaryID(for: photoID)
    }

    /// Folded partner counterpart `MediaItem.id`s merged into `photoID`.
    func counterpartIDs(for photoID: String) -> [String] {
        _ = revision
        return duplicateResolution.counterpartIDs(for: photoID)
    }

    /// Every `MediaItem.id` in the folded group containing `photoID` (primary first).
    func foldedPhotoIDs(for photoID: String) -> [String] {
        _ = revision
        return duplicateResolution.allIDs(for: photoID)
    }

    /// True when `photoID` or any folded cross-partner duplicate counterpart is favorited.
    func isMergedFavorite(photoID: String) -> Bool {
        _ = revision
        let primary = duplicateResolution.primaryID(for: photoID)
        return mergedFavoriteIDs.contains(primary)
    }

    /// Target `MediaItem.id` for writing or editing this person's own memory:
    /// edits an existing own memory on its true `MediaItem` (even if that sits on
    /// a counterpart), and routes brand-new own memories to the primary item.
    func ownWritingTargetPhotoID(for photoID: String) -> String {
        _ = revision
        let primary = duplicateResolution.primaryID(for: photoID)
        let snippets = photos[primary]?.photo.memories ?? []
        let ownSnippets = snippets.filter {
            $0.isOwn && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if ownSnippets.contains(where: { (memoryOwnerByID[$0.memoryID] ?? primary) == primary }) {
            return primary
        }
        if let counterpartOwn = ownSnippets.first, let ownerItemID = memoryOwnerByID[counterpartOwn.memoryID] {
            return ownerItemID
        }
        return primary
    }

    /// The photo a memory is written on, from the replica's records (mapped to
    /// its folded primary when part of a cross-partner duplicate pair); nil
    /// while they cannot answer or when the memory is not here.
    func photoID(ofMemory memoryID: String) -> String? {
        _ = revision
        guard let snapshot: ReplicaSnapshot = store.photoReplica.photosSnapshot() else { return nil }
        guard let rawPhotoID = snapshot.tables.memoryByRow.values.first(where: { (memory: MemoryRecord) -> Bool in
            memory.id == memoryID
        })?.photoID else { return nil }
        return duplicateResolution.primaryID(for: rawPhotoID)
    }

    // MARK: Cover resolution, framing focus, aspect ratios & burst stacks

    /// The front cover photo ID for `chapterID` respecting manual
    /// `TripCoverChoice` > Vision `ChapterCoverBook` > default `chapter.cover`.
    func resolvedCoverPhotoID(for chapterID: String) -> String? {
        _ = revision
        _ = decisionRevision
        if let card = cards.first(where: { $0.id == chapterID }), let first = card.coverPhotoIDs.first {
            return first
        }
        return chapters[chapterID]?.cover?.id
    }

    /// True when the user explicitly chose a manual cover for `chapterID`.
    func hasManualCover(for chapterID: String) -> Bool {
        _ = decisionRevision
        let chosen = decodedManualCovers()
        guard let hand = chosen[chapterID], !hand.isEmpty else { return false }
        if let chapter = chapters[chapterID] {
            return chapter.containsItem(id: hand) || chapter.containsItem(id: duplicateResolution.primaryID(for: hand))
        }
        return true
    }

    private func decodedManualCovers() -> [String: String] {
        let raw: String = decisions.string(forKey: TripCoverChoice.defaultsKey) ?? ""
        if let cachedManualCovers, cachedManualCovers.raw == raw {
            return cachedManualCovers.choices
        }
        let decoded: [String: String] = TripCoverChoice.decode(raw)
        cachedManualCovers = (raw, decoded)
        return decoded
    }

    /// Best framing focus for a chapter's cover photo:
    /// manual `TripCoverFocusChoice` > `ChapterCoverBook.focus` > face box > computed saliency.
    func coverFocus(for chapterID: String, photoID: String) -> CoverFocus? {
        _ = revision
        _ = decisionRevision
        if let manual = TripCoverFocusChoice.focus(for: chapterID, itemID: photoID, defaults: decisions) {
            return manual
        }
        return photoFocus(for: photoID)
    }

    /// Best framing focus for any photo tile (portrait face protection):
    /// `ChapterCoverBook.focus` > `FaceRecord` union box > lazily computed Vision focus.
    func photoFocus(for photoID: String) -> CoverFocus? {
        _ = revision
        _ = decisionRevision
        let book = ChapterCoverStore.book(defaults: decisions)
        if let stored = book.focus[photoID] {
            return stored
        }
        if let face = faceFocusByPhoto[photoID] {
            return face
        }
        return computedFocusByPhoto[photoID]
    }

    /// Computes face/saliency focus on `VisionLane` (never on Swift's
    /// cooperative pool) once for `photoID` when no focus is stored yet,
    /// deduplicating concurrent requests and caching the result in memory.
    func ensureFocus(for photoID: String, image: CGImage) async -> CoverFocus? {
        if let existing = photoFocus(for: photoID) {
            return existing
        }
        if let inFlight = inFlightFocus[photoID] {
            return await inFlight.value
        }
        let task = Task<CoverFocus, Never> { @MainActor [weak self] in
            let computed: CoverFocus? = await VisionLane.run {
                ChapterCoverLooks.focus(of: image)
            }
            let resolved = computed ?? CoverFocus(x: 0.5, y: 0.5)
            if let self {
                self.computedFocusByPhoto[photoID] = resolved
                self.inFlightFocus.removeValue(forKey: photoID)
                self.decisionRevision &+= 1
            }
            return resolved
        }
        inFlightFocus[photoID] = task
        return await task.value
    }

    /// Natural aspect ratio (`width / height`) for `photoID`, if known.
    func aspectRatio(for photoID: String) -> Double? {
        _ = revision
        return aspectRatios[photoID]
    }

    /// O(1) CoW snapshots for off-main consumers (e.g. Recap builder) so they never scan items on `@MainActor`.
    var aspectRatiosSnapshot: [String: Double] { _ = revision; return aspectRatios }
    var duplicateResolutionSnapshot: CrossPartnerDuplicateResolution { _ = revision; return duplicateResolution }

    /// Collapsed burst-stack slots for one chapter day (with cross-partner
    /// duplicate counterparts folded silently with zero stack count badge).
    func daySlots(
        orderedPhotoIDs: [String],
        unpackedPhotoIDs: Set<String>,
        expandedStackIDs: Set<String> = []
    ) -> [ChapterDaySlot] {
        _ = revision
        let dedupedIDs: [String] = duplicateResolution.isEmpty
            ? orderedPhotoIDs
            : duplicateResolution.foldOrderedIDs(orderedPhotoIDs)
        return ChapterBurstGrouping.group(
            orderedIDs: dedupedIDs,
            stackIndex: stackIndex,
            unpackedPhotoIDs: unpackedPhotoIDs,
            expandedStackIDs: expandedStackIDs
        )
    }

    /// Offline trilingual country and nearby town names for `chapterID`.
    func offlinePlaceNames(forChapter chapterID: String) -> [String] {
        _ = revision
        return offlinePlacesByChapterID[chapterID] ?? []
    }

    // MARK: Light Chapter Management (Rename + Set Cover) & CollectionMemory

    func canSetPrivateChapterName(for chapterID: String) -> Bool {
        _ = decisionRevision
        return aliasBridge?.canSetAlias(chapterID) ?? false
    }

    /// True on the partner's device for a chapter she received, also while the
    /// share's trip list has not synced yet (cold launch, offline): only the owner
    /// changes its real name and cover (Q3). Fails closed when the trip is missing.
    func isReceivedByPartner(_ chapterID: String) -> Bool {
        _ = decisionRevision
        guard let bridge = aliasBridge else { return false }
        if bridge.canSetAlias(chapterID) { return true }
        guard let context = liveModelContext(preferringChapterID: chapterID) else { return true }
        let targetID = chapterID
        var descriptor = FetchDescriptor<Trip>(predicate: #Predicate<Trip> { $0.id == targetID })
        descriptor.fetchLimit = 1
        guard let trip = try? context.fetch(descriptor).first else { return true }
        return TripRegrouping.isPartnerReceivedChapter(trip, context: context)
    }

    func canEditRealChapterMetadata(for chapterID: String) -> Bool {
        !isReceivedByPartner(chapterID)
    }

    func realChapterName(for chapterID: String) -> String? {
        _ = revision
        return rawChapters[chapterID]?.name ?? chapters[chapterID]?.name
    }

    func displayTitle(for chapterID: String, realName: String) -> String {
        _ = decisionRevision
        guard let bridge = aliasBridge, bridge.canSetAlias(chapterID) else { return realName }
        return ChapterDisplayTitleResolver.displayTitle(
            for: ChapterTitleTarget(tripID: chapterID, realTitle: realName),
            viewer: .partner(bridge.ledger())
        )
    }

    @discardableResult
    func setPrivateChapterName(_ rawAlias: String?, forChapter chapterID: String) -> Bool {
        guard let bridge = aliasBridge, bridge.canSetAlias(chapterID) else { return false }
        let changed = bridge.setAlias(rawAlias, chapterID, realChapterName(for: chapterID))
        if changed { reapplyPrivateChapterNames() }
        return changed
    }

    func reapplyPrivateChapterNames() {
        let titleChanged = projectAllChapters()
        showCards(cards.map { card in
            guard let chapter = chapters[card.id] else { return card }
            return card.showing(
                name: chapter.name,
                realName: rawChapters[card.id]?.name ?? card.realName,
                isShared: sharedChapterIDs?.contains(card.id) ?? true
            )
        })
        decisionRevision &+= 1
        if titleChanged { revision &+= 1 }
    }

    /// Cards that came out the same are not published again: this runs before
    /// every build, and the pages would draw the old cards once more for nothing.
    private func showCards(_ new: [ChapterCard]) {
        if new != cards { cards = new }
    }

    /// Re-projects every chapter's title; true when any title changed.
    private func projectAllChapters() -> Bool {
        let ledger = aliasBridge?.ledger() ?? PrivateChapterNameLedger()
        var titleChanged = false
        for (id, raw) in rawChapters {
            let projected = projectChapter(raw, ledger: ledger)
            if chapters[id]?.name != projected.name { titleChanged = true }
            chapters[id] = projected
        }
        return titleChanged
    }

    private func projectChapter(_ raw: TimelineTrip, ledger: PrivateChapterNameLedger) -> TimelineTrip {
        guard let bridge = aliasBridge, bridge.canSetAlias(raw.id) else { return raw }
        let display = ChapterDisplayTitleResolver.displayTitle(
            for: ChapterTitleTarget(tripID: raw.id, realTitle: raw.name),
            viewer: .partner(ledger)
        )
        return display == raw.name ? raw : raw.named(display)
    }

    /// Renames `chapterID` using the same `Trip.overrideName` semantics as Mac
    /// (`TripRenaming`), saves via `saveOrReport()`, and notifies iPhone sync.
    @discardableResult
    func renameChapter(id chapterID: String, to newName: String, now: Date = .now) -> Bool {
        guard let context = liveModelContext(preferringChapterID: chapterID) else { return false }
        let targetID = chapterID
        var descriptor = FetchDescriptor<Trip>(predicate: #Predicate<Trip> { $0.id == targetID })
        descriptor.fetchLimit = 1
        guard let trip = try? context.fetch(descriptor).first else { return false }
        if let bridge = aliasBridge, bridge.canSetAlias(chapterID) {
            let changed = bridge.setAlias(newName, chapterID, trip.effectiveName)
            if changed { reapplyPrivateChapterNames() }
            return changed
        }
        if TripRegrouping.isPartnerReceivedChapter(trip, sharing: SharingController.current, context: context) {
            return false
        }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextOverride: String? = (trimmed.isEmpty || trimmed == trip.name) ? nil : trimmed
        if trip.overrideName == nextOverride {
            return true
        }
        trip.overrideName = nextOverride
        trip.updatedAt = now
        trip.updatedBy = MomentsAccount.localID
        guard context.saveOrReport() else { return false }
        SharingController.current?.notePhoneSave(saved: [SyncRecordKey(.trip, trip.id)], deleted: [])

        // Immediately reflect the new title in memory so the UI does not wait
        // for the asynchronous replica pass.
        if let existing = rawChapters[chapterID] ?? chapters[chapterID] {
            let renamed = existing.named(trip.effectiveName)
            rawChapters[chapterID] = renamed
            chapters[chapterID] = renamed
            cards = cards.map { card in
                card.id == chapterID
                    ? card.showing(name: renamed.name, realName: renamed.name, isShared: card.isShared)
                    : card
            }
            revision &+= 1
        }
        return true
    }

    /// Sets a manual chapter cover photo (`TripCoverChoice`), or clears it
    /// (`photoID == nil`) along with any manual framing override
    /// (`TripCoverFocusChoice`) to restore automatic cover selection.
    func setChapterCover(_ photoID: String?, forChapter chapterID: String) {
        guard canEditRealChapterMetadata(for: chapterID) else { return }
        var choices = TripCoverChoice.decode(decisions.string(forKey: TripCoverChoice.defaultsKey) ?? "")
        if let photoID, !photoID.isEmpty {
            choices[chapterID] = photoID
        } else {
            choices.removeValue(forKey: chapterID)
            TripCoverFocusChoice.clearChapter(chapterID, defaults: decisions)
        }
        decisions.set(TripCoverChoice.encode(choices), forKey: TripCoverChoice.defaultsKey)
        reloadDecisionViews()
    }

    /// Creates, updates, or deletes the local user's `CollectionMemory` for a
    /// whole day (`.day`, `yyyy-MM-dd`) or whole chapter (`.trip`, `chapterID`).
    /// `edited` is what the editor was opened on: that text changes, not
    /// another of theirs, which may be shared when this one is not. New words
    /// about a day are for whoever may see `chapterID`, whose page they were
    /// typed in.
    @discardableResult
    func saveCollectionMemory(
        scope: NoteMemoryScope,
        scopeKey: String,
        text: String,
        edited: EditedCollectionMemory? = nil,
        chapterID: String? = nil,
        now: Date = .now
    ) -> Bool {
        let key = scopeKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, let context = liveModelContext(preferringChapterID: scope == .trip ? key : nil) else {
            return false
        }
        let scopeRaw = scope.rawValue
        let descriptor = FetchDescriptor<CollectionMemory>(
            predicate: #Predicate<CollectionMemory> { $0.scopeRaw == scopeRaw && $0.scopeKey == key },
            sortBy: [SortDescriptor(\CollectionMemory.createdAt), SortDescriptor(\CollectionMemory.id)]
        )
        let rows = (try? context.fetch(descriptor)) ?? []
        let own = rows.filter { AuthorNames.isLocal($0.authorAccountID) }
        let existingOwn: CollectionMemory?
        if let edited { existingOwn = edited.find(in: own) } else { existingOwn = own.first }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        var savedKeys = Set<SyncRecordKey>()
        var deletedKeys = Set<SyncRecordKey>()

        if trimmed.isEmpty {
            if let existingOwn {
                deletedKeys.insert(SyncRecordKey(.collectionMemory, existingOwn.id))
                context.delete(existingOwn)
            } else {
                return true
            }
        } else if let existingOwn {
            guard existingOwn.text != trimmed else { return true }
            existingOwn.rewrite(trimmed, inChapter: chapterID, now: now)
            savedKeys.insert(SyncRecordKey(.collectionMemory, existingOwn.id))
        } else {
            let created = CollectionMemory(
                id: edited?.newID ?? UUID().uuidString,
                scope: scope,
                scopeKey: key,
                text: trimmed,
                authorAccountID: MomentsAccount.localID,
                createdAt: now,
                sourceNoteID: scope == .day
                    ? (edited ?? EditedCollectionMemory()).source(inChapter: chapterID)
                    : SourceNotes.withoutMark(edited?.sourceNoteID)
            )
            context.insert(created)
            savedKeys.insert(SyncRecordKey(.collectionMemory, created.id))
        }

        guard context.saveOrReport() else { return false }
        if !savedKeys.isEmpty || !deletedKeys.isEmpty {
            SharingController.current?.notePhoneSave(saved: savedKeys, deleted: deletedKeys)
        }
        collectionMemoriesRevision &+= 1
        return true
    }

    // MARK: On-Demand Chapter Film Availability & Fetch

    /// Returns whether a Chapter Film is available to watch on demand for
    /// `chapterID`, checking local bounded cache, optional local `FilmFolder`,
    /// and synced `LocalDecision` metadata (`moments.film.available.<id>`).
    func availableFilm(forChapter chapterID: String) -> ChapterFilmAvailability? {
        _ = decisionRevision
        if let cached = filmCache.cachedFileURL(forChapter: chapterID) {
            return .local(cached)
        }
        if let filmFolder,
           let record = filmFolder.record(chapterID),
           let shown = record.shownVersion {
            let localURL = filmFolder.filmURL(chapterID, version: shown.id)
            if FileManager.default.fileExists(atPath: localURL.path) {
                return .local(localURL)
            }
        }
        let stored = decisions.string(forKey: ChapterFilmMetadata.decisionKey(forChapter: chapterID))
        if let meta = ChapterFilmMetadata.decode(from: stored) {
            if let raw = meta.url, let parsed = URL(string: raw), parsed.isFileURL,
               FileManager.default.fileExists(atPath: parsed.path) {
                return .local(parsed)
            }
            return .remote(meta)
        }
        return nil
    }

    /// Streams/fetches the Chapter Film `.mp4` on demand into the bounded
    /// backup-excluded local cache (`Caches/ChapterFilms/`). Never runs
    /// automatically in the background.
    func fetchFilm(
        forChapter chapterID: String,
        transport: @escaping @Sendable (URL) async throws -> (Data, URLResponse) = { url in
            try await URLSession.shared.data(from: url)
        }
    ) async throws -> URL? {
        guard let availability = availableFilm(forChapter: chapterID) else { return nil }
        return try await filmCache.fetch(chapterID: chapterID, availability: availability, transport: transport)
    }

    /// Re-applies cover choices, framing decisions, and partner private names to already-built cards.
    func reloadDecisionViews() {
        let chosen = decodedManualCovers()
        let book = ChapterCoverStore.book(defaults: decisions)
        let titleChanged = projectAllChapters()
        showCards(cards.map { card in
            guard let chapter = chapters[card.id] else { return card }
            return card.showing(
                name: chapter.name,
                realName: rawChapters[card.id]?.name ?? card.realName,
                isShared: card.isShared,
                coverPhotoIDs: Self.resolvedCoverPhotoIDs(for: chapter, chosen: chosen, book: book, resolution: duplicateResolution)
            )
        })
        decisionRevision &+= 1
        if titleChanged { revision &+= 1 }
    }

    private struct ShelfStructureKey: Equatable {
        let serial: Int
        let photoPlaceRevision: Int
        let chapterSourcesRevision: Int
        let photoFaceRevision: Int
    }

    /// Builds the shelf again when the library moved since the last build.
    /// Returns true when the shelf now matches the library.
    @discardableResult
    func refresh() async -> Bool {
        let key: Int = buildKey
        if key == builtKey { return true }
        let structureKey = ShelfStructureKey(
            serial: store.serial,
            photoPlaceRevision: store.photoPlaceRevision,
            chapterSourcesRevision: store.chapterSourcesRevision,
            photoFaceRevision: store.photoFaceRevision
        )
        // When only `photoReplica.generation` moved after a current build
        // (for example a favorite or comment save that touched no photo,
        // place, chapter, memory or face), update merged favorites without
        // rebuilding the whole timeline.
        if isBuilt,
           lastBuiltWasCurrent,
           lastBuiltStructureKey == structureKey,
           let replicaSnapshot = store.photoReplica.photosSnapshot() {
            let updatedFavorites = Self.mergedFavorites(from: replicaSnapshot, resolution: duplicateResolution)
            let changed: Bool = updatedFavorites != mergedFavoriteIDs
            mergedFavoriteIDs = updatedFavorites
            // UI reads `PhoneActions.favoritesRevision` directly; only bump
            // `revision` when cross-partner duplicate folding exists so
            // `isMergedFavorite(photoID:)` observers stay current without
            // triggering full-screen shelf invalidations on ordinary favorites.
            if changed && !duplicateResolution.isEmpty {
                revision &+= 1
            }
            builtKey = key
            return key == buildKey
        }
        buildsBegun += 1
        let build: Int = buildsBegun
        guard let photos: ChaptersPhotoSource.Photos = await ChaptersPhotoSource.photos(from: store),
              let trips: [String: TripRecord] = store.photoReplica.trips() else { return false }
        let replicaSnapshot: ReplicaSnapshot? = store.photoReplica.photosSnapshot()
        let stackDecisions: [StackDecision] = readStackDecisions()
        let analysisEntries: [String: PhotoStackAnalysis] = PhotoStackAnalysisStore.shared.isLoaded
            ? PhotoStackAnalysisStore.shared.entries
            : [:]
        let sourceTrips: [TimelineSourceTrip] = trips.values
            .sorted { (lhs: TripRecord, rhs: TripRecord) -> Bool in lhs.id < rhs.id }
            .map { (trip: TripRecord) -> TimelineSourceTrip in
                TimelineSourceTrip(
                    id: trip.id,
                    name: trip.effectiveName,
                    itemIDs: photos.photoIDsByTrip[trip.id] ?? [],
                    startDate: trip.startDate,
                    endDate: trip.endDate
                )
            }
        let serial: Int = store.serial
        let placeRevision: Int = store.placeRevision
        let reusedPlaceIndex: NearestPlaceIndex? = (cachedPlaceIndex?.serial == serial && cachedPlaceIndex?.placeRevision == placeRevision)
            ? cachedPlaceIndex?.index
            : nil
        let placeTable: PlaceTable? = reusedPlaceIndex == nil ? store.photoReplica.placeTable() : nil
        let fallbackPlaceEntries: [NearestPlaceIndex.Entry]
        if reusedPlaceIndex == nil && placeTable == nil {
            fallbackPlaceEntries = store.places.compactMap { place in
                guard let latitude = place.latitude, let longitude = place.longitude,
                      let name = PlaceDisplayName.resolvedName(of: place) else { return nil }
                return NearestPlaceIndex.Entry(point: GeoPoint(latitude: latitude, longitude: longitude), name: name)
            }
        } else {
            fallbackPlaceEntries = []
        }
        let calendar: Calendar = calendar
        let snapshots: [TimelineItemSnapshot] = photos.snapshots
        let built = await Task.detached(priority: .userInitiated) { () -> ShelfBuildOutput in
            let index: NearestPlaceIndex = reusedPlaceIndex
                ?? placeTable.map(NearestPlaceIndex.init(placeTable:))
                ?? NearestPlaceIndex(entries: fallbackPlaceEntries)
            let hinted: [TimelineItemSnapshot] = snapshots.map { (snapshot: TimelineItemSnapshot) -> TimelineItemSnapshot in
                snapshot.withPlaceHint(snapshot.chapterPlaceHint(in: index))
            }
            let document = TimelineBuilder(calendar: calendar).build(items: hinted, trips: sourceTrips)
            let rawShelved = ChapterShelf.shelved(document)
            let folded = ChapterShelf.foldCrossPartnerDuplicates(in: rawShelved, snapshot: replicaSnapshot)
            let shelved = folded.chapters
            let aspects = ChapterShelf.extractAspectRatios(from: replicaSnapshot)
            let faceFocuses = ChapterShelf.extractFaceFocuses(from: replicaSnapshot)
            let stacks = ChapterShelf.buildStackIndex(
                from: replicaSnapshot,
                analysis: analysisEntries,
                decisions: stackDecisions,
                excludingIDs: Set(folded.resolution.primaryByCounterpart.keys)
            )
            let offlinePlaces = ChapterShelf.extractOfflinePlaces(for: shelved)
            return ShelfBuildOutput(
                shelved: shelved,
                cards: shelved.map { (chapter: TimelineTrip) -> ChapterCard in ChapterCard(chapter: chapter, isShared: true) },
                photos: ChapterShelf.photosByID(in: shelved),
                placeIndex: index,
                aspectRatios: aspects,
                faceFocuses: faceFocuses,
                stackIndex: stacks,
                duplicateResolution: folded.resolution,
                memoryOwnerByID: folded.memoryOwnerByID,
                mergedFavoriteIDs: folded.mergedFavoriteIDs,
                offlinePlacesByChapterID: offlinePlaces
            )
        }.value
        // A newer build began meanwhile: it has the newer library.
        guard build == buildsBegun else { return false }
        let shelved: [TimelineTrip] = built.shelved
        let ledger = aliasBridge?.ledger() ?? PrivateChapterNameLedger()
        rawChapters = Dictionary(shelved.map { (chapter: TimelineTrip) -> (String, TimelineTrip) in (chapter.id, chapter) }, uniquingKeysWith: { (first: TimelineTrip, _: TimelineTrip) -> TimelineTrip in first })
        // What was read from the photos is ready; only what may have moved
        // during the build (names, marks, covers) is worked out here.
        let projectedShelved: [TimelineTrip] = shelved.map { projectChapter($0, ledger: ledger) }
        chapters = Dictionary(projectedShelved.map { (chapter: TimelineTrip) -> (String, TimelineTrip) in (chapter.id, chapter) }, uniquingKeysWith: { (first: TimelineTrip, _: TimelineTrip) -> TimelineTrip in first })
        self.photos = built.photos
        cachedPlaceIndex = (serial, placeRevision, built.placeIndex)
        aspectRatios = built.aspectRatios
        faceFocusByPhoto = built.faceFocuses
        stackIndex = built.stackIndex
        duplicateResolution = built.duplicateResolution
        memoryOwnerByID = built.memoryOwnerByID
        mergedFavoriteIDs = built.mergedFavoriteIDs
        offlinePlacesByChapterID = built.offlinePlacesByChapterID
        let chosen = decodedManualCovers()
        let book = ChapterCoverStore.book(defaults: decisions)
        cards = zip(built.cards, projectedShelved).map { (card: ChapterCard, chapter: TimelineTrip) -> ChapterCard in
            card.showing(
                name: chapter.name,
                realName: card.realName,
                isShared: sharedChapterIDs?.contains(chapter.id) ?? true,
                coverPhotoIDs: Self.resolvedCoverPhotoIDs(for: chapter, chosen: chosen, book: book, resolution: built.duplicateResolution)
            )
        }
        isBuilt = true
        fullBuildCount &+= 1
        lastBuiltStructureKey = structureKey
        lastBuiltWasCurrent = replicaSnapshot != nil
        revision &+= 1
        // A save during the build leaves the key moved: the next refresh
        // builds again.
        builtKey = key
        return key == buildKey
    }

    /// Each photo with the first chapter it is in.
    nonisolated private static func photosByID(in chapters: [TimelineTrip]) -> [String: (chapterID: String, photo: TimelineItemSnapshot)] {
        var byPhoto: [String: (chapterID: String, photo: TimelineItemSnapshot)] = [:]
        for chapter in chapters {
            for photo in chapter.orderedItems where byPhoto[photo.id] == nil {
                byPhoto[photo.id] = (chapter.id, photo)
            }
        }
        return byPhoto
    }

    nonisolated private static func mergedFavorites(
        from snapshot: ReplicaSnapshot,
        resolution: CrossPartnerDuplicateResolution
    ) -> Set<String> {
        var result = Set<String>()
        for (_, record) in snapshot.tables.recordByRow where !record.isDeleted && record.isFavorite {
            result.insert(resolution.primaryID(for: record.id))
        }
        return result
    }

    private struct ShelfBuildOutput: Sendable {
        let shelved: [TimelineTrip]
        /// One per chapter, in the same order, under its real name.
        let cards: [ChapterCard]
        let photos: [String: (chapterID: String, photo: TimelineItemSnapshot)]
        let placeIndex: NearestPlaceIndex
        let aspectRatios: [String: Double]
        let faceFocuses: [String: CoverFocus]
        let stackIndex: PhotoStackIndex
        let duplicateResolution: CrossPartnerDuplicateResolution
        let memoryOwnerByID: [String: String]
        let mergedFavoriteIDs: Set<String>
        let offlinePlacesByChapterID: [String: [String]]
    }

    struct CrossPartnerFoldResult: Sendable {
        let chapters: [TimelineTrip]
        let resolution: CrossPartnerDuplicateResolution
        let memoryOwnerByID: [String: String]
        let mergedFavoriteIDs: Set<String>
    }

    /// Folds cross-partner duplicate photo/video pairs per chapter (keeping the
    /// own/local original as primary with zero burst stack badge) and unions
    /// memories and favorites from folded counterparts onto the primary snapshot.
    nonisolated static func foldCrossPartnerDuplicates(
        in chapters: [TimelineTrip],
        snapshot: ReplicaSnapshot?
    ) -> CrossPartnerFoldResult {
        guard let snapshot, !chapters.isEmpty else {
            return CrossPartnerFoldResult(
                chapters: chapters,
                resolution: .empty,
                memoryOwnerByID: [:],
                mergedFavoriteIDs: []
            )
        }

        var recordByID: [String: PhotoRecord] = [:]
        recordByID.reserveCapacity(snapshot.tables.recordByRow.count)
        for (_, record) in snapshot.tables.recordByRow where !record.isDeleted {
            recordByID[record.id] = record
        }

        var memoriesByPhotoID: [String: [MemoryRecord]] = [:]
        for (_, memory) in snapshot.tables.memoryByRow {
            guard let photoID = memory.photoID else { continue }
            memoriesByPhotoID[photoID, default: []].append(memory)
        }

        var foldedChapters: [TimelineTrip] = []
        foldedChapters.reserveCapacity(chapters.count)
        var chapterResolutions: [CrossPartnerDuplicateResolution] = []
        var memoryOwnerByID: [String: String] = [:]
        var mergedFavorites = Set<String>()

        for (_, record) in recordByID where record.isFavorite {
            mergedFavorites.insert(record.id)
        }

        for chapter in chapters {
            let items = chapter.orderedItems
            var hasOwn = false
            var hasPartner = false
            var candidates: [CrossPartnerDuplicateCandidate] = []
            candidates.reserveCapacity(items.count)

            for item in items {
                guard let record = recordByID[item.id] else { continue }
                let isOwn: Bool = record.ownerAccountID.map { $0 == MomentsAccount.localID }
                    ?? (record.sourceRaw != SyncModelCoding.sharedSourceRaw)
                if isOwn { hasOwn = true } else { hasPartner = true }
                let location: GeoPoint? = {
                    guard let lat = record.latitude, let lon = record.longitude,
                          lat.isFinite, lon.isFinite else { return nil }
                    return GeoPoint(latitude: lat, longitude: lon)
                }()
                candidates.append(CrossPartnerDuplicateCandidate(
                    id: record.id,
                    isOwn: isOwn,
                    hasLocalOriginal: record.sourceRaw != SyncModelCoding.sharedSourceRaw,
                    ownerAccountID: record.ownerAccountID,
                    mediaKind: CrossPartnerMediaKind(kindRaw: record.kindRaw),
                    captureDate: record.effectiveCaptureDate,
                    width: record.width,
                    height: record.height,
                    duration: record.duration,
                    perceptualHash: record.perceptualHash,
                    location: location,
                    isFavorite: record.isFavorite,
                    isScreenshot: record.isScreenshot
                ))
            }

            guard hasOwn && hasPartner else {
                foldedChapters.append(chapter)
                continue
            }

            let resolution = CrossPartnerDuplicateResolver.resolve(candidates)
            guard !resolution.isEmpty else {
                foldedChapters.append(chapter)
                continue
            }

            chapterResolutions.append(resolution)
            let snapshotByID: [String: TimelineItemSnapshot] = Dictionary(
                items.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )

            // Build merged primary snapshots for every folded group in this chapter.
            var mergedPrimaryByID: [String: TimelineItemSnapshot] = [:]
            for group in resolution.groups {
                guard let primary = snapshotByID[group.representativeID] else { continue }
                if group.isFavorite {
                    mergedFavorites.insert(group.representativeID)
                }

                var memoryEntries: [CrossPartnerMemoryEntry] = []
                var rawAuthorByMemoryID: [String: String] = [:]
                var sealedByMemoryID: [String: Bool] = [:]
                var sealedByAuthorText: [String: Bool] = [:]
                for memberID in group.allIDs {
                    if let records = memoriesByPhotoID[memberID], !records.isEmpty {
                        for memory in records {
                            rawAuthorByMemoryID[memory.id] = memory.authorRaw
                            sealedByMemoryID[memory.id] = memory.isSealedUntilBothWritten
                            let authorKey = memory.isOwn ? MomentsAccount.localID : "partner:\(memory.authorRaw)"
                            let trimmed = memory.text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if memory.isSealedUntilBothWritten, !trimmed.isEmpty {
                                sealedByAuthorText["\(authorKey)\u{0}\(trimmed)"] = true
                            }
                            memoryEntries.append(CrossPartnerMemoryEntry(
                                id: memory.id,
                                mediaItemID: memberID,
                                authorAccountID: authorKey,
                                isOwn: memory.isOwn,
                                text: memory.text,
                                createdAt: memory.createdAt,
                                updatedAt: memory.updatedAt
                            ))
                        }
                    } else if let memberSnap = snapshotByID[memberID] {
                        for (index, snippet) in memberSnap.memories.enumerated() {
                            let id = snippet.memoryID.isEmpty ? "\(memberID)-snippet-\(index)" : snippet.memoryID
                            rawAuthorByMemoryID[id] = snippet.authorRaw
                            sealedByMemoryID[id] = snippet.isSealedUntilBothWritten
                            let authorKey = snippet.isOwn ? MomentsAccount.localID : "partner:\(snippet.authorRaw)"
                            let trimmed = snippet.text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if snippet.isSealedUntilBothWritten, !trimmed.isEmpty {
                                sealedByAuthorText["\(authorKey)\u{0}\(trimmed)"] = true
                            }
                            memoryEntries.append(CrossPartnerMemoryEntry(
                                id: id,
                                mediaItemID: memberID,
                                authorAccountID: authorKey,
                                isOwn: snippet.isOwn,
                                text: snippet.text,
                                createdAt: memberSnap.date ?? .distantPast
                            ))
                        }
                    }
                }

                let mergedEntries = CrossPartnerDuplicateResolver.mergeMemories(
                    memoryEntries,
                    primaryID: group.representativeID
                )
                for entry in mergedEntries {
                    memoryOwnerByID[entry.id] = entry.mediaItemID
                }

                let mergedSnippets: [TimelineMemorySnippet] = mergedEntries.enumerated().map { index, entry in
                    let trimmed = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let isSealed = (sealedByMemoryID[entry.id] ?? false)
                        || (sealedByAuthorText["\(entry.authorAccountID)\u{0}\(trimmed)"] ?? false)
                    return TimelineMemorySnippet(
                        id: "\(primary.id)-memory-\(index)",
                        text: entry.text,
                        authorRaw: rawAuthorByMemoryID[entry.id] ?? (entry.isOwn ? MemoryAuthor.me.rawValue : MemoryAuthor.partner.rawValue),
                        isOwn: entry.isOwn,
                        memoryID: entry.id,
                        isSealedUntilBothWritten: isSealed
                    )
                }

                let resolvedPlaceHint: String? = primary.placeHint
                    ?? group.counterpartIDs.compactMap { snapshotByID[$0]?.placeHint }.first

                mergedPrimaryByID[primary.id] = TimelineItemSnapshot(
                    id: primary.id,
                    title: primary.title,
                    date: primary.date,
                    latitude: primary.latitude,
                    longitude: primary.longitude,
                    kindRaw: primary.kindRaw,
                    tripID: primary.tripID,
                    placeHint: resolvedPlaceHint,
                    memories: mergedSnippets,
                    dayKey: primary.dayKey
                )
            }

            // Rebuild chapter days dropping folded counterpart items and substituting merged primaries.
            var newDays: [TimelineDay] = []
            newDays.reserveCapacity(chapter.days.count)
            for day in chapter.days {
                var keptEvents: [TimelineEvent] = []
                var hasPhotos = false
                for event in day.events {
                    switch event {
                    case let .place(place):
                        var nextItems: [TimelineItemSnapshot] = []
                        nextItems.reserveCapacity(place.items.count)
                        for item in place.items {
                            if resolution.isCounterpart(item.id) {
                                continue
                            }
                            nextItems.append(mergedPrimaryByID[item.id] ?? item)
                        }
                        guard !nextItems.isEmpty else { continue }
                        hasPhotos = true
                        keptEvents.append(.place(TimelinePlace(
                            id: place.id,
                            date: place.date,
                            name: place.name,
                            cityName: place.cityName,
                            items: nextItems
                        )))
                    case .travel:
                        keptEvents.append(event)
                    }
                }
                guard hasPhotos else { continue }
                while case .some(.travel) = keptEvents.first { keptEvents.removeFirst() }
                while case .some(.travel) = keptEvents.last { keptEvents.removeLast() }
                newDays.append(TimelineDay(
                    id: day.id,
                    date: day.date,
                    events: keptEvents,
                    memoryKey: day.memoryKey
                ))
            }

            foldedChapters.append(TimelineTrip(
                id: chapter.id,
                name: chapter.name,
                days: newDays,
                startDate: chapter.startDate,
                plannedEndDate: chapter.plannedEndDate
            ))
        }

        return CrossPartnerFoldResult(
            chapters: foldedChapters,
            resolution: CrossPartnerDuplicateResolution.combining(chapterResolutions),
            memoryOwnerByID: memoryOwnerByID,
            mergedFavoriteIDs: mergedFavorites
        )
    }

    /// Resolves up to 3 cover photo IDs for `chapter`:
    /// front cover (`TripCoverChoice` > `ChapterCoverBook.picks` > `chapter.covers.first`),
    /// followed by backing prints from Vision `shortlist` > `chapter.covers`.
    nonisolated static func resolvedCoverPhotoIDs(
        for chapter: TimelineTrip,
        chosen: [String: String],
        book: ChapterCoverBook,
        resolution: CrossPartnerDuplicateResolution = .empty
    ) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        func appendIfValid(_ rawID: String?) {
            guard let rawID, !rawID.isEmpty else { return }
            let id = resolution.primaryID(for: rawID)
            guard chapter.containsItem(id: id), seen.insert(id).inserted else { return }
            result.append(id)
        }
        appendIfValid(chosen[chapter.id])
        if let pick = book.picks[chapter.id] {
            appendIfValid(pick.itemID)
            for candidate in pick.shortlist where result.count < 3 {
                appendIfValid(candidate)
            }
        }
        for cover in chapter.covers where result.count < 3 {
            appendIfValid(cover.id)
        }
        return result
    }

    nonisolated private static func extractAspectRatios(from snapshot: ReplicaSnapshot?) -> [String: Double] {
        guard let snapshot else { return [:] }
        var ratios: [String: Double] = [:]
        for (_, record) in snapshot.tables.recordByRow where !record.isDeleted {
            guard record.width > 0, record.height > 0 else { continue }
            ratios[record.id] = Double(record.width) / Double(record.height)
        }
        return ratios
    }

    nonisolated private static func extractFaceFocuses(from snapshot: ReplicaSnapshot?) -> [String: CoverFocus] {
        guard let snapshot else { return [:] }
        var rectsByMedia: [String: [CoverCrop.Rect]] = [:]
        for (_, face) in snapshot.tables.faceByRow {
            guard face.rectWidth >= 0.04, face.rectHeight > 0 else { continue }
            // FaceObservation stores Vision bottom-left origin; convert to top-left origin.
            let topLeftY = max(0.0, 1.0 - (face.rectY + face.rectHeight))
            rectsByMedia[face.mediaID, default: []].append(
                CoverCrop.Rect(x: face.rectX, y: topLeftY, width: face.rectWidth, height: face.rectHeight)
            )
        }
        var focuses: [String: CoverFocus] = [:]
        focuses.reserveCapacity(rectsByMedia.count)
        for (mediaID, rects) in rectsByMedia {
            let largest = rects
                .sorted { ($0.width * $0.height) > ($1.width * $1.height) }
                .prefix(3)
            guard let first = largest.first else { continue }
            var minX = first.x
            var minY = first.y
            var maxX = first.maxX
            var maxY = first.maxY
            for box in largest.dropFirst() {
                minX = min(minX, box.x)
                minY = min(minY, box.y)
                maxX = max(maxX, box.maxX)
                maxY = max(maxY, box.maxY)
            }
            let union = CoverCrop.Rect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
            focuses[mediaID] = CoverCrop.faceFocus(unionTopLeftBox: union)
        }
        return focuses
    }

    nonisolated static func buildStackIndex(
        from snapshot: ReplicaSnapshot?,
        analysis: [String: PhotoStackAnalysis],
        decisions: [StackDecision],
        excludingIDs: Set<String> = []
    ) -> PhotoStackIndex {
        guard let snapshot else { return .empty }
        var stackPhotos: [StackPhoto] = []
        for (_, record) in snapshot.tables.recordByRow
            where !record.isDeleted && record.kind != .video && !record.isScreenshot && !excludingIDs.contains(record.id) {
            let entry = analysis[record.id]
            stackPhotos.append(StackPhoto(
                id: record.id,
                captureDate: record.effectiveCaptureDate,
                perceptualHash: StackPhoto.hash(fromHex: record.perceptualHash),
                featurePrint: entry?.featurePrint,
                visualClusterID: entry?.visualClusterID,
                quality: entry?.quality
            ))
        }
        guard stackPhotos.count > 1 else { return .empty }
        return PhotoStackDetector().detect(stackPhotos, decisions: decisions)
    }

    nonisolated private static func extractOfflinePlaces(for chapters: [TimelineTrip]) -> [String: [String]] {
        guard let offline = OfflinePlaces.shipped else { return [:] }
        var cellCache: [String: [String]] = [:]
        var result: [String: [String]] = [:]
        for chapter in chapters {
            var seen = Set<String>()
            var names: [String] = []
            for item in chapter.orderedItems {
                guard let lat = item.latitude, let lon = item.longitude, lat.isFinite, lon.isFinite else { continue }
                let cellKey = "\(Int((lat * 20).rounded())):\(Int((lon * 20).rounded()))"
                let found: [String]
                if let cached = cellCache[cellKey] {
                    found = cached
                } else {
                    let looked = offline.searchNames(at: GeoPoint(latitude: lat, longitude: lon))
                    cellCache[cellKey] = looked
                    found = looked
                }
                for name in found where seen.insert(name).inserted {
                    names.append(name)
                }
            }
            if !names.isEmpty {
                result[chapter.id] = names
            }
        }
        return result
    }

    private func readStackDecisions() -> [StackDecision] {
        guard let context = liveModelContext(preferringChapterID: nil) else { return [] }
        let stackKind = UserGroup.Kind.stack.rawValue
        let groups = (try? context.fetch(FetchDescriptor<UserGroup>(predicate: #Predicate<UserGroup> { $0.kindRaw == stackKind }))) ?? []
        return groups.compactMap(PhotoStackModel.decision(of:))
    }

    private func liveModelContext(preferringChapterID chapterID: String?) -> ModelContext? {
        if let chapterID, let chapter = chapters[chapterID] {
            for item in chapter.orderedItems {
                if let context = store.liveItem(id: item.id)?.modelContext {
                    return context
                }
            }
        }
        return store.items.first?.modelContext
            ?? store.places.first?.modelContext
            ?? store.faces.first?.modelContext
    }

    /// The chapters a shelf lists: every trip with photos (not the photos
    /// in none), newest first, then the undated.
    nonisolated static func shelved(_ document: TimelineDocument) -> [TimelineTrip] {
        let listed: [TimelineTrip] = document.trips.filter { (chapter: TimelineTrip) -> Bool in !chapter.isUnsorted && chapter.itemCount > 0 }
        let dated: [TimelineTrip] = listed.filter { (chapter: TimelineTrip) -> Bool in chapter.startDate != nil }
            .sorted { (lhs: TimelineTrip, rhs: TimelineTrip) -> Bool in
                (lhs.startDate ?? .distantPast, lhs.id) > (rhs.startDate ?? .distantPast, rhs.id)
            }
        let undated: [TimelineTrip] = listed.filter { (chapter: TimelineTrip) -> Bool in chapter.startDate == nil }
        return dated + undated
    }
}

extension TimelineItemSnapshot {
    /// The place a chapter build labels this photo with: the nearest known
    /// place within 100 km of where it was taken, from its raw latitude and
    /// longitude, so it can run off the main actor. The same rule as
    /// `nearestPlaceName(for:)`; both apps' Chapters builds use it.
    func chapterPlaceHint(in index: NearestPlaceIndex) -> String? {
        guard let latitude, let longitude else { return nil }
        return index.nearestName(to: GeoPoint(latitude: latitude, longitude: longitude), within: 100_000)
    }
}
