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
        let cachedTranslations = PhoneChapterSearchTranslation.translations(for: germanText, in: terms)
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
            translatedTerms: terms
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
}
