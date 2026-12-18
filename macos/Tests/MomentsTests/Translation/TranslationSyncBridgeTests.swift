import Foundation
import MomentsCore
import SwiftData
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
    private var _batchCallCount = 0
    private var _receivedBatches: [[TranslationRequest]] = []
    private var _ranOnMainThreadFlags: [Bool] = []
    var translateText: (String) -> String
    var customBatchHandler: ((Int, [TranslationRequest]) async throws -> [TranslationResult])?

    var batchCallCount: Int { lock.lock(); defer { lock.unlock() }; return _batchCallCount }
    var receivedBatches: [[TranslationRequest]] { lock.lock(); defer { lock.unlock() }; return _receivedBatches }
    var ranOnMainThreadFlags: [Bool] { lock.lock(); defer { lock.unlock() }; return _ranOnMainThreadFlags }

    init(
        tier: TranslationEngineTier = .appleHighFidelity,
        providerDisplayName: String = "Apple",
        availabilityStatus: TranslationAvailability = .installed,
        delay: Duration = .zero,
        translateText: @escaping (String) -> String = { "译:\($0)" },
        customBatchHandler: ((Int, [TranslationRequest]) async throws -> [TranslationResult])? = nil
    ) {
        self.engineTier = tier; self.providerDisplayName = providerDisplayName
        self.availabilityStatus = availabilityStatus; self.delay = delay
        self.translateText = translateText; self.customBatchHandler = customBatchHandler
    }

    func availability(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationAvailability { lock.lock(); defer { lock.unlock() }; return availabilityStatus }
    func translate(_ request: TranslationRequest) async throws -> TranslationResult { try await translateBatch([request])[0] }

    func translateBatch(_ requests: [TranslationRequest]) async throws -> [TranslationResult] {
        lock.lock()
        _batchCallCount += 1
        let callIndex = _batchCallCount
        _receivedBatches.append(requests)
        _ranOnMainThreadFlags.append(Thread.isMainThread)
        let sleepDuration = delay; let fn = translateText; let handler = customBatchHandler
        lock.unlock()
        if let handler { return try await handler(callIndex, requests) }
        if sleepDuration > .zero { try await Task.sleep(for: sleepDuration) }
        return requests.map { TranslationResult(id: $0.id, translatedText: fn($0.text), sourceLanguage: $0.sourceLanguage, targetLanguage: $0.targetLanguage, engineTier: engineTier, providerDisplayName: providerDisplayName) }
    }
}

final class T5FakeAppleBackend: AppleTranslationBackend, @unchecked Sendable {
    private let lock = NSLock()
    let supportsDirectBackgroundSession: Bool
    let supportsHighFidelityStrategy = true
    let supportsNativeSkipsTranslation = false
    var availabilityStatus: TranslationAvailability
    var directCallCount = 0

    init(availabilityStatus: TranslationAvailability = .installed, supportsDirectBackgroundSession: Bool = true) {
        self.availabilityStatus = availabilityStatus
        self.supportsDirectBackgroundSession = supportsDirectBackgroundSession
    }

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

    func testNotificationTimeoutJoinsInFlightPrewarmWithoutCancellingIt() async {
        let engine = T5StubEngine(delay: .milliseconds(180)) { _ in "湖边日落非常温柔。" }
        let (bridge, cache) = makeBridge(engine: engine)
        let text = "Der Sonnenuntergang am See war heute besonders warm."
        let arrival = SyncArrival(kind: .memory, recordID: "m-shared", memoryID: "m-shared", text: text)

        let prewarmTask = Task { await bridge.prewarm(arrivals: [arrival], defaults: defaults, waitForTransition: false) }
        try? await Task.sleep(for: .milliseconds(30))

        // Notification hits timeout while joining prewarm's in-flight slot: returns nil without cancelling prewarm.
        let timedOut = await bridge.translateForNotification(text: text, id: "m-shared", timeout: .milliseconds(40))
        XCTAssertNil(timedOut)

        let outcome = await prewarmTask.value
        XCTAssertEqual(outcome.translatedCount, 1)
        XCTAssertEqual(outcome.translationsByID["m-shared"], "湖边日落非常温柔。")
        XCTAssertEqual(engine.batchCallCount, 1)
        XCTAssertEqual(cache.count, 1)

        // Next notification hits L0 cache immediately with zero extra engine calls.
        let cached = await bridge.translateForNotification(text: text, id: "m-shared", timeout: .seconds(1))
        XCTAssertEqual(cached, "湖边日落非常温柔。")
        XCTAssertEqual(engine.batchCallCount, 1)
    }

    func testEnqueuePrewarmRegistersAndCleansUpWithoutLeakingTasks() async {
        let engine = T5StubEngine()
        let (bridge, cache) = makeBridge(engine: engine)

        for idx in 0..<30 {
            let arrival = SyncArrival(
                kind: .memory,
                recordID: "m-rapid-\(idx)",
                memoryID: "m-rapid-\(idx)",
                text: "Heute war ein ruhiger Tag am Meer Nummer \(idx)."
            )
            bridge.enqueuePrewarm(arrivals: [arrival], defaults: defaults)
        }

        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while bridge.pendingPrewarmTaskCount > 0 && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(bridge.pendingPrewarmTaskCount, 0)
        XCTAssertEqual(cache.count, 30)
    }

    func testEngineUnavailableOnMacOS15SkipsSilentlyWithoutErrorLog() async {
        let macOS15Backend = T5FakeAppleBackend(availabilityStatus: .installed, supportsDirectBackgroundSession: false)
        let (bridge, cache) = makeBridge(
            engine: AppleTranslationEngine(preferHighFidelity: true, hostBridge: nil, backend: macOS15Backend)
        )
        let beforeErrorCount = MomentsLog.journal.recent.filter {
            $0.name == "translation-sync-prewarm-failed" || $0.name == "translation-notification-failed"
        }.count

        let arrival = SyncArrival(kind: .memory, recordID: "m-mac15", memoryID: "m-mac15", text: "Wir treffen uns morgen früh am Bahnhof.")
        let prewarmOutcome = await bridge.prewarm(arrivals: [arrival], defaults: defaults, waitForTransition: false)
        let notificationResult = await bridge.translateForNotification(text: arrival.text, id: arrival.recordID, timeout: .seconds(1))

        let afterErrorCount = MomentsLog.journal.recent.filter {
            $0.name == "translation-sync-prewarm-failed" || $0.name == "translation-notification-failed"
        }.count
        XCTAssertEqual(prewarmOutcome.translatedCount, 0)
        XCTAssertEqual(prewarmOutcome.failedCount, 0)
        XCTAssertEqual(prewarmOutcome.skippedCount, 1)
        XCTAssertNil(notificationResult)
        XCTAssertEqual(cache.count, 0)
        XCTAssertEqual(afterErrorCount, beforeErrorCount)
    }

    func testLibraryStoreSyncsVisiblePersonGlossaryOnStartAndPersonSave() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let lukas = Person(name: "Lukas")
        let hidden = Person(name: "HiddenFriend", hidden: true)
        context.insert(lukas)
        context.insert(hidden)
        try context.save()

        defaults.set("Alex", forKey: AuthorNames.myNameKey)
        defaults.set("小满", forKey: AuthorNames.partnerNameKey)

        let backend = T5FakeAppleBackend(availabilityStatus: .installed, supportsDirectBackgroundSession: true)
        let (bridge, cache) = makeBridge(
            engine: AppleTranslationEngine(preferHighFidelity: true, hostBridge: nil, backend: backend)
        )
        let store = LibraryStore()
        store.onProtectedGlossaryChanged = { glossary in
            bridge.updateProtectedGlossary(glossary)
        }
        store.start(context: context)

        let initialViewGlossary = TranslationGlossary.fromAuthorNames(
            myName: "Alex",
            partnerName: "小满",
            personNames: ["Lukas"]
        )
        let initialBridgeGlossary = bridge.effectiveGlossary(defaults: defaults)
        XCTAssertEqual(initialBridgeGlossary.personNames, ["Lukas"])
        XCTAssertFalse(initialBridgeGlossary.personNames.contains("HiddenFriend"))
        XCTAssertEqual(initialBridgeGlossary.fingerprint, initialViewGlossary.fingerprint)

        // Add another visible person and verify ModelContext.didSave updates the bridge glossary automatically.
        let hanna = Person(name: "Hanna")
        context.insert(hanna)
        try context.save()

        let updatedViewGlossary = TranslationGlossary.fromAuthorNames(
            myName: "Alex",
            partnerName: "小满",
            personNames: ["Lukas", "Hanna"]
        )
        let updatedBridgeGlossary = bridge.effectiveGlossary(defaults: defaults)
        XCTAssertEqual(Set(updatedBridgeGlossary.personNames), Set(["Lukas", "Hanna"]))
        XCTAssertEqual(updatedBridgeGlossary.fingerprint, updatedViewGlossary.fingerprint)

        // Prewarm through the bridge: person names stay protected and the view's L0 lookup hits cache with 0 SQLite reads.
        let source = "Lukas und Hanna trinken Kaffee in München."
        let arrival = SyncArrival(kind: .memory, recordID: "m-glossary-sync", memoryID: "m-glossary-sync", text: source)
        let outcome = await bridge.prewarm(arrivals: [arrival], defaults: defaults, waitForTransition: false)
        XCTAssertEqual(outcome.translatedCount, 1)
        let translated = try XCTUnwrap(outcome.translationsByID["m-glossary-sync"])
        XCTAssertTrue(translated.contains("Lukas"))
        XCTAssertTrue(translated.contains("Hanna"))
        XCTAssertFalse(translated.contains("WRONG-LUKAS"))
        XCTAssertFalse(translated.contains("WRONG-HANNA"))

        let readsBefore = cache.sqliteReadCount
        let hit = cache.bestEntry(sourceText: source, targetLanguage: .chineseSimplified, glossary: updatedViewGlossary)
        XCTAssertEqual(hit?.translatedText, translated)
        XCTAssertEqual(cache.sqliteReadCount, readsBefore, "view lookup using matching glossary must hit L0 memory cache")

        // Hiding a person removes them from the protected glossary on save.
        hanna.hidden = true
        try context.save()
        XCTAssertEqual(bridge.effectiveGlossary(defaults: defaults).personNames, ["Lukas"])
    }

    func testLeaveShareAndAccountSwitchClearCacheCoordinatorFeederAndCancelInFlightPrewarms() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let cacheDir = tempRoot.appendingPathComponent("LeaveShareInvalidationCache", isDirectory: true)
        let cache = TranslationCache(directoryURL: cacheDir)
        let feeder = TranslationSearchFeeder()
        feeder.attach(cache: cache, loadSynchronously: true)
        defer { feeder.detach(clearIndex: false) }

        let fastEngine = T5StubEngine(translateText: { _ in "前伴侣的京都咖啡回忆" })
        let slowEngine = T5StubEngine(delay: .milliseconds(350), translateText: { _ in "绝不能在退出共享后写回缓存" })

        var coordinator: TranslationCoordinator? = TranslationCoordinator(
            engine: fastEngine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { T5StubEngine(tier: .cloudAI(modelID: ""), availabilityStatus: .unsupported) },
            transitionGate: nil
        )
        weak var weakCoordinator = coordinator

        let bridge = TranslationSyncBridge(
            engine: slowEngine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            transitionGate: nil
        )

        let exPartnerText = "Wir saßen heute Nachmittag bei Regen im Café in Kyoto."
        let input = TranslationItemInput(id: "m-ex-1", text: exPartnerText, author: .partner)
        let translatedState = await coordinator!.translate(input)
        guard case .translated(let res) = translatedState else {
            return XCTFail("Expected translated state before leaving share, got \(translatedState)")
        }
        XCTAssertEqual(res.translatedText, "前伴侣的京都咖啡回忆")
        XCTAssertEqual(cache.count, 1)
        XCTAssertFalse(coordinator!.statesByLookupKey.isEmpty)
        XCTAssertFalse(feeder.termsBySourceHash.isEmpty)

        // Start a slow background prewarm that is still in-flight when leaving the share.
        let inFlightArrival = SyncArrival(
            kind: .memory,
            recordID: "m-inflight-1",
            memoryID: "m-inflight-1",
            text: "Noch eine neue Erinnerung vom Spaziergang am Fluss."
        )
        bridge.enqueuePrewarm(arrivals: [inFlightArrival], defaults: defaults)
        XCTAssertEqual(bridge.pendingPrewarmTaskCount, 1)

        // 1. Leave share (forgetSyncing) clears cache (memory + disk), coordinator states, feeder, and cancels prewarms.
        let sharing = SharingController()
        let syncStore = try SyncStateStore(folder: tempRoot.appendingPathComponent("SyncState", isDirectory: true))
        sharing.testConfigureLifecycleState(
            container: container,
            settingsStore: syncStore,
            settings: SyncStateStore.Settings(role: .participant),
            phase: .shared(isOwner: false)
        )
        sharing.onTranslationReset = {
            bridge.invalidateForShareOrAccountReset()
        }
        await sharing.testForgetSyncing(removingReceived: true)

        XCTAssertEqual(cache.count, 0, "Leaving share must clear TranslationCache memory and disk entries")
        XCTAssertTrue(coordinator!.statesByLookupKey.isEmpty, "TranslationCoordinator must clear statesByLookupKey on cache .cleared")
        XCTAssertTrue(feeder.termsBySourceHash.isEmpty, "TranslationSearchFeeder must clear indexed terms on cache .cleared")
        XCTAssertEqual(bridge.pendingPrewarmTaskCount, 0, "Leaving share must cancel in-flight TranslationSyncBridge prewarms")

        // Verify disk SQLite is genuinely empty and the cancelled in-flight prewarm never writes back.
        try? await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(cache.count, 0, "Cancelled prewarm must never write stale text back after leave-share reset")
        let reopened = TranslationCache(directoryURL: cacheDir)
        XCTAssertEqual(reopened.count, 0, "On-disk SQLite cache must remain empty after leaving share")

        // 2. Account switch (lockForForeignAccountSwitch) clears everything again.
        _ = await coordinator!.translate(input)
        XCTAssertEqual(cache.count, 1)
        XCTAssertFalse(coordinator!.statesByLookupKey.isEmpty)
        XCTAssertFalse(feeder.termsBySourceHash.isEmpty)
        bridge.enqueuePrewarm(arrivals: [inFlightArrival], defaults: defaults)
        XCTAssertEqual(bridge.pendingPrewarmTaskCount, 1)

        await sharing.lockForForeignAccountSwitch(foreignAccountID: "foreign-mac-account-b")

        XCTAssertEqual(cache.count, 0, "Account switch must clear TranslationCache")
        XCTAssertTrue(coordinator!.statesByLookupKey.isEmpty, "Account switch must clear TranslationCoordinator states")
        XCTAssertTrue(feeder.termsBySourceHash.isEmpty, "Account switch must clear TranslationSearchFeeder")
        XCTAssertEqual(bridge.pendingPrewarmTaskCount, 0, "Account switch must cancel in-flight prewarms")

        try? await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(cache.count, 0)

        // 3. Verify TranslationCoordinator cache observer does not cause a retain cycle.
        coordinator = nil
        XCTAssertNil(weakCoordinator, "TranslationCoordinator must deallocate cleanly without retain cycle from cache observer")
    }
}
