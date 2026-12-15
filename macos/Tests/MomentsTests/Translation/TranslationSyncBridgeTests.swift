import Foundation
import MomentsCore
import XCTest
@testable import Moments

/// Shared deterministic test doubles for `TranslationSyncBridgeTests` and
/// `PartnerNotifierTranslationTests`.
final class T5StubEngine: TranslationEngine, @unchecked Sendable {
    private let lock = NSLock()
    let engineTier: TranslationEngineTier
    let providerDisplayName: String
    var availabilityStatus: TranslationAvailability
    var delay: Duration
    var batchCallCount = 0
    var receivedBatches: [[TranslationRequest]] = []
    var ranOnMainThreadFlags: [Bool] = []
    var translateText: (String) -> String

    init(
        tier: TranslationEngineTier = .appleHighFidelity,
        providerDisplayName: String = "Apple",
        availabilityStatus: TranslationAvailability = .installed,
        delay: Duration = .zero,
        translateText: @escaping (String) -> String = { "译:\($0)" }
    ) {
        self.engineTier = tier; self.providerDisplayName = providerDisplayName
        self.availabilityStatus = availabilityStatus; self.delay = delay; self.translateText = translateText
    }

    func availability(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationAvailability { lock.lock(); defer { lock.unlock() }; return availabilityStatus }
    func translate(_ request: TranslationRequest) async throws -> TranslationResult { try await translateBatch([request])[0] }

    func translateBatch(_ requests: [TranslationRequest]) async throws -> [TranslationResult] {
        lock.lock()
        batchCallCount += 1; receivedBatches.append(requests); ranOnMainThreadFlags.append(Thread.isMainThread)
        let sleepDuration = delay; let fn = translateText
        lock.unlock()
        if sleepDuration > .zero { try await Task.sleep(for: sleepDuration) }
        return requests.map { TranslationResult(id: $0.id, translatedText: fn($0.text), sourceLanguage: $0.sourceLanguage, targetLanguage: $0.targetLanguage, engineTier: engineTier, providerDisplayName: providerDisplayName) }
    }
}

final class T5FakeAppleBackend: AppleTranslationBackend, @unchecked Sendable {
    private let lock = NSLock()
    let supportsDirectBackgroundSession = true
    let supportsHighFidelityStrategy = true
    let supportsNativeSkipsTranslation = false
    var availabilityStatus: TranslationAvailability
    var directCallCount = 0

    init(availabilityStatus: TranslationAvailability = .installed) { self.availabilityStatus = availabilityStatus }

    func availability(from source: TranslationLanguage, to target: TranslationLanguage, preferHighFidelity: Bool) async -> TranslationAvailability {
        lock.lock(); defer { lock.unlock() }
        return availabilityStatus
    }

    func translateBatchDirect(_ payloads: [TranslationSessionPayload], source: TranslationLanguage, target: TranslationLanguage, preferHighFidelity: Bool) async throws -> [String: String] {
        lock.lock(); directCallCount += 1; lock.unlock()
        var output: [String: String] = [:]
        for payload in payloads {
            let input = payload.bypassProtection ? payload.protectedText.originalText : payload.protectedText.placeholderText
            output[payload.id] = input
                .replacingOccurrences(of: "Lukas", with: "WRONG-LUKAS")
                .replacingOccurrences(of: "Hanna", with: "WRONG-HANNA")
                .replacingOccurrences(of: "小满", with: "WRONG-NICK")
                .replacingOccurrences(of: "trinken Kaffee in München", with: "在慕尼黑喝咖啡")
                .replacingOccurrences(of: "und", with: "和")
        }
        return output
    }
}

private final class SpyHostBridge: TranslationSessionBridging, @unchecked Sendable {
    private let lock = NSLock()
    var prepareDownloadCount = 0
    var hostTranslateCount = 0
    func translateBatchViaHost(_ payloads: [TranslationSessionPayload], source: TranslationLanguage, target: TranslationLanguage, preferHighFidelity: Bool) async throws -> [String: String] {
        lock.lock(); hostTranslateCount += 1; lock.unlock(); return [:]
    }
    func prepareLanguagePack(from source: TranslationLanguage, to target: TranslationLanguage) async throws {
        lock.lock(); prepareDownloadCount += 1; lock.unlock()
    }
}

@MainActor
final class TranslationSyncBridgeTests: XCTestCase {
    private var tempRoot: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("Moments-SyncBridgeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        suiteName = "com.moments.tests.translation-sync-bridge.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        try super.tearDownWithError()
    }

    private func makeBridge(
        engine: any TranslationEngine,
        gate: TransitionFreezeGate? = nil,
        glossary: TranslationGlossary = .empty
    ) -> (TranslationSyncBridge, TranslationCache) {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent(UUID().uuidString, isDirectory: true))
        let bridge = TranslationSyncBridge(
            engine: engine, cache: cache, settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified }, transitionGate: gate, glossary: glossary
        )
        return (bridge, cache)
    }

    func testPrewarmTranslatesPartnerArrivalsAndUsesL0CacheOnRepeat() async {
        let engine = T5StubEngine()
        let (bridge, _) = makeBridge(engine: engine)
        let arrivals = [
            SyncArrival(kind: .memory, recordID: "mem-1", memoryID: "mem-1", text: "Wir waren heute am Tegernsee und die Sonne schien."),
            SyncArrival(kind: .comment, recordID: "com-1", memoryID: "mem-1", text: "Das war ein wunderschöner Ausflug zusammen!"),
            SyncArrival(kind: .memory, recordID: "mem-1", memoryID: "mem-1", text: "Wir waren heute am Tegernsee und die Sonne schien."),
        ]

        let first = await bridge.prewarm(arrivals: arrivals, defaults: defaults, waitForTransition: false)
        XCTAssertEqual(first.translatedCount, 2)
        XCTAssertEqual(first.cacheHitCount, 0)
        XCTAssertEqual(engine.batchCallCount, 1)
        XCTAssertEqual(engine.receivedBatches.first?.count, 2)
        XCTAssertEqual(first.translationsByID["mem-1"], "译:\(arrivals[0].text)")

        let second = await bridge.prewarm(arrivals: arrivals, defaults: defaults, waitForTransition: false)
        XCTAssertEqual(second.translatedCount, 0)
        XCTAssertEqual(second.cacheHitCount, 2)
        XCTAssertEqual(engine.batchCallCount, 1)
    }

    func testPrewarmWaitsForTransitionFreezeGateAndRunsOffMainThread() async {
        let engine = T5StubEngine()
        let gate = TransitionFreezeGate()
        let (bridge, _) = makeBridge(engine: engine, gate: gate)
        let arrival = SyncArrival(kind: .memory, recordID: "mem-gate", memoryID: "mem-gate", text: "Der Abend am Hafen war unglaublich ruhig und schön.")

        let token = gate.begin(maxDuration: .seconds(5))
        let task = Task { await bridge.prewarm(arrivals: [arrival], defaults: defaults, waitForTransition: true) }
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(engine.batchCallCount, 0)

        gate.end(token)
        let outcome = await task.value
        XCTAssertEqual(outcome.translatedCount, 1)
        XCTAssertEqual(engine.ranOnMainThreadFlags, [false])
    }

    func testPrewarmSkipsWhenSwitchOffOwnContentOrCloudAI() async {
        let engine = T5StubEngine()
        let (bridge, cache) = makeBridge(engine: engine)

        // Own items are never auto-translated; partner items are.
        let mixed = [
            TranslationItemInput(id: "own-1", text: "Ich habe heute selbst auf Deutsch geschrieben.", author: .own),
            TranslationItemInput(id: "partner-1", text: "Wir fahren nächsten Sommer wieder an diesen Strand.", author: .partner),
        ]
        let mixedOutcome = await bridge.prewarm(mixed, waitForTransition: false)
        XCTAssertEqual(mixedOutcome.translatedCount, 1)
        XCTAssertEqual(mixedOutcome.skippedCount, 1)
        XCTAssertNil(mixedOutcome.translationsByID["own-1"])

        // Auto-translate switch OFF -> zero calls.
        TranslationSettings.setAutoTranslateEnabled(false, in: defaults)
        let offOutcome = await bridge.prewarm(
            arrivals: [SyncArrival(kind: .memory, recordID: "m-off", memoryID: "m-off", text: "Heute hat es geregnet.")],
            defaults: defaults, waitForTransition: false
        )
        XCTAssertEqual(offOutcome.translatedCount, 0)
        XCTAssertEqual(engine.batchCallCount, 1)

        // Cloud AI engine is always refused.
        TranslationSettings.setAutoTranslateEnabled(true, in: defaults)
        let cloudEngine = T5StubEngine(tier: .cloudAI(modelID: "synthetic-cloud"), providerDisplayName: "Cloud")
        let (cloudBridge, cloudCache) = makeBridge(engine: cloudEngine)
        let cloudOutcome = await cloudBridge.prewarm(
            arrivals: [SyncArrival(kind: .memory, recordID: "m-cloud", memoryID: "m-cloud", text: "Dieses Essen war großartig!")],
            defaults: defaults, waitForTransition: false
        )
        XCTAssertEqual(cloudOutcome.translatedCount, 0)
        XCTAssertEqual(cloudEngine.batchCallCount, 0)
        XCTAssertEqual(cloudCache.count, 0)
        XCTAssertEqual(cache.count, 1)
    }

    func testPrewarmSkipsSilentlyWithoutDownloadingAndProtectsNames() async {
        let backendUnsupported = T5FakeAppleBackend(availabilityStatus: .supported)
        let hostSpy = SpyHostBridge()
        let (noPackBridge, noPackCache) = makeBridge(
            engine: AppleTranslationEngine(preferHighFidelity: true, hostBridge: hostSpy, backend: backendUnsupported)
        )
        let noPackOutcome = await noPackBridge.prewarm(
            arrivals: [SyncArrival(kind: .memory, recordID: "m-nopack", memoryID: "m-nopack", text: "Guten Morgen aus dem Café am Fluss.")],
            defaults: defaults, waitForTransition: false
        )
        XCTAssertEqual(noPackOutcome.missingPackCount, 1)
        XCTAssertEqual(backendUnsupported.directCallCount, 0)
        XCTAssertEqual(hostSpy.prepareDownloadCount, 0)
        XCTAssertEqual(noPackCache.count, 0)

        defaults.set("小满", forKey: AuthorNames.myNameKey)
        defaults.set("Hanna", forKey: AuthorNames.partnerNameKey)
        let (namesBridge, _) = makeBridge(
            engine: AppleTranslationEngine(preferHighFidelity: true, hostBridge: nil, backend: T5FakeAppleBackend(availabilityStatus: .installed)),
            glossary: TranslationGlossary(personNames: ["Lukas"])
        )
        let namesOutcome = await namesBridge.prewarm(
            arrivals: [SyncArrival(kind: .memory, recordID: "m-names", memoryID: "m-names", text: "Lukas und Hanna trinken Kaffee in München.")],
            defaults: defaults, waitForTransition: false
        )
        let translated = namesOutcome.translationsByID["m-names"] ?? ""
        XCTAssertTrue(translated.contains("Lukas") && translated.contains("Hanna"))
        XCTAssertFalse(translated.contains("WRONG-LUKAS") || translated.contains("WRONG-HANNA"))
        XCTAssertTrue(translated.contains("慕尼黑"))
    }
}
