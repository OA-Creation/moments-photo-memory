import CryptoKit
import Foundation
import MomentsCore
import SwiftData
import UIKit
import XCTest
@testable import MomentsPhone

/// Headless unit tests for Item 85 Wave 2 Package P8:
/// - A-02: Cover choice/shortlist/focus framing + portrait anti-decapitation + trailing single aspect ratio
/// - A-03: Burst stack collapse keeping authored memories & favorites unpacked + inline expand/collapse
/// - A-10: Native Chapters search across title, city/country, date/year, people/relations, memories & comments
/// - A-14: Real day & chapter CollectionMemory persistence and reading
/// - C-06: Inline reply saving real Comments and clearing drafts
/// - C-07: Light chapter management (Rename Chapter + Set as Cover / Use Automatic Cover)
/// - C-03: On-demand encrypted Chapter Film cache (backup-excluded, bounded LRU, never auto-fetched)
/// - A-15: Real partner & own face avatars via PhonePeople
@MainActor
final class PhoneChaptersEvolutionP8Tests: XCTestCase {
    private var wasReplicaEnabled = false
    private var tempDirs: [URL] = []

    override func setUp() async throws {
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasReplicaEnabled
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs = []
    }

    // MARK: - A-02: Cover resolution, focus framing & trailing odd single aspect

    func testCoverResolutionPrefersManualOverVisionBookAndShortlistBackingPrints() {
        let items = (1...5).map { idx in
            TimelineItemSnapshot(id: "p\(idx)", title: "Photo \(idx)")
        }
        let place = TimelinePlace(id: "pl1", date: nil, name: "Harbor", cityName: "Casablanca", items: items)
        let day = TimelineDay(id: "d1", date: nil, events: [.place(place)], memoryKey: "2026-05-01")
        let trip = TimelineTrip(id: "trip-1", name: "Coast", days: [day], startDate: nil)

        var book = ChapterCoverBook()
        book.picks["trip-1"] = ChapterCoverBook.Pick(
            itemID: "p3",
            shortlist: ["p3", "p4", "p2"],
            photoCount: 5,
            digest: "digest"
        )

        // Vision pick leads with shortlist backing prints when no manual override exists.
        let automatic = ChapterShelf.resolvedCoverPhotoIDs(for: trip, chosen: [:], book: book)
        XCTAssertEqual(automatic, ["p3", "p4", "p2"])

        // Manual TripCoverChoice wins over Vision pick while preserving shortlist backing prints.
        let manual = ChapterShelf.resolvedCoverPhotoIDs(for: trip, chosen: ["trip-1": "p5"], book: book)
        XCTAssertEqual(manual, ["p5", "p3", "p4"])

        // Stale manual choice for a photo no longer in the chapter falls back cleanly to Vision pick.
        let stale = ChapterShelf.resolvedCoverPhotoIDs(for: trip, chosen: ["trip-1": "missing"], book: book)
        XCTAssertEqual(stale, ["p3", "p4", "p2"])
    }

    func testCoverFocusPriorityAndPortraitSafeFallbackAndTrailingSingleClamping() async throws {
        let suite = makeTestDefaults()
        let (container, store) = try makeStore()
        let context = container.mainContext

        let trip = Trip(id: "trip-focus", name: "Portraits")
        context.insert(trip)
        let item = MediaItem(
            id: "portrait-1",
            captureDate: Date(timeIntervalSince1970: 1_770_000_000),
            width: 600,
            height: 900,
            title: "Portrait",
            tripID: trip.id,
            trip: trip
        )
        context.insert(item)
        // Vision bottom-left box near top of frame (rectY = 0.72, height = 0.18 -> topLeftY = 0.10).
        let face = FaceObservation(
            id: "face-1",
            mediaID: item.id,
            rect: (x: 0.40, y: 0.72, w: 0.20, h: 0.18),
            embedding: Data(),
            cropData: Data(),
            quality: 0.9
        )
        context.insert(face)
        try context.save()

        let shelf = ChapterShelf(store: store, decisions: suite, filmCache: makeTempFilmCache())
        let built = await waitUntil { await shelf.refresh() && shelf.isBuilt }
        XCTAssertTrue(built)

        // 1. FaceObservation produces a top-anchored face-safe focus (never decapitating head).
        let faceFocus = try XCTUnwrap(shelf.coverFocus(for: trip.id, photoID: item.id))
        XCTAssertEqual(faceFocus.x, 0.50, accuracy: 0.01)
        XCTAssertLessThanOrEqual(faceFocus.y, 0.22)

        // 2. Stored ChapterCoverBook focus overrides raw face focus.
        var book = ChapterCoverBook()
        book.focus[item.id] = CoverFocus(x: 0.42, y: 0.26)
        ChapterCoverStore.save(book, defaults: suite)
        shelf.reloadDecisionViews()
        let bookFocus = try XCTUnwrap(shelf.coverFocus(for: trip.id, photoID: item.id))
        XCTAssertEqual(bookFocus, CoverFocus(x: 0.42, y: 0.26))

        // 3. Manual TripCoverFocusChoice (matching Mac PR #512) overrides everything else.
        TripCoverFocusChoice.set(CoverFocus(x: 0.55, y: 0.19), for: trip.id, itemID: item.id, defaults: suite)
        shelf.reloadDecisionViews()
        let manualFocus = try XCTUnwrap(shelf.coverFocus(for: trip.id, photoID: item.id))
        XCTAssertEqual(manualFocus, CoverFocus(x: 0.55, y: 0.19))

        // 4. Portrait default focus without explicit focus biases upper third (y = 0.30).
        let portraitFallback = PhoneFocusedFill.effectiveFocus(for: CGSize(width: 600, height: 900), explicit: nil)
        XCTAssertEqual(portraitFallback.y, 0.30, accuracy: 0.001)
        let landscapeFallback = PhoneFocusedFill.effectiveFocus(for: CGSize(width: 900, height: 600), explicit: nil)
        XCTAssertEqual(landscapeFallback.y, 0.50, accuracy: 0.001)

        // 5. Natural aspect ratio stored on shelf & trailing odd single clamping bounds.
        XCTAssertEqual(try XCTUnwrap(shelf.aspectRatio(for: item.id)), 600.0 / 900.0, accuracy: 0.001)
        XCTAssertEqual(ChapterBurstGrouping.clampedSingleAspectRatio(width: 600, height: 1200), 0.85, accuracy: 0.001)
        XCTAssertEqual(ChapterBurstGrouping.clampedSingleAspectRatio(width: 2400, height: 800), 1.65, accuracy: 0.001)
        XCTAssertEqual(ChapterBurstGrouping.clampedSingleAspectRatio(width: 1200, height: 900), 4.0 / 3.0, accuracy: 0.001)
    }

    // MARK: - A-03: Burst stacks collapse & keep memories/favorites unpacked

    func testBurstStackCollapseKeepsMemoriesAndFavoritesUnpackedAndSupportsExpand() {
        let stack = PhotoStack(
            id: "stack-b1",
            memberIDs: ["b1", "b2", "b3", "b4"],
            coverID: "b2",
            isCoverChosen: false
        )
        let index = PhotoStackIndex([stack])
        let ordered = ["solo-0", "b1", "b2", "b3", "b4", "solo-1"]

        // b3 has an authored memory -> stays unpacked; remaining 3 frames collapse onto cover b2.
        let collapsed = ChapterBurstGrouping.group(
            orderedIDs: ordered,
            stackIndex: index,
            unpackedPhotoIDs: ["b3"],
            expandedStackIDs: []
        )
        XCTAssertEqual(collapsed.map(\.photoID), ["solo-0", "b2", "b3", "solo-1"])
        let stackSlot = collapsed.first(where: { $0.photoID == "b2" })
        XCTAssertEqual(stackSlot?.isCollapsedStack, true)
        XCTAssertEqual(stackSlot?.count, 3)
        XCTAssertEqual(stackSlot?.memberIDs, ["b1", "b2", "b4"])

        // When expanded inline, all 4 burst frames appear individually.
        let expanded = ChapterBurstGrouping.group(
            orderedIDs: ordered,
            stackIndex: index,
            unpackedPhotoIDs: ["b3"],
            expandedStackIDs: ["stack-b1"]
        )
        XCTAssertEqual(expanded.map(\.photoID), ordered)
        XCTAssertTrue(expanded.allSatisfy { !$0.isCollapsedStack })
    }

    func testChapterShelfDetectsBurstStacksFromPerceptualHash() async throws {
        let suite = makeTestDefaults()
        let (container, store) = try makeStore()
        let context = container.mainContext

        let trip = Trip(id: "trip-burst", name: "Beach Burst")
        context.insert(trip)
        let baseDate = Date(timeIntervalSince1970: 1_771_000_000)
        for offset in 0..<3 {
            let item = MediaItem(
                id: "burst-\(offset)",
                captureDate: baseDate.addingTimeInterval(Double(offset)),
                width: 800,
                height: 600,
                title: "Shot \(offset)",
                tripID: trip.id,
                trip: trip
            )
            item.perceptualHash = "0123456789abcdef"
            context.insert(item)
        }
        try context.save()

        let shelf = ChapterShelf(store: store, decisions: suite, filmCache: makeTempFilmCache())
        let built = await waitUntil { await shelf.refresh() && shelf.isBuilt }
        XCTAssertTrue(built)

        let slots = shelf.daySlots(orderedPhotoIDs: ["burst-0", "burst-1", "burst-2"], unpackedPhotoIDs: [])
        XCTAssertEqual(slots.count, 1)
        XCTAssertEqual(slots.first?.isCollapsedStack, true)
        XCTAssertEqual(slots.first?.count, 3)
    }

    // MARK: - A-10: ChaptersPage search matching

    func testChapterSearchMatchesTitlePlacesCountriesDatesPeopleMemoriesAndPinyin() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let start = DateComponents(calendar: calendar, year: 2026, month: 11, day: 12).date!
        let end = DateComponents(calendar: calendar, year: 2026, month: 11, day: 18).date!

        let doc = ChapterSearchDocument(
            chapterID: "ch-cq",
            title: "重庆之行",
            placeNames: ["重庆", "洪崖洞", "Morocco", "摩洛哥"],
            peopleNames: ["林小雨", "伴侣"],
            relationExactWords: ["partner", "wife"],
            memoryTexts: ["Night hotpot by the river", "Best sunset over Casablanca"],
            dayKeys: ["2026-11-12", "2026-11-18"],
            startDate: start,
            endDate: end
        )

        XCTAssertTrue(doc.matches(query: "重庆", calendar: calendar))
        XCTAssertTrue(doc.matches(query: "重慶", calendar: calendar))
        XCTAssertTrue(doc.matches(query: "chongqing", calendar: calendar))
        XCTAssertTrue(doc.matches(query: "cq", calendar: calendar))
        XCTAssertTrue(doc.matches(query: "Morocco", calendar: calendar))
        XCTAssertTrue(doc.matches(query: "2026", calendar: calendar))
        XCTAssertTrue(doc.matches(query: "Nov 2026", calendar: calendar))
        XCTAssertTrue(doc.matches(query: "林小雨", calendar: calendar))
        XCTAssertTrue(doc.matches(query: "wife", calendar: calendar))
        XCTAssertTrue(doc.matches(query: "hotpot", calendar: calendar))
        XCTAssertTrue(doc.matches(query: "Casablanca 2026", calendar: calendar))
        XCTAssertFalse(doc.matches(query: "Tokyo", calendar: calendar))
        XCTAssertFalse(doc.matches(query: "2024", calendar: calendar))
    }

    // MARK: - A-14: Real Day & Chapter CollectionMemory editor persistence

    func testSaveCollectionMemoryCreatesUpdatesAndDeletesDayAndTripMemories() async throws {
        let session = try PhoneSession.openInMemory(scenario: .threeChapters)
        let built = await waitUntil { await session.shelf.refresh() && session.shelf.isBuilt }
        XCTAssertTrue(built)

        let chapterID = DemoSeeder.thirdDemoTripID
        let dayKey = "2026-08-14"

        // Create day-level CollectionMemory
        XCTAssertTrue(session.shelf.saveCollectionMemory(scope: .day, scopeKey: dayKey, text: "Walked along the pier at dusk.", chapterID: chapterID))
        let createdDay = session.actions.collectionMemories(forChapter: chapterID, dayKeys: [dayKey])
            .filter { $0.scope == .day && $0.scopeKey == dayKey }
        XCTAssertEqual(createdDay.map(\.text), ["Walked along the pier at dusk."])

        // Update existing day-level CollectionMemory in place (no duplicates)
        XCTAssertTrue(session.shelf.saveCollectionMemory(scope: .day, scopeKey: dayKey, text: "Walked along the pier under lanterns.", chapterID: chapterID))
        let updatedDay = session.actions.collectionMemories(forChapter: chapterID, dayKeys: [dayKey])
            .filter { $0.scope == .day && $0.scopeKey == dayKey }
        XCTAssertEqual(updatedDay.map(\.text), ["Walked along the pier under lanterns."])
        XCTAssertEqual(updatedDay.map(\.sourceNoteID), [SourceNotes.chapters([chapterID])], "It still names the chapter it was typed in")

        // Create whole-chapter CollectionMemory
        XCTAssertTrue(session.shelf.saveCollectionMemory(scope: .trip, scopeKey: chapterID, text: "Our favorite autumn getaway."))
        let tripMems = session.actions.collectionMemories(forChapter: chapterID, dayKeys: [dayKey])
            .filter { $0.scope == .trip && $0.scopeKey == chapterID }
        XCTAssertEqual(tripMems.map(\.text), ["Our favorite autumn getaway."])

        // Clearing text deletes the own day memory cleanly
        XCTAssertTrue(session.shelf.saveCollectionMemory(scope: .day, scopeKey: dayKey, text: "   "))
        let deletedDay = session.actions.collectionMemories(forChapter: chapterID, dayKeys: [dayKey])
            .filter { $0.scope == .day && $0.scopeKey == dayKey }
        XCTAssertTrue(deletedDay.isEmpty)
    }

    // MARK: - C-06: Inline reply saves real Comment and notifies sync

    func testInlineReplySavesCommentAndNotifiesLocalSave() async throws {
        var recordedSaves: Set<SyncRecordKey> = []
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            onLocalSave: { saved, _ in
                recordedSaves.formUnion(saved)
            }
        )
        let built = await waitUntil { await session.shelf.refresh() && session.shelf.isBuilt }
        XCTAssertTrue(built)

        let demo = try XCTUnwrap(session.demo)
        let targetMemoryID = try XCTUnwrap(demo.partnerMemoryIDs.first)

        session.actions.setCommentDraft("Such a great evening!", for: targetMemoryID)
        XCTAssertEqual(session.actions.commentDraft(for: targetMemoryID), "Such a great evening!")

        let saved = try XCTUnwrap(session.actions.addComment("Such a great evening!", to: targetMemoryID))
        XCTAssertEqual(saved.text, "Such a great evening!")
        XCTAssertTrue(saved.isOwn)
        XCTAssertEqual(session.actions.commentDraft(for: targetMemoryID), "")
        XCTAssertTrue(recordedSaves.contains(SyncRecordKey(.comment, saved.id)))
        XCTAssertTrue(session.actions.comments(for: targetMemoryID).contains(where: { $0.id == saved.id }))
    }

    // MARK: - C-07 (Option 6B): Rename Chapter + Set as Cover / Reset Cover

    func testLightChapterManagementRenameAndSetAndResetCover() async throws {
        let suite = makeTestDefaults()
        let (container, store) = try makeStore()
        let context = container.mainContext

        let trip = Trip(id: "trip-mgmt", name: "Automatic Title")
        context.insert(trip)
        let p1 = MediaItem(id: "m1", captureDate: Date(timeIntervalSince1970: 1_772_000_000), width: 800, height: 600, title: "First", tripID: trip.id, trip: trip)
        let p2 = MediaItem(id: "m2", captureDate: Date(timeIntervalSince1970: 1_772_001_000), width: 800, height: 600, title: "Second", tripID: trip.id, trip: trip)
        context.insert(p1)
        context.insert(p2)
        try context.save()

        let shelf = ChapterShelf(store: store, decisions: suite, filmCache: makeTempFilmCache())
        let built = await waitUntil { await shelf.refresh() && shelf.isBuilt }
        XCTAssertTrue(built)

        // Rename chapter updates Trip.overrideName and immediately reflects on ChapterShelf cards.
        XCTAssertTrue(shelf.renameChapter(id: trip.id, to: "Autumn in Kyoto"))
        XCTAssertEqual(shelf.cards.first(where: { $0.id == trip.id })?.name, "Autumn in Kyoto")
        XCTAssertEqual(trip.overrideName, "Autumn in Kyoto")

        // Set as chapter cover persists in TripCoverChoice and updates resolvedCoverPhotoID.
        shelf.setChapterCover("m2", forChapter: trip.id)
        XCTAssertTrue(shelf.hasManualCover(for: trip.id))
        XCTAssertEqual(shelf.resolvedCoverPhotoID(for: trip.id), "m2")
        XCTAssertEqual(shelf.cards.first(where: { $0.id == trip.id })?.coverPhotoIDs.first, "m2")

        // Also set a manual cover focus and verify "Use automatic cover" clears both cover and focus.
        TripCoverFocusChoice.set(CoverFocus(x: 0.5, y: 0.2), for: trip.id, itemID: "m2", defaults: suite)
        shelf.setChapterCover(nil, forChapter: trip.id)
        XCTAssertFalse(shelf.hasManualCover(for: trip.id))
        XCTAssertNil(TripCoverFocusChoice.focus(for: trip.id, itemID: "m2", defaults: suite))
        XCTAssertEqual(shelf.resolvedCoverPhotoID(for: trip.id), "m1")
    }

    // MARK: - C-03: On-demand encrypted Chapter Film fetch & bounded backup-excluded cache

    func testChapterFilmOnDemandEncryptedFetchAndBoundedBackupExcludedCache() async throws {
        let suite = makeTestDefaults()
        let cache = makeTempFilmCache(maxBytes: 120, maxFiles: 2)
        let (_, store) = try makeStore()
        let shelf = ChapterShelf(store: store, decisions: suite, filmCache: cache)

        // Prepare synthetic encrypted MP4 payload using AES-GCM.
        let plaintext = Data(repeating: 0x42, count: 64)
        let digest = SHA256.hash(data: plaintext).map { String(format: "%02x", $0) }.joined()
        let key = SymmetricKey(size: .bits256)
        let keyBase64 = key.withUnsafeBytes { Data($0).base64EncodedString() }
        let sealed = try AES.GCM.seal(plaintext, using: key)
        let ciphertext = try XCTUnwrap(sealed.combined)

        let metaJSON = """
        {"url":"https://films.example.invalid/ch1.mp4","seconds":42,"sha256":"\(digest)","encryptionKeyBase64":"\(keyBase64)"}
        """
        suite.set(metaJSON, forKey: ChapterFilmMetadata.decisionKey(forChapter: "ch1"))

        // Discovery reports remote film without auto-downloading anything.
        var fetchCalls = 0
        let available = shelf.availableFilm(forChapter: "ch1")
        XCTAssertNotNil(available)
        XCTAssertNil(cache.cachedFileURL(forChapter: "ch1"))
        XCTAssertEqual(fetchCalls, 0)

        // Explicit fetch downloads, decrypts, verifies SHA-256, excludes cache from backup.
        let fetchedURL = try await shelf.fetchFilm(forChapter: "ch1") { url in
            fetchCalls += 1
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (ciphertext, resp)
        }
        let localURL = try XCTUnwrap(fetchedURL)
        XCTAssertEqual(fetchCalls, 1)
        XCTAssertEqual(try Data(contentsOf: localURL), plaintext)
        let dirValues = try cache.directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(dirValues.isExcludedFromBackup, true)

        // Subsequent play hits local cache with 0 network calls.
        let cachedResult = try await shelf.fetchFilm(forChapter: "ch1") { _ in
            XCTFail("Cached film must not re-fetch over network")
            throw URLError(.badURL)
        }
        let cachedURL = try XCTUnwrap(cachedResult)
        XCTAssertEqual(cachedURL.standardizedFileURL, localURL.standardizedFileURL)

        // Bounded LRU eviction enforces maxBytes/maxFiles when newer films arrive.
        try cache.store(Data(repeating: 0x43, count: 70), forChapter: "ch2")
        XCTAssertNil(cache.cachedFileURL(forChapter: "ch1"))
        XCTAssertNotNil(cache.cachedFileURL(forChapter: "ch2"))
    }

    // MARK: - A-15: Real partner & own face avatars via PhonePeople

    func testPhonePeopleProvidesRealOwnAndPartnerFaceAvatars() async throws {
        let (container, store) = try makeStore()
        let context = container.mainContext
        let avatarDir = makeTempDir()
        let avatars = PersonAvatarFiles(folder: avatarDir)
        let defaults = makeTestDefaults()

        let me = Person(id: "person-me", name: "Maple")
        let partner = Person(id: "person-partner", name: "Partner")
        context.insert(me)
        context.insert(partner)
        try context.save()

        let relations = PersonRelations([
            "person-me": .kind(.me),
            "person-partner": .kind(.partner)
        ])
        let plist = try XCTUnwrap(LibraryDecisions.encode(relations.stored))
        context.insert(LocalDecision(key: PeopleDecisionKeys.relations, value: plist))
        try context.save()

        // Write valid synthetic 32x32 JPEG avatars for both people.
        let syntheticJPEG = try XCTUnwrap(makeSyntheticJPEG())
        try FileManager.default.createDirectory(at: avatarDir, withIntermediateDirectories: true)
        try syntheticJPEG.write(to: avatars.url(personID: "person-me"))
        try syntheticJPEG.write(to: avatars.url(personID: "person-partner"))

        let people = PhonePeople(
            store: store,
            context: context,
            avatars: avatars,
            authorNamesDefaults: defaults
        )
        people.refresh()

        XCTAssertNotNil(people.partnerAvatarImage())
        let meEntry = try XCTUnwrap(people.people.first(where: { $0.relation?.role == .me }))
        XCTAssertNotNil(people.avatarSwiftUIImage(for: meEntry.id))
    }

    // MARK: - Helpers

    private func makeStore() throws -> (ModelContainer, LibraryStore) {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let store = LibraryStore()
        store.start(context: container.mainContext)
        return (container, store)
    }

    private func makeTestDefaults() -> UserDefaults {
        let suiteName = "PhoneChaptersEvolutionP8Tests.\(UUID().uuidString)"
        let defaults = temporaryDefaults(suiteName)!
        return defaults
    }

    private func makeTempDir() -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "P8Tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        tempDirs.append(url)
        return url
    }

    private func makeTempFilmCache(maxBytes: Int64 = ChapterFilmCache.defaultMaxBytes, maxFiles: Int = ChapterFilmCache.defaultMaxFiles) -> ChapterFilmCache {
        ChapterFilmCache(directory: makeTempDir(), maxBytes: maxBytes, maxFiles: maxFiles)
    }

    private func makeSyntheticJPEG() -> Data? {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32))
        let image = renderer.image { ctx in
            UIColor.orange.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
        return image.jpegData(compressionQuality: 0.8)
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }
}
