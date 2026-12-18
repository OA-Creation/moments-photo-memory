import Foundation
import MomentsCore
import XCTest
@testable import MomentsPhone

private final class PhoneSearchStubTranslationEngine: TranslationEngine, @unchecked Sendable {
    let engineTier: TranslationEngineTier = .appleHighFidelity
    let providerDisplayName: String = "Apple"

    func availability(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationAvailability {
        .installed
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        TranslationResult(
            id: request.id,
            translatedText: "晚上在先斗町吃了热腾腾的拉面。",
            sourceLanguage: request.sourceLanguage,
            targetLanguage: request.targetLanguage,
            engineTier: engineTier,
            providerDisplayName: providerDisplayName
        )
    }
}

private struct PhoneSearchUnavailableCloudEngine: TranslationEngine {
    let engineTier: TranslationEngineTier = .cloudAI(modelID: "")
    let providerDisplayName: String = "Cloud AI (test)"

    func availability(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationAvailability {
        .unsupported
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        throw AIFailure(.notSetUp, detail: "unit test stub")
    }
}

@MainActor
final class PhoneChapterSearchIT3Tests: XCTestCase {
    private var tempRoot: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MomentsPhone-IT3Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        suiteName = "com.moments.phone.tests.it3.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDownWithError() throws {
        PhoneChapterSearchTranslationCache.shared.resetForTests()
        TranslationSearchFeeder.shared.resetForTests()
        defaults.removePersistentDomain(forName: suiteName)
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    func testPhoneRouteChapterCarriesOptionalSearchQuery() {
        let plain: PhoneRoute = .chapter("journeyA")
        let explicitNil: PhoneRoute = .chapter("journeyA", searchQuery: nil)
        let withQuery: PhoneRoute = .chapter("journeyA", searchQuery: "morning")

        XCTAssertEqual(plain, explicitNil)
        XCTAssertNotEqual(plain, withQuery)
        XCTAssertEqual(withQuery, .chapter("journeyA", searchQuery: "morning"))
    }

    func testTranslationLookupReadsCoordinatorCacheAndMatchesTranslatedMemory() async throws {
        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("TranslationCache", isDirectory: true),
            maxAge: 90 * 86_400,
            maxBytes: 20 * 1_024 * 1_024
        )
        let coordinator = TranslationCoordinator(
            engine: PhoneSearchStubTranslationEngine(),
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { PhoneSearchUnavailableCloudEngine() },
            transitionGate: nil
        )
        let germanText = "Am Abend gab es heiße Nudelsuppe in Pontocho."
        let input = TranslationItemInput(id: "mem-partner-1", text: germanText, author: .partner)
        _ = await coordinator.translate(input)

        let cacheHolder = PhoneChapterSearchTranslationCache()
        let terms = await cacheHolder.loadOnceIfNeeded(coordinator: coordinator)
        XCTAssertEqual(cacheHolder.snapshotLoadCount, 1, "First load should scan TranslationCache once off-main")
        let cachedTranslations = chapterSearchTranslatedTerms(for: [germanText], in: terms)
        XCTAssertTrue(cachedTranslations.contains("晚上在先斗町吃了热腾腾的拉面。"))

        // Second lookup on the same session cache must not trigger another SQLite snapshot scan.
        let secondTerms = await cacheHolder.loadOnceIfNeeded(coordinator: coordinator)
        XCTAssertEqual(cacheHolder.snapshotLoadCount, 1, "Cached session terms must not rescan SQLite on repeat calls")
        XCTAssertEqual(secondTerms, terms)

        let session = try PhoneSession.openInMemory(scenario: .threeChapters)
        let photoDate = Date(timeIntervalSince1970: 1_762_257_600)
        let syntheticPhoto = TimelineItemSnapshot(
            id: "P-DE-1",
            date: photoDate,
            placeHint: "Pontocho",
            memories: [
                TimelineMemorySnippet(
                    id: "mem-partner-1",
                    text: germanText,
                    authorRaw: "partner",
                    isOwn: false,
                    memoryID: "mem-partner-1"
                ),
            ],
            dayKey: "2025-11-04"
        )
        let place = TimelinePlace(id: "pl-1", date: photoDate, name: "Pontocho", cityName: "Kyoto", items: [syntheticPhoto])
        let day = TimelineDay(id: "d-1", date: photoDate, events: [.place(place)], memoryKey: "2025-11-04")
        let customChapter = TimelineTrip(
            id: "journeyA",
            name: "京都秋日",
            days: [day],
            startDate: photoDate
        )
        let card = ChapterCard(chapter: customChapter, isShared: true)
        let doc = ChaptersPage.makeSearchDocument(
            for: card,
            chapter: customChapter,
            translatedTermsBySourceHash: terms
        )
        XCTAssertTrue(doc.matches(query: "拉面"), "Chapters search document should match cached translated memory text")

        let result = await PhoneChapterSearchBuilder.matchAsync(
            chapter: customChapter,
            query: "拉面",
            actions: session.actions,
            people: session.people,
            placeNameByPhotoID: ["P-DE-1": "Pontocho"],
            translationCoordinator: coordinator,
            glossary: .empty,
            calendar: Calendar(identifier: .gregorian),
            translationCache: cacheHolder
        )

        XCTAssertEqual(cacheHolder.snapshotLoadCount, 1, "ChapterRead matchAsync must reuse the session translation cache")
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.hits.first?.photoID, "P-DE-1")
        XCTAssertEqual(result.hits.first?.snippet?.isTranslated, true)
        XCTAssertEqual(result.hits.first?.snippet?.isOwn, false)
        XCTAssertEqual(
            result.hits.first?.snippet?.segments.filter(\.isHighlighted).map(\.text),
            ["拉面"]
        )
    }

    func testChaptersSearchControllerDebouncesRapidKeystrokesAndClearsImmediately() async throws {
        let controller = ChaptersSearchController()
        let delay: Duration = .milliseconds(80)

        controller.updateQuery("r", delay: delay)
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(controller.debouncedQuery, "", "Debounce must not fire before delay elapses")

        controller.updateQuery("ra", delay: delay)
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(controller.debouncedQuery, "", "Rapid keystrokes must cancel the previous debounce")

        controller.updateQuery("ramen", delay: delay)
        try await Task.sleep(for: .milliseconds(130))
        XCTAssertEqual(controller.debouncedQuery, "ramen", "Final settled query should publish after debounce")

        // Clearing to empty bypasses debounce immediately.
        controller.updateQuery("   ", delay: delay)
        XCTAssertEqual(controller.debouncedQuery, "")
        XCTAssertNil(controller.matchingChapterIDs)
    }

    func testChaptersSearchControllerMatchesOffMainAndCancelsStaleSearch() async throws {
        let controller = ChaptersSearchController()
        let docA = ChapterSearchDocument(
            chapterID: "cA", title: "Kyoto", placeNames: [], peopleNames: [],
            relationExactWords: [], memoryTexts: ["ramen"], dayKeys: [], startDate: nil, endDate: nil
        )
        let docB = ChapterSearchDocument(
            chapterID: "cB", title: "Osaka", placeNames: [], peopleNames: [],
            relationExactWords: [], memoryTexts: ["coffee"], dayKeys: [], startDate: nil, endDate: nil
        )

        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _ranOffMain = false
            var ranOffMain: Bool { lock.withLock { _ranOffMain } }
            func recordOffMain(_ value: Bool) { lock.withLock { _ranOffMain = value } }
        }
        let flag = FlagBox()

        await controller.evaluate(documents: [docA, docB], query: "ramen", calendar: .autoupdatingCurrent) { docs, q, cal in
            flag.recordOffMain(!Thread.isMainThread)
            return ChaptersSearchController.defaultMatch(documents: docs, query: q, calendar: cal)
        }
        XCTAssertTrue(flag.ranOffMain, "Chapter search matching must execute off the main thread")
        XCTAssertEqual(controller.matchingChapterIDs, ["cA"])

        // Start a slow stale search, then immediately supersede it with a fast newer query.
        let slowTask = Task { @MainActor in
            await controller.evaluate(documents: [docA, docB], query: "ramen", calendar: .autoupdatingCurrent) { docs, q, cal in
                Thread.sleep(forTimeInterval: 0.12)
                return ChaptersSearchController.defaultMatch(documents: docs, query: q, calendar: cal)
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        await controller.evaluate(documents: [docA, docB], query: "coffee", calendar: .autoupdatingCurrent)
        await slowTask.value
        XCTAssertEqual(controller.matchingChapterIDs, ["cB"], "Cancelled stale search must not overwrite newer results")
    }

    func testSearchLocateCopyFormatsSingularAndPlural() {
        let single = ChapterReadSearchLocateCopy.locateHeadline(query: "拉面", count: 1)
        let multiple = ChapterReadSearchLocateCopy.locateHeadline(query: "拉面", count: 4)
        XCTAssertTrue(single.contains("拉面"))
        XCTAssertTrue(single.contains("1"))
        XCTAssertTrue(multiple.contains("拉面"))
        XCTAssertTrue(multiple.contains("4"))
        XCTAssertFalse(ChapterReadSearchLocateCopy.showAllTitle.isEmpty)
    }

    func testBlindBoxSealedPartnerMemoryIsExcludedByOriginalAndTranslatedTextUntilOwnMemoryWritten() async throws {
        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("BlindBoxTranslationCache", isDirectory: true),
            maxAge: 90 * 86_400,
            maxBytes: 20 * 1_024 * 1_024
        )
        let coordinator = TranslationCoordinator(
            engine: PhoneSearchStubTranslationEngine(),
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { PhoneSearchUnavailableCloudEngine() },
            transitionGate: nil
        )
        let germanSecret = "Geheime Nudelsuppe am Abend."
        _ = await coordinator.translate(TranslationItemInput(id: "mem-sealed", text: germanSecret, author: .partner))

        let cacheHolder = PhoneChapterSearchTranslationCache()
        let terms = await cacheHolder.loadOnceIfNeeded(coordinator: coordinator)
        XCTAssertTrue(
            chapterSearchTranslatedTerms(for: [germanSecret], in: terms).contains("晚上在先斗町吃了热腾腾的拉面。"),
            "Precondition: translated text must be cached before testing blind-box exclusion"
        )

        let session = try PhoneSession.openInMemory(scenario: .threeChapters)
        let photoDate = Date(timeIntervalSince1970: 1_762_257_600)
        let sealedPartnerMemory = TimelineMemorySnippet(
            id: "mem-sealed",
            text: germanSecret,
            authorRaw: "partner",
            isOwn: false,
            memoryID: "mem-sealed",
            isSealedUntilBothWritten: true
        )
        let sealedPhoto = TimelineItemSnapshot(
            id: "P-SEALED-1",
            date: photoDate,
            placeHint: "Arashiyama",
            memories: [sealedPartnerMemory],
            dayKey: "2025-11-04"
        )
        let sealedChapter = TimelineTrip(
            id: "journey-sealed",
            name: "岚山漫步",
            days: [TimelineDay(id: "d-s", date: photoDate, events: [.place(TimelinePlace(id: "pl-s", date: photoDate, name: "Arashiyama", cityName: "Kyoto", items: [sealedPhoto]))], memoryKey: "2025-11-04")],
            startDate: photoDate
        )
        let sealedCard = ChapterCard(chapter: sealedChapter, isShared: true)
        let sealedDoc = ChaptersPage.makeSearchDocument(
            for: sealedCard,
            chapter: sealedChapter,
            commentsByMemory: ["mem-sealed": ["Geheimer Kommentar."]],
            translatedTermsBySourceHash: terms
        )
        XCTAssertFalse(sealedDoc.matches(query: "Geheime"), "Sealed blind-box memory must not match by original text on ChaptersPage")
        XCTAssertFalse(sealedDoc.matches(query: "拉面"), "Sealed blind-box memory must not match by translated text on ChaptersPage")
        XCTAssertFalse(sealedDoc.matches(query: "Kommentar"), "Comments on a sealed blind-box memory must not match on ChaptersPage")

        let sealedOriginalHits = await PhoneChapterSearchBuilder.matchAsync(
            chapter: sealedChapter, query: "Geheime", actions: session.actions, people: session.people,
            placeNameByPhotoID: ["P-SEALED-1": "Arashiyama"], translationCoordinator: coordinator,
            glossary: .empty, calendar: Calendar(identifier: .gregorian), translationCache: cacheHolder
        )
        let sealedTranslatedHits = await PhoneChapterSearchBuilder.matchAsync(
            chapter: sealedChapter, query: "拉面", actions: session.actions, people: session.people,
            placeNameByPhotoID: ["P-SEALED-1": "Arashiyama"], translationCoordinator: coordinator,
            glossary: .empty, calendar: Calendar(identifier: .gregorian), translationCache: cacheHolder
        )
        XCTAssertTrue(sealedOriginalHits.isEmpty, "Sealed blind-box memory must not leak original hits in ChapterRead locate mode")
        XCTAssertTrue(sealedTranslatedHits.isEmpty, "Sealed blind-box memory must not leak translated hits in ChapterRead locate mode")

        // Once the local user writes an own memory on the same photo, both original and translated partner text unlock.
        let ownMemory = TimelineMemorySnippet(
            id: "mem-own-unlock",
            text: "My own note.",
            authorRaw: "me",
            isOwn: true,
            memoryID: "mem-own-unlock",
            isSealedUntilBothWritten: false
        )
        let unlockedPhoto = TimelineItemSnapshot(
            id: "P-SEALED-1",
            date: photoDate,
            placeHint: "Arashiyama",
            memories: [ownMemory, sealedPartnerMemory],
            dayKey: "2025-11-04"
        )
        let unlockedChapter = TimelineTrip(
            id: "journey-sealed",
            name: "岚山漫步",
            days: [TimelineDay(id: "d-s", date: photoDate, events: [.place(TimelinePlace(id: "pl-s", date: photoDate, name: "Arashiyama", cityName: "Kyoto", items: [unlockedPhoto]))], memoryKey: "2025-11-04")],
            startDate: photoDate
        )
        let unlockedDoc = ChaptersPage.makeSearchDocument(
            for: ChapterCard(chapter: unlockedChapter, isShared: true),
            chapter: unlockedChapter,
            translatedTermsBySourceHash: terms
        )
        XCTAssertTrue(unlockedDoc.matches(query: "Geheime"), "Unlocked blind-box memory should match by original text")
        XCTAssertTrue(unlockedDoc.matches(query: "拉面"), "Unlocked blind-box memory should match by translated text")

        let unlockedOriginalHits = await PhoneChapterSearchBuilder.matchAsync(
            chapter: unlockedChapter, query: "Geheime", actions: session.actions, people: session.people,
            placeNameByPhotoID: ["P-SEALED-1": "Arashiyama"], translationCoordinator: coordinator,
            glossary: .empty, calendar: Calendar(identifier: .gregorian), translationCache: cacheHolder
        )
        let unlockedTranslatedHits = await PhoneChapterSearchBuilder.matchAsync(
            chapter: unlockedChapter, query: "拉面", actions: session.actions, people: session.people,
            placeNameByPhotoID: ["P-SEALED-1": "Arashiyama"], translationCoordinator: coordinator,
            glossary: .empty, calendar: Calendar(identifier: .gregorian), translationCache: cacheHolder
        )
        XCTAssertEqual(unlockedOriginalHits.hits.map(\.photoID), ["P-SEALED-1"])
        XCTAssertEqual(unlockedTranslatedHits.hits.map(\.photoID), ["P-SEALED-1"])
        XCTAssertEqual(unlockedTranslatedHits.hits.first?.snippet?.isTranslated, true)
    }

    func testNavBarHiderPolicyGuardsTransitionAndRootStack() {
        XCTAssertTrue(ChapterReadSearchNavBarHider.shouldHideNavigationBar(
            viewControllerCount: 2, isNavigationBarHidden: false, isTransitioning: false
        ))
        XCTAssertFalse(ChapterReadSearchNavBarHider.shouldHideNavigationBar(
            viewControllerCount: 1, isNavigationBarHidden: false, isTransitioning: false
        ), "Root view controller must never hide the navigation bar")
        XCTAssertFalse(ChapterReadSearchNavBarHider.shouldHideNavigationBar(
            viewControllerCount: 2, isNavigationBarHidden: false, isTransitioning: true
        ), "Must not fight UIKit mid-transition (e.g. interactive back-swipe)")
        XCTAssertFalse(ChapterReadSearchNavBarHider.shouldHideNavigationBar(
            viewControllerCount: 2, isNavigationBarHidden: true, isTransitioning: false
        ), "Already-hidden navigation bar needs no redundant toggle")
    }

    func testChapterSearchTranslatedTermsMatchesRawAndTrimmedKeysDeduplicated() {
        let raw = "  Herbst in Kyoto  "
        let trimmed = "Herbst in Kyoto"
        let map: [String: [String]] = [
            TranslationCacheKey.hashText(raw): ["京都秋日", "京之秋"],
            TranslationCacheKey.hashText(trimmed): ["京都秋日", "秋游京都"],
        ]
        let resolved = chapterSearchTranslatedTerms(for: [raw], in: map)
        XCTAssertEqual(resolved, ["京都秋日", "京之秋", "秋游京都"])
    }

    func testInMemoryDisplayedTranslationDoesNotHitSQLiteOnColdL0Miss() async throws {
        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("ColdL0Cache", isDirectory: true),
            maxAge: 90 * 86_400,
            maxBytes: 20 * 1_024 * 1_024
        )
        let seederCoordinator = TranslationCoordinator(
            engine: PhoneSearchStubTranslationEngine(),
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { PhoneSearchUnavailableCloudEngine() },
            transitionGate: nil
        )
        let germanText = "Kaltes Bier am Fluss."
        _ = await seederCoordinator.translate(TranslationItemInput(id: "m-cold", text: germanText, author: .partner))

        // Fresh coordinator sharing the same SQLite cache has empty `statesByLookupKey` (cold L0 miss).
        let coldCoordinator = TranslationCoordinator(
            engine: PhoneSearchStubTranslationEngine(),
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { PhoneSearchUnavailableCloudEngine() },
            transitionGate: nil
        )
        XCTAssertTrue(coldCoordinator.statesByLookupKey.isEmpty)
        XCTAssertNil(
            PhoneChapterSearchBuilder.inMemoryDisplayedTranslation(
                text: germanText, isOwn: false, glossary: .empty, coordinator: coldCoordinator
            ),
            "Cold L0 miss must return nil without falling through to coordinator.state(for:) / SQLite"
        )

        // Populated in-memory coordinator returns the displayed translation without touching SQLite.
        XCTAssertEqual(
            PhoneChapterSearchBuilder.inMemoryDisplayedTranslation(
                text: germanText, isOwn: false, glossary: .empty, coordinator: seederCoordinator
            ),
            "晚上在先斗町吃了热腾腾的拉面。"
        )

        // Off-main matchAsync on the cold coordinator still finds & highlights the SQLite-cached translation via the off-main snapshot.
        let session = try PhoneSession.openInMemory(scenario: .threeChapters)
        let photoDate = Date(timeIntervalSince1970: 1_762_257_600)
        let photo = TimelineItemSnapshot(
            id: "P-COLD-1", date: photoDate, placeHint: "Kamogawa",
            memories: [TimelineMemorySnippet(id: "m-cold", text: germanText, authorRaw: "partner", isOwn: false, memoryID: "m-cold")],
            dayKey: "2025-11-04"
        )
        let chapter = TimelineTrip(
            id: "journey-cold", name: "鸭川",
            days: [TimelineDay(id: "d-c", date: photoDate, events: [.place(TimelinePlace(id: "pl-c", date: photoDate, name: "Kamogawa", cityName: "Kyoto", items: [photo]))], memoryKey: "2025-11-04")],
            startDate: photoDate
        )
        let cacheHolder = PhoneChapterSearchTranslationCache()
        let hits = await PhoneChapterSearchBuilder.matchAsync(
            chapter: chapter, query: "拉面", actions: session.actions, people: session.people,
            placeNameByPhotoID: ["P-COLD-1": "Kamogawa"], translationCoordinator: coldCoordinator,
            glossary: .empty, calendar: Calendar(identifier: .gregorian), translationCache: cacheHolder
        )
        XCTAssertEqual(hits.hits.map(\.photoID), ["P-COLD-1"])
        XCTAssertEqual(hits.hits.first?.snippet?.isTranslated, true)
    }
}
