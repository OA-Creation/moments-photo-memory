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

    func testOutOfOrderVersionEventsNeverOverwriteHigherTierWithLowerTier() throws {
        let fixture = try makeFixture()
        let cache = makeCache()
        let source = "Frischer Apfelkuchen im Garten."
        let hash = TranslationCacheKey.hashText(source)
        fixture.context.insert(Memory(text: source, author: .partner, authorAccountID: "synthetic-partner", mediaID: "p1"))
        try fixture.context.save()

        var observedVersions: [UInt64] = []
        let spyToken = cache.addChangeObserver { event in observedVersions.append(event.version) }
        defer { cache.removeChangeObserver(spyToken) }

        TranslationSearchFeeder.shared.attach(cache: cache, loadSynchronously: true)
        _ = found("Apfelkuchen", in: fixture)

        // Deliver a newer higher-tier version first, then a stale lower-tier version out of order.
        let lowVersion: UInt64 = 10
        let highVersion: UInt64 = 11
        TranslationSearchFeeder.shared.applyEvent(
            .updated(translationsBySourceHash: [hash: ["院子里的精品苹果派"]], version: highVersion),
            from: cache
        )
        TranslationSearchFeeder.shared.applyEvent(
            .updated(translationsBySourceHash: [hash: ["花园低档苹果饼"]], version: lowVersion),
            from: cache
        )

        XCTAssertEqual(TranslationSearchFeeder.shared.termsBySourceHash[hash], ["院子里的精品苹果派"])
        XCTAssertEqual(found("精品苹果派", in: fixture), ["p1"])
        XCTAssertEqual(found("低档苹果饼", in: fixture), [], "Older lower-tier event must never overwrite newer higher-tier translation")

        // Verify real cache writes emit strictly monotonic versions.
        storeEntry(in: cache, source: source, translated: "苹果派一", tier: .appleLowLatency)
        storeEntry(in: cache, source: source, translated: "苹果派二", tier: .cloudAI(modelID: "refined"))
        cache.clearAll()
        XCTAssertEqual(observedVersions.count, 3)
        XCTAssertLessThan(observedVersions[0], observedVersions[1])
        XCTAssertLessThan(observedVersions[1], observedVersions[2])
    }

    func testLateEventsAndSnapshotsAfterClearNeverResurrectStaleTranslations() throws {
        let fixture = try makeFixture()
        let cache = makeCache()
        let sourceA = "Spaziergang am Flussufer."
        let sourceB = "Kaffee auf der Terrasse."
        let hashA = TranslationCacheKey.hashText(sourceA)
        let hashB = TranslationCacheKey.hashText(sourceB)
        fixture.context.insert(Memory(text: sourceA, author: .partner, authorAccountID: "synthetic-partner", mediaID: "p1"))
        fixture.context.insert(Memory(text: sourceB, author: .partner, authorAccountID: "synthetic-partner", mediaID: "p2"))
        try fixture.context.save()

        TranslationSearchFeeder.shared.attach(cache: cache, loadSynchronously: true)
        _ = found("Flussufer", in: fixture)

        // 1. Pre-clear update (v=2) and post-clear newer update (v=4) arrive before delayed clear (v=3).
        TranslationSearchFeeder.shared.applyEvent(.updated(translationsBySourceHash: [hashA: ["河岸漫步"]], version: 2), from: cache)
        TranslationSearchFeeder.shared.applyEvent(.updated(translationsBySourceHash: [hashB: ["露台咖啡"]], version: 4), from: cache)
        XCTAssertEqual(found("河岸漫步", in: fixture), ["p1"])
        XCTAssertEqual(found("露台咖啡", in: fixture), ["p2"])

        // Delayed clear at v=3 must remove hashA (v=2 <= 3) while keeping newer hashB (v=4 > 3).
        TranslationSearchFeeder.shared.applyEvent(.cleared(version: 3), from: cache)
        XCTAssertEqual(found("河岸漫步", in: fixture), [], "Pre-clear entry must be removed by clear(v=3)")
        XCTAssertEqual(found("露台咖啡", in: fixture), ["p2"], "Newer post-clear entry (v=4) must survive delayed clear(v=3)")

        // 2. Late update (v=2) and stale snapshot (v=1) arriving after clear(v=3) must not resurrect hashA.
        TranslationSearchFeeder.shared.applyEvent(.updated(translationsBySourceHash: [hashA: ["河岸漫步复活"]], version: 2), from: cache)
        TranslationSearchFeeder.shared.applySnapshot(
            TranslationCache.TranslationSnapshot(version: 1, translationsBySourceHash: [hashA: ["旧快照河岸"]]),
            from: cache
        )
        XCTAssertEqual(found("河岸漫步复活", in: fixture), [])
        XCTAssertEqual(found("旧快照河岸", in: fixture), [])
        XCTAssertEqual(found("露台咖啡", in: fixture), ["p2"])
    }

    func testAttachWeaklyCapturesCacheWithoutRetainCycleAndCleansUpOnDetachAndDeinit() throws {
        let feeder = TranslationSearchFeeder()
        weak var weakCache: TranslationCache?
        do {
            let scopedCache = makeCache()
            weakCache = scopedCache
            feeder.attach(cache: scopedCache, loadSynchronously: true)
            XCTAssertEqual(scopedCache.changeObserverCount, 1)
        }
        // Without calling detach(), releasing the external strong reference must deallocate cache.
        XCTAssertNil(weakCache, "TranslationSearchFeeder observer closure must not retain TranslationCache")

        // Deallocating a feeder must automatically remove its observer in deinit.
        let persistentCache = makeCache()
        do {
            let scopedFeeder = TranslationSearchFeeder()
            scopedFeeder.attach(cache: persistentCache, loadSynchronously: true)
            XCTAssertEqual(persistentCache.changeObserverCount, 1)
        }
        XCTAssertEqual(persistentCache.changeObserverCount, 0, "TranslationSearchFeeder.deinit must unregister its cache observer")

        // Explicit detach() must also remove the observer cleanly.
        feeder.attach(cache: persistentCache, loadSynchronously: true)
        XCTAssertEqual(persistentCache.changeObserverCount, 1)
        feeder.detach(clearIndex: true)
        XCTAssertEqual(persistentCache.changeObserverCount, 0)
    }

    func testConcurrentBackgroundStoreAndMainThreadClearConvergeWithoutResurrection() async throws {
        let cache = makeCache()
        let feeder = TranslationSearchFeeder()
        feeder.attach(cache: cache, loadSynchronously: true)

        for round in 0..<25 {
            let text = "Concurrent round \(round) am See."
            let bgTask = Task.detached(priority: .utility) {
                cache.store(
                    result: TranslationResult(
                        id: "r-\(round)", translatedText: "并发第\(round)轮",
                        sourceLanguage: .german, targetLanguage: .chineseSimplified,
                        engineTier: .appleHighFidelity, providerDisplayName: "Apple"
                    ),
                    sourceText: text
                )
            }
            cache.clearAll()
            await bgTask.value
        }
        cache.clearAll()

        // Let any queued MainActor observer Tasks drain and verify zero resurrected entries.
        let settled = await waitUntil(timeout: 2) { feeder.termsBySourceHash.isEmpty }
        XCTAssertTrue(settled, "Feeder must converge to empty after final clearAll with zero resurrected entries")
        XCTAssertEqual(feeder.termsBySourceHash, cache.allTranslationsBySourceHash())
    }

    func testAsyncProductionSnapshotPathLoadsLargeCacheWithoutBlockingL0Reads() async throws {
        let fixture = try makeFixture()
        let cache = makeCache()
        let targetSource = "Abendwind über dem ruhigen See."
        fixture.context.insert(Memory(text: targetSource, author: .partner, authorAccountID: "synthetic-partner", mediaID: "p1"))
        try fixture.context.save()

        // Seed 300 entries to exercise off-lock SQLITE_OPEN_READONLY snapshot scanning.
        storeEntry(in: cache, source: targetSource, translated: "平静湖面上的晚风。")
        for i in 0..<300 {
            storeEntry(in: cache, source: "Eintrag Nummer \(i) aus dem Archiv.", translated: "档案第\(i)条译文")
        }

        // Prime L0 memory cache for targetSource, then start production async load (`loadSynchronously: false`).
        _ = cache.bestEntry(sourceText: targetSource, targetLanguage: .chineseSimplified)
        TranslationSearchFeeder.shared.start(cache: cache)

        // Concurrent L0 reads on main thread must remain zero-SQLite-I/O while snapshot scans off-lock.
        let readsBefore = cache.sqliteReadCount
        for _ in 0..<50 {
            XCTAssertEqual(cache.bestEntry(sourceText: targetSource, targetLanguage: .chineseSimplified)?.translatedText, "平静湖面上的晚风。")
        }
        XCTAssertEqual(cache.sqliteReadCount, readsBefore)

        // Concurrent live update during async snapshot load must not be clobbered by the snapshot.
        let liveSource = "Heißer Tee nach dem Regen."
        fixture.context.insert(Memory(text: liveSource, author: .partner, authorAccountID: "synthetic-partner", mediaID: "p2"))
        try fixture.context.save()
        storeEntry(in: cache, source: liveSource, translated: "雨后的热茶。")

        let loaded = await waitUntil(timeout: 3) {
            TranslationSearchFeeder.shared.termsBySourceHash.count >= 302
        }
        XCTAssertTrue(loaded, "Production async start(cache:) must load all snapshot + concurrent entries")
        XCTAssertEqual(found("晚风", in: fixture), ["p1"])
        XCTAssertEqual(found("热茶", in: fixture), ["p2"])
    }

    func testExistingChineseAndEnglishSearchResultsAndRelevanceRankingStayUnchangedWithTranslations() throws {
        let fixture = try makeFixture()
        let cache = makeCache()
        let m1Text = "Morning coffee by the Synthetic Harbor pier."
        let m2Text = "在合成山顶喝咖啡看云海。"
        fixture.context.insert(Memory(text: m1Text, author: .partner, authorAccountID: "synthetic-partner", mediaID: "p1"))
        fixture.context.insert(Memory(text: m2Text, author: .me, mediaItem: fixture.store.itemsByID["p2"]))
        try fixture.context.save()

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        calendar.locale = Locale(identifier: "en_US")
        func result(_ query: String) -> LibrarySearchIndex.SearchMatchResult? {
            LibrarySearchIndex.matchingResult(
                query: query, store: fixture.store, people: [], personIndex: [:], context: fixture.context, calendar: calendar
            )
        }

        let baselineEN = result("coffee")
        let baselineZH = result("山顶")
        let baselinePlace = result("Synthetic Harbor")
        XCTAssertEqual(baselineEN?.ids, ["p1"])
        XCTAssertEqual(baselineZH?.ids, ["p2"])
        XCTAssertEqual(baselinePlace?.ids, ["p1"])

        // Add translations that don't inject baseline query terms into unrelated photos.
        TranslationSearchFeeder.shared.attach(cache: cache, loadSynchronously: true)
        storeEntry(in: cache, source: m1Text, translated: "清晨在码头旁喝饮品。", from: .english, to: .chineseSimplified)
        storeEntry(in: cache, source: m2Text, translated: "Wolkenmeer auf dem Gipfel beobachtet.", from: .chineseSimplified, to: .german)

        XCTAssertEqual(result("coffee"), baselineEN, "Existing English search results and scores must stay unchanged")
        XCTAssertEqual(result("山顶"), baselineZH, "Existing Chinese search results and scores must stay unchanged")
        XCTAssertEqual(result("Synthetic Harbor"), baselinePlace, "Existing place search results and scores must stay unchanged")
        XCTAssertEqual(found("Wolkenmeer", in: fixture), ["p2"])
    }

    func testPersonNamesAndRelationsAreIsolatedFromTranslations() throws {
        defer { LibraryDecisions.shared.removeObject(forKey: PeopleRelationStore.key) }
        let fixture = try makeFixture()
        let cache = makeCache()
        let lukas = Person(id: "person-lukas", name: "Lukas")
        let xiaoyu = Person(id: "person-xy", name: "林小雨")
        let people = [lukas, xiaoyu]
        let personIndex: [String: Set<String>] = ["p1": [lukas.id], "p2": [xiaoyu.id]]
        PeopleRelationStore.set(.kind(.bestFriend), for: lukas.id)

        // Even if cache holds a translation keyed by a person's name string, Person.name must never consult TranslationCache.
        TranslationSearchFeeder.shared.attach(cache: cache, loadSynchronously: true)
        storeEntry(in: cache, source: "Lukas", translated: "绝不应命中的人名译文")

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        calendar.locale = Locale(identifier: "en_US")
        func searchWithPeople(_ query: String) -> Set<String>? {
            LibrarySearchIndex.matchingIDs(
                query: query, store: fixture.store, people: people, personIndex: personIndex, context: fixture.context, calendar: calendar
            )
        }

        XCTAssertEqual(searchWithPeople("Lukas"), ["p1"])
        XCTAssertEqual(searchWithPeople("闺蜜"), ["p1"])
        XCTAssertEqual(searchWithPeople("林小雨"), ["p2"])
        XCTAssertEqual(searchWithPeople("lxy"), ["p2"])
        XCTAssertEqual(searchWithPeople("绝不应命中的人名译文"), [], "Person names must never be translated or polluted in search")
    }

    func testPruneEvictionIdentityResetAndReentrantObserverWorkWithoutDeadlock() throws {
        let fixture = try makeFixture()
        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("PruneCache", isDirectory: true),
            maxAge: 60
        )
        let source = "Alte Erinnerung am Bahnsteig."
        fixture.context.insert(Memory(text: source, author: .partner, authorAccountID: "synthetic-partner", mediaID: "p1"))
        try fixture.context.save()

        TranslationSearchFeeder.shared.attach(cache: cache, loadSynchronously: true)
        _ = found("Bahnsteig", in: fixture)

        // Reentrant observer reads cache and unsubscribes itself inside callback -> must not deadlock.
        let t0 = Date()
        var reentrantHit: String?
        var reentrantToken: UUID?
        reentrantToken = cache.addChangeObserver { _ in
            reentrantHit = cache.bestEntry(sourceText: source, targetLanguage: .chineseSimplified, now: t0)?.translatedText
            if let token = reentrantToken {
                cache.removeChangeObserver(token)
                reentrantToken = nil
            }
        }

        cache.store(
            result: TranslationResult(id: "old", translatedText: "站台上的旧回忆。", sourceLanguage: .german, targetLanguage: .chineseSimplified, engineTier: .appleHighFidelity, providerDisplayName: "Apple"),
            sourceText: source,
            now: t0
        )
        XCTAssertEqual(reentrantHit, "站台上的旧回忆。")
        XCTAssertEqual(found("站台", in: fixture), ["p1"])

        // 1. Age-based prune evicts expired entry and removes it from search.
        cache.prune(now: t0.addingTimeInterval(120))
        XCTAssertEqual(found("站台", in: fixture), [], "Pruned translation must be removed from LibrarySearchIndex")

        // 2. Identity reset (account switch) clears cache and removes hits from search.
        storeEntry(in: cache, source: source, translated: "换号前译文。")
        XCTAssertEqual(found("换号前", in: fixture), ["p1"])
        _ = cache.reconcileLibraryIdentity(TranslationLibraryIdentity(ownerHash: "account-A"))
        XCTAssertEqual(found("换号前", in: fixture), [], "Library identity reset must clear translated search hits")

        // 3. archiveAside clears cache and removes hits from search.
        storeEntry(in: cache, source: source, translated: "归档前译文。")
        XCTAssertEqual(found("归档前", in: fixture), ["p1"])
        let archiveDir = tempRoot.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        try cache.archiveAside(into: archiveDir)
        XCTAssertEqual(found("归档前", in: fixture), [], "archiveAside must clear translated search hits")
    }

    func testStartSkipsSharedCacheInTestHostAndBatchStoreDefersMainThreadRefold() throws {
        // 1. Under unit-test host, start() must skip shared cache without attaching an observer.
        XCTAssertTrue(TranslationSearchFeeder.skipsSharedCacheInTests)
        let freshFeeder = TranslationSearchFeeder()
        freshFeeder.start()
        XCTAssertFalse(freshFeeder.isObserving, "start() must skip shared cache under test hosts")

        // 2. Batch store on main thread uses budget: 0 (queues rewriteOnly without synchronous refold),
        //    while an immediate exact search drains rewriteOnly and matches right away.
        let fixture = try makeFixture()
        let cache = makeCache()
        let source = "Spaziergang im verschneiten Wald."
        fixture.context.insert(Memory(text: source, author: .partner, authorAccountID: "synthetic-partner", mediaID: "p1"))
        try fixture.context.save()

        TranslationSearchFeeder.shared.attach(cache: cache, loadSynchronously: true)
        XCTAssertEqual(found("verschneiten", in: fixture), ["p1"])
        LibrarySearchIndex.finishReading()

        let changedBefore = LibrarySearchIndex.entriesChanged
        storeEntry(in: cache, source: source, translated: "雪林零阻塞漫步。")
        XCTAssertEqual(
            LibrarySearchIndex.entriesChanged,
            changedBefore,
            "Main-thread cache.store must not synchronously refold SearchCorpus (budget: 0)"
        )
        XCTAssertTrue(LibrarySearchIndex.queueForTests.rewriteOnly.contains("p1"))

        // Immediate search drains rewriteOnly synchronously and finds the new translation.
        XCTAssertEqual(found("零阻塞漫步", in: fixture), ["p1"])
    }

    func testConcurrentReadOnlySnapshotsWithClearAllAndArchiveAsideKeepWriterHealthy() async throws {
        let cache = makeCache()
        let feeder = TranslationSearchFeeder()
        feeder.attach(cache: cache, loadSynchronously: true)
        let archiveDir = tempRoot.appendingPathComponent("ConcurrentArchive", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        for i in 0..<80 {
            storeEntry(in: cache, source: "Vorlauf \(i)", translated: "预置\(i)")
        }

        let readerTask = Task.detached(priority: .utility) {
            for _ in 0..<40 {
                _ = cache.translationSnapshotBySourceHash()
            }
        }
        let writerTask = Task.detached(priority: .userInitiated) {
            for round in 0..<10 {
                cache.store(
                    result: TranslationResult(
                        id: "w-\(round)", translatedText: "写入第\(round)轮",
                        sourceLanguage: .german, targetLanguage: .chineseSimplified,
                        engineTier: .appleHighFidelity, providerDisplayName: "Apple"
                    ),
                    sourceText: "Writer round \(round)"
                )
                if round % 2 == 0 {
                    cache.clearAll()
                } else {
                    try? cache.archiveAside(into: archiveDir)
                }
            }
            cache.clearAll()
        }

        await readerTask.value
        await writerTask.value

        // Primary writer must remain completely healthy after concurrent snapshot/reset stress.
        let postSource = "Nach dem Stresstest am See."
        storeEntry(in: cache, source: postSource, translated: "压测后湖边正常写入。")
        XCTAssertEqual(cache.bestEntry(sourceText: postSource, targetLanguage: .chineseSimplified)?.translatedText, "压测后湖边正常写入。")

        let postHash = TranslationCacheKey.hashText(postSource)
        let converged = await waitUntil(timeout: 2) {
            feeder.termsBySourceHash == [postHash: ["压测后湖边正常写入。"]]
        }
        XCTAssertTrue(converged, "Feeder must hold only post-stress entry with zero resurrected stale data")
    }

    func testExactTranslationSearchDuringPendingFullRead() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        let title = "Alpenüberquerung Sommerreise"
        let trip = Trip(id: "trip-alps", name: title)
        context.insert(trip)
        let ids = (0..<1_600).map { "alps-\($0)" }
        for id in ids {
            let photo = MediaItem(id: id, captureDate: Date(timeIntervalSince1970: 1_715_947_200), tripID: trip.id)
            photo.trip = trip
            context.insert(photo)
        }
        try context.save()
        let store = LibraryStore()
        store.start(context: context)
        TranslationSearchFeeder.shared.attach(cache: makeCache(), loadSynchronously: true)
        func matches(_ query: String) -> Set<String>? {
            LibrarySearchIndex.matchingIDs(query: query, store: store, people: [], personIndex: [:], context: context)
        }
        let translated = "Alpinepass"
        _ = matches(title)
        LibrarySearchIndex.finishReading()
        XCTAssertEqual(matches(title), Set(ids))
        XCTAssertEqual(matches(translated), [])

        // No suspension between the update and the query. The field queue
        // exceeds the typing budget, but existing entries must change now.
        LibrarySearchIndex.installFullReadForTests(ids)
        LibrarySearchIndex.applyTranslationTerms([TranslationCacheKey.hashText(title): [translated]])
        XCTAssertEqual(matches(translated)?.count, ids.count)
        LibrarySearchIndex.finishReading()
        XCTAssertEqual(matches(translated), Set(ids))

        LibrarySearchIndex.installFullReadForTests(ids)
        LibrarySearchIndex.clearTranslationTerms()
        XCTAssertEqual(matches(translated)?.count, 0)
        LibrarySearchIndex.finishReading()
        XCTAssertEqual(matches(translated), [])

        // Reverse the order too. A field read arriving while the bulk
        // rewrite awaits sorting must leave the exact-search obligation intact.
        LibrarySearchIndex.applyTranslationTerms([TranslationCacheKey.hashText(title): [translated]])
        LibrarySearchIndex.enqueueForTests(ids, rewriteOnly: false)
        XCTAssertEqual(matches(translated)?.count, ids.count)
        LibrarySearchIndex.finishReading()
        XCTAssertEqual(matches(translated), Set(ids))
    }

    func testLargeBatchOver256PhotosImmediateSearchNeverDropsDeferredRewrites() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        let cache = makeCache()

        let tripTitle = "Alpenüberquerung Sommerreise"
        let trip = Trip(id: "trip-alps", name: tripTitle)
        context.insert(trip)
        let baseDate = Date(timeIntervalSince1970: 1_715_947_200)
        for i in 0..<300 {
            let item = MediaItem(
                id: String(format: "bulk-%03d", i),
                captureDate: baseDate.addingTimeInterval(Double(i * 60)),
                tripID: trip.id,
                localDayKey: "2024-05-17"
            )
            item.trip = trip
            context.insert(item)
        }
        try context.save()
        let store = LibraryStore()
        store.start(context: context)
        let fixture = Fixture(store: store, context: context)

        TranslationSearchFeeder.shared.attach(cache: cache, loadSynchronously: true)
        XCTAssertEqual(found("Alpenüberquerung", in: fixture).count, 300)
        LibrarySearchIndex.finishReading()

        // 1. Applying translation touches 300 (> 256) photos via budget: 0 -> enqueueInBackground.
        // Yield once so backgroundEnqueueTask enters `await Task.detached` with in-flight batch,
        // then search immediately; `takeRewriteOnly()` must preserve all 300 IDs.
        storeEntry(in: cache, source: tripTitle, translated: "阿尔卑斯徒步夏旅")
        await Task.yield()
        XCTAssertEqual(found("阿尔卑斯徒步", in: fixture).count, 300, "Immediate search must not drop >256 in-flight deferred rewrites")

        // 2. Clearing cache touches 300 (> 256) photos via budget: 0 -> enqueueInBackground.
        // Yield once into `await Task.detached`, then search immediately; zero stale hits may survive.
        cache.clearAll()
        await Task.yield()
        XCTAssertEqual(found("阿尔卑斯徒步", in: fixture), [], "Immediate search after clearAll must drop all >256 stale hits")
    }
}
