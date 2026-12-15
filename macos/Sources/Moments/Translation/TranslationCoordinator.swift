import Foundation
import MomentsCore
import Observation

/// Input describing one translatable piece of content (a `Memory`, `Comment`,
/// `CollectionMemory`, `PlaceNote`, or title) passed to `TranslationCoordinator`.
struct TranslationItemInput: Equatable, Hashable, Sendable {
    let id: String
    let text: String
    let author: TranslationContentAuthor
    let authorPrior: AuthorLanguagePrior?
    let glossary: TranslationGlossary
    let trigger: TranslationTrigger

    init(
        id: String,
        text: String,
        author: TranslationContentAuthor,
        authorPrior: AuthorLanguagePrior? = nil,
        glossary: TranslationGlossary = .empty,
        trigger: TranslationTrigger = .automatic
    ) {
        self.id = id
        self.text = text
        self.author = author
        self.authorPrior = authorPrior
        self.glossary = glossary
        self.trigger = trigger
    }
}

/// Observable display state for a single translatable text item.
enum TranslationItemState: Equatable, Sendable {
    case idle
    /// Stay on original text with no translation caption (same language, own
    /// content on automatic trigger, pure emoji/numbers, or auto-translate off).
    case original
    /// Translation request is currently running.
    case translating
    /// Translation is ready (from L0 cache or freshly translated).
    case translated(TranslationResult)
    /// Language pair is supported by Apple Translation, but its offline pack
    /// is not installed yet. UI shows a quiet inline prompt that triggers
    /// `prepareTranslation()` ONLY when tapped.
    case needsLanguagePack(source: TranslationLanguage, target: TranslationLanguage)
    /// Language pair is unsupported by the active engine.
    case unsupported(source: TranslationLanguage, target: TranslationLanguage)
    /// Transient translation error; UI stays quietly on original text.
    case failed

    var translatedResult: TranslationResult? {
        if case .translated(let result) = self {
            return result
        }
        return nil
    }
}

/// Coordinates L0 synchronous cache lookup (0 ms), L1 chapter-entry batch
/// pre-warming (after transition settle), single-item translation, explicit
/// user-triggered language-pack download, and settings observation across both
/// the Mac and iPhone apps.
@MainActor
@Observable
final class TranslationCoordinator {
    let engine: any TranslationEngine
    let cache: TranslationCache
    let detector: any LanguageDetecting

    @ObservationIgnored private let settingsDefaults: UserDefaults
    @ObservationIgnored private let targetLanguageProvider: @Sendable () -> TranslationLanguage
    @ObservationIgnored private let languagePackPreparer: (@Sendable (TranslationLanguage, TranslationLanguage) async throws -> Void)?
    @ObservationIgnored private let transitionGate: TransitionFreezeGate?
    @ObservationIgnored private let clock: @Sendable () -> Date
    @ObservationIgnored private var inFlightTasks: [String: Task<TranslationItemState, Never>] = [:]
    @ObservationIgnored private var settingsObserver: NSObjectProtocol?

    /// Mirrors `TranslationSettings.isAutoTranslateEnabled`, completely
    /// decoupled from `AISettings.enabled`.
    private(set) var isAutoTranslateEnabled: Bool

    /// Viewer's currently resolved target language.
    private(set) var targetLanguage: TranslationLanguage

    /// Latest state keyed by content-addressed lookup key
    /// `(SHA256(text), targetLanguage, glossaryHash)` so editing the source
    /// text immediately moves to a new key and drops stale state.
    private(set) var statesByLookupKey: [String: TranslationItemState] = [:]

    /// Language pairs currently running an explicit user-triggered download.
    private(set) var downloadingPairs: Set<TranslationLanguagePair> = []

    init(
        engine: any TranslationEngine,
        cache: TranslationCache = TranslationCache(),
        detector: any LanguageDetecting = NaturalLanguageDetector(),
        settingsDefaults: UserDefaults = TranslationSettings.store,
        targetLanguageProvider: @escaping @Sendable () -> TranslationLanguage = {
            TranslationSettings.resolveViewerTargetLanguage()
        },
        languagePackPreparer: (@Sendable (TranslationLanguage, TranslationLanguage) async throws -> Void)? = nil,
        transitionGate: TransitionFreezeGate? = .shared,
        clock: @escaping @Sendable () -> Date = { .now }
    ) {
        self.engine = engine
        self.cache = cache
        self.detector = detector
        self.settingsDefaults = settingsDefaults
        self.targetLanguageProvider = targetLanguageProvider
        if let languagePackPreparer {
            self.languagePackPreparer = languagePackPreparer
        } else if let appleEngine = engine as? AppleTranslationEngine {
            self.languagePackPreparer = { source, target in
                try await appleEngine.prepareLanguagePack(from: source, to: target)
            }
        } else {
            self.languagePackPreparer = nil
        }
        self.transitionGate = transitionGate
        self.clock = clock
        self.isAutoTranslateEnabled = TranslationSettings.isAutoTranslateEnabled(in: settingsDefaults)
        self.targetLanguage = targetLanguageProvider()

        if settingsDefaults === TranslationSettings.store {
            settingsObserver = NotificationCenter.default.addObserver(
                forName: .translationSettingsDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.reloadSettings()
                }
            }
        }
    }

    deinit {
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
        }
        for task in inFlightTasks.values {
            task.cancel()
        }
    }

    // MARK: - Settings & Language

    func setAutoTranslateEnabled(_ enabled: Bool) {
        TranslationSettings.setAutoTranslateEnabled(enabled, in: settingsDefaults)
        isAutoTranslateEnabled = enabled
    }

    func reloadSettings() {
        isAutoTranslateEnabled = TranslationSettings.isAutoTranslateEnabled(in: settingsDefaults)
    }

    func refreshTargetLanguage() {
        targetLanguage = targetLanguageProvider()
    }

    /// Stable content-addressed lookup key for `statesByLookupKey`.
    func lookupKey(
        for text: String,
        targetLanguage overrideTarget: TranslationLanguage? = nil,
        glossary: TranslationGlossary = .empty
    ) -> String {
        let target = overrideTarget ?? targetLanguage
        return "\(TranslationCacheKey.hashText(text))|\(target.canonicalCode)|\(glossary.fingerprint)"
    }

    // MARK: - L0 Synchronous Cache Lookup (0 ms)

    /// Zero-latency L0 lookup used on first render frame. Checks the in-memory
    /// and local disk cache without invoking any engine or blocking the UI.
    func cachedTranslation(
        for input: TranslationItemInput,
        targetLanguage overrideTarget: TranslationLanguage? = nil
    ) -> TranslationResult? {
        if input.trigger == .automatic && !isAutoTranslateEnabled {
            return nil
        }
        if input.trigger == .automatic && input.author == .own {
            return nil
        }
        guard LanguageDetectionRules.hasTranslatableContent(input.text) else {
            return nil
        }
        let target = overrideTarget ?? targetLanguage
        guard let entry = cache.bestEntry(
            sourceText: input.text,
            targetLanguage: target,
            glossary: input.glossary,
            now: clock()
        ) else {
            return nil
        }
        return entry.asTranslationResult(id: input.id)
    }

    /// Returns the current observable state for `input`, transparently serving
    /// an L0 cache hit when `statesByLookupKey` has not been populated yet.
    func state(
        for input: TranslationItemInput,
        targetLanguage overrideTarget: TranslationLanguage? = nil
    ) -> TranslationItemState {
        if input.trigger == .automatic && !isAutoTranslateEnabled {
            return .original
        }
        if input.trigger == .automatic && input.author == .own {
            return .original
        }
        let target = overrideTarget ?? targetLanguage
        let key = lookupKey(for: input.text, targetLanguage: target, glossary: input.glossary)
        if let existing = statesByLookupKey[key] {
            return existing
        }
        if let hit = cachedTranslation(for: input, targetLanguage: target) {
            return .translated(hit)
        }
        return .idle
    }

    // MARK: - Single-Item Translation

    /// Evaluates and translates a single item (L0 cache hit → mixed-language
    /// plan → engine batch → write cache). Deduplicates concurrent calls for
    /// the same `(text, targetLanguage, glossary)`.
    @discardableResult
    func translate(
        _ input: TranslationItemInput,
        targetLanguage overrideTarget: TranslationLanguage? = nil,
        forceRefresh: Bool = false
    ) async -> TranslationItemState {
        if input.trigger == .automatic && !isAutoTranslateEnabled {
            return .original
        }
        if input.trigger == .automatic && input.author == .own {
            return .original
        }
        let target = overrideTarget ?? targetLanguage
        let key = lookupKey(for: input.text, targetLanguage: target, glossary: input.glossary)

        if !forceRefresh, let cached = cachedTranslation(for: input, targetLanguage: target) {
            let state = TranslationItemState.translated(cached)
            statesByLookupKey[key] = state
            return state
        }

        if !forceRefresh, let existingTask = inFlightTasks[key] {
            return await existingTask.value
        }

        let plan = MixedLanguageSplitter.split(
            text: input.text,
            targetLanguage: target,
            author: input.author,
            trigger: input.trigger,
            authorPrior: input.authorPrior,
            detector: detector
        )
        guard plan.needsTranslation else {
            statesByLookupKey[key] = .original
            return .original
        }

        statesByLookupKey[key] = .translating

        let task = Task<TranslationItemState, Never> { @MainActor [weak self] in
            guard let self else { return .failed }
            defer { self.inFlightTasks.removeValue(forKey: key) }
            let resolved = await self.executeSinglePlan(plan, input: input, target: target)
            if !Task.isCancelled {
                self.statesByLookupKey[key] = resolved
            }
            return resolved
        }
        inFlightTasks[key] = task
        return await task.value
    }

    // MARK: - L1 Chapter-Entry Batch Pre-Warm

    /// Pre-warms translations for every uncached foreign-language item in a
    /// chapter or page.
    ///
    /// - Waits for `TransitionFreezeGate.waitUntilSettled()` when
    ///   `waitForTransition` is `true` so navigation/hero animations stay
    ///   locked at 120 Hz.
    /// - Serves L0 cache hits immediately without hitting the engine.
    /// - Buckets all translatable segments across every uncached item by
    ///   source language so Apple `TranslationSession` executes one batch per
    ///   source language.
    /// - Never triggers language-pack downloads; uninstalled `.supported`
    ///   pairs publish `.needsLanguagePack(source:target:)`.
    @discardableResult
    func prewarmChapter(
        _ items: [TranslationItemInput],
        targetLanguage overrideTarget: TranslationLanguage? = nil,
        waitForTransition: Bool = true
    ) async -> [String: TranslationItemState] {
        guard isAutoTranslateEnabled, !items.isEmpty else {
            return [:]
        }

        if waitForTransition, let transitionGate {
            await transitionGate.waitUntilSettled()
        }
        guard !Task.isCancelled else { return [:] }

        let target = overrideTarget ?? targetLanguage
        var resultsByItemID: [String: TranslationItemState] = [:]
        resultsByItemID.reserveCapacity(items.count)

        struct PlannedItem {
            let input: TranslationItemInput
            let lookupKey: String
            let plan: TranslationPlan
            let segmentIDMap: [String: String] // requestID -> segment.id
        }

        var plannedItems: [PlannedItem] = []
        var requestsBySource: [TranslationLanguage: [TranslationRequest]] = [:]
        var sourceOrder: [TranslationLanguage] = []

        // Pass 1: L0 cache check & segmentation planning.
        for item in items {
            guard !Task.isCancelled else { return resultsByItemID }

            if item.trigger == .automatic && item.author == .own {
                resultsByItemID[item.id] = .original
                continue
            }
            let key = lookupKey(for: item.text, targetLanguage: target, glossary: item.glossary)
            if let hit = cachedTranslation(for: item, targetLanguage: target) {
                let state = TranslationItemState.translated(hit)
                statesByLookupKey[key] = state
                resultsByItemID[item.id] = state
                continue
            }

            let plan = MixedLanguageSplitter.split(
                text: item.text,
                targetLanguage: target,
                author: item.author,
                trigger: item.trigger,
                authorPrior: item.authorPrior,
                detector: detector
            )
            guard plan.needsTranslation else {
                statesByLookupKey[key] = .original
                resultsByItemID[item.id] = .original
                continue
            }

            var segmentIDMap: [String: String] = [:]
            for segment in plan.translatableSegments {
                guard let source = segment.sourceLanguage else { continue }
                let requestID = "\(plannedItems.count):\(segment.id)"
                segmentIDMap[requestID] = segment.id
                if requestsBySource[source] == nil {
                    sourceOrder.append(source)
                }
                requestsBySource[source, default: []].append(
                    TranslationRequest(
                        id: requestID,
                        text: segment.text,
                        sourceLanguage: source,
                        targetLanguage: target,
                        glossary: item.glossary
                    )
                )
            }

            statesByLookupKey[key] = .translating
            plannedItems.append(
                PlannedItem(
                    input: item,
                    lookupKey: key,
                    plan: plan,
                    segmentIDMap: segmentIDMap
                )
            )
        }

        guard !plannedItems.isEmpty else {
            return resultsByItemID
        }

        // Pass 2: Availability gate & one batch call per installed source language.
        var availabilityBySource: [TranslationLanguage: TranslationAvailability] = [:]
        var translatedByRequestID: [String: TranslationResult] = [:]
        var failedSources: Set<TranslationLanguage> = []

        for source in sourceOrder {
            guard !Task.isCancelled else { return resultsByItemID }
            let status = await engine.availability(from: source, to: target)
            availabilityBySource[source] = status

            guard status == .installed, let batchRequests = requestsBySource[source], !batchRequests.isEmpty else {
                continue
            }

            do {
                let batchResults = try await engine.translateBatch(batchRequests)
                for result in batchResults {
                    translatedByRequestID[result.id] = result
                }
            } catch TranslationEngineError.languagePackNotInstalled {
                availabilityBySource[source] = .supported
            } catch TranslationEngineError.unsupportedLanguagePair {
                availabilityBySource[source] = .unsupported
            } catch TranslationEngineError.cancelled {
                return resultsByItemID
            } catch {
                MomentsLog.error(.app, "translation-chapter-batch-failed", error: error)
                failedSources.insert(source)
            }
        }

        guard !Task.isCancelled else { return resultsByItemID }

        // Pass 3: Reassemble each item, write cache, and publish state.
        let now = clock()
        for planned in plannedItems {
            let sourcesNeeded = Set(planned.plan.translatableSegments.compactMap(\.sourceLanguage))

            if let missingSource = sourcesNeeded.first(where: { availabilityBySource[$0] == .supported }) {
                let state = TranslationItemState.needsLanguagePack(source: missingSource, target: target)
                statesByLookupKey[planned.lookupKey] = state
                resultsByItemID[planned.input.id] = state
                continue
            }

            if let unsupportedSource = sourcesNeeded.first(where: { availabilityBySource[$0] == .unsupported }) {
                let state = TranslationItemState.unsupported(source: unsupportedSource, target: target)
                statesByLookupKey[planned.lookupKey] = state
                resultsByItemID[planned.input.id] = state
                continue
            }

            if sourcesNeeded.contains(where: { failedSources.contains($0) }) {
                statesByLookupKey[planned.lookupKey] = .failed
                resultsByItemID[planned.input.id] = .failed
                continue
            }

            var segmentTranslations: [String: String] = [:]
            var primarySource: TranslationLanguage?
            var tier = engine.engineTier
            var providerName = engine.providerDisplayName

            for (requestID, segmentID) in planned.segmentIDMap {
                if let result = translatedByRequestID[requestID] {
                    segmentTranslations[segmentID] = result.translatedText
                    if primarySource == nil {
                        primarySource = result.sourceLanguage
                        tier = result.engineTier
                        providerName = result.providerDisplayName
                    }
                }
            }

            guard let resolvedSource = primarySource ?? planned.plan.translatableSegments.first?.sourceLanguage else {
                statesByLookupKey[planned.lookupKey] = .failed
                resultsByItemID[planned.input.id] = .failed
                continue
            }

            let reassembled = planned.plan.reassemble(translations: segmentTranslations)
            let finalResult = TranslationResult(
                id: planned.input.id,
                translatedText: reassembled,
                sourceLanguage: resolvedSource,
                targetLanguage: target,
                engineTier: tier,
                providerDisplayName: providerName
            )

            cache.store(
                result: finalResult,
                sourceText: planned.input.text,
                glossary: planned.input.glossary,
                now: now
            )

            let state = TranslationItemState.translated(finalResult)
            statesByLookupKey[planned.lookupKey] = state
            resultsByItemID[planned.input.id] = state
        }

        return resultsByItemID
    }

    // MARK: - Explicit User-Triggered Language Pack Download

    /// Triggers Apple's native download prompt for `(source, target)` ONLY
    /// when invoked by an explicit user tap, then retries `retryItems` if
    /// supplied.
    func requestLanguagePackDownload(
        from source: TranslationLanguage,
        to target: TranslationLanguage,
        retryItems: [TranslationItemInput] = []
    ) async throws {
        guard let languagePackPreparer else {
            throw TranslationEngineError.engineUnavailable(
                reason: "No language pack preparer is configured"
            )
        }
        let pair = TranslationLanguagePair(source: source, target: target)
        downloadingPairs.insert(pair)
        defer { downloadingPairs.remove(pair) }

        try await languagePackPreparer(source, target)

        if !retryItems.isEmpty {
            _ = await prewarmChapter(retryItems, targetLanguage: target, waitForTransition: false)
        }
    }

    // MARK: - Override & Cache Lifecycle

    /// Stores a refined translation (such as a single-item Cloud AI override
    /// from T3) into `TranslationCache` and updates observable state immediately.
    func storeOverride(
        _ result: TranslationResult,
        forSourceText sourceText: String,
        glossary: TranslationGlossary = .empty
    ) {
        cache.store(
            result: result,
            sourceText: sourceText,
            glossary: glossary,
            now: clock()
        )
        let key = lookupKey(
            for: sourceText,
            targetLanguage: result.targetLanguage,
            glossary: glossary
        )
        statesByLookupKey[key] = .translated(result)
    }

    /// Clears all cached translations and resets in-memory observable state.
    func resetCache() {
        for task in inFlightTasks.values {
            task.cancel()
        }
        inFlightTasks.removeAll()
        statesByLookupKey.removeAll()
        cache.clearAll()
    }

    // MARK: - Private Execution

    private func executeSinglePlan(
        _ plan: TranslationPlan,
        input: TranslationItemInput,
        target: TranslationLanguage
    ) async -> TranslationItemState {
        let buckets = plan.segmentsBySourceLanguage
        let orderedSources = plan.translatableSegments
            .compactMap(\.sourceLanguage)
            .reduce(into: [TranslationLanguage]()) { acc, lang in
                if !acc.contains(lang) { acc.append(lang) }
            }

        var segmentTranslations: [String: String] = [:]
        var tier = engine.engineTier
        var providerName = engine.providerDisplayName

        for source in orderedSources {
            if Task.isCancelled { return .idle }
            let availability = await engine.availability(from: source, to: target)
            switch availability {
            case .installed:
                break
            case .supported:
                return .needsLanguagePack(source: source, target: target)
            case .unsupported:
                return .unsupported(source: source, target: target)
            }

            guard let segments = buckets[source], !segments.isEmpty else { continue }
            let requests = segments.map { segment in
                TranslationRequest(
                    id: segment.id,
                    text: segment.text,
                    sourceLanguage: source,
                    targetLanguage: target,
                    glossary: input.glossary
                )
            }

            do {
                let results = try await engine.translateBatch(requests)
                for result in results {
                    segmentTranslations[result.id] = result.translatedText
                    tier = result.engineTier
                    providerName = result.providerDisplayName
                }
            } catch TranslationEngineError.languagePackNotInstalled(let missingSource, let missingTarget) {
                return .needsLanguagePack(source: missingSource, target: missingTarget)
            } catch TranslationEngineError.unsupportedLanguagePair(let badSource, let badTarget) {
                return .unsupported(source: badSource, target: badTarget)
            } catch TranslationEngineError.cancelled {
                return .idle
            } catch {
                MomentsLog.error(.app, "translation-item-failed", error: error)
                return .failed
            }
        }

        guard let primarySource = orderedSources.first else {
            return .original
        }
        let reassembled = plan.reassemble(translations: segmentTranslations)
        let finalResult = TranslationResult(
            id: input.id,
            translatedText: reassembled,
            sourceLanguage: primarySource,
            targetLanguage: target,
            engineTier: tier,
            providerDisplayName: providerName
        )

        cache.store(
            result: finalResult,
            sourceText: input.text,
            glossary: input.glossary,
            now: clock()
        )
        return .translated(finalResult)
    }
}
