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
        try requests.map { req in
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

@MainActor
final class TranslatedTextBlockTests: XCTestCase {
    private var tempRoot: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Moments-TranslatedTextBlockTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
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
}
