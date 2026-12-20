import XCTest
import MomentsCore
@testable import Moments

/// Deterministic MainActor signal so async tests never rely on `Task.yield()` counts.
@MainActor
private final class TestSignal {
    private var count = 0
    private var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func fire() {
        count += 1
        var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in waiters {
            if count >= waiter.target {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        waiters = remaining
    }

    func wait(for target: Int = 1) async {
        if count >= target { return }
        await withCheckedContinuation { continuation in
            if count >= target {
                continuation.resume()
            } else {
                waiters.append((target, continuation))
            }
        }
    }
}

private final class CancellableContinuationBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var cancelled = false

    func store(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        if cancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(throwing: CancellationError())
    }
}

private final class StubTranslationEngine: TranslationEngine, @unchecked Sendable {
    private let lock = NSLock()
    let engineTier: TranslationEngineTier
    let providerDisplayName: String
    var availabilityByPair: [String: TranslationAvailability]
    var batchCallCount = 0
    var receivedBatches: [[TranslationRequest]] = []
    var asyncTranslateHandler: ([TranslationRequest]) async throws -> [TranslationResult]

    init(
        tier: TranslationEngineTier = .appleHighFidelity,
        providerDisplayName: String = "Apple",
        availabilityByPair: [String: TranslationAvailability] = [:],
        translateHandler: @escaping (TranslationRequest) throws -> String = { "ZH(\($0.text))" }
    ) {
        self.engineTier = tier
        self.providerDisplayName = providerDisplayName
        self.availabilityByPair = availabilityByPair
        self.asyncTranslateHandler = { requests in
            try requests.map { req in
                TranslationResult(
                    id: req.id,
                    translatedText: try translateHandler(req),
                    sourceLanguage: req.sourceLanguage,
                    targetLanguage: req.targetLanguage,
                    engineTier: tier,
                    providerDisplayName: providerDisplayName
                )
            }
        }
    }

    init(
        tier: TranslationEngineTier = .appleHighFidelity,
        providerDisplayName: String = "Apple",
        availabilityByPair: [String: TranslationAvailability] = [:],
        asyncBatchHandler: @escaping ([TranslationRequest]) async throws -> [TranslationResult]
    ) {
        self.engineTier = tier
        self.providerDisplayName = providerDisplayName
        self.availabilityByPair = availabilityByPair
        self.asyncTranslateHandler = asyncBatchHandler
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
        let handler = asyncTranslateHandler
        lock.unlock()

        return try await handler(requests)
    }
}

private struct UnavailableCloudStubEngine: TranslationEngine {
    let engineTier: TranslationEngineTier = .cloudAI(modelID: "")
    let providerDisplayName: String = "Cloud AI (test)"

    func availability(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationAvailability {
        .unsupported
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        throw AIFailure(.notSetUp, detail: "unit test stub")
    }
}

private final class LateCompletingCloudStubEngine: TranslationEngine, @unchecked Sendable {
    let engineTier: TranslationEngineTier = .cloudAI(modelID: "late-stub")
    let providerDisplayName = "LateStub"
    private let lock = NSLock()
    private var pending: [(TranslationRequest, CheckedContinuation<TranslationResult, Error>)] = []
    private var startedWaiter: CheckedContinuation<Void, Never>?

    func availability(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationAvailability {
        .installed
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            pending.append((request, continuation))
            let startedWaiter = self.startedWaiter
            self.startedWaiter = nil
            lock.unlock()
            startedWaiter?.resume()
        }
    }

    func waitUntilStarted() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if pending.isEmpty {
                startedWaiter = continuation
                lock.unlock()
            } else {
                lock.unlock()
                continuation.resume()
            }
        }
    }

    func complete(translatedText: String) {
        lock.lock()
        guard !pending.isEmpty else { lock.unlock(); return }
        let (request, continuation) = pending.removeFirst()
        pending.removeAll()
        lock.unlock()
        continuation.resume(returning: TranslationResult(
            id: request.id,
            translatedText: translatedText,
            sourceLanguage: request.sourceLanguage,
            targetLanguage: request.targetLanguage,
            engineTier: engineTier,
            providerDisplayName: providerDisplayName
        ))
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
            cloudEngineProvider: { UnavailableCloudStubEngine() },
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
            cloudEngineProvider: { UnavailableCloudStubEngine() },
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

    func testConcurrentTranslateSameItemDeduplicatesIntoSingleEngineCall() async {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("DedupSingle", isDirectory: true))
        let enteredEngine = TestSignal()
        var resumeEngine: CheckedContinuation<[TranslationResult], Error>?
        let engine = StubTranslationEngine { _ in
            try await withCheckedThrowingContinuation { continuation in
                Task { @MainActor in
                    resumeEngine = continuation
                    enteredEngine.fire()
                }
            }
        }
        let coordinator = TranslationCoordinator(
            engine: engine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { UnavailableCloudStubEngine() },
            transitionGate: nil
        )

        let itemA = TranslationItemInput(id: "c1", text: "Das war ein wunderschöner Abend!", author: .partner)
        let itemB = TranslationItemInput(id: "c2", text: "Das war ein wunderschöner Abend!", author: .partner)

        let taskA = Task { await coordinator.translate(itemA) }
        await enteredEngine.wait(for: 1)

        // Second concurrent call arrives while first is in-flight -> piggybacks on same slot.
        let taskB = Task { await coordinator.translate(itemB) }
        await Task.yield()
        XCTAssertEqual(engine.batchCallCount, 1)

        let req = engine.receivedBatches[0][0]
        resumeEngine?.resume(returning: [
            TranslationResult(
                id: req.id,
                translatedText: "那是一个美好的夜晚！",
                sourceLanguage: .german,
                targetLanguage: .chineseSimplified,
                engineTier: .appleHighFidelity,
                providerDisplayName: "Apple"
            )
        ])

        let resultA = await taskA.value
        let resultB = await taskB.value
        XCTAssertEqual(resultA.translatedResult?.id, "c1")
        XCTAssertEqual(resultB.translatedResult?.id, "c2")
        XCTAssertEqual(resultA.translatedResult?.translatedText, "那是一个美好的夜晚！")
        XCTAssertEqual(resultB.translatedResult?.translatedText, "那是一个美好的夜晚！")
        XCTAssertEqual(engine.batchCallCount, 1)
    }

    func testForceRefreshPreventsStaleOverwriteOrDedupDeletion() async {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("ForceRefresh", isDirectory: true))
        let enteredEngine = TestSignal()
        var continuations: [CheckedContinuation<[TranslationResult], Error>] = []
        let engine = StubTranslationEngine { _ in
            try await withCheckedThrowingContinuation { continuation in
                Task { @MainActor in
                    continuations.append(continuation)
                    enteredEngine.fire()
                }
            }
        }
        let coordinator = TranslationCoordinator(
            engine: engine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { UnavailableCloudStubEngine() },
            transitionGate: nil
        )

        let item = TranslationItemInput(id: "m-race", text: "Wir fahren morgen früh nach Wien.", author: .partner)

        let firstTask = Task { await coordinator.translate(item) }
        await enteredEngine.wait(for: 1)
        XCTAssertEqual(continuations.count, 1)

        // Start a forceRefresh while generation 1 is still pending.
        let secondTask = Task { await coordinator.translate(item, forceRefresh: true) }
        await enteredEngine.wait(for: 2)
        XCTAssertEqual(continuations.count, 2)

        // Generation 2 completes FIRST with fresh output.
        let req2 = engine.receivedBatches[1][0]
        continuations[1].resume(returning: [
            TranslationResult(
                id: req2.id,
                translatedText: "最新译文：我们明早去维也纳。",
                sourceLanguage: .german,
                targetLanguage: .chineseSimplified,
                engineTier: .appleHighFidelity,
                providerDisplayName: "Apple"
            )
        ])
        let secondOutcome = await secondTask.value
        XCTAssertEqual(secondOutcome.translatedResult?.translatedText, "最新译文：我们明早去维也纳。")

        // Generation 1 completes LATE with stale output -> MUST NOT overwrite state or cache.
        let req1 = engine.receivedBatches[0][0]
        continuations[0].resume(returning: [
            TranslationResult(
                id: req1.id,
                translatedText: "过时译文",
                sourceLanguage: .german,
                targetLanguage: .chineseSimplified,
                engineTier: .appleHighFidelity,
                providerDisplayName: "Apple"
            )
        ])
        _ = await firstTask.value

        XCTAssertEqual(coordinator.state(for: item).translatedResult?.translatedText, "最新译文：我们明早去维也纳。")
        XCTAssertEqual(coordinator.cachedTranslation(for: item)?.translatedText, "最新译文：我们明早去维也纳。")
    }

    func testPrewarmChapterDeduplicatesDuplicatesAndSharesInFlightWithTranslate() async {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("PrewarmDedup", isDirectory: true))
        let enteredEngine = TestSignal()
        var resumeBatch: CheckedContinuation<[TranslationResult], Error>?
        let engine = StubTranslationEngine { _ in
            try await withCheckedThrowingContinuation { continuation in
                Task { @MainActor in
                    resumeBatch = continuation
                    enteredEngine.fire()
                }
            }
        }
        let coordinator = TranslationCoordinator(
            engine: engine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { UnavailableCloudStubEngine() },
            transitionGate: nil
        )

        let dup1 = TranslationItemInput(id: "c1", text: "Vielen Dank für die schönen Fotos!", author: .partner)
        let dup2 = TranslationItemInput(id: "c2", text: "Vielen Dank für die schönen Fotos!", author: .partner)
        let other = TranslationItemInput(id: "c3", text: "Ich freue mich schon auf nächste Woche.", author: .partner)

        let prewarmTask = Task {
            await coordinator.prewarmChapter([dup1, dup2, other], waitForTransition: false)
        }
        await enteredEngine.wait(for: 1)

        // While prewarm is in-flight, a visible row calls translate(dup1):
        // must piggyback on the in-flight slot instead of calling the engine again.
        let rowTask = Task {
            await coordinator.translate(dup1)
        }
        await Task.yield()

        XCTAssertEqual(engine.batchCallCount, 1)
        XCTAssertEqual(engine.receivedBatches[0].count, 2, "Duplicate texts must be sent only once")

        let results = engine.receivedBatches[0].map { req in
            TranslationResult(
                id: req.id,
                translatedText: "ZH(\(req.text))",
                sourceLanguage: req.sourceLanguage,
                targetLanguage: req.targetLanguage,
                engineTier: .appleHighFidelity,
                providerDisplayName: "Apple"
            )
        }
        resumeBatch?.resume(returning: results)

        let prewarmMap = await prewarmTask.value
        let rowState = await rowTask.value

        XCTAssertEqual(prewarmMap["c1"]?.translatedResult?.id, "c1")
        XCTAssertEqual(prewarmMap["c2"]?.translatedResult?.id, "c2")
        XCTAssertEqual(prewarmMap["c3"]?.translatedResult?.id, "c3")
        XCTAssertEqual(rowState.translatedResult?.translatedText, "ZH(\(dup1.text))")
        XCTAssertEqual(engine.batchCallCount, 1)
    }

    func testPrewarmChapterCancellationRollsBackTranslatingState() async {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("CancelRollback", isDirectory: true))
        let enteredEngine = TestSignal()
        let cancelBox = CancellableContinuationBox<[TranslationResult]>()
        var attempt = 0
        let engine = StubTranslationEngine { requests in
            attempt += 1
            if attempt == 1 {
                return try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        cancelBox.store(continuation)
                        Task { @MainActor in enteredEngine.fire() }
                    }
                } onCancel: {
                    cancelBox.cancel()
                }
            }
            return requests.map { req in
                TranslationResult(
                    id: req.id,
                    translatedText: "ZH(\(req.text))",
                    sourceLanguage: req.sourceLanguage,
                    targetLanguage: req.targetLanguage,
                    engineTier: .appleHighFidelity,
                    providerDisplayName: "Apple"
                )
            }
        }

        let coordinator = TranslationCoordinator(
            engine: engine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { UnavailableCloudStubEngine() },
            transitionGate: nil
        )
        let item = TranslationItemInput(id: "m-cancel", text: "Wir bleiben noch zwei Tage in den Bergen.", author: .partner)

        let task = Task {
            await coordinator.prewarmChapter([item], waitForTransition: false)
        }
        await enteredEngine.wait(for: 1)
        XCTAssertEqual(coordinator.state(for: item), .translating)

        task.cancel()
        _ = await task.value

        // Must roll back from `.translating` to `.idle` so re-entering the chapter works.
        XCTAssertEqual(coordinator.state(for: item), .idle)

        let retry = await coordinator.prewarmChapter([item], waitForTransition: false)
        XCTAssertEqual(retry["m-cancel"]?.translatedResult?.translatedText, "ZH(\(item.text))")
    }

    func testOwnAuthorContentIsNeverAutoTranslatedOrServedFromPartnerCache() async {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("OwnIsolation", isDirectory: true))
        let engine = StubTranslationEngine()
        let coordinator = TranslationCoordinator(
            engine: engine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { UnavailableCloudStubEngine() },
            transitionGate: nil
        )

        let sharedSentence = "Das Essen hier schmeckt unglaublich gut!"
        let partnerItem = TranslationItemInput(id: "partner-1", text: sharedSentence, author: .partner)
        let ownItem = TranslationItemInput(id: "own-1", text: sharedSentence, author: .own)

        // Partner writes the sentence -> cached.
        let partnerState = await coordinator.translate(partnerItem)
        XCTAssertNotNil(partnerState.translatedResult)
        XCTAssertEqual(engine.batchCallCount, 1)

        // Own item with the exact same foreign text stays untouched on automatic trigger.
        XCTAssertNil(coordinator.cachedTranslation(for: ownItem))
        XCTAssertEqual(coordinator.state(for: ownItem), .original)
        let ownState = await coordinator.translate(ownItem)
        XCTAssertEqual(ownState, .original)
        XCTAssertEqual(engine.batchCallCount, 1)
    }

    func testMissingLanguagePackPublishesPromptWithoutAutoDownloadAndDeduplicatesConcurrentTaps() async throws {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("MissingPack", isDirectory: true))
        let engine = StubTranslationEngine(availabilityByPair: ["de->zh-Hans": .supported])
        let enteredPrepare = TestSignal()
        var prepareCalls = 0
        var resumeDownload: CheckedContinuation<Void, Error>?

        let coordinator = TranslationCoordinator(
            engine: engine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            languagePackPreparer: { source, target in
                try await withCheckedThrowingContinuation { continuation in
                    Task { @MainActor in
                        prepareCalls += 1
                        resumeDownload = continuation
                        enteredPrepare.fire()
                    }
                }
                engine.setAvailability(.installed, from: source, to: target)
            },
            cloudEngineProvider: { UnavailableCloudStubEngine() },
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

        // Two overlapping taps on the same pair deduplicate to ONE download call.
        let tap1 = Task {
            try await coordinator.requestLanguagePackDownload(
                from: .german,
                to: .chineseSimplified,
                retryItems: [item]
            )
        }
        await enteredPrepare.wait(for: 1)

        let tap2 = Task {
            try await coordinator.requestLanguagePackDownload(
                from: .german,
                to: .chineseSimplified,
                retryItems: [item]
            )
        }
        await Task.yield()
        XCTAssertEqual(prepareCalls, 1)
        XCTAssertTrue(coordinator.downloadingPairs.contains(TranslationLanguagePair(source: .german, target: .chineseSimplified)))

        resumeDownload?.resume()
        try await tap1.value
        try await tap2.value

        XCTAssertEqual(prepareCalls, 1)
        XCTAssertTrue(coordinator.downloadingPairs.isEmpty)
        XCTAssertEqual(
            coordinator.state(for: item).translatedResult?.translatedText,
            "ZH(\(item.text))"
        )
    }

    func testAutoTranslateToggleDisablesAutomaticTranslationWhileManualAndPostDownloadRetryStillWork() async throws {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("Toggle", isDirectory: true))
        let engine = StubTranslationEngine(availabilityByPair: ["de->zh-Hans": .supported])
        // Turn AI organizing off in the same defaults domain: auto-translate stays ON.
        defaults.set(false, forKey: AISettings.enabledKey)

        let coordinator = TranslationCoordinator(
            engine: engine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            languagePackPreparer: { source, target in
                engine.setAvailability(.installed, from: source, to: target)
            },
            cloudEngineProvider: { UnavailableCloudStubEngine() },
            transitionGate: nil
        )
        XCTAssertTrue(coordinator.isAutoTranslateEnabled)

        let autoItem = TranslationItemInput(
            id: "m-auto",
            text: "Ein wunderschöner Tag am Meer mit viel Sonnenschein.",
            author: .partner,
            trigger: .automatic
        )
        let manualItem = TranslationItemInput(
            id: "m-manual",
            text: "Ein wunderschöner Tag am Meer mit viel Sonnenschein.",
            author: .partner,
            trigger: .manual
        )

        coordinator.setAutoTranslateEnabled(false)
        XCTAssertFalse(coordinator.isAutoTranslateEnabled)
        let disabledState = await coordinator.translate(autoItem)
        XCTAssertEqual(disabledState, .original)
        XCTAssertEqual(engine.batchCallCount, 0)

        // Manual trigger still evaluates and reports missing language pack.
        let manualMissing = await coordinator.translate(manualItem)
        XCTAssertEqual(manualMissing, .needsLanguagePack(source: .german, target: .chineseSimplified))

        // After user downloads pack, manual retryItem translates even with auto-translate OFF.
        try await coordinator.requestLanguagePackDownload(
            from: .german,
            to: .chineseSimplified,
            retryItems: [manualItem]
        )
        XCTAssertEqual(
            coordinator.state(for: manualItem).translatedResult?.translatedText,
            "ZH(\(manualItem.text))"
        )
    }

    func testUnsupportedErrorsAndMissingSegmentsNeverPolluteCache() async {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("NoPollution", isDirectory: true))

        // 1. Unsupported language pair.
        let unsupportedEngine = StubTranslationEngine(availabilityByPair: ["de->zh-Hans": .unsupported])
        let unsupportedCoord = TranslationCoordinator(
            engine: unsupportedEngine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { UnavailableCloudStubEngine() },
            transitionGate: nil
        )
        let item = TranslationItemInput(id: "m1", text: "Wir treffen uns um acht Uhr am Bahnhof.", author: .partner)
        let unsupportedState = await unsupportedCoord.translate(item)
        XCTAssertEqual(unsupportedState, .unsupported(source: .german, target: .chineseSimplified))
        XCTAssertEqual(cache.count, 0)

        // 2. Engine throws transient failure.
        let failingEngine = StubTranslationEngine { _ in
            throw TranslationEngineError.underlying("Test/500")
        }
        let failingCoord = TranslationCoordinator(
            engine: failingEngine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { UnavailableCloudStubEngine() },
            transitionGate: nil
        )
        let failedState = await failingCoord.translate(item)
        XCTAssertEqual(failedState, .failed)
        XCTAssertEqual(cache.count, 0)

        // 3. Engine drops segment responses (partial/empty batch return) -> must fail, never cache original text.
        let partialEngine = StubTranslationEngine { _ in [] }
        let partialCoord = TranslationCoordinator(
            engine: partialEngine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { UnavailableCloudStubEngine() },
            transitionGate: nil
        )
        let partialSingle = await partialCoord.translate(item)
        XCTAssertEqual(partialSingle, .failed)
        XCTAssertEqual(cache.count, 0)

        let partialChapter = await partialCoord.prewarmChapter([item], waitForTransition: false)
        XCTAssertEqual(partialChapter["m1"], .failed)
        XCTAssertEqual(cache.count, 0)
    }

    func testStoreOverrideUpdatesL0CacheWithCloudAIRefinement() async {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("Override", isDirectory: true))
        let engine = StubTranslationEngine(tier: .appleHighFidelity, providerDisplayName: "Apple")
        let coordinator = TranslationCoordinator(
            engine: engine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { UnavailableCloudStubEngine() },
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

    func testLateRefinementDoesNotRefillCacheAfterReset() async throws {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("LateRefinement", isDirectory: true))
        let cloud = LateCompletingCloudStubEngine()
        let coordinator = TranslationCoordinator(
            engine: StubTranslationEngine(),
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { UnavailableCloudStubEngine() },
            transitionGate: nil
        )
        let item = TranslationItemInput(id: "m-late", text: "Heute war ein guter Tag.", author: .partner, trigger: .manual)
        let refinement = Task { @MainActor in
            try await coordinator.refineWithCloudAI(
                item,
                using: cloud,
                targetLanguage: .chineseSimplified,
                sourceLanguage: .german
            )
        }
        await cloud.waitUntilStarted()
        coordinator.resetCache()
        cloud.complete(translatedText: "今天是美好的一天。")
        _ = try await refinement.value
        XCTAssertNil(coordinator.cachedTranslation(for: item), "A late refinement must not refill a cleared cache")
    }
}
