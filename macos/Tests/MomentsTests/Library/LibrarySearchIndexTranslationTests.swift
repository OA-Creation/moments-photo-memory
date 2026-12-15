import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Verifies incremental cross-language search fed from local `TranslationCache`
/// into `LibrarySearchIndex` without writing to SwiftData or changing the schema.
@MainActor
final class LibrarySearchIndexTranslationTests: XCTestCase {
    private var container: ModelContainer?
    private var tempRoot: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        LibrarySearchIndex.reset()
        TranslationSearchFeeder.shared.resetForTests()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Moments-SearchTranslationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        suiteName = "com.moments.tests.search-translation.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() async throws {
        TranslationSearchFeeder.shared.resetForTests()
        await LibrarySearchIndex.resetAndWaitForReadsForTests()
        defaults.removePersistentDomain(forName: suiteName)
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        container = nil
    }

    private struct Fixture { let store: LibraryStore; let context: ModelContext }

    private func makeFixture() throws -> Fixture {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        let may17 = Date(timeIntervalSince1970: 1_715_947_200)
        let may18 = may17.addingTimeInterval(86_400)
        let harbor = Place(id: "place-harbor", name: "Synthetic Harbor", kind: .city, latitude: 0.01, longitude: 0.01)
        let hill = Place(id: "place-hill", name: "合成山顶", kind: .city, latitude: 0.02, longitude: 0.02)
        let trip = Trip(id: "trip-lake", name: "Bodensee Ausflug")
        let p1 = MediaItem(id: "p1", captureDate: may17, tripID: trip.id, localDayKey: "2024-05-17")
        let p2 = MediaItem(id: "p2", captureDate: may18, localDayKey: "2024-05-18")
        p1.place = harbor; p1.trip = trip; p2.place = hill
        context.insert(harbor); context.insert(hill); context.insert(trip); context.insert(p1); context.insert(p2)
        try context.save()
        let store = LibraryStore()
        store.start(context: context)
        return Fixture(store: store, context: context)
    }

    private func makeCache() -> TranslationCache {
        TranslationCache(directoryURL: tempRoot.appendingPathComponent(UUID().uuidString, isDirectory: true))
    }

    private func found(_ query: String, in fixture: Fixture) -> [String] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        calendar.locale = Locale(identifier: "en_US")
        let matches = LibrarySearchIndex.matchingIDs(
            query: query, store: fixture.store, people: [], personIndex: [:], context: fixture.context, calendar: calendar
        )
        return LibraryFilterEngine.filteredItems(fixture.store.items, by: LibraryFilterCriteria(searchText: query), calendar: calendar, searchMatches: matches)
            .map(\.id).sorted()
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return condition()
    }

    private func storeEntry(
        in cache: TranslationCache,
        source: String,
        translated: String,
        from: TranslationLanguage = .german,
        to: TranslationLanguage = .chineseSimplified,
        tier: TranslationEngineTier = .appleHighFidelity
    ) {
        cache.store(
            result: TranslationResult(id: UUID().uuidString, translatedText: translated, sourceLanguage: from, targetLanguage: to, engineTier: tier, providerDisplayName: "Apple"),
            sourceText: source
        )
    }

    func testChineseAndGermanCrossLanguageSearchAcrossMemoriesCommentsAndPlaces() throws {
        let fixture = try makeFixture()
        let cache = makeCache()

        let deMemory = "Frische Brezeln am Bodensee gegessen."
        let deComment = "Nächstes Mal bringen wir eine Thermoskanne mit."
        let zhMemory = "在山顶看了一场金色日落。"
        let dePlaceNote = "Gemütliche Bäckerei direkt am Leuchtturm."

        let m1 = Memory(text: deMemory, author: .partner, authorAccountID: "synthetic-partner", mediaID: "p1")
        let m2 = Memory(text: zhMemory, author: .me, mediaItem: fixture.store.itemsByID["p2"])
        fixture.context.insert(m1); fixture.context.insert(m2)
        fixture.context.insert(Comment(memoryID: m1.id, text: deComment, authorAccountID: "synthetic-partner"))
        fixture.context.insert(PlaceNote(placeName: "Synthetic Harbor", text: dePlaceNote))
        try fixture.context.save()

        TranslationSearchFeeder.shared.attach(cache: cache, loadSynchronously: true)
        XCTAssertEqual(found("Brezeln", in: fixture), ["p1"])
        XCTAssertEqual(found("扭结面包", in: fixture), [])
        XCTAssertEqual(found("Sonnenuntergang", in: fixture), [])

        storeEntry(in: cache, source: deMemory, translated: "在博登湖边吃了新鲜的扭结面包。")
        storeEntry(in: cache, source: deComment, translated: "下次我们带上保温壶。")
        storeEntry(in: cache, source: dePlaceNote, translated: "灯塔旁温馨的面包坊。")
        storeEntry(in: cache, source: zhMemory, translated: "Einen goldenen Sonnenuntergang auf dem Berggipfel gesehen.", from: .chineseSimplified, to: .german)

        XCTAssertEqual(found("扭结面包", in: fixture), ["p1"])
        XCTAssertEqual(found("保温壶", in: fixture), ["p1"])
        XCTAssertEqual(found("面包坊", in: fixture), ["p1"])
        XCTAssertEqual(found("Sonnenuntergang", in: fixture), ["p2"])
        XCTAssertEqual(found("Berggipfel", in: fixture), ["p2"])
        XCTAssertEqual(found("Brezeln", in: fixture), ["p1"])
        XCTAssertEqual(found("日落", in: fixture), ["p2"])
    }

    func testEditingSourceMemoryDropsOldTranslationAndReindexesNewTranslation() async throws {
        let fixture = try makeFixture()
        let cache = makeCache()
        let original = "Frische Brezeln am See."
        let edited = "Schokoladenkuchen im Stadtpark."
        let memory = Memory(text: original, author: .partner, authorAccountID: "synthetic-partner", mediaID: "p1")
        fixture.context.insert(memory)
        try fixture.context.save()

        storeEntry(in: cache, source: original, translated: "湖边的新鲜扭结面包。")
        TranslationSearchFeeder.shared.attach(cache: cache, loadSynchronously: true)
        XCTAssertEqual(found("扭结面包", in: fixture), ["p1"])

        let oldMark = fixture.store.searchSourceMark
        memory.text = edited
        try fixture.context.save()
        let moved = await waitUntil(timeout: 3) { fixture.store.searchSourceMark != oldMark }
        XCTAssertTrue(moved)

        XCTAssertEqual(found("扭结面包", in: fixture), [])
        XCTAssertEqual(found("Stadtpark", in: fixture), ["p1"])
        XCTAssertEqual(found("巧克力蛋糕", in: fixture), [])

        storeEntry(in: cache, source: edited, translated: "城市公园里的巧克力蛋糕。")
        XCTAssertEqual(found("巧克力蛋糕", in: fixture), ["p1"])
        XCTAssertEqual(found("扭结面包", in: fixture), [])
    }

    func testTierUpgradeAndClearingCacheUpdateSearchWithoutMutatingStore() throws {
        let fixture = try makeFixture()
        let cache = makeCache()
        let source = "Abendessen im kleinen Hafenrestaurant."
        let memory = Memory(text: source, author: .partner, authorAccountID: "synthetic-partner", mediaID: "p1")
        fixture.context.insert(memory)
        try fixture.context.save()

        TranslationSearchFeeder.shared.attach(cache: cache, loadSynchronously: true)
        _ = found("Hafenrestaurant", in: fixture)

        storeEntry(in: cache, source: source, translated: "在小码头餐馆吃晚饭。", tier: .appleLowLatency)
        XCTAssertEqual(found("小码头餐馆", in: fixture), ["p1"])

        storeEntry(in: cache, source: source, translated: "在港湾小馆享用晚餐。", tier: .cloudAI(modelID: "refined"))
        XCTAssertEqual(found("港湾小馆", in: fixture), ["p1"])
        XCTAssertEqual(found("小码头餐馆", in: fixture), [])

        cache.clearAll()
        XCTAssertEqual(found("港湾小馆", in: fixture), [])
        XCTAssertEqual(found("Hafenrestaurant", in: fixture), ["p1"])
        XCTAssertEqual(memory.text, source)
    }

    func testSyncBridgePrewarmAutomaticallyFeedsLibrarySearchIndex() async throws {
        let fixture = try makeFixture()
        let cache = makeCache()
        let source = "Wir haben heute frische Erdbeeren auf dem Markt gekauft."
        fixture.context.insert(Memory(text: source, author: .partner, authorAccountID: "synthetic-partner", mediaID: "p1"))
        try fixture.context.save()

        TranslationSearchFeeder.shared.attach(cache: cache, loadSynchronously: true)
        XCTAssertEqual(found("草莓", in: fixture), [])

        let bridge = TranslationSyncBridge(
            engine: T5StubEngine { _ in "我们今天在集市上买了新鲜草莓。" },
            cache: cache, settingsDefaults: defaults, targetLanguageProvider: { .chineseSimplified }, transitionGate: nil
        )
        let outcome = await bridge.prewarm(
            arrivals: [SyncArrival(kind: .memory, recordID: "mem-sync", memoryID: "mem-sync", text: source)],
            defaults: defaults, waitForTransition: false
        )
        XCTAssertEqual(outcome.translatedCount, 1)

        let indexed = await waitUntil(timeout: 2) { self.found("草莓", in: fixture) == ["p1"] }
        XCTAssertTrue(indexed)
    }
}
