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
}
