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

        let terms = PhoneChapterSearchTranslation.termsBySourceHash(coordinator: coordinator)
        let cachedTranslations = PhoneChapterSearchTranslation.translations(for: germanText, in: terms)
        XCTAssertTrue(cachedTranslations.contains("晚上在先斗町吃了热腾腾的拉面。"))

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

        let result = PhoneChapterSearchBuilder.match(
            chapter: customChapter,
            query: "拉面",
            actions: session.actions,
            people: session.people,
            placeNameByPhotoID: ["P-DE-1": "Pontocho"],
            translationCoordinator: coordinator,
            glossary: .empty,
            calendar: Calendar(identifier: .gregorian)
        )

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.hits.first?.photoID, "P-DE-1")
        XCTAssertEqual(result.hits.first?.snippet?.isTranslated, true)
        XCTAssertEqual(result.hits.first?.snippet?.isOwn, false)
        XCTAssertEqual(
            result.hits.first?.snippet?.segments.filter(\.isHighlighted).map(\.text),
            ["拉面"]
        )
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
