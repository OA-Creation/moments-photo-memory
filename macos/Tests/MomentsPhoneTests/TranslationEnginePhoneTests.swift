import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

private final class PhoneStubTranslationEngine: TranslationEngine, @unchecked Sendable {
    let engineTier: TranslationEngineTier = .appleHighFidelity
    let providerDisplayName: String = "Apple"
    private let lock = NSLock()
    var availabilityStatus: TranslationAvailability = .installed
    var batchCalls = 0

    func availability(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationAvailability {
        lock.lock()
        defer { lock.unlock() }
        return availabilityStatus
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        try await translateBatch([request])[0]
    }

    func translateBatch(_ requests: [TranslationRequest]) async throws -> [TranslationResult] {
        lock.lock()
        batchCalls += 1
        lock.unlock()
        return requests.map { req in
            TranslationResult(
                id: req.id,
                translatedText: "iPhoneZH(\(req.text))",
                sourceLanguage: req.sourceLanguage,
                targetLanguage: req.targetLanguage,
                engineTier: engineTier,
                providerDisplayName: providerDisplayName
            )
        }
    }
}

private struct PhoneUnavailableCloudEngine: TranslationEngine {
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
final class TranslationEnginePhoneTests: XCTestCase {
    private var tempRoot: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MomentsPhone-TranslationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        suiteName = "com.moments.phone.tests.translation.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    func testSharedCacheAndCoordinatorWorkOnIOSWithBatchPrewarmAndSHA256Invalidation() async {
        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("TranslationCache", isDirectory: true),
            maxAge: 90 * 86_400,
            maxBytes: 20 * 1_024 * 1_024
        )
        let engine = PhoneStubTranslationEngine()
        let coordinator = TranslationCoordinator(
            engine: engine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { PhoneUnavailableCloudEngine() },
            transitionGate: nil
        )

        XCTAssertTrue(coordinator.isAutoTranslateEnabled)

        let items = [
            TranslationItemInput(id: "p1", text: "Wir haben heute Abend zusammen gekocht und gelacht.", author: .partner),
            TranslationItemInput(id: "p2", text: "Der Sonnenuntergang über dem Wasser war unglaublich schön.", author: .partner),
        ]

        let firstRun = await coordinator.prewarmChapter(items, waitForTransition: false)
        XCTAssertEqual(engine.batchCalls, 1)
        XCTAssertEqual(firstRun["p1"]?.translatedResult?.translatedText, "iPhoneZH(\(items[0].text))")
        XCTAssertEqual(firstRun["p2"]?.translatedResult?.translatedText, "iPhoneZH(\(items[1].text))")

        // L0 cache hit on re-run avoids calling engine again.
        _ = await coordinator.prewarmChapter(items, waitForTransition: false)
        XCTAssertEqual(engine.batchCalls, 1)

        // Source text edit invalidates hash and retranslates automatically.
        let edited = TranslationItemInput(
            id: "p1",
            text: "Wir haben heute Abend zusammen gekocht und lange geredet.",
            author: .partner
        )
        XCTAssertNil(coordinator.cachedTranslation(for: edited))
        let updated = await coordinator.translate(edited)
        XCTAssertEqual(updated.translatedResult?.translatedText, "iPhoneZH(\(edited.text))")
        XCTAssertEqual(engine.batchCalls, 2)
    }

    func testPhoneSettingsDecoupledFromAIAndAccountSwitchClearsCache() throws {
        // AI organizing disabled does not disable automatic translation.
        defaults.set(false, forKey: AISettings.enabledKey)
        XCTAssertTrue(TranslationSettings.isAutoTranslateEnabled(in: defaults))

        let storeFolder = tempRoot.appendingPathComponent("PhoneStore", isDirectory: true)
        try FileManager.default.createDirectory(at: storeFolder, withIntermediateDirectories: true)
        let ownerURL = storeFolder.appendingPathComponent("Moments.store-owner")
        try Data("phone-account-1".utf8).write(to: ownerURL)

        let cache = TranslationCache(directoryURL: TranslationCache.directoryURL(storeFolder: storeFolder))
        // Initial bind on empty cache records account-1 without clearing.
        XCTAssertFalse(cache.reconcileLibraryIdentity(storeFolder: storeFolder, defaults: defaults))

        let key = TranslationCacheKey(
            sourceText: "Bis morgen!",
            targetLanguage: .chineseSimplified,
            engineTier: .appleHighFidelity
        )
        cache.store(key: key, sourceLanguage: .german, translatedText: "明天见！", providerDisplayName: "Apple")
        XCTAssertFalse(cache.reconcileLibraryIdentity(storeFolder: storeFolder, defaults: defaults))
        XCTAssertEqual(cache.count, 1)

        // Switching iCloud account on phone clears stale cache entries.
        try Data("phone-account-2".utf8).write(to: ownerURL, options: .atomic)
        XCTAssertTrue(cache.reconcileLibraryIdentity(storeFolder: storeFolder, defaults: defaults))
        XCTAssertEqual(cache.count, 0)
    }

    func testPhoneEngineNeverAutoDownloadsWhenPackIsSupportedButNotInstalled() async {
        let engine = PhoneStubTranslationEngine()
        engine.availabilityStatus = .supported
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("NoAutoDownload", isDirectory: true))
        var prepareCalls = 0

        let coordinator = TranslationCoordinator(
            engine: engine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            languagePackPreparer: { _, _ in prepareCalls += 1 },
            cloudEngineProvider: { PhoneUnavailableCloudEngine() },
            transitionGate: nil
        )

        let item = TranslationItemInput(
            id: "p-de",
            text: "Es regnet heute den ganzen Tag in München.",
            author: .partner
        )
        let state = await coordinator.translate(item)
        XCTAssertEqual(state, .needsLanguagePack(source: .german, target: .chineseSimplified))
        XCTAssertEqual(prepareCalls, 0)
        XCTAssertEqual(engine.batchCalls, 0)
    }

    func testWritingPagePartnerTranslationItemsExcludeOwnMemoriesAndOwnComments() {
        let memories: [WritingMemoryItem] = [
            WritingMemoryItem(
                id: "own-1",
                memoryID: "mem-own",
                text: "Best hot cocoa by the river!",
                isOwn: true,
                isUnsent: false,
                isOpened: false
            ),
            WritingMemoryItem(
                id: "partner-1",
                memoryID: "mem-partner",
                text: "Am Kamogawa war der Wind etwas kühl.",
                isOwn: false,
                isUnsent: false,
                isOpened: true
            ),
        ]
        let now = Date()
        let commentsByMemoryID: [String: [PhoneComment]] = [
            "mem-own": [
                PhoneComment(
                    id: "c-partner-on-own",
                    memoryID: "mem-own",
                    parentCommentID: nil,
                    text: "Nächstes Mal nehmen wir noch Zimtschnecken mit!",
                    isOwn: false,
                    createdAt: now,
                    updatedAt: now
                ),
                PhoneComment(
                    id: "c-own-reply",
                    memoryID: "mem-own",
                    parentCommentID: "c-partner-on-own",
                    text: "Deal!",
                    isOwn: true,
                    createdAt: now.addingTimeInterval(60),
                    updatedAt: now.addingTimeInterval(60)
                ),
            ],
            "mem-partner": [
                PhoneComment(
                    id: "c-partner-root",
                    memoryID: "mem-partner",
                    parentCommentID: nil,
                    text: "Und die Laternen gingen kurz darauf an.",
                    isOwn: false,
                    createdAt: now,
                    updatedAt: now
                ),
            ],
        ]

        let items = PhoneWritingTranslationSupport.partnerTranslationItems(
            memories: memories,
            commentsByMemoryID: { commentsByMemoryID[$0] ?? [] }
        )

        XCTAssertEqual(items.map(\.id), ["c-partner-on-own", "mem-partner", "c-partner-root"])
        XCTAssertTrue(items.allSatisfy { $0.author == .partner })
    }

    func testWritingPageMissingLanguagePackPromptsOnlyFirstItemAndDownloadRetriesWholePage() async throws {
        let engine = PhoneStubTranslationEngine()
        engine.availabilityStatus = .supported
        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("WritingMissingPack", isDirectory: true)
        )
        var prepareCalls = 0

        let coordinator = TranslationCoordinator(
            engine: engine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            languagePackPreparer: { _, _ in
                prepareCalls += 1
                engine.availabilityStatus = .installed
            },
            cloudEngineProvider: { PhoneUnavailableCloudEngine() },
            transitionGate: nil
        )

        let memories: [WritingMemoryItem] = [
            WritingMemoryItem(
                id: "partner-1",
                memoryID: "mem-partner",
                text: "Am Kamogawa war der Wind etwas kühl, aber der heiße Kakao war wunderbar.",
                isOwn: false,
                isUnsent: false,
                isOpened: false
            ),
        ]
        let now = Date()
        let comments: [PhoneComment] = [
            PhoneComment(
                id: "c-1",
                memoryID: "mem-partner",
                parentCommentID: nil,
                text: "Nächstes Mal nehmen wir noch Zimtschnecken mit!",
                isOwn: false,
                createdAt: now,
                updatedAt: now
            ),
            PhoneComment(
                id: "c-2",
                memoryID: "mem-partner",
                parentCommentID: "c-1",
                text: "Kurz vor Sonnenuntergang riss der Himmel wieder auf.",
                isOwn: false,
                createdAt: now.addingTimeInterval(30),
                updatedAt: now.addingTimeInterval(30)
            ),
        ]

        let pageItems = PhoneWritingTranslationSupport.partnerTranslationItems(
            memories: memories,
            commentsByMemoryID: { $0 == "mem-partner" ? comments : [] }
        )
        XCTAssertEqual(pageItems.map(\.id), ["mem-partner", "c-1", "c-2"])

        for item in pageItems {
            let state = await coordinator.translate(item)
            XCTAssertEqual(state, .needsLanguagePack(source: .german, target: .chineseSimplified))
        }

        // Only the first missing-pack item on the page displays the inline download prompt.
        let firstMissing = PhoneWritingTranslationSupport.firstMissingLanguagePackItemID(
            in: pageItems,
            coordinator: coordinator
        )
        XCTAssertEqual(firstMissing, "mem-partner")
        XCTAssertTrue(PhoneWritingTranslationSupport.showsLanguagePackPrompt(for: "mem-partner", firstMissingItemID: firstMissing))
        XCTAssertFalse(PhoneWritingTranslationSupport.showsLanguagePackPrompt(for: "c-1", firstMissingItemID: firstMissing))
        XCTAssertFalse(PhoneWritingTranslationSupport.showsLanguagePackPrompt(for: "c-2", firstMissingItemID: firstMissing))

        // Tapping download on that first item prepares the pack once and retries the whole page.
        try await PhoneWritingTranslationSupport.downloadLanguagePackAndRetryPage(
            from: .german,
            to: .chineseSimplified,
            pageItems: pageItems,
            coordinator: coordinator
        )

        XCTAssertEqual(prepareCalls, 1)
        for item in pageItems {
            XCTAssertEqual(
                coordinator.state(for: item).translatedResult?.translatedText,
                "iPhoneZH(\(item.text))"
            )
        }
        XCTAssertNil(
            PhoneWritingTranslationSupport.firstMissingLanguagePackItemID(
                in: pageItems,
                coordinator: coordinator
            )
        )
    }

    func testWritingPageGuidanceUsesIPhoneAISettingsPathAndScopedContext() {
        let message = PhoneTranslationGuidance.aiNotConfiguredMessage
        let actionTitle = PhoneTranslationGuidance.aiNotConfiguredActionTitle
        let aiSectionTitle = String(localized: "Organize with AI")

        XCTAssertFalse(message.isEmpty)
        XCTAssertTrue(actionTitle.contains(aiSectionTitle), "expected iPhone AI section title in \(actionTitle)")
        XCTAssertFalse(actionTitle.contains("AI & Films"), "iPhone guidance must not reference Mac's AI & Films tab")

        let block = TranslatedTextBlock(
            itemID: "mem-partner",
            text: "Am Kamogawa war der Wind etwas kühl.",
            author: .partner,
            showsLanguagePackPrompt: false,
            aiNotConfiguredMessage: message,
            aiNotConfiguredActionTitle: actionTitle
        )
        XCTAssertFalse(block.showsLanguagePackPrompt)
        XCTAssertEqual(block.aiNotConfiguredMessage, message)
        XCTAssertEqual(block.aiNotConfiguredActionTitle, actionTitle)

        let now = Date()
        let replies = [
            PhoneComment(id: "c1", memoryID: "mem-partner", parentCommentID: nil, text: "Ja, sehr schön!", isOwn: false, createdAt: now, updatedAt: now),
            PhoneComment(id: "c2", memoryID: "mem-partner", parentCommentID: "c1", text: "Me too!", isOwn: true, createdAt: now.addingTimeInterval(10), updatedAt: now.addingTimeInterval(10)),
        ]
        let context = PhoneWritingTranslationSupport.memoryContext(
            memoryID: "mem-partner",
            comments: replies,
            coarsePlaceName: "Kyoto"
        )
        XCTAssertEqual(context.coarsePlaceName, "Kyoto")
        XCTAssertEqual(context.authorRoleDescription, "partner memory")
        XCTAssertEqual(context.surroundingComments, ["Ja, sehr schön!", "Me too!"])

        XCTAssertEqual(PhoneAuthorInlineAvatar.initial(for: "lina"), "L")
        XCTAssertEqual(PhoneAuthorInlineAvatar.initial(for: "  对方 "), "对")
        XCTAssertEqual(PhoneAuthorInlineAvatar.initial(for: "我"), "我")
        XCTAssertEqual(PhoneAuthorInlineAvatar.initial(for: "   "), "")

        // EarlierVersionsSheet translates partner revisions and keeps own revisions untouched.
        XCTAssertTrue(EarlierVersionsTranslationRule.shouldTranslate(isOwn: false))
        XCTAssertFalse(EarlierVersionsTranslationRule.shouldTranslate(isOwn: true))
        XCTAssertEqual(EarlierVersionsTranslationRule.currentItemID(memoryID: "mem-1"), "earlier.current.mem-1")
        XCTAssertEqual(EarlierVersionsTranslationRule.revisionItemID(versionID: "rev-1"), "earlier.revision.rev-1")
    }

    func testInMemoryPhoneSessionUsesNoOpAndUnavailableCloudEngines() async throws {
        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
        let input = TranslationItemInput(
            id: "noop-test",
            text: "Am Kamogawa war der Wind etwas kühl.",
            author: .partner
        )
        let state = await session.translationCoordinator.translate(input, targetLanguage: .chineseSimplified)
        XCTAssertEqual(
            state,
            .unsupported(source: .german, target: .chineseSimplified),
            "in-memory test session must use no-op engine, never real AppleTranslationEngine"
        )

        do {
            _ = try await session.translationCoordinator.refineWithCloudAI(
                input,
                context: nil,
                targetLanguage: .chineseSimplified
            )
            XCTFail("in-memory test session must never call real CloudAITranslationEngine")
        } catch let error as TranslationEngineError {
            guard case .engineUnavailable = error else {
                XCTFail("unexpected TranslationEngineError: \(error)")
                return
            }
        }
    }

    func testChapterTitleTranslationShowsOriginalCaptionOnlyForPartnerNamedChapters() async {
        // Ownership resolution rule: explicit updatedBy wins; otherwise shared chapters
        // received from partner count as partner-named while own chapters stay untouched.
        XCTAssertTrue(
            PhoneActions.isPartnerNamedChapter(updatedBy: "partner-account", isShared: true, isShareOwner: true)
        )
        XCTAssertFalse(
            PhoneActions.isPartnerNamedChapter(updatedBy: MomentsAccount.localID, isShared: true, isShareOwner: false)
        )
        XCTAssertTrue(
            PhoneActions.isPartnerNamedChapter(updatedBy: nil, isShared: true, isShareOwner: false)
        )
        XCTAssertFalse(
            PhoneActions.isPartnerNamedChapter(updatedBy: nil, isShared: true, isShareOwner: true)
        )
        XCTAssertFalse(
            PhoneActions.isPartnerNamedChapter(updatedBy: nil, isShared: false, isShareOwner: false)
        )

        let engine = PhoneStubTranslationEngine()
        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("ChapterTitle", isDirectory: true)
        )
        let coordinator = TranslationCoordinator(
            engine: engine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { PhoneUnavailableCloudEngine() },
            transitionGate: nil
        )
        let glossary = PhoneTranslationGlossary.make(
            people: [],
            myName: "Alex",
            partnerName: "Lina"
        )
        let rawTitle = "Herbst in Kyoto mit dir"
        let titleItemID = ChapterReadTranslationSupport.chapterTitleItemID(
            for: "trip-kyoto",
            fallbackTitle: rawTitle
        )
        XCTAssertEqual(titleItemID, "trip.title.trip-kyoto")

        // Before translation, no "Original: …" caption is shown.
        XCTAssertNil(
            ChapterReadTranslationSupport.originalTitleCaption(
                rawTitle: rawTitle,
                chapterID: "trip-kyoto",
                isPartnerNamedTitle: true,
                glossary: glossary,
                coordinator: coordinator
            )
        )

        _ = await coordinator.translate(
            TranslationItemInput(
                id: titleItemID,
                text: rawTitle,
                author: .partner,
                glossary: glossary
            )
        )

        // Own chapter title never translates or shows an original-title caption.
        XCTAssertEqual(
            ChapterReadTranslationSupport.resolvedChapterTitle(
                rawTitle: rawTitle,
                chapterID: "trip-kyoto",
                isPartnerNamedTitle: false,
                glossary: glossary,
                coordinator: coordinator
            ),
            rawTitle
        )
        XCTAssertNil(
            ChapterReadTranslationSupport.originalTitleCaption(
                rawTitle: rawTitle,
                chapterID: "trip-kyoto",
                isPartnerNamedTitle: false,
                glossary: glossary,
                coordinator: coordinator
            )
        )

        // Partner-named chapter title resolves to translated text (shared by Recent
        // unwritten cards & ChapterRead) and shows the localized "Original: <title>" caption.
        XCTAssertEqual(
            ChapterReadTranslationSupport.resolvedChapterTitle(
                rawTitle: rawTitle,
                chapterID: "trip-kyoto",
                isPartnerNamedTitle: true,
                glossary: glossary,
                coordinator: coordinator
            ),
            "iPhoneZH(\(rawTitle))"
        )
        let caption = ChapterReadTranslationSupport.originalTitleCaption(
            rawTitle: rawTitle,
            chapterID: "trip-kyoto",
            isPartnerNamedTitle: true,
            glossary: glossary,
            coordinator: coordinator
        )
        XCTAssertNotNil(caption)
        XCTAssertTrue(caption?.contains(rawTitle) == true, "expected raw title in caption: \(String(describing: caption))")

        // Turning auto-translate off returns raw title and suppresses the caption cleanly.
        coordinator.setAutoTranslateEnabled(false)
        XCTAssertEqual(
            ChapterReadTranslationSupport.resolvedChapterTitle(
                rawTitle: rawTitle,
                chapterID: "trip-kyoto",
                isPartnerNamedTitle: true,
                glossary: glossary,
                coordinator: coordinator
            ),
            rawTitle
        )
        XCTAssertNil(
            ChapterReadTranslationSupport.originalTitleCaption(
                rawTitle: rawTitle,
                chapterID: "trip-kyoto",
                isPartnerNamedTitle: true,
                glossary: glossary,
                coordinator: coordinator
            )
        )

        // Whole-chapter memories use a light card with same-line trailing footnote
        // only when a translation footnote is present; day memories stay uncarded.
        XCTAssertTrue(ChapterReadTripMemoryCardRule.usesLightCard(for: .trip))
        XCTAssertFalse(ChapterReadTripMemoryCardRule.usesLightCard(for: .day))
        XCTAssertFalse(ChapterReadTripMemoryCardRule.showsTrailingFootnote(.none))
        XCTAssertTrue(
            ChapterReadTripMemoryCardRule.showsTrailingFootnote(
                .showingTranslation(providerDisplayName: "Apple", sourceLanguage: .german)
            )
        )
    }

    func testChapterReadMissingLanguagePackDeduplicatesToFirstItemPerPageWithoutSubscribingParent() async {
        let engine = PhoneStubTranslationEngine()
        engine.availabilityStatus = .supported
        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("ChapterReadDedup", isDirectory: true)
        )
        let coordinator = TranslationCoordinator(
            engine: engine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { PhoneUnavailableCloudEngine() },
            transitionGate: nil
        )

        let items: [TranslationItemInput] = [
            TranslationItemInput(id: "trip-mem-1", text: "Fünf ganze Tage kaum aufs Handy geschaut.", author: .partner),
            TranslationItemInput(id: "photo-mem-1", text: "Am Kamogawa war der Wind etwas kühl.", author: .partner),
            TranslationItemInput(id: "comment-1", text: "Nächsten Herbst kommen wir wieder.", author: .partner),
        ]
        for item in items {
            let state = await coordinator.translate(item)
            XCTAssertEqual(state, .needsLanguagePack(source: .german, target: .chineseSimplified))
        }

        XCTAssertTrue(
            ChapterReadTranslationSupport.showsLanguagePackPrompt(
                for: "trip-mem-1",
                in: items,
                coordinator: coordinator
            )
        )
        XCTAssertFalse(
            ChapterReadTranslationSupport.showsLanguagePackPrompt(
                for: "photo-mem-1",
                in: items,
                coordinator: coordinator
            )
        )
        XCTAssertFalse(
            ChapterReadTranslationSupport.showsLanguagePackPrompt(
                for: "comment-1",
                in: items,
                coordinator: coordinator
            )
        )

        // Task key on RecentUnwrittenCardChip changes on defaultEngine and languagePackRevision.
        let keyApple0 = RecentUnwrittenCardTranslationRule.taskKey(
            chapterID: "journeyB",
            chapterName: "Herbst in Kyoto",
            isPartnerNamedChapter: true,
            targetLanguageCode: "zh-Hans",
            isAutoTranslateEnabled: true,
            defaultEngine: .apple,
            glossaryFingerprint: "none",
            languagePackRevision: 0
        )
        let keyCloud0 = RecentUnwrittenCardTranslationRule.taskKey(
            chapterID: "journeyB",
            chapterName: "Herbst in Kyoto",
            isPartnerNamedChapter: true,
            targetLanguageCode: "zh-Hans",
            isAutoTranslateEnabled: true,
            defaultEngine: .cloudAI,
            glossaryFingerprint: "none",
            languagePackRevision: 0
        )
        let keyApple1 = RecentUnwrittenCardTranslationRule.taskKey(
            chapterID: "journeyB",
            chapterName: "Herbst in Kyoto",
            isPartnerNamedChapter: true,
            targetLanguageCode: "zh-Hans",
            isAutoTranslateEnabled: true,
            defaultEngine: .apple,
            glossaryFingerprint: "none",
            languagePackRevision: 1
        )
        XCTAssertNotEqual(keyApple0, keyCloud0)
        XCTAssertNotEqual(keyApple0, keyApple1)
    }

    func testRecentUpdateRowUsesCompactPureTranslationWithoutFootnoteOrMenu() {
        let standardPresentation = RecentUpdateTranslationSupport.presentation(isAccessibilitySize: false)
        XCTAssertEqual(standardPresentation, .compact(lineLimit: 2))
        XCTAssertEqual(
            RecentUpdateTranslationSupport.presentation(isAccessibilitySize: true),
            .compact(lineLimit: 3)
        )

        let result = TranslationResult(
            id: "recent-1",
            translatedText: "鸭川旁边的风有点凉，但手里捧着热可可就笑出声了。",
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified,
            engineTier: .appleHighFidelity,
            providerDisplayName: "Apple"
        )
        let model = TranslatedTextDisplayModel.make(
            originalText: "Am Kamogawa war der Wind etwas kühl, aber mit dem heißen Kakao mussten wir lachen.",
            author: .partner,
            presentation: standardPresentation,
            state: .translated(result),
            isAutoTranslateEnabled: true,
            showingOriginal: false,
            isDownloadingPack: false,
            isRefiningWithAI: false,
            notice: .none
        )

        XCTAssertEqual(model.renderedText, result.translatedText)
        XCTAssertEqual(model.footnote, .none)
        XCTAssertFalse(model.showsContextMenu)
        XCTAssertFalse(model.showsRefineWithAIAction)

        let item = RecentUpdateRow.Single(
            id: "recent-1",
            kind: .comment,
            chapterID: "trip-kyoto",
            chapterName: "Kyoto",
            photoID: "p-1",
            memoryID: "m-1",
            preview: "Nächstes Mal nehmen wir noch Zimtschnecken mit!",
            date: Date(),
            isUnread: true
        )
        let context = RecentUpdateTranslationSupport.context(for: item)
        XCTAssertEqual(context.authorRoleDescription, "partner reply")
        XCTAssertEqual(context.coarsePlaceName, "Kyoto")
    }

    func testPhoneTranslationGlossaryProtectsPeopleNamesAndFiltersFallbackLabels() {
        let entries: [PhonePeople.Entry] = [
            PhonePeople.Entry(id: "p1", name: "Lina", photoCount: 12, relation: nil, avatarFileURL: nil),
            PhonePeople.Entry(id: "p2", name: "Momo", photoCount: 4, relation: nil, avatarFileURL: nil),
        ]
        let glossary = PhoneTranslationGlossary.make(
            people: entries,
            myName: "Me",
            partnerName: "Linchen"
        )
        XCTAssertEqual(Set(glossary.personNames), Set(["Lina", "Momo"]))
        XCTAssertEqual(glossary.nicknames, ["Linchen"])
        XCTAssertFalse(glossary.nicknames.contains("Me"))

        let items = PhoneWritingTranslationSupport.partnerTranslationItems(
            memories: [
                WritingMemoryItem(
                    id: "partner-1",
                    memoryID: "mem-1",
                    text: "Lina und Momo am Fluss.",
                    isOwn: false,
                    isUnsent: false,
                    isOpened: false
                ),
            ],
            glossary: glossary,
            commentsByMemoryID: { _ in [] }
        )
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].glossary, glossary)
    }

    func testPhoneSessionOpenOwnReusesSharedTranslationCacheForLiveStoreFolder() async throws {
        let libraryFolder = tempRoot.appendingPathComponent("LivePhoneLibrary", isDirectory: true)
        let sharedCache = TranslationCache(
            directoryURL: TranslationCache.directoryURL(storeFolder: libraryFolder)
        )
        let library = PhoneLibrary(folder: libraryFolder)
        let session = try await PhoneSession.openOwn(
            library: library,
            defaults: defaults,
            lookUp: { .signedOut },
            translationCacheDirectoryMatch: TranslationCache.directoryURL(storeFolder: libraryFolder),
            sharedTranslationCache: { sharedCache }
        )

        XCTAssertTrue(
            session.translationCoordinator.cache === sharedCache,
            "PhoneSession.openOwn must share the exact TranslationCache instance used by TranslationSyncBridge and TranslationSearchFeeder"
        )

        // Prewarming through a bridge backed by the same cache must hit L0 memory in session.translationCoordinator.cache
        // and notify an attached TranslationSearchFeeder immediately.
        let feeder = TranslationSearchFeeder()
        feeder.attach(cache: sharedCache, loadSynchronously: true)
        defer { feeder.detach(clearIndex: false) }

        let bridge = TranslationSyncBridge(
            engine: PhoneStubTranslationEngine(),
            cache: sharedCache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            transitionGate: nil
        )
        let source = "Wir haben heute am See Kaffee getrunken."
        let arrival = SyncArrival(kind: .memory, recordID: "m-phone-shared", memoryID: "m-phone-shared", text: source)
        let outcome = await bridge.prewarm(arrivals: [arrival], defaults: defaults, waitForTransition: false)
        XCTAssertEqual(outcome.translatedCount, 1)

        let readsBefore = session.translationCoordinator.cache.sqliteReadCount
        let hit = session.translationCoordinator.cache.bestEntry(
            sourceText: source,
            targetLanguage: .chineseSimplified,
            glossary: bridge.effectiveGlossary(defaults: defaults)
        )
        XCTAssertNotNil(hit)
        XCTAssertEqual(session.translationCoordinator.cache.sqliteReadCount, readsBefore)
        XCTAssertFalse(feeder.termsBySourceHash[TranslationCacheKey.hashText(source)]?.isEmpty ?? true)

        // Production path check: defaultStoreFolder resolves to the shared cache, while an unrelated temp folder stays isolated.
        let liveStoreFolder = MomentsPersistence.defaultStoreFolder()
        let resolvedLive = PhoneSession.resolveTranslationCache(
            forStoreFolder: liveStoreFolder,
            liveDirectoryURL: TranslationCache.directoryURL(storeFolder: liveStoreFolder),
            sharedCache: { sharedCache }
        )
        XCTAssertTrue(resolvedLive === sharedCache)

        let isolatedFolder = tempRoot.appendingPathComponent("IsolatedPhoneLibrary", isDirectory: true)
        let resolvedIsolated = PhoneSession.resolveTranslationCache(
            forStoreFolder: isolatedFolder,
            liveDirectoryURL: TranslationCache.directoryURL(storeFolder: liveStoreFolder),
            sharedCache: { sharedCache }
        )
        XCTAssertFalse(resolvedIsolated === sharedCache)
    }

    func testPhonePeopleRefreshSyncsProtectedGlossaryToBridgeAndMatchesViewCacheKey() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let lina = Person(name: "Lina")
        let hidden = Person(name: "HiddenPerson", hidden: true)
        context.insert(lina)
        context.insert(hidden)
        try context.save()

        defaults.set("Alex", forKey: AuthorNames.myNameKey)
        defaults.set("Linchen", forKey: AuthorNames.partnerNameKey)

        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("PhonePeopleGlossaryCache", isDirectory: true)
        )
        let bridge = TranslationSyncBridge(
            engine: PhoneStubTranslationEngine(),
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            transitionGate: nil
        )

        let store = LibraryStore()
        store.start(context: context)
        let phonePeople = PhonePeople(
            store: store,
            context: context,
            avatars: nil,
            authorNamesDefaults: defaults
        )
        phonePeople.onProtectedGlossaryChanged = { glossary in
            bridge.updateProtectedGlossary(glossary)
        }
        phonePeople.refresh()

        let viewGlossary = phonePeople.translationGlossary(myName: "Alex", partnerName: "Linchen")
        let bridgeGlossary = bridge.effectiveGlossary(defaults: defaults)
        XCTAssertEqual(bridgeGlossary.personNames, ["Lina"])
        XCTAssertFalse(bridgeGlossary.personNames.contains("HiddenPerson"))
        XCTAssertEqual(bridgeGlossary.fingerprint, viewGlossary.fingerprint)

        // Prewarm through bridge and verify PhonePeople's view glossary hits L0 cache directly.
        let source = "Lina hat uns heute am Bahnhof abgeholt."
        let arrival = SyncArrival(kind: .memory, recordID: "m-iphone-glossary", memoryID: "m-iphone-glossary", text: source)
        let outcome = await bridge.prewarm(arrivals: [arrival], defaults: defaults, waitForTransition: false)
        XCTAssertEqual(outcome.translatedCount, 1)

        let readsBefore = cache.sqliteReadCount
        let hit = cache.bestEntry(sourceText: source, targetLanguage: .chineseSimplified, glossary: viewGlossary)
        XCTAssertNotNil(hit)
        XCTAssertEqual(cache.sqliteReadCount, readsBefore)

        // Renaming the person and refreshing updates the bridge glossary and keeps L0 key parity.
        lina.name = "Lina M."
        try context.save()
        phonePeople.refresh()

        let updatedViewGlossary = phonePeople.translationGlossary(myName: "Alex", partnerName: "Linchen")
        let updatedBridgeGlossary = bridge.effectiveGlossary(defaults: defaults)
        XCTAssertEqual(updatedBridgeGlossary.personNames, ["Lina M."])
        XCTAssertEqual(updatedBridgeGlossary.fingerprint, updatedViewGlossary.fingerprint)
    }

    func testChapterSearchDocumentMatchesCachedCrossLanguageTranslationsFromFeeder() {
        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("ChapterSearchFeederCache", isDirectory: true)
        )
        let feeder = TranslationSearchFeeder()
        feeder.attach(cache: cache, loadSynchronously: true)
        defer { feeder.detach(clearIndex: false) }

        let initialRevision = feeder.revision
        let germanMemory = "Heißer Kakao am Kamogawa in Kyoto."
        let chineseTitle = "京都樱花"

        let docWithoutTranslations = ChapterSearchDocument(
            chapterID: "trip-1",
            title: chineseTitle,
            placeNames: ["Kyoto"],
            peopleNames: [],
            relationExactWords: [],
            memoryTexts: [germanMemory],
            dayKeys: ["2026-04-02"],
            startDate: nil,
            endDate: nil
        )
        XCTAssertFalse(docWithoutTranslations.matches(query: "热可可"))
        XCTAssertFalse(docWithoutTranslations.matches(query: "Kirschblüte"))

        cache.store(
            result: TranslationResult(
                id: "m-1",
                translatedText: "京都鸭川的热可可。",
                sourceLanguage: .german,
                targetLanguage: .chineseSimplified,
                engineTier: .appleHighFidelity,
                providerDisplayName: "Apple"
            ),
            sourceText: germanMemory
        )
        cache.store(
            result: TranslationResult(
                id: "t-1",
                translatedText: "Kirschblüte in Kyoto",
                sourceLanguage: .chineseSimplified,
                targetLanguage: .german,
                engineTier: .appleHighFidelity,
                providerDisplayName: "Apple"
            ),
            sourceText: chineseTitle
        )

        XCTAssertGreaterThan(feeder.revision, initialRevision)

        let docWithTranslations = ChapterSearchDocument(
            chapterID: "trip-1",
            title: chineseTitle,
            placeNames: ["Kyoto"],
            peopleNames: [],
            relationExactWords: [],
            memoryTexts: [germanMemory],
            dayKeys: ["2026-04-02"],
            startDate: nil,
            endDate: nil,
            translatedTermsBySourceHash: feeder.termsBySourceHash
        )
        XCTAssertTrue(docWithTranslations.matches(query: "热可可"), "Chinese query must match German memory via TranslationSearchFeeder")
        XCTAssertTrue(docWithTranslations.matches(query: "Kirschblüte"), "German query must match Chinese chapter title via TranslationSearchFeeder")

        let revisionBeforeClear = feeder.revision
        cache.clearAll()
        XCTAssertGreaterThan(feeder.revision, revisionBeforeClear)

        let docAfterClear = ChapterSearchDocument(
            chapterID: "trip-1",
            title: chineseTitle,
            placeNames: ["Kyoto"],
            peopleNames: [],
            relationExactWords: [],
            memoryTexts: [germanMemory],
            dayKeys: ["2026-04-02"],
            startDate: nil,
            endDate: nil,
            translatedTermsBySourceHash: feeder.termsBySourceHash
        )
        XCTAssertFalse(docAfterClear.matches(query: "热可可"), "Cleared translation cache must no longer match stale translation terms")
    }

    func testMomentsGridProjectionAndAsyncControllerMatchCachedTranslationsAcrossLanguages() async throws {
        let wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        defer { PhotoReplica.isEnabled = wasReplicaEnabled }

        let session = try PhoneSession.openInMemory(scenario: nil, startsStore: true)
        let context = session.container.mainContext
        let calendar = Calendar(identifier: .gregorian)
        let captureDate = Date(timeIntervalSince1970: 1_775_000_000)

        let chapterTitle = "Herbst am Kamogawa"
        let germanMemory = "Wir haben heißen Kakao am Fluss getrunken."
        let chineseReply = "下次秋天再一起来吃乌冬面"

        let trip = Trip(id: "trip-t5", name: chapterTitle, startDate: captureDate, endDate: captureDate)
        let item = MediaItem(id: "photo-t5", captureDate: captureDate, tripID: trip.id, trip: trip)
        item.sourceRaw = SyncModelCoding.sharedSourceRaw
        item.ownerAccountID = "partner-synthetic"
        let memory = Memory(
            id: "mem-t5",
            text: germanMemory,
            author: .partner,
            authorAccountID: "partner-synthetic",
            updatedBy: "partner-synthetic",
            mediaItem: item
        )
        let comment = Comment(
            id: "com-t5",
            memoryID: memory.id,
            text: chineseReply,
            authorAccountID: MomentsAccount.localID
        )
        context.insert(trip)
        context.insert(item)
        context.insert(memory)
        context.insert(comment)
        try context.save()
        session.store.refreshNow()

        let deadline = Date().addingTimeInterval(10)
        while (!session.shelf.isBuilt || session.shelf.cards.isEmpty) && Date() < deadline {
            _ = await session.shelf.refresh()
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(session.shelf.cards.isEmpty)

        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("MomentsSearchFeederCache", isDirectory: true)
        )
        let feeder = TranslationSearchFeeder()
        feeder.attach(cache: cache, loadSynchronously: true)
        defer { feeder.detach(clearIndex: false) }

        let controller = MomentsAsyncProjectionController()
        let keyWithoutTranslations = MomentsInputsCacheKey(
            shelfRevision: session.shelf.revision,
            collectionMemoriesRevision: session.shelf.collectionMemoriesRevision,
            cardCount: session.shelf.cards.count,
            commentsRevision: session.actions.commentsRevision,
            favoritesRevision: session.actions.favoritesRevision,
            recentDayDraftVersion: session.actions.recentDayDraftVersion,
            mediaIndexVersion: session.actions.mediaIndexVersion,
            peopleRevision: session.people.revision,
            translationRevision: feeder.revision,
            noSharedChapters: false,
            calendarKey: MomentsGridCalendarKey(calendar)
        )
        await controller.rebuildInputsIfNeeded(
            key: keyWithoutTranslations,
            shelf: session.shelf,
            actions: session.actions,
            people: session.people.people,
            personIDsByPhoto: session.people.personIDsByPhoto,
            translatedTermsBySourceHash: feeder.termsBySourceHash,
            filter: .none,
            searchQuery: "热可可",
            calendar: calendar
        )
        XCTAssertEqual(controller.snapshot.displayedCount, 0, "Without cached translations, Chinese query must not match German memory")

        // Store zh <-> de translations for memory, reply, and chapter title.
        cache.store(
            result: TranslationResult(
                id: "m-t5",
                translatedText: "我们在河边喝了热可可。",
                sourceLanguage: .german,
                targetLanguage: .chineseSimplified,
                engineTier: .appleHighFidelity,
                providerDisplayName: "Apple"
            ),
            sourceText: germanMemory
        )
        cache.store(
            result: TranslationResult(
                id: "c-t5",
                translatedText: "Nächsten Herbst essen wir wieder Udon zusammen.",
                sourceLanguage: .chineseSimplified,
                targetLanguage: .german,
                engineTier: .appleHighFidelity,
                providerDisplayName: "Apple"
            ),
            sourceText: chineseReply
        )
        cache.store(
            result: TranslationResult(
                id: "t-t5",
                translatedText: "鸭川秋日",
                sourceLanguage: .german,
                targetLanguage: .chineseSimplified,
                engineTier: .appleHighFidelity,
                providerDisplayName: "Apple"
            ),
            sourceText: chapterTitle
        )

        let versionBefore = controller.inputsVersion
        let keyWithTranslations = MomentsInputsCacheKey(
            shelfRevision: keyWithoutTranslations.shelfRevision,
            collectionMemoriesRevision: keyWithoutTranslations.collectionMemoriesRevision,
            cardCount: keyWithoutTranslations.cardCount,
            commentsRevision: keyWithoutTranslations.commentsRevision,
            favoritesRevision: keyWithoutTranslations.favoritesRevision,
            recentDayDraftVersion: keyWithoutTranslations.recentDayDraftVersion,
            mediaIndexVersion: keyWithoutTranslations.mediaIndexVersion,
            peopleRevision: keyWithoutTranslations.peopleRevision,
            translationRevision: feeder.revision,
            noSharedChapters: false,
            calendarKey: keyWithoutTranslations.calendarKey
        )
        await controller.rebuildInputsIfNeeded(
            key: keyWithTranslations,
            shelf: session.shelf,
            actions: session.actions,
            people: session.people.people,
            personIDsByPhoto: session.people.personIDsByPhoto,
            translatedTermsBySourceHash: feeder.termsBySourceHash,
            filter: .none,
            searchQuery: "热可可",
            calendar: calendar
        )
        XCTAssertGreaterThan(controller.inputsVersion, versionBefore, "translationRevision bump must rebuild Moments search index")
        XCTAssertEqual(controller.snapshot.allVisibleIDs, ["photo-t5"], "Chinese query must match German memory")

        // Verify German query matches Chinese reply and Chinese query matches German chapter title via MomentsGridProjection.
        let inputs = MomentsGridProjection.inputs(
            from: session.shelf,
            actions: session.actions,
            people: session.people.people,
            personIDsByPhoto: session.people.personIDsByPhoto,
            translatedTermsBySourceHash: feeder.termsBySourceHash
        )
        let index = MomentsGridProjection.buildSearchIndex(from: inputs, calendar: calendar)
        let udonMatches = MomentsGridProjection.sections(from: inputs, searchQuery: "Udon", searchIndex: index, calendar: calendar)
        XCTAssertEqual(udonMatches.flatMap(\.photos).map(\.id), ["photo-t5"], "German query must match Chinese reply")
        let titleMatches = MomentsGridProjection.sections(from: inputs, searchQuery: "鸭川", searchIndex: index, calendar: calendar)
        XCTAssertEqual(titleMatches.flatMap(\.photos).map(\.id), ["photo-t5"], "Chinese query must match German chapter title")

        // Clearing TranslationCache invalidates the feeder and removes cross-language hits.
        cache.clearAll()
        let clearedInputs = MomentsGridProjection.inputs(
            from: session.shelf,
            actions: session.actions,
            people: session.people.people,
            personIDsByPhoto: session.people.personIDsByPhoto,
            translatedTermsBySourceHash: feeder.termsBySourceHash
        )
        let clearedIndex = MomentsGridProjection.buildSearchIndex(from: clearedInputs, calendar: calendar)
        let afterClear = MomentsGridProjection.sections(from: clearedInputs, searchQuery: "热可可", searchIndex: clearedIndex, calendar: calendar)
        XCTAssertTrue(afterClear.isEmpty)
    }

    func testPhoneSessionLeaveShareAndAccountSwitchInvalidateSharedTranslationCacheCoordinatorAndFeeder() async throws {
        let libraryFolder = tempRoot.appendingPathComponent("AccountSwitchPhoneLibrary", isDirectory: true)
        let library = PhoneLibrary(folder: libraryFolder)
        try library.prepare()
        try library.mark(owner: PhoneAccount.mark(of: "account-a"))
        // Create an existing store for account-a so moveAside + reconcileLibraryIdentity triggers cleanly.
        _ = try library.open(notices: defaults)

        let cacheDir = TranslationCache.directoryURL(storeFolder: libraryFolder)
        let sharedCache = TranslationCache(directoryURL: cacheDir)
        _ = sharedCache.reconcileLibraryIdentity(storeFolder: libraryFolder, defaults: defaults)

        let feeder = TranslationSearchFeeder()
        feeder.attach(cache: sharedCache, loadSynchronously: true)
        defer { feeder.detach(clearIndex: false) }

        let oldCoordinator = TranslationCoordinator(
            engine: PhoneStubTranslationEngine(),
            cache: sharedCache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { PhoneUnavailableCloudEngine() },
            transitionGate: nil
        )

        let oldPartnerText = "Alte Erinnerung aus dem Konto A im Café."
        _ = await oldCoordinator.translate(TranslationItemInput(id: "old-a-1", text: oldPartnerText, author: .partner))
        XCTAssertEqual(sharedCache.count, 1)
        XCTAssertFalse(oldCoordinator.statesByLookupKey.isEmpty)
        XCTAssertFalse(feeder.termsBySourceHash.isEmpty)

        // 1. Cold-start account switch (`account-a` -> `account-b`): moveAside + reconcileLibraryIdentity clears sharedCache, feeder, and coordinator state.
        let session = try await PhoneSession.openOwn(
            library: library,
            defaults: defaults,
            lookUp: { .signedIn(PhoneAccount.mark(of: "account-b")) },
            translationCacheDirectoryMatch: cacheDir,
            sharedTranslationCache: { sharedCache }
        )
        XCTAssertTrue(session.translationCoordinator.cache === sharedCache)
        XCTAssertEqual(sharedCache.count, 0, "Cold-start account switch must clear shared TranslationCache")
        XCTAssertTrue(oldCoordinator.statesByLookupKey.isEmpty, "Cache .cleared must clear observing TranslationCoordinator state")
        XCTAssertTrue(feeder.termsBySourceHash.isEmpty, "Cache .cleared must clear TranslationSearchFeeder")
        XCTAssertEqual(TranslationCache(directoryURL: cacheDir).count, 0, "On-disk SQLite cache must be empty after account switch")

        // 2. Mid-session foreign account detection on open PhoneSession clears coordinator, sharedCache, and feeder immediately.
        let sessionText = "Neue Erinnerung in Konto B am Strand."
        let sessionResult = TranslationResult(
            id: "b-1",
            translatedText: "账号 B 的海边回忆。",
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified,
            engineTier: .appleHighFidelity,
            providerDisplayName: "Apple"
        )
        session.translationCoordinator.applyManualOverride(sessionResult, forSourceText: sessionText)
        XCTAssertEqual(sharedCache.count, 1)
        XCTAssertFalse(session.translationCoordinator.statesByLookupKey.isEmpty)
        XCTAssertFalse(feeder.termsBySourceHash.isEmpty)

        session.handleForeignAccountDetected(mark: PhoneAccount.mark(of: "account-c"))
        XCTAssertEqual(sharedCache.count, 0, "Mid-session foreign account detection must clear shared TranslationCache")
        XCTAssertTrue(session.translationCoordinator.statesByLookupKey.isEmpty)
        XCTAssertTrue(feeder.termsBySourceHash.isEmpty)

        // 3. Leaving a share on iPhone clears sharedCache (memory + disk), coordinator states, feeder, and cancels in-flight bridge prewarms.
        session.translationCoordinator.applyManualOverride(sessionResult, forSourceText: sessionText)
        XCTAssertEqual(sharedCache.count, 1)
        XCTAssertFalse(session.translationCoordinator.statesByLookupKey.isEmpty)
        XCTAssertFalse(feeder.termsBySourceHash.isEmpty)

        let bridge = TranslationSyncBridge(
            engine: PhoneStubTranslationEngine(),
            cache: sharedCache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            transitionGate: nil
        )
        let sharing = try XCTUnwrap(session.sharing)
        let syncStore = try SyncStateStore(folder: tempRoot.appendingPathComponent("PhoneSyncState", isDirectory: true))
        sharing.testConfigureLifecycleState(
            container: session.container,
            settingsStore: syncStore,
            settings: SyncStateStore.Settings(role: .participant),
            phase: .shared(isOwner: false)
        )
        sharing.onTranslationReset = {
            bridge.invalidateForShareOrAccountReset()
        }
        await sharing.testForgetSyncing(removingReceived: true)

        XCTAssertEqual(sharedCache.count, 0, "Leaving share on iPhone must clear shared TranslationCache")
        XCTAssertTrue(session.translationCoordinator.statesByLookupKey.isEmpty)
        XCTAssertTrue(feeder.termsBySourceHash.isEmpty)
        XCTAssertEqual(TranslationCache(directoryURL: cacheDir).count, 0)
    }

    func testSealedBlindBoxCachedTranslationsStayHiddenInChaptersAndMomentsSearchUntilOpened() {
        let calendar = Calendar(identifier: .gregorian)
        let date = Date(timeIntervalSince1970: 1_776_000_000)
        let sealedGermanMemory = "Geheimer Blindbox Brief mit Erdbeerkuchen."
        let sealedGermanComment = "Geheimer Kommentar über Blaubeeren."

        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("BlindBoxSearchCache", isDirectory: true)
        )
        let feeder = TranslationSearchFeeder()
        feeder.attach(cache: cache, loadSynchronously: true)
        defer { feeder.detach(clearIndex: false) }

        // Even if translations for sealed text already sit in TranslationCache, they must never leak into search.
        cache.store(
            result: TranslationResult(
                id: "bb-m",
                translatedText: "藏起来的草莓蛋糕盲盒信件。",
                sourceLanguage: .german,
                targetLanguage: .chineseSimplified,
                engineTier: .appleHighFidelity,
                providerDisplayName: "Apple"
            ),
            sourceText: sealedGermanMemory
        )
        cache.store(
            result: TranslationResult(
                id: "bb-c",
                translatedText: "关于蓝莓的秘密回复。",
                sourceLanguage: .german,
                targetLanguage: .chineseSimplified,
                engineTier: .appleHighFidelity,
                providerDisplayName: "Apple"
            ),
            sourceText: sealedGermanComment
        )

        let sealedPartnerSnippet = TimelineMemorySnippet(
            id: "s-partner",
            text: sealedGermanMemory,
            authorRaw: MemoryAuthor.partner.rawValue,
            isOwn: false,
            memoryID: "mem-bb-1",
            isSealedUntilBothWritten: true
        )
        let ownSnippet = TimelineMemorySnippet(
            id: "s-own",
            text: "我也写完了！",
            authorRaw: MemoryAuthor.me.rawValue,
            isOwn: true,
            memoryID: "mem-bb-own",
            isSealedUntilBothWritten: false
        )

        func makeChapter(memories: [TimelineMemorySnippet]) -> (ChapterCard, TimelineTrip) {
            let item = TimelinePhotoItem(
                id: "photo-bb-1",
                date: date,
                dayKey: "2026-04-12",
                title: "IMG_1001.JPG",
                kindRaw: MediaKind.photo.rawValue,
                width: 1200,
                height: 900,
                duration: nil,
                placeHint: nil,
                latitude: nil,
                longitude: nil,
                memories: memories,
                isFavorite: false,
                isOwnPhoto: false
            )
            let place = TimelinePlace(id: "pl-bb", name: "Park", cityName: "Berlin", items: [item])
            let day = TimelineDay(id: "day-bb", date: date, memoryKey: "2026-04-12", places: [place])
            let trip = TimelineTrip(id: "trip-bb", name: "Berlin", startDate: date, endDate: date, isUnsorted: false, days: [day])
            let card = ChapterCard(
                id: "trip-bb",
                name: "Berlin",
                startDate: date,
                endDate: date,
                isUnsorted: false,
                isShared: true,
                photoCount: 1,
                videoCount: 0,
                coverPhotoID: "photo-bb-1",
                coverFocusX: 0.5,
                coverFocusY: 0.5,
                cityNames: ["Berlin"],
                ownMemoryCount: memories.filter(\.isOwn).count,
                partnerMemoryCount: memories.filter { !$0.isOwn }.count,
                latestActivityDate: date
            )
            return (card, trip)
        }

        // 1. Sealed state (no own memory yet): cached translations must NOT match in Chapters or Moments search.
        let (sealedCard, sealedTrip) = makeChapter(memories: [sealedPartnerSnippet])
        let sealedChapterDoc = ChaptersPage.makeSearchDocument(
            for: sealedCard,
            chapter: sealedTrip,
            commentsByMemory: ["mem-bb-1": [sealedGermanComment]],
            translatedTermsBySourceHash: feeder.termsBySourceHash
        )
        XCTAssertFalse(sealedChapterDoc.matches(query: "草莓蛋糕", calendar: calendar))
        XCTAssertFalse(sealedChapterDoc.matches(query: "蓝莓", calendar: calendar))

        let sealedSnapshot = MomentsProjectionSourceSnapshot(
            bundles: [.init(card: sealedCard, chapter: sealedTrip, offlinePlaceNames: [], chapterMemories: [], dayMemoriesByDayKey: [:])],
            dailyLifeTitle: "Daily life",
            commentsByMemory: ["mem-bb-1": [sealedGermanComment]],
            favoritePhotoIDs: [],
            livePhotoIDs: [],
            personIDsByPhoto: [:],
            personTermsByID: [:],
            includeComments: true,
            translatedTermsBySourceHash: feeder.termsBySourceHash
        )
        let sealedInputs = MomentsGridProjection.buildInputs(from: sealedSnapshot)
        let sealedIndex = MomentsGridProjection.buildSearchIndex(from: sealedInputs, calendar: calendar)
        XCTAssertTrue(MomentsGridProjection.sections(from: sealedInputs, searchQuery: "草莓蛋糕", searchIndex: sealedIndex, calendar: calendar).isEmpty)
        XCTAssertTrue(MomentsGridProjection.sections(from: sealedInputs, searchQuery: "蓝莓", searchIndex: sealedIndex, calendar: calendar).isEmpty)

        // 2. Opened state (own memory written): cached translations now match in both Chapters and Moments search.
        let (openedCard, openedTrip) = makeChapter(memories: [sealedPartnerSnippet, ownSnippet])
        let openedChapterDoc = ChaptersPage.makeSearchDocument(
            for: openedCard,
            chapter: openedTrip,
            commentsByMemory: ["mem-bb-1": [sealedGermanComment]],
            translatedTermsBySourceHash: feeder.termsBySourceHash
        )
        XCTAssertTrue(openedChapterDoc.matches(query: "草莓蛋糕", calendar: calendar))
        XCTAssertTrue(openedChapterDoc.matches(query: "蓝莓", calendar: calendar))

        let openedSnapshot = MomentsProjectionSourceSnapshot(
            bundles: [.init(card: openedCard, chapter: openedTrip, offlinePlaceNames: [], chapterMemories: [], dayMemoriesByDayKey: [:])],
            dailyLifeTitle: "Daily life",
            commentsByMemory: ["mem-bb-1": [sealedGermanComment]],
            favoritePhotoIDs: [],
            livePhotoIDs: [],
            personIDsByPhoto: [:],
            personTermsByID: [:],
            includeComments: true,
            translatedTermsBySourceHash: feeder.termsBySourceHash
        )
        let openedInputs = MomentsGridProjection.buildInputs(from: openedSnapshot)
        let openedIndex = MomentsGridProjection.buildSearchIndex(from: openedInputs, calendar: calendar)
        XCTAssertEqual(MomentsGridProjection.sections(from: openedInputs, searchQuery: "草莓蛋糕", searchIndex: openedIndex, calendar: calendar).flatMap(\.photos).map(\.id), ["photo-bb-1"])
        XCTAssertEqual(MomentsGridProjection.sections(from: openedInputs, searchQuery: "蓝莓", searchIndex: openedIndex, calendar: calendar).flatMap(\.photos).map(\.id), ["photo-bb-1"])
    }

    func testMomentsProjectionCoalescesBurstPrewarmRevisionsAndSkipsRebuildsWhileNotSearching() async throws {
        let session = try PhoneSession.openInMemory(scenario: .threeChapters)
        let calendar = Calendar(identifier: .gregorian)
        let deadline = Date().addingTimeInterval(10)
        while !session.shelf.isBuilt && Date() < deadline {
            _ = await session.shelf.refresh()
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(session.shelf.isBuilt)

        let controller = MomentsAsyncProjectionController()

        // 1. N = 25 background prewarm revisions while NOT searching must cause 0 commits and 0 rebuilds.
        for rev in 1...25 {
            controller.noteTranslationRevisionChanged(rev, isSearchActive: false, delay: .milliseconds(40))
        }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(controller.effectiveTranslationRevision, 0, "Background prewarms must not bump inputsKey while not searching")
        XCTAssertEqual(controller.translationRevisionCommitCount, 0)
        XCTAssertEqual(controller.inputsBuildStartCount, 0)

        // 2. Entering search commits the accumulated revision once.
        controller.syncTranslationRevisionForSearchIfNeeded(latestRevision: 25)
        XCTAssertEqual(controller.effectiveTranslationRevision, 25)
        XCTAssertEqual(controller.translationRevisionCommitCount, 1)

        // 3. N = 25 rapid prewarm revisions while searching coalesce into at most ONE commit and ONE rebuild.
        for rev in 26...50 {
            controller.noteTranslationRevisionChanged(rev, isSearchActive: true, delay: .milliseconds(80))
        }
        XCTAssertEqual(controller.effectiveTranslationRevision, 25, "Burst revisions must wait for coalescing window")
        XCTAssertEqual(controller.translationRevisionCommitCount, 1)

        try? await Task.sleep(for: .milliseconds(160))
        XCTAssertEqual(controller.effectiveTranslationRevision, 50)
        XCTAssertEqual(controller.translationRevisionCommitCount, 2, "25 burst prewarm revisions must coalesce into at most one commit")

        let key = MomentsInputsCacheKey(
            shelfRevision: session.shelf.revision,
            collectionMemoriesRevision: session.shelf.collectionMemoriesRevision,
            cardCount: session.shelf.cards.count,
            commentsRevision: session.actions.commentsRevision,
            favoritesRevision: session.actions.favoritesRevision,
            recentDayDraftVersion: session.actions.recentDayDraftVersion,
            mediaIndexVersion: session.actions.mediaIndexVersion,
            peopleRevision: session.people.revision,
            translationRevision: controller.effectiveTranslationRevision,
            noSharedChapters: false,
            calendarKey: MomentsGridCalendarKey(calendar)
        )
        await controller.rebuildInputsIfNeeded(
            key: key,
            shelf: session.shelf,
            actions: session.actions,
            people: session.people.people,
            personIDsByPhoto: session.people.personIDsByPhoto,
            filter: .none,
            searchQuery: "",
            calendar: calendar
        )
        XCTAssertEqual(controller.inputsBuildStartCount, 1)
    }

    func testMomentsProjectionRebuildCancelsStaleDetachedBuildTaskPromptly() async throws {
        let session = try PhoneSession.openInMemory(scenario: .threeChapters)
        let calendar = Calendar(identifier: .gregorian)
        let deadline = Date().addingTimeInterval(10)
        while !session.shelf.isBuilt && Date() < deadline {
            _ = await session.shelf.refresh()
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(session.shelf.isBuilt)

        actor CheckpointProbe {
            var started = false
            var observedCancelled = false
            var startedContinuation: CheckedContinuation<Void, Never>?

            func markStarted() {
                started = true
                startedContinuation?.resume()
                startedContinuation = nil
            }

            func waitUntilStarted() async {
                if started { return }
                await withCheckedContinuation { startedContinuation = $0 }
            }

            func recordCancelled(_ value: Bool) {
                observedCancelled = value
            }
        }

        let probe = CheckpointProbe()
        let controller = MomentsAsyncProjectionController()
        controller.onBackgroundInputsBuildCheckpoint = {
            await probe.markStarted()
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                // Cancelled promptly by parent/superseding rebuild.
            }
            await probe.recordCancelled(Task.isCancelled)
        }

        let staleKey = MomentsInputsCacheKey(
            shelfRevision: session.shelf.revision,
            collectionMemoriesRevision: session.shelf.collectionMemoriesRevision,
            cardCount: session.shelf.cards.count,
            commentsRevision: session.actions.commentsRevision,
            favoritesRevision: session.actions.favoritesRevision,
            recentDayDraftVersion: session.actions.recentDayDraftVersion,
            mediaIndexVersion: session.actions.mediaIndexVersion,
            peopleRevision: session.people.revision,
            translationRevision: 1,
            noSharedChapters: false,
            calendarKey: MomentsGridCalendarKey(calendar)
        )
        let staleTask = Task { @MainActor in
            await controller.rebuildInputsIfNeeded(
                key: staleKey,
                shelf: session.shelf,
                actions: session.actions,
                people: session.people.people,
                personIDsByPhoto: session.people.personIDsByPhoto,
                filter: .none,
                searchQuery: "",
                calendar: calendar
            )
        }

        await probe.waitUntilStarted()
        let cancelStart = ContinuousClock.now
        staleTask.cancel()
        await staleTask.value
        let elapsed = cancelStart.duration(to: .now)

        let wasCancelled = await probe.observedCancelled
        XCTAssertTrue(wasCancelled, "Detached Moments rebuild task must observe cancellation when parent task is cancelled")
        XCTAssertLessThan(elapsed, .seconds(2), "Cancelled rebuild must exit immediately rather than sleeping to completion")
        XCTAssertEqual(controller.inputsVersion, 0, "Cancelled stale rebuild must not install results")

        // A superseding rebuild with a newer key succeeds cleanly after clearing the test hook.
        controller.onBackgroundInputsBuildCheckpoint = nil
        var freshKey = staleKey
        freshKey.translationRevision = 2
        await controller.rebuildInputsIfNeeded(
            key: freshKey,
            shelf: session.shelf,
            actions: session.actions,
            people: session.people.people,
            personIDsByPhoto: session.people.personIDsByPhoto,
            filter: .none,
            searchQuery: "",
            calendar: calendar
        )
        XCTAssertEqual(controller.inputsVersion, 1)
        XCTAssertGreaterThan(controller.totalLibraryPhotos, 0)
    }

    func testHoistedChapterAndDayTranslationsApplyAcrossAllPhotosAndKeepPhotoSpecificTranslationsIsolated() {
        let calendar = Calendar(identifier: .gregorian)
        let date = Date(timeIntervalSince1970: 1_776_200_000)
        let chapterTitle = "Kyoto Herbst"
        let chapterMemory = "Ein langer Herbstspaziergang durch den Bambuswald."
        let dayMemory = "Abendessen direkt am Kanal."
        let photoMemory = "Heißer Matcha im kleinen Teehaus."

        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("HoistedSearchCache", isDirectory: true)
        )
        let feeder = TranslationSearchFeeder()
        feeder.attach(cache: cache, loadSynchronously: true)
        defer { feeder.detach(clearIndex: false) }

        for (id, src, dst) in [
            ("h-title", chapterTitle, "京都秋色"),
            ("h-chap", chapterMemory, "竹林里的秋日漫步。"),
            ("h-day", dayMemory, "运河边的晚餐。"),
            ("h-photo", photoMemory, "小茶馆里的热抹茶。"),
        ] {
            cache.store(
                result: TranslationResult(
                    id: id,
                    translatedText: dst,
                    sourceLanguage: .german,
                    targetLanguage: .chineseSimplified,
                    engineTier: .appleHighFidelity,
                    providerDisplayName: "Apple"
                ),
                sourceText: src
            )
        }

        let items: [TimelinePhotoItem] = (0..<12).map { index in
            let memories: [TimelineMemorySnippet] = index == 0
                ? [TimelineMemorySnippet(id: "m-0", text: photoMemory, authorRaw: MemoryAuthor.partner.rawValue, isOwn: false, memoryID: "mem-0")]
                : []
            return TimelinePhotoItem(
                id: "p-\(index)",
                date: date.addingTimeInterval(Double(index) * 60),
                dayKey: "2026-10-15",
                title: "IMG_\(1000 + index).JPG",
                kindRaw: MediaKind.photo.rawValue,
                width: 1200,
                height: 900,
                duration: nil,
                placeHint: nil,
                latitude: nil,
                longitude: nil,
                memories: memories,
                isFavorite: false,
                isOwnPhoto: false
            )
        }
        let place = TimelinePlace(id: "pl-h", name: "Arashiyama", cityName: "Kyoto", items: items)
        let day = TimelineDay(id: "day-h", date: date, memoryKey: "2026-10-15", places: [place])
        let trip = TimelineTrip(id: "trip-h", name: chapterTitle, startDate: date, endDate: date, isUnsorted: false, days: [day])
        let card = ChapterCard(
            id: "trip-h",
            name: chapterTitle,
            startDate: date,
            endDate: date,
            isUnsorted: false,
            isShared: true,
            photoCount: items.count,
            videoCount: 0,
            coverPhotoID: "p-0",
            coverFocusX: 0.5,
            coverFocusY: 0.5,
            cityNames: ["Kyoto"],
            ownMemoryCount: 0,
            partnerMemoryCount: 1,
            latestActivityDate: date
        )
        let snapshot = MomentsProjectionSourceSnapshot(
            bundles: [.init(
                card: card,
                chapter: trip,
                offlinePlaceNames: [],
                chapterMemories: [chapterMemory],
                dayMemoriesByDayKey: ["2026-10-15": [dayMemory]]
            )],
            dailyLifeTitle: "Daily life",
            commentsByMemory: [:],
            favoritePhotoIDs: [],
            livePhotoIDs: [],
            personIDsByPhoto: [:],
            personTermsByID: [:],
            includeComments: true,
            translatedTermsBySourceHash: feeder.termsBySourceHash
        )

        let inputs = MomentsGridProjection.buildInputs(from: snapshot)
        let index = MomentsGridProjection.buildSearchIndex(from: inputs, calendar: calendar)

        XCTAssertEqual(MomentsGridProjection.sections(from: inputs, searchQuery: "京都秋色", searchIndex: index, calendar: calendar).flatMap(\.photos).count, 12)
        XCTAssertEqual(MomentsGridProjection.sections(from: inputs, searchQuery: "秋日漫步", searchIndex: index, calendar: calendar).flatMap(\.photos).count, 12)
        XCTAssertEqual(MomentsGridProjection.sections(from: inputs, searchQuery: "运河边", searchIndex: index, calendar: calendar).flatMap(\.photos).count, 12)
        XCTAssertEqual(MomentsGridProjection.sections(from: inputs, searchQuery: "热抹茶", searchIndex: index, calendar: calendar).flatMap(\.photos).map(\.id), ["p-0"])
    }
}
