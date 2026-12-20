import Foundation
import MomentsCore
import SwiftUI
import XCTest
@testable import Moments

private final class BlockStubEngine: TranslationEngine, @unchecked Sendable {
    let engineTier: TranslationEngineTier
    let providerDisplayName: String
    private let lock = NSLock()
    var availabilityStatus: TranslationAvailability = .installed
    var translateResult: (TranslationRequest) throws -> String
    private var requestsSeen: [TranslationRequest] = []
    var receivedRequests: [TranslationRequest] { lock.withLock { requestsSeen } }

    init(
        tier: TranslationEngineTier = .appleHighFidelity,
        providerDisplayName: String = "Apple",
        availabilityStatus: TranslationAvailability = .installed,
        translateResult: @escaping (TranslationRequest) throws -> String = { "译:\($0.text)" }
    ) {
        self.engineTier = tier
        self.providerDisplayName = providerDisplayName
        self.availabilityStatus = availabilityStatus
        self.translateResult = translateResult
    }

    func availability(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationAvailability {
        lock.lock()
        defer { lock.unlock() }
        return availabilityStatus
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        try await translateBatch([request])[0]
    }

    func translateBatch(_ requests: [TranslationRequest]) async throws -> [TranslationResult] {
        lock.withLock { requestsSeen.append(contentsOf: requests) }
        return try requests.map { req in
            TranslationResult(
                id: req.id,
                translatedText: try translateResult(req),
                sourceLanguage: req.sourceLanguage,
                targetLanguage: req.targetLanguage,
                engineTier: engineTier,
                providerDisplayName: providerDisplayName
            )
        }
    }
}

private final class CancellableCloudStubEngine: TranslationEngine, @unchecked Sendable {
    let engineTier: TranslationEngineTier = .cloudAI(modelID: "stub-cloud")
    let providerDisplayName: String = "StubCloud"
    private let lock = NSLock()
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var cancelledWaiters: [CheckedContinuation<Void, Never>] = []
    private var activeContinuation: CheckedContinuation<TranslationResult, Error>?
    private var activeRequest: TranslationRequest?
    private var requestsSeen: [TranslationRequest] = []
    private var _startCount = 0
    private var _cancelCount = 0

    var startCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _startCount
    }

    var cancelCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _cancelCount
    }

    var receivedRequests: [TranslationRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requestsSeen
    }

    func availability(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationAvailability {
        .installed
    }

    func waitUntilStarted() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if _startCount > 0 {
                lock.unlock()
                continuation.resume()
            } else {
                startedWaiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func waitUntilCancelled() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if _cancelCount > 0 {
                lock.unlock()
                continuation.resume()
            } else {
                cancelledWaiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                _startCount += 1
                let waiters = startedWaiters
                startedWaiters.removeAll()
                if Task.isCancelled {
                    _cancelCount += 1
                    let cWaiters = cancelledWaiters
                    cancelledWaiters.removeAll()
                    lock.unlock()
                    waiters.forEach { $0.resume() }
                    cWaiters.forEach { $0.resume() }
                    continuation.resume(throwing: CancellationError())
                    return
                }
                activeContinuation = continuation
                activeRequest = request
                requestsSeen.append(request)
                lock.unlock()
                waiters.forEach { $0.resume() }
            }
        } onCancel: {
            lock.lock()
            _cancelCount += 1
            let pending = activeContinuation
            activeContinuation = nil
            activeRequest = nil
            let cWaiters = cancelledWaiters
            cancelledWaiters.removeAll()
            lock.unlock()
            pending?.resume(throwing: CancellationError())
            cWaiters.forEach { $0.resume() }
        }
    }

    func complete(translatedText: String) {
        lock.lock()
        let pending = activeContinuation
        let request = activeRequest
        activeContinuation = nil
        activeRequest = nil
        lock.unlock()
        guard let pending, let request else { return }
        pending.resume(
            returning: TranslationResult(
                id: request.id,
                translatedText: translatedText,
                sourceLanguage: request.sourceLanguage,
                targetLanguage: request.targetLanguage,
                engineTier: engineTier,
                providerDisplayName: providerDisplayName
            )
        )
    }
}

private struct BlockUnavailableCloudEngine: TranslationEngine {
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
final class TranslatedTextBlockTests: XCTestCase {
    private var tempRoot: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = try SyntheticAudioFixture.makeVerifiedTempDirectory(name: "Moments-TranslatedTextBlockTests")
        suiteName = "com.moments.tests.translatedTextBlock.\(UUID().uuidString)"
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

    private func makeResult(
        id: String = "m1",
        translatedText: String = "鸭川旁边的风有点凉。",
        source: TranslationLanguage = .german,
        target: TranslationLanguage = .chineseSimplified,
        tier: TranslationEngineTier = .appleHighFidelity,
        provider: String = "Apple"
    ) -> TranslationResult {
        TranslationResult(
            id: id,
            translatedText: translatedText,
            sourceLanguage: source,
            targetLanguage: target,
            engineTier: tier,
            providerDisplayName: provider
        )
    }

    // MARK: - Partner-only auto-translation

    func testOwnTextAlwaysStaysOriginalWithZeroTranslationChrome() {
        let translated = makeResult()
        let model = TranslatedTextDisplayModel.make(
            originalText: "Golden hour by the river.",
            author: .own,
            presentation: .expanded,
            state: .translated(translated),
            isAutoTranslateEnabled: true,
            showingOriginal: false,
            isDownloadingPack: false,
            isRefiningWithAI: false,
            notice: .aiNotConfigured
        )

        XCTAssertEqual(model.renderedText, "Golden hour by the river.")
        XCTAssertFalse(model.isShowingTranslation)
        XCTAssertNil(model.translationResult)
        XCTAssertEqual(model.footnote, .none)
        XCTAssertEqual(model.notice, .none)
        XCTAssertFalse(model.canToggleOriginal)
        XCTAssertFalse(model.showsRefineWithAIAction)
        XCTAssertFalse(model.showsContextMenu)
    }

    // MARK: - Expanded footnote & toggle states

    func testExpandedTranslatedShowsAppleFootnoteAndTogglesCleanlyToOriginal() {
        let original = "Am Kamogawa war der Wind etwas kühl."
        let result = makeResult(translatedText: "鸭川旁边的风有点凉。", provider: "Apple")

        let showingTranslation = TranslatedTextDisplayModel.make(
            originalText: original,
            author: .partner,
            presentation: .expanded,
            state: .translated(result),
            isAutoTranslateEnabled: true,
            showingOriginal: false,
            isDownloadingPack: false,
            isRefiningWithAI: false,
            notice: .none
        )

        XCTAssertEqual(showingTranslation.renderedText, "鸭川旁边的风有点凉。")
        XCTAssertTrue(showingTranslation.isShowingTranslation)
        XCTAssertEqual(
            showingTranslation.footnote,
            .showingTranslation(providerDisplayName: "Apple", sourceLanguage: .german)
        )
        XCTAssertTrue(showingTranslation.canToggleOriginal)
        XCTAssertTrue(showingTranslation.showsRefineWithAIAction)

        let showingOriginal = TranslatedTextDisplayModel.make(
            originalText: original,
            author: .partner,
            presentation: .expanded,
            state: .translated(result),
            isAutoTranslateEnabled: true,
            showingOriginal: true,
            isDownloadingPack: false,
            isRefiningWithAI: false,
            notice: .none
        )

        XCTAssertEqual(showingOriginal.renderedText, original)
        XCTAssertFalse(showingOriginal.isShowingTranslation)
        XCTAssertEqual(showingOriginal.footnote, .showingOriginal(sourceLanguage: .german))
        XCTAssertEqual(showingOriginal.translationResult, result)
        XCTAssertTrue(showingOriginal.canToggleOriginal)
    }

    func testCloudAIRefinedTranslationShowsModelNameAttribution() {
        let result = makeResult(
            translatedText: "鸭川边起风了，微凉。",
            tier: .cloudAI(modelID: "claude-sonnet-4"),
            provider: "Claude"
        )
        let model = TranslatedTextDisplayModel.make(
            originalText: "Am Kamogawa war der Wind etwas kühl.",
            author: .partner,
            presentation: .expanded,
            state: .translated(result),
            isAutoTranslateEnabled: true,
            showingOriginal: false,
            isDownloadingPack: false,
            isRefiningWithAI: false,
            notice: .none
        )

        XCTAssertEqual(model.renderedText, "鸭川边起风了，微凉。")
        XCTAssertEqual(
            model.footnote,
            .showingTranslation(providerDisplayName: "Claude", sourceLanguage: .german)
        )
    }

    // MARK: - Missing language pack & inline download

    func testMissingLanguagePackKeepsOriginalAndShowsExplicitDownloadGuidance() {
        let original = "Am Kamogawa war der Wind etwas kühl."
        let idlePack = TranslatedTextDisplayModel.make(
            originalText: original,
            author: .partner,
            presentation: .expanded,
            state: .needsLanguagePack(source: .german, target: .chineseSimplified),
            isAutoTranslateEnabled: true,
            showingOriginal: false,
            isDownloadingPack: false,
            isRefiningWithAI: false,
            notice: .none
        )

        XCTAssertEqual(idlePack.renderedText, original)
        XCTAssertFalse(idlePack.isShowingTranslation)
        XCTAssertEqual(
            idlePack.footnote,
            .needsLanguagePack(source: .german, target: .chineseSimplified, isDownloading: false)
        )
        XCTAssertFalse(idlePack.canToggleOriginal)
        XCTAssertTrue(idlePack.showsRefineWithAIAction)

        let downloadingPack = TranslatedTextDisplayModel.make(
            originalText: original,
            author: .partner,
            presentation: .expanded,
            state: .needsLanguagePack(source: .german, target: .chineseSimplified),
            isAutoTranslateEnabled: true,
            showingOriginal: false,
            isDownloadingPack: true,
            isRefiningWithAI: false,
            notice: .none
        )
        XCTAssertEqual(
            downloadingPack.footnote,
            .needsLanguagePack(source: .german, target: .chineseSimplified, isDownloading: true)
        )
    }

    // MARK: - Compact card presentation (2 lines, zero buttons)

    func testCompactPresentationShowsPureTranslationWithZeroButtonsOrFootnotes() {
        let result = makeResult(translatedText: "鸭川旁边的风有点凉。")
        let translatedCard = TranslatedTextDisplayModel.make(
            originalText: "Am Kamogawa war der Wind etwas kühl.",
            author: .partner,
            presentation: .compact(lineLimit: 2),
            state: .translated(result),
            isAutoTranslateEnabled: true,
            showingOriginal: false,
            isDownloadingPack: false,
            isRefiningWithAI: false,
            notice: .aiNotConfigured
        )

        XCTAssertEqual(translatedCard.renderedText, "鸭川旁边的风有点凉。")
        XCTAssertTrue(translatedCard.isShowingTranslation)
        XCTAssertEqual(translatedCard.footnote, .none)
        XCTAssertEqual(translatedCard.notice, .none)
        XCTAssertFalse(translatedCard.canToggleOriginal)
        XCTAssertFalse(translatedCard.showsRefineWithAIAction)
        XCTAssertFalse(translatedCard.showsContextMenu)

        // When auto-translate is off, compact card reverts to original silently.
        let disabledCard = TranslatedTextDisplayModel.make(
            originalText: "Am Kamogawa war der Wind etwas kühl.",
            author: .partner,
            presentation: .compact(lineLimit: 2),
            state: .translated(result),
            isAutoTranslateEnabled: false,
            showingOriginal: false,
            isDownloadingPack: false,
            isRefiningWithAI: false,
            notice: .none
        )
        XCTAssertEqual(disabledCard.renderedText, "Am Kamogawa war der Wind etwas kühl.")
        XCTAssertFalse(disabledCard.isShowingTranslation)
        XCTAssertEqual(disabledCard.footnote, .none)
    }

    // MARK: - Auto-translate off still keeps manual AI refine available

    func testAutoTranslateOffHidesFootnoteButAllowsManualRefineOnPartnerText() {
        let model = TranslatedTextDisplayModel.make(
            originalText: "Am Kamogawa war der Wind etwas kühl.",
            author: .partner,
            presentation: .expanded,
            state: .original,
            isAutoTranslateEnabled: false,
            showingOriginal: false,
            isDownloadingPack: false,
            isRefiningWithAI: false,
            notice: .none
        )

        XCTAssertEqual(model.renderedText, "Am Kamogawa war der Wind etwas kühl.")
        XCTAssertEqual(model.footnote, .none)
        XCTAssertFalse(model.canToggleOriginal)
        XCTAssertTrue(model.showsRefineWithAIAction)
        XCTAssertTrue(model.showsContextMenu)
    }

    // MARK: - AI refinement loading and notice states

    func testAIRefiningShowsWaitingFootnoteAndPreservesText() {
        let result = makeResult(translatedText: "鸭川旁边的风有点凉。")
        let refining = TranslatedTextDisplayModel.make(
            originalText: "Am Kamogawa war der Wind etwas kühl.",
            author: .partner,
            presentation: .expanded,
            state: .translated(result),
            isAutoTranslateEnabled: true,
            showingOriginal: false,
            isDownloadingPack: false,
            isRefiningWithAI: true,
            notice: .none
        )

        XCTAssertEqual(refining.renderedText, "鸭川旁边的风有点凉。")
        XCTAssertEqual(refining.footnote, .refiningWithAI)

        let unconfigured = TranslatedTextDisplayModel.make(
            originalText: "Am Kamogawa war der Wind etwas kühl.",
            author: .partner,
            presentation: .expanded,
            state: .translated(result),
            isAutoTranslateEnabled: true,
            showingOriginal: false,
            isDownloadingPack: false,
            isRefiningWithAI: false,
            notice: .aiNotConfigured
        )
        XCTAssertEqual(unconfigured.notice, .aiNotConfigured)
        XCTAssertEqual(unconfigured.renderedText, "鸭川旁边的风有点凉。")
    }

    // MARK: - 250ms InkReveal handoff window

    func testInkRevealDeferralRuleRespectsArmedStateCacheHitAndTimeout() {
        XCTAssertEqual(TranslatedTextBlock.inkRevealWaitWindow, .milliseconds(250))

        // Armed + partner + auto-translate on + still translating -> defer up to 250ms.
        XCTAssertTrue(
            TranslatedTextDisplayModel.shouldDeferInkReveal(
                inkRevealKey: "partner:m1",
                isInkArmed: true,
                author: .partner,
                isAutoTranslateEnabled: true,
                state: .translating,
                hasTimedOut: false
            )
        )

        // L0 cache hit -> reveal immediately on frame 0 without waiting.
        XCTAssertFalse(
            TranslatedTextDisplayModel.shouldDeferInkReveal(
                inkRevealKey: "partner:m1",
                isInkArmed: true,
                author: .partner,
                isAutoTranslateEnabled: true,
                state: .translated(makeResult()),
                hasTimedOut: false
            )
        )

        // 250ms elapsed -> stop deferring and reveal original immediately.
        XCTAssertFalse(
            TranslatedTextDisplayModel.shouldDeferInkReveal(
                inkRevealKey: "partner:m1",
                isInkArmed: true,
                author: .partner,
                isAutoTranslateEnabled: true,
                state: .translating,
                hasTimedOut: true
            )
        )

        // Unarmed or own memory or auto-translate off -> never defer.
        XCTAssertFalse(
            TranslatedTextDisplayModel.shouldDeferInkReveal(
                inkRevealKey: "partner:m1",
                isInkArmed: false,
                author: .partner,
                isAutoTranslateEnabled: true,
                state: .idle,
                hasTimedOut: false
            )
        )
        XCTAssertFalse(
            TranslatedTextDisplayModel.shouldDeferInkReveal(
                inkRevealKey: "partner:m1",
                isInkArmed: true,
                author: .own,
                isAutoTranslateEnabled: true,
                state: .idle,
                hasTimedOut: false
            )
        )
        XCTAssertFalse(
            TranslatedTextDisplayModel.shouldDeferInkReveal(
                inkRevealKey: "partner:m1",
                isInkArmed: true,
                author: .partner,
                isAutoTranslateEnabled: false,
                state: .idle,
                hasTimedOut: false
            )
        )
    }

    // MARK: - Formatting & Coordinator integration

    func testLocalizedLanguageNamesFormatCleanlyAcrossAppLocales() {
        XCTAssertEqual(
            TranslatedTextFormatting.localizedLanguageName(for: .german, locale: Locale(identifier: "zh-Hans")),
            "德语"
        )
        XCTAssertEqual(
            TranslatedTextFormatting.localizedLanguageName(for: .german, locale: Locale(identifier: "en")),
            "German"
        )
        XCTAssertEqual(
            TranslatedTextFormatting.localizedLanguageName(for: .german, locale: Locale(identifier: "de")),
            "Deutsch"
        )
    }

    func testCoordinatorIntegrationWithBlockInputAndOverride() async {
        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("TranslationCache", isDirectory: true),
            maxAge: 90 * 86_400,
            maxBytes: 20 * 1_024 * 1_024
        )
        let engine = BlockStubEngine()
        let coordinator = TranslationCoordinator(
            engine: engine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { BlockUnavailableCloudEngine() },
            transitionGate: nil
        )

        let original = "Am Kamogawa war der Wind etwas kühl, aber mit dem heißen Kakao mussten wir lachen."
        let input = TranslationItemInput(id: "m1", text: original, author: .partner)

        let state = await coordinator.translate(input)
        XCTAssertEqual(state.translatedResult?.providerDisplayName, "Apple")
        XCTAssertEqual(state.translatedResult?.translatedText, "译:\(original)")

        // Override with refined AI translation updates observable state immediately.
        let refined = makeResult(
            id: "m1",
            translatedText: "鸭川旁的风微凉，但捧着热可可我们忍不住笑出声。",
            tier: .cloudAI(modelID: "claude-sonnet-4"),
            provider: "Claude"
        )
        coordinator.storeOverride(refined, forSourceText: original)
        let afterOverride = coordinator.state(for: input)
        XCTAssertEqual(afterOverride.translatedResult?.providerDisplayName, "Claude")
        XCTAssertEqual(afterOverride.translatedResult?.translatedText, refined.translatedText)

        // Verify TranslatedTextBlock initializes cleanly with all shared callbacks.
        let block = TranslatedTextBlock(
            itemID: "m1",
            text: original,
            author: .partner,
            presentation: .expanded,
            coordinator: coordinator,
            onRefineWithAI: { _, _ in refined },
            onOpenAISettings: {},
            accessibilityIDPrefix: "test.memory.m1"
        )
        XCTAssertEqual(block.itemID, "m1")
        XCTAssertEqual(block.author, .partner)
    }

    func testManualAIRefinementDisplaysWhenAutoTranslateIsOff() {
        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("ManualRefineAutoOff", isDirectory: true),
            maxAge: 90 * 86_400,
            maxBytes: 20 * 1_024 * 1_024
        )
        let engine = BlockStubEngine()
        TranslationSettings.setAutoTranslateEnabled(false, in: defaults)
        let coordinator = TranslationCoordinator(
            engine: engine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { BlockUnavailableCloudEngine() },
            transitionGate: nil
        )

        let original = "Am Kamogawa war der Wind etwas kühl, aber mit dem heißen Kakao mussten wir lachen."
        let automaticInput = TranslationItemInput(id: "m-off", text: original, author: .partner, trigger: .automatic)
        let refined = makeResult(
            id: "m-off",
            translatedText: "鸭川的风有些凉，捧着热可可的我们忍不住笑了起来。",
            tier: .cloudAI(modelID: "claude-sonnet-4"),
            provider: "Claude"
        )
        coordinator.storeOverride(refined, forSourceText: original)

        // Automatic lookup returns `.original` while auto-translate is off.
        let baseState = coordinator.state(for: automaticInput)
        XCTAssertEqual(baseState, .original)

        // Manual AI refinement still resolves to `.translated(refined)` and displays with toggleable footnote.
        let resolved = TranslatedTextBlock.resolveDisplayState(
            coordinatorState: baseState,
            isAutoTranslateEnabled: coordinator.isAutoTranslateEnabled,
            manualRefinedResult: refined
        )
        XCTAssertEqual(resolved, .translated(refined))

        let display = TranslatedTextDisplayModel.make(
            originalText: original,
            author: .partner,
            presentation: .expanded,
            state: resolved,
            isAutoTranslateEnabled: false,
            showingOriginal: false,
            isDownloadingPack: false,
            isRefiningWithAI: false,
            notice: .none
        )
        XCTAssertEqual(display.renderedText, refined.translatedText)
        XCTAssertTrue(display.isShowingTranslation)
        XCTAssertTrue(display.canToggleOriginal)
        XCTAssertEqual(
            display.footnote,
            .showingTranslation(providerDisplayName: "Claude", sourceLanguage: .german)
        )
    }

    func testLateRefinementIsRejectedAfterSourceTextChanges() {
        let generation = UUID()
        XCTAssertFalse(TranslatedTextBlock.acceptsRefinement(
            requestItemID: "m1",
            requestText: "Original text",
            requestTarget: .chineseSimplified,
            requestCacheGeneration: generation,
            currentItemID: "m1",
            currentText: "Edited text",
            currentTarget: .chineseSimplified,
            currentCacheGeneration: generation
        ))
        XCTAssertFalse(TranslatedTextBlock.acceptsRefinement(
            requestItemID: "m1",
            requestText: "Original text",
            requestTarget: .chineseSimplified,
            requestCacheGeneration: generation,
            currentItemID: "m1",
            currentText: "Original text",
            currentTarget: .chineseSimplified,
            currentCacheGeneration: UUID()
        ))
    }

    func testLanguagePackDownloadClearsSiblingNeedsLanguagePackStatesAndBumpsRevision() async throws {
        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("SiblingPackDownload", isDirectory: true),
            maxAge: 90 * 86_400,
            maxBytes: 20 * 1_024 * 1_024
        )
        let engine = BlockStubEngine(availabilityStatus: .supported)
        let coordinator = TranslationCoordinator(
            engine: engine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            languagePackPreparer: { _, _ in
                engine.availabilityStatus = .installed
            },
            cloudEngineProvider: { BlockUnavailableCloudEngine() },
            transitionGate: nil
        )

        let item1 = TranslationItemInput(
            id: "m-pack-1",
            text: "Am Kamogawa war der Wind etwas kühl, aber der Kakao war heiß.",
            author: .partner
        )
        let item2 = TranslationItemInput(
            id: "m-pack-2",
            text: "Kurz vor Sonnenuntergang riss der Himmel auf und alle Laternen gingen an.",
            author: .partner
        )

        let state1 = await coordinator.translate(item1)
        let state2 = await coordinator.translate(item2)
        XCTAssertEqual(state1, .needsLanguagePack(source: .german, target: .chineseSimplified))
        XCTAssertEqual(state2, .needsLanguagePack(source: .german, target: .chineseSimplified))
        let revisionBefore = coordinator.languagePackRevision

        // Download initiated from item1 only retries item1 directly, yet must clear item2's stale
        // `.needsLanguagePack` state and bump `languagePackRevision` so sibling blocks retry cleanly.
        try await coordinator.requestLanguagePackDownload(
            from: .german,
            to: .chineseSimplified,
            retryItems: [item1]
        )

        XCTAssertGreaterThan(coordinator.languagePackRevision, revisionBefore)
        XCTAssertEqual(coordinator.state(for: item1).translatedResult?.translatedText, "译:\(item1.text)")
        XCTAssertEqual(coordinator.state(for: item2), .idle)

        let retriedState2 = await coordinator.translate(item2)
        XCTAssertEqual(retriedState2.translatedResult?.translatedText, "译:\(item2.text)")
    }

    func testLanguageSettingsSectionModelDefaultsOnAndStaysDecoupledFromAI() {
        let model = TranslationSettingsModel(
            defaults: defaults,
            cloudAIConfiguredProvider: { false }
        )
        XCTAssertTrue(model.isAutoTranslateEnabled)

        // Turning off automatic translation persists cleanly and does not touch AISettings.
        let aiBefore = AISettings.load(from: defaults).enabled
        model.isAutoTranslateEnabled = false
        XCTAssertFalse(TranslationSettings.isAutoTranslateEnabled(in: defaults))
        XCTAssertEqual(AISettings.load(from: defaults).enabled, aiBefore)

        // Reloading re-syncs if another surface flips the toggle back on.
        TranslationSettings.setAutoTranslateEnabled(true, in: defaults)
        model.reload()
        XCTAssertTrue(model.isAutoTranslateEnabled)
    }

    func testMacOSTextSelectionDefersToContextMenuWhenTranslationMenuIsPresent() {
        #if os(macOS)
        XCTAssertFalse(
            TranslatedTextBlock.allowsTextSelection(
                requested: true,
                presentation: .expanded,
                showsContextMenu: true
            )
        )
        XCTAssertTrue(
            TranslatedTextBlock.allowsTextSelection(
                requested: true,
                presentation: .expanded,
                showsContextMenu: false
            )
        )
        #endif
        XCTAssertFalse(
            TranslatedTextBlock.allowsTextSelection(
                requested: true,
                presentation: .compact(lineLimit: 2),
                showsContextMenu: false
            )
        )
    }

    func testMakeTranslationCoordinatorProtectsUnreconciledStoreAndIsolatesNonTranslationUITests() async {
        let sessionHost = TranslationSessionHostController()

        // 1. Unit-test host returns nil (no real AppleTranslationEngine, no disk cache).
        let unitHostCoordinator = MomentsApp.makeTranslationCoordinator(
            sessionHost: sessionHost,
            isolated: true,
            hasReconciledStore: false,
            isUnitTestHost: true,
            isTranslationUITest: false,
            isMissingPackUITest: false,
            isolatedCacheDirectory: tempRoot
        )
        XCTAssertNil(unitHostCoordinator)

        // 2. Non-isolated launch with an unreconciled store (e.g. failed open in Release)
        // must return nil and never open `TranslationCache.shared`.
        let unreconciledCoordinator = MomentsApp.makeTranslationCoordinator(
            sessionHost: sessionHost,
            isolated: false,
            hasReconciledStore: false,
            isUnitTestHost: false,
            isTranslationUITest: false,
            isMissingPackUITest: false,
            isolatedCacheDirectory: nil
        )
        XCTAssertNil(unreconciledCoordinator)

        // 3. Isolated non-translation UI test uses a no-op stub engine (not real AppleTranslationEngine).
        let otherUITestCoordinator = MomentsApp.makeTranslationCoordinator(
            sessionHost: sessionHost,
            isolated: true,
            hasReconciledStore: false,
            isUnitTestHost: false,
            isTranslationUITest: false,
            isMissingPackUITest: false,
            isolatedCacheDirectory: tempRoot.appendingPathComponent("OtherUITest", isDirectory: true)
        )
        XCTAssertNotNil(otherUITestCoordinator)
        if let otherUITestCoordinator {
            XCTAssertFalse(otherUITestCoordinator.engine is AppleTranslationEngine)
            let availability = await otherUITestCoordinator.engine.availability(from: .german, to: .chineseSimplified)
            XCTAssertEqual(availability, .unsupported)
        }
    }

    func testTranslationGlossaryFromAuthorNamesProtectsCoupleAndPeopleNames() {
        let glossary = TranslationGlossary.fromAuthorNames(
            myName: "  Maple ",
            partnerName: "Lukas",
            personNames: ["Anna", "Lukas", "  "]
        )
        XCTAssertEqual(glossary.nicknames, ["Lukas", "Maple"])
        XCTAssertEqual(glossary.personNames, ["Lukas", "Anna"])
        XCTAssertFalse(glossary.isEmpty)
        XCTAssertNotEqual(glossary.fingerprint, TranslationGlossary.empty.fingerprint)
    }

    // MARK: - Default Engine Selection & iPhone Additive Parameters

    func testDefaultEngineKeyRawValuesAndUnconfiguredFallback() {
        XCTAssertEqual(TranslationSettings.defaultEngineKey, "moments.translation.defaultEngine")
        XCTAssertEqual(TranslationDefaultEngine.apple.rawValue, "apple")
        XCTAssertEqual(TranslationDefaultEngine.cloudAI.rawValue, "cloudAI")

        // Defaults to .apple when unset.
        XCTAssertEqual(TranslationSettings.defaultEngine(in: defaults), .apple)

        // Persists .cloudAI, but effectiveDefaultEngine always falls back to .apple when AI is not configured.
        TranslationSettings.setDefaultEngine(.cloudAI, in: defaults)
        XCTAssertEqual(defaults.string(forKey: TranslationSettings.defaultEngineKey), "cloudAI")
        XCTAssertEqual(TranslationSettings.defaultEngine(in: defaults), .cloudAI)
        XCTAssertEqual(TranslationSettings.effectiveDefaultEngine(in: defaults, isCloudAIConfigured: false), .apple)
        XCTAssertEqual(TranslationSettings.effectiveDefaultEngine(in: defaults, isCloudAIConfigured: true), .cloudAI)

        // TranslationSettingsModel prevents selecting .cloudAI when unconfigured
        // without overwriting the persisted "cloudAI" preference.
        let unconfiguredModel = TranslationSettingsModel(defaults: defaults, cloudAIConfiguredProvider: { false })
        XCTAssertEqual(unconfiguredModel.defaultEngine, .apple)
        XCTAssertEqual(unconfiguredModel.effectiveDefaultEngine, .apple)
        unconfiguredModel.defaultEngine = .cloudAI
        XCTAssertEqual(unconfiguredModel.defaultEngine, .apple)
        XCTAssertEqual(TranslationSettings.defaultEngine(in: defaults), .cloudAI)
    }

    func testReloadPreservesStoredCloudAIWhileUnconfiguredAndRestoresWhenReconfigured() {
        TranslationSettings.setDefaultEngine(.cloudAI, in: defaults)
        var aiConfigured = false
        let model = TranslationSettingsModel(
            defaults: defaults,
            cloudAIConfiguredProvider: { aiConfigured }
        )

        // Initially unconfigured: display falls back to Apple, storage stays "cloudAI".
        XCTAssertFalse(model.isCloudAIConfigured)
        XCTAssertEqual(model.effectiveDefaultEngine, .apple)
        XCTAssertEqual(model.defaultEngine, .apple)
        XCTAssertEqual(defaults.string(forKey: TranslationSettings.defaultEngineKey), "cloudAI")
        XCTAssertEqual(TranslationSettings.defaultEngine(in: defaults), .cloudAI)

        // Calling reload() while AI is unconfigured must NOT overwrite stored "cloudAI".
        model.reload()
        XCTAssertEqual(model.effectiveDefaultEngine, .apple)
        XCTAssertEqual(defaults.string(forKey: TranslationSettings.defaultEngineKey), "cloudAI")
        XCTAssertEqual(TranslationSettings.defaultEngine(in: defaults), .cloudAI)

        // Once AI is configured again, reload() restores display to My AI (.cloudAI).
        aiConfigured = true
        model.reload()
        XCTAssertTrue(model.isCloudAIConfigured)
        XCTAssertEqual(model.effectiveDefaultEngine, .cloudAI)
        XCTAssertEqual(model.defaultEngine, .cloudAI)
        XCTAssertEqual(TranslationSettings.defaultEngine(in: defaults), .cloudAI)

        // Temporarily losing AI again still leaves storage intact until the user explicitly picks Apple.
        aiConfigured = false
        model.reload()
        XCTAssertEqual(model.effectiveDefaultEngine, .apple)
        XCTAssertEqual(TranslationSettings.defaultEngine(in: defaults), .cloudAI)

        model.defaultEngine = .apple
        XCTAssertEqual(TranslationSettings.defaultEngine(in: defaults), .apple)
        XCTAssertEqual(defaults.string(forKey: TranslationSettings.defaultEngineKey), "apple")
    }

    func testCoordinatorRoutesToCloudAIWhenSelectedAndFallsBackToAppleWhenUnconfigured() async {
        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("DefaultEngineRouting", isDirectory: true),
            maxAge: 90 * 86_400,
            maxBytes: 20 * 1_024 * 1_024
        )
        let appleEngine = BlockStubEngine(
            tier: .appleHighFidelity,
            providerDisplayName: "Apple",
            translateResult: { "Apple:\($0.text)" }
        )
        let cloudEngine = BlockStubEngine(
            tier: .cloudAI(modelID: "claude-sonnet-4"),
            providerDisplayName: "Claude",
            availabilityStatus: .installed,
            translateResult: { "Claude:\($0.text)" }
        )

        TranslationSettings.setDefaultEngine(.cloudAI, in: defaults)
        let coordinator = TranslationCoordinator(
            engine: appleEngine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { cloudEngine },
            transitionGate: nil
        )

        let text1 = "Am Kamogawa war der Wind etwas kühl, aber mit dem heißen Kakao mussten wir lachen."
        let state1 = await coordinator.translate(TranslationItemInput(id: "c1", text: text1, author: .partner))
        XCTAssertEqual(state1.translatedResult?.providerDisplayName, "Claude")
        XCTAssertEqual(state1.translatedResult?.translatedText, "Claude:\(text1)")

        // When cloud AI is unavailable/unconfigured, coordinator falls back safely to Apple offline.
        cloudEngine.availabilityStatus = .unsupported
        let text2 = "Kurz vor Sonnenuntergang riss der Himmel auf und alle Laternen gingen an."
        let state2 = await coordinator.translate(TranslationItemInput(id: "c2", text: text2, author: .partner))
        XCTAssertEqual(state2.translatedResult?.providerDisplayName, "Apple")
        XCTAssertEqual(state2.translatedResult?.translatedText, "Apple:\(text2)")
    }

    func testVoiceTranscriptAutomaticDisplayNeverCallsCloudButExplicitRefinementSendsOnlyText() async throws {
        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("VoiceTranscriptApproval", isDirectory: true),
            maxAge: 90 * 86_400,
            maxBytes: 20 * 1_024 * 1_024
        )
        let appleEngine = BlockStubEngine(
            tier: .appleHighFidelity,
            providerDisplayName: "Apple",
            translateResult: { "Apple:\($0.text)" }
        )
        let cloudEngine = BlockStubEngine(
            tier: .cloudAI(modelID: "claude-sonnet-4"),
            providerDisplayName: "Claude",
            availabilityStatus: .installed,
            translateResult: { "Claude:\($0.text)" }
        )
        TranslationSettings.setDefaultEngine(.cloudAI, in: defaults)
        let coordinator = TranslationCoordinator(
            engine: appleEngine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { cloudEngine },
            transitionGate: nil
        )
        let transcript = "Wir saßen am Fluss und hörten dem Regen zu."
        VoiceMemoriesFlag.setEnabled(true, in: defaults)
        XCTAssertTrue(VoiceMemoriesFlag.isEnabled(in: defaults))
        XCTAssertTrue(coordinator.isAutoTranslateEnabled)
        let block = VoiceMemoryStrip.partnerTranscript(id: "synthetic-partner-1", text: transcript, glossary: .empty)
        let voiceInput = block.automaticInput
        let automatic = await TranslatedTextBlock.runAutomaticTranslationIfNeeded(
            input: voiceInput, coordinator: coordinator, cloudDebounce: .zero
        )
        XCTAssertEqual(automatic?.translatedResult?.engineTier, .appleHighFidelity)
        XCTAssertTrue(cloudEngine.receivedRequests.isEmpty)

        // Downloading a pack is not consent to send text, even on a manual retry.
        let retry = await coordinator.translate(block.manualInput, forceRefresh: true)
        XCTAssertEqual(retry.translatedResult?.engineTier, .appleHighFidelity)
        XCTAssertTrue(cloudEngine.receivedRequests.isEmpty)

        let refined = try await coordinator.refineWithCloudAI(block.manualInput)
        XCTAssertEqual(coordinator.state(for: voiceInput), .translated(refined))
        XCTAssertEqual(coordinator.cachedTranslation(for: voiceInput), refined)
        let sibling = VoiceMemoryStrip.partnerTranscript(id: "second", text: transcript, glossary: .empty)
        let warmed = await coordinator.prewarmChapter([sibling.manualInput], waitForTransition: false)
        XCTAssertEqual(warmed[sibling.itemID]?.translatedResult?.engineTier, .appleHighFidelity)
        XCTAssertEqual(cloudEngine.receivedRequests, [
            TranslationRequest(id: "voice.synthetic-partner-1", text: transcript,
                               sourceLanguage: .german, targetLanguage: .chineseSimplified)
        ])
    }

    func testVoiceTranscriptDoesNotJoinIdenticalWrittenCloudTranslation() async {
        TranslationSettings.setDefaultEngine(.cloudAI, in: defaults)
        let cloud = CancellableCloudStubEngine()
        let coordinator = TranslationCoordinator(
            engine: BlockStubEngine(), cache: TranslationCache(directoryURL: tempRoot),
            settingsDefaults: defaults, targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { cloud }, transitionGate: nil
        )
        let text = "Wir saßen am Fluss und hörten dem Regen zu."
        let written = TranslationItemInput(id: "written", text: text, author: .partner)
        let voice = VoiceMemoryStrip.partnerTranscript(id: "second", text: text, glossary: .empty).automaticInput
        let task = Task { await coordinator.translate(written) }
        await cloud.waitUntilStarted()
        XCTAssertEqual(coordinator.state(for: voice), .idle)
        cloud.complete(translatedText: "Synthetic translation")
        _ = await task.value
        XCTAssertNil(coordinator.cachedTranslation(for: voice))
        XCTAssertEqual(coordinator.state(for: voice), .idle)
        let result = await coordinator.translate(voice)
        XCTAssertEqual(result.translatedResult?.engineTier, .appleHighFidelity)
        XCTAssertEqual(cloud.startCount, 1)
    }

    func testVoiceTranscriptCannotJoinCloudRequestWhoseTextMatchesOldFormattedCacheKey() async {
        TranslationSettings.setDefaultEngine(.cloudAI, in: defaults)
        let cloud = CancellableCloudStubEngine()
        let deviceTranslation = expectation(description: "voice transcript uses the on-device engine")
        let apple = BlockStubEngine(translateResult: { request in
            deviceTranslation.fulfill()
            return "Apple:\(request.text)"
        })
        let coordinator = TranslationCoordinator(
            engine: apple, cache: TranslationCache(directoryURL: tempRoot),
            settingsDefaults: defaults, targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { cloud }, transitionGate: nil
        )
        let transcript = "Hallo! Heute sind wir am See gewesen."
        let oldFormattedKey = "voice|7|voice.v|\(transcript)"
        let written = TranslationItemInput(id: "written", text: oldFormattedKey, author: .partner)
        let voice = VoiceMemoryStrip.partnerTranscript(id: "v", text: transcript, glossary: .empty).automaticInput
        XCTAssertNotEqual(coordinator.lookupKey(for: written), coordinator.lookupKey(for: voice))
        let writtenTask = Task { await coordinator.translate(written) }
        await cloud.waitUntilStarted()

        let voiceTask = Task { await coordinator.translate(voice) }
        await fulfillment(of: [deviceTranslation], timeout: 2)
        cloud.complete(translatedText: "Written text result")
        let voiceResult = await voiceTask.value
        XCTAssertEqual(voiceResult.translatedResult?.engineTier, .appleHighFidelity)
        XCTAssertEqual(cloud.startCount, 1)

        _ = await writtenTask.value
        XCTAssertEqual(coordinator.state(for: voice).translatedResult?.engineTier, .appleHighFidelity)
        XCTAssertEqual(cloud.receivedRequests.count, 1)
        XCTAssertEqual(cloud.receivedRequests.first?.text, oldFormattedKey)
    }

    func testShowsLanguagePackPromptFalseHidesRepeatedDownloadFootnote() {
        let model = TranslatedTextDisplayModel.make(
            originalText: "Am Kamogawa war der Wind etwas kühl.",
            author: .partner,
            presentation: .expanded,
            state: .needsLanguagePack(source: .german, target: .chineseSimplified),
            isAutoTranslateEnabled: true,
            showingOriginal: false,
            isDownloadingPack: false,
            isRefiningWithAI: false,
            notice: .none,
            showsLanguagePackPrompt: false
        )

        XCTAssertEqual(model.footnote, .none)
        XCTAssertTrue(model.showsRefineWithAIAction)

        // Verify additive parameters compile cleanly with custom platform copy.
        let block = TranslatedTextBlock(
            itemID: "m-ios",
            text: "Am Kamogawa war der Wind etwas kühl.",
            author: .partner,
            showsLanguagePackPrompt: false,
            aiNotConfiguredMessage: "Custom iPhone AI guidance.",
            aiNotConfiguredActionTitle: "Open AI Settings"
        )
        XCTAssertFalse(block.showsLanguagePackPrompt)
        XCTAssertEqual(block.aiNotConfiguredMessage, "Custom iPhone AI guidance.")
        XCTAssertEqual(block.aiNotConfiguredActionTitle, "Open AI Settings")
    }

    func testRefineWithCloudAIDefaultsToInjectedCloudEngineProvider() async throws {
        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("RefineProvider", isDirectory: true),
            maxAge: 90 * 86_400,
            maxBytes: 20 * 1_024 * 1_024
        )
        let appleEngine = BlockStubEngine(
            tier: .appleHighFidelity,
            providerDisplayName: "Apple",
            translateResult: { "Apple:\($0.text)" }
        )
        var providerInvocations = 0
        let injectedCloudEngine = BlockStubEngine(
            tier: .cloudAI(modelID: "claude-sonnet-4"),
            providerDisplayName: "InjectedCloud",
            availabilityStatus: .installed,
            translateResult: { "InjectedCloud:\($0.text)" }
        )
        let coordinator = TranslationCoordinator(
            engine: appleEngine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: {
                providerInvocations += 1
                return injectedCloudEngine
            },
            transitionGate: nil
        )

        let text = "Am Kamogawa war der Wind etwas kühl, aber der Kakao war heiß."
        let input = TranslationItemInput(id: "r-prov", text: text, author: .partner, trigger: .manual)
        // Call refineWithCloudAI WITHOUT `using:` — must use injected cloudEngineProvider,
        // never construct a real CloudAITranslationEngine or touch AIKeychain.
        let refined = try await coordinator.refineWithCloudAI(input)
        XCTAssertEqual(providerInvocations, 1)
        XCTAssertEqual(refined.providerDisplayName, "InjectedCloud")
        XCTAssertEqual(refined.translatedText, "InjectedCloud:\(text)")
    }

    func testCancellingOffscreenTranslateCancelsUnderlyingCloudWorkTaskAndRollsBackState() async {
        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("CancelCloudWork", isDirectory: true),
            maxAge: 90 * 86_400,
            maxBytes: 20 * 1_024 * 1_024
        )
        let appleEngine = BlockStubEngine(
            tier: .appleHighFidelity,
            providerDisplayName: "Apple",
            translateResult: { "Apple:\($0.text)" }
        )
        let cloudEngine = CancellableCloudStubEngine()
        TranslationSettings.setDefaultEngine(.cloudAI, in: defaults)
        let coordinator = TranslationCoordinator(
            engine: appleEngine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { cloudEngine },
            transitionGate: nil
        )

        let item = TranslationItemInput(
            id: "scroll-away-1",
            text: "Am Kamogawa war der Wind etwas kühl, aber mit dem heißen Kakao mussten wir lachen.",
            author: .partner
        )

        let viewTask = Task {
            await coordinator.translate(item)
        }
        await cloudEngine.waitUntilStarted()
        XCTAssertEqual(cloudEngine.startCount, 1)
        XCTAssertEqual(coordinator.state(for: item), .translating)

        // Simulating a grid/chapter card scrolling off-screen cancels its `.task`:
        // the underlying cloud workTask must be cancelled, state rolled back to `.idle`,
        // and cache left clean.
        viewTask.cancel()
        await cloudEngine.waitUntilCancelled()
        let outcome = await viewTask.value

        XCTAssertEqual(outcome, .idle)
        XCTAssertEqual(cloudEngine.cancelCount, 1)
        XCTAssertEqual(coordinator.state(for: item), .idle)
        XCTAssertEqual(cache.count, 0)
    }

    func testCloudAIFailureFallsBackToAppleWithoutPollutingCache() async {
        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("CloudFallback", isDirectory: true),
            maxAge: 90 * 86_400,
            maxBytes: 20 * 1_024 * 1_024
        )
        let appleEngine = BlockStubEngine(
            tier: .appleHighFidelity,
            providerDisplayName: "Apple",
            translateResult: { "Apple:\($0.text)" }
        )
        let failingCloud = BlockStubEngine(
            tier: .cloudAI(modelID: "claude-sonnet-4"),
            providerDisplayName: "Claude",
            availabilityStatus: .installed,
            translateResult: { _ in
                throw TranslationEngineError.underlying("simulated-500")
            }
        )
        TranslationSettings.setDefaultEngine(.cloudAI, in: defaults)
        let coordinator = TranslationCoordinator(
            engine: appleEngine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { failingCloud },
            transitionGate: nil
        )

        let text = "Kurz vor Sonnenuntergang riss der Himmel auf und alle Laternen gingen an."
        let input = TranslationItemInput(id: "fb-1", text: text, author: .partner)
        let state = await coordinator.translate(input)
        XCTAssertEqual(state.translatedResult?.providerDisplayName, "Apple")
        XCTAssertEqual(state.translatedResult?.translatedText, "Apple:\(text)")
        XCTAssertEqual(coordinator.cachedTranslation(for: input)?.engineTier, .appleHighFidelity)
    }

    func testPrewarmChapterSkipsCloudAIWhenConfigured() async {
        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("SkipCloudPrewarm", isDirectory: true),
            maxAge: 90 * 86_400,
            maxBytes: 20 * 1_024 * 1_024
        )
        let appleEngine = BlockStubEngine()
        var cloudTranslateCalls = 0
        let cloudEngine = BlockStubEngine(
            tier: .cloudAI(modelID: "claude-sonnet-4"),
            providerDisplayName: "Claude",
            availabilityStatus: .installed,
            translateResult: { req in
                cloudTranslateCalls += 1
                return "Claude:\(req.text)"
            }
        )
        TranslationSettings.setDefaultEngine(.cloudAI, in: defaults)
        let coordinator = TranslationCoordinator(
            engine: appleEngine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { cloudEngine },
            transitionGate: nil
        )

        let items = [
            TranslationItemInput(id: "pw-1", text: "Am Kamogawa war der Wind etwas kühl.", author: .partner),
            TranslationItemInput(id: "pw-2", text: "Der heiße Kakao war wunderbar.", author: .partner),
        ]
        let results = await coordinator.prewarmChapter(items, waitForTransition: false)
        XCTAssertTrue(results.isEmpty)
        XCTAssertEqual(cloudTranslateCalls, 0)
    }

    func testSecondViewJoinsInFlightTranslationAndSurvivesFirstWaiterCancellation() async {
        let cache = TranslationCache(
            directoryURL: tempRoot.appendingPathComponent("JoinInFlight", isDirectory: true),
            maxAge: 90 * 86_400,
            maxBytes: 20 * 1_024 * 1_024
        )
        let appleEngine = BlockStubEngine(
            tier: .appleHighFidelity,
            providerDisplayName: "Apple",
            translateResult: { "Apple:\($0.text)" }
        )
        let cloudEngine = CancellableCloudStubEngine()
        TranslationSettings.setDefaultEngine(.cloudAI, in: defaults)
        let coordinator = TranslationCoordinator(
            engine: appleEngine,
            cache: cache,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { cloudEngine },
            transitionGate: nil
        )

        let item = TranslationItemInput(
            id: "nav-push-handoff",
            text: "Am Kamogawa war der Wind etwas kühl, aber mit dem heißen Kakao mussten wir lachen.",
            author: .partner
        )

        let firstViewTask = Task {
            await TranslatedTextBlock.runAutomaticTranslationIfNeeded(
                input: item,
                coordinator: coordinator,
                cloudDebounce: .zero
            )
        }
        await cloudEngine.waitUntilStarted()
        XCTAssertEqual(cloudEngine.startCount, 1)
        XCTAssertEqual(coordinator.state(for: item), .translating)

        // Second view mounts while the item is already `.translating` (e.g., pushed onto NavigationStack).
        // It must join the in-flight slot instead of bailing out on `state != .idle`.
        let secondViewTask = Task {
            await TranslatedTextBlock.runAutomaticTranslationIfNeeded(
                input: item,
                coordinator: coordinator,
                cloudDebounce: .zero
            )
        }
        await Task.yield()
        await Task.yield()

        // First view disappears and cancels its `.task`. Because the second view joined as a waiter,
        // the underlying work must stay alive and state must never reset to `.idle`.
        firstViewTask.cancel()
        let firstOutcome = await firstViewTask.value
        await Task.yield()

        XCTAssertEqual(firstOutcome, .idle)
        XCTAssertEqual(cloudEngine.cancelCount, 0)
        XCTAssertEqual(cloudEngine.startCount, 1)
        XCTAssertEqual(coordinator.state(for: item), .translating)

        // When the underlying translation finishes, the surviving second view receives the result.
        cloudEngine.complete(translatedText: "鸭川旁边的风有点凉，但喝着热可可我们都笑了。")
        let secondOutcome = await secondViewTask.value

        XCTAssertEqual(
            secondOutcome?.translatedResult?.translatedText,
            "鸭川旁边的风有点凉，但喝着热可可我们都笑了。"
        )
        XCTAssertEqual(
            coordinator.state(for: item).translatedResult?.translatedText,
            "鸭川旁边的风有点凉，但喝着热可可我们都笑了。"
        )
    }
}
