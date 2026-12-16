import Foundation
import MomentsCore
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
}
