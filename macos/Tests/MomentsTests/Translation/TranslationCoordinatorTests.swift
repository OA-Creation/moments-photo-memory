import XCTest
import MomentsCore
@testable import Moments

private final class StubTranslationEngine: TranslationEngine, @unchecked Sendable {
    private let lock = NSLock()
    let engineTier: TranslationEngineTier
    let providerDisplayName: String
    var availabilityByPair: [String: TranslationAvailability]
    var batchCallCount = 0
    var receivedBatches: [[TranslationRequest]] = []
    var translateHandler: (TranslationRequest) throws -> String

    init(
        tier: TranslationEngineTier = .appleHighFidelity,
        providerDisplayName: String = "Apple",
        availabilityByPair: [String: TranslationAvailability] = [:],
        translateHandler: @escaping (TranslationRequest) throws -> String = { "ZH(\($0.text))" }
    ) {
        self.engineTier = tier
        self.providerDisplayName = providerDisplayName
        self.availabilityByPair = availabilityByPair
        self.translateHandler = translateHandler
    }

    func setAvailability(_ status: TranslationAvailability, from source: TranslationLanguage, to target: TranslationLanguage) {
        lock.lock()
        availabilityByPair["\(source.canonicalCode)->\(target.canonicalCode)"] = status
        lock.unlock()
    }

    func availability(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationAvailability {
        lock.lock()
        defer { lock.unlock() }
        return availabilityByPair["\(source.canonicalCode)->\(target.canonicalCode)"] ?? .installed
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        try await translateBatch([request])[0]
    }

    func translateBatch(_ requests: [TranslationRequest]) async throws -> [TranslationResult] {
        lock.lock()
        batchCallCount += 1
        receivedBatches.append(requests)
        let handler = translateHandler
        lock.unlock()

        return try requests.map { req in
            TranslationResult(
                id: req.id,
                translatedText: try handler(req),
                sourceLanguage: req.sourceLanguage,
                targetLanguage: req.targetLanguage,
                engineTier: engineTier,
                providerDisplayName: providerDisplayName
            )
        }
    }
}

@MainActor
final class TranslationCoordinatorTests: XCTestCase {
    private var tempRoot: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Moments-TranslationCoordinatorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        suiteName = "com.moments.tests.translation-coordinator.\(UUID().uuidString)"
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

    func testL0CacheHitReturnsImmediatelyWithoutInvokingEngineAndInvalidatesOnSourceEdit() async {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("Cache", isDirectory: true))
        let engine = StubTranslationEngine()
        let coordinator = TranslationCoordinator(
            engine: engine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            transitionGate: nil
        )

        let item = TranslationItemInput(
            id: "mem-1",
            text: "Wir waren heute am Tegernsee und das Wetter war traumhaft!",
            author: .partner
        )

        // First call translates and populates L0 cache.
        let first = await coordinator.translate(item)
        guard case .translated(let result) = first else {
            return XCTFail("Expected translated state, got \(first)")
        }
        XCTAssertEqual(result.translatedText, "ZH(\(item.text))")
        XCTAssertEqual(engine.batchCallCount, 1)

        // L0 synchronous lookup hits immediately with 0 additional engine calls.
        let l0Hit = coordinator.cachedTranslation(for: item)
        XCTAssertEqual(l0Hit?.translatedText, result.translatedText)

        let second = await coordinator.translate(item)
        XCTAssertEqual(second, first)
        XCTAssertEqual(engine.batchCallCount, 1)

        // Editing the original text misses L0 cache and automatically retranslates.
        let edited = TranslationItemInput(
            id: "mem-1",
            text: "Wir waren heute am Tegernsee und der Sonnenuntergang war magisch!",
            author: .partner
        )
        XCTAssertNil(coordinator.cachedTranslation(for: edited))
        let retranslated = await coordinator.translate(edited)
        guard case .translated(let editedResult) = retranslated else {
            return XCTFail("Expected retranslated state, got \(retranslated)")
        }
        XCTAssertEqual(editedResult.translatedText, "ZH(\(edited.text))")
        XCTAssertEqual(engine.batchCallCount, 2)
    }

    func testL1ChapterPrewarmWaitsForTransitionAndBucketsAllItemsIntoOneBatch() async {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("ChapterCache", isDirectory: true))
        let engine = StubTranslationEngine()
        let gate = TransitionFreezeGate()
        let coordinator = TranslationCoordinator(
            engine: engine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            transitionGate: gate
        )

        let items = [
            TranslationItemInput(id: "m1", text: "Heute sind wir früh aufgestanden und zum See gefahren.", author: .partner),
            TranslationItemInput(id: "m2", text: "Der Kaffee im kleinen Café war wirklich fantastisch!", author: .partner),
            TranslationItemInput(id: "m3", text: "今天天气太棒了，湖水特别清澈！", author: .partner),
            TranslationItemInput(id: "m4", text: "Das habe ich selbst auf Deutsch geschrieben.", author: .own),
        ]

        let token = gate.begin(maxDuration: .seconds(5))
        let prewarmTask = Task {
            await coordinator.prewarmChapter(items, waitForTransition: true)
        }

        // While the transition freeze gate is active, pre-warming must not touch the engine.
        await Task.yield()
        XCTAssertEqual(engine.batchCallCount, 0)

        // Releasing the transition unblocks L1 batch pre-warming.
        gate.end(token)
        let results = await prewarmTask.value

        // Only the 2 partner German memories are translated, combined into ONE batch call.
        XCTAssertEqual(engine.batchCallCount, 1)
        XCTAssertEqual(engine.receivedBatches.first?.count, 2)

        XCTAssertEqual(results["m1"]?.translatedResult?.translatedText, "ZH(\(items[0].text))")
        XCTAssertEqual(results["m2"]?.translatedResult?.translatedText, "ZH(\(items[1].text))")
        XCTAssertEqual(results["m3"], .original)
        XCTAssertEqual(results["m4"], .original)

        // Subsequent L0 lookups hit cache instantaneously.
        XCTAssertNotNil(coordinator.cachedTranslation(for: items[0]))
        XCTAssertNotNil(coordinator.cachedTranslation(for: items[1]))
    }

    func testMissingLanguagePackPublishesPromptWithoutAutoDownloadUntilUserTaps() async throws {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("MissingPack", isDirectory: true))
        let engine = StubTranslationEngine(availabilityByPair: ["de->zh-Hans": .supported])
        var prepareCalls = 0

        let coordinator = TranslationCoordinator(
            engine: engine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            languagePackPreparer: { source, target in
                prepareCalls += 1
                engine.setAvailability(.installed, from: source, to: target)
            },
            transitionGate: nil
        )

        let item = TranslationItemInput(
            id: "m-de",
            text: "Wir haben den ganzen Nachmittag in den Bergen verbracht.",
            author: .partner
        )

        let initial = await coordinator.prewarmChapter([item], waitForTransition: false)
        XCTAssertEqual(initial["m-de"], .needsLanguagePack(source: .german, target: .chineseSimplified))
        XCTAssertEqual(prepareCalls, 0)
        XCTAssertEqual(engine.batchCallCount, 0)

        // Explicit user tap downloads the pack and automatically translates retryItems.
        try await coordinator.requestLanguagePackDownload(
            from: .german,
            to: .chineseSimplified,
            retryItems: [item]
        )
        XCTAssertEqual(prepareCalls, 1)
        XCTAssertEqual(engine.batchCallCount, 1)
        XCTAssertEqual(
            coordinator.state(for: item).translatedResult?.translatedText,
            "ZH(\(item.text))"
        )
    }

    func testAutoTranslateToggleDisablesAutomaticTranslationIndependentlyOfAI() async {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("Toggle", isDirectory: true))
        let engine = StubTranslationEngine()
        // Turn AI organizing off in the same defaults domain: auto-translate stays ON.
        defaults.set(false, forKey: AISettings.enabledKey)

        let coordinator = TranslationCoordinator(
            engine: engine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            transitionGate: nil
        )
        XCTAssertTrue(coordinator.isAutoTranslateEnabled)

        let item = TranslationItemInput(
            id: "m1",
            text: "Ein wunderschöner Tag am Meer mit viel Sonnenschein.",
            author: .partner
        )

        coordinator.setAutoTranslateEnabled(false)
        XCTAssertFalse(coordinator.isAutoTranslateEnabled)
        let disabledState = await coordinator.translate(item)
        XCTAssertEqual(disabledState, .original)
        XCTAssertEqual(engine.batchCallCount, 0)

        // Re-enabling immediately allows translation.
        coordinator.setAutoTranslateEnabled(true)
        let translated = await coordinator.translate(item)
        XCTAssertNotNil(translated.translatedResult)
        XCTAssertEqual(engine.batchCallCount, 1)
    }

    func testStoreOverrideUpdatesL0CacheWithCloudAIRefinement() async {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("Override", isDirectory: true))
        let engine = StubTranslationEngine(tier: .appleHighFidelity, providerDisplayName: "Apple")
        let coordinator = TranslationCoordinator(
            engine: engine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            transitionGate: nil
        )

        let item = TranslationItemInput(
            id: "m1",
            text: "Es war einfach herrlich dort oben auf dem Gipfel!",
            author: .partner
        )
        _ = await coordinator.translate(item)
        XCTAssertEqual(coordinator.cachedTranslation(for: item)?.engineTier, .appleHighFidelity)

        let refined = TranslationResult(
            id: item.id,
            translatedText: "站在山顶上的那一刻简直太棒了！",
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified,
            engineTier: .cloudAI(modelID: "claude-haiku"),
            providerDisplayName: "Claude Haiku"
        )
        coordinator.storeOverride(refined, forSourceText: item.text)

        let best = coordinator.cachedTranslation(for: item)
        XCTAssertEqual(best?.translatedText, "站在山顶上的那一刻简直太棒了！")
        XCTAssertEqual(best?.engineTier, .cloudAI(modelID: "claude-haiku"))
        XCTAssertEqual(coordinator.state(for: item), .translated(refined))
    }
}
