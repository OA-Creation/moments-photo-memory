import Foundation
import MomentsCore
import Observation
import os

/// Input describing one translatable piece of content (a `Memory`, `Comment`,
/// `CollectionMemory`, `PlaceNote`, or title) passed to `TranslationCoordinator`.
struct TranslationItemInput: Equatable, Hashable, Sendable {
    let id: String
    let text: String
    let author: TranslationContentAuthor
    let authorPrior: AuthorLanguagePrior?
    let glossary: TranslationGlossary
    let trigger: TranslationTrigger
    let requiresExplicitCloudApproval: Bool

    var sourceKind: TranslationSourceKind {
        requiresExplicitCloudApproval ? .voiceTranscript(id: id) : .text
    }

    init(
        id: String,
        text: String,
        author: TranslationContentAuthor,
        authorPrior: AuthorLanguagePrior? = nil,
        glossary: TranslationGlossary = .empty,
        trigger: TranslationTrigger = .automatic,
        requiresExplicitCloudApproval: Bool = false
    ) {
        self.id = id
        self.text = text
        self.author = author
        self.authorPrior = authorPrior
        self.glossary = glossary
        self.trigger = trigger
        self.requiresExplicitCloudApproval = requiresExplicitCloudApproval
    }
}

/// Structurally separates ordinary text from approval-gated voice transcripts
/// for both coordinator work slots and cached translations.
struct TranslationLookupKey: Hashable, Sendable {
    let sourceHash: String
    let sourceKind: TranslationSourceKind
    let targetCode: String
    let glossaryHash: String

    init(sourceText: String, sourceKind: TranslationSourceKind, targetLanguage: TranslationLanguage, glossary: TranslationGlossary) {
        self.sourceHash = TranslationCacheKey.hashText(sourceText, sourceKind: sourceKind)
        self.sourceKind = sourceKind
        self.targetCode = targetLanguage.canonicalCode
        self.glossaryHash = glossary.fingerprint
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

    func rebindingID(_ id: String) -> TranslationItemState {
        guard case .translated(let result) = self, result.id != id else {
            return self
        }
        return .translated(
            TranslationResult(
                id: id,
                translatedText: result.translatedText,
                sourceLanguage: result.sourceLanguage,
                targetLanguage: result.targetLanguage,
                engineTier: result.engineTier,
                providerDisplayName: result.providerDisplayName
            )
        )
    }
}

/// Shared, cancellation-responsive in-flight waiter slot so `translate` and
/// `prewarmChapter` deduplicate identical `(text, targetLanguage, glossary)`
/// requests while each caller's own cancellation wakes up immediately.
@MainActor
private final class TranslationInFlightSlot {
    let token: UUID
    private var outcome: TranslationItemState?
    private var waiters: [(id: UUID, continuation: CheckedContinuation<TranslationItemState, Never>)] = []
    private var cancelUnderlyingAction: (() -> Void)?

    init(token: UUID, onCancelUnderlying: (() -> Void)? = nil) {
        self.token = token
        self.cancelUnderlyingAction = onCancelUnderlying
    }

    func setCancelUnderlying(_ action: @escaping () -> Void) {
        self.cancelUnderlyingAction = action
    }

    var isResolved: Bool {
        outcome != nil
    }

    func wait() async -> TranslationItemState {
        if let outcome {
            return outcome
        }
        if Task.isCancelled {
            if waiters.isEmpty, cancelUnderlyingAction != nil {
                cancelUnderlying()
            }
            return .idle
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let outcome = self.outcome {
                    continuation.resume(returning: outcome)
                    return
                }
                if Task.isCancelled {
                    if self.waiters.isEmpty, self.cancelUnderlyingAction != nil {
                        self.cancelUnderlying()
                    }
                    continuation.resume(returning: .idle)
                    return
                }
                self.waiters.append((waiterID, continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiter(id: waiterID)
            }
        }
    }

    func resolve(_ state: TranslationItemState) {
        guard outcome == nil else { return }
        outcome = state
        cancelUnderlyingAction = nil
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.continuation.resume(returning: state)
        }
    }

    func cancelUnderlying() {
        let action = cancelUnderlyingAction
        cancelUnderlyingAction = nil
        action?()
        resolve(.idle)
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: .idle)
        if waiters.isEmpty, cancelUnderlyingAction != nil {
            cancelUnderlying()
        }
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
    @ObservationIgnored private let cloudEngineProvider: @Sendable () -> any TranslationEngine
    @ObservationIgnored private let transitionGate: TransitionFreezeGate?
    @ObservationIgnored private let clock: @Sendable () -> Date

    /// Unified in-flight deduplication table shared by `translate` and
    /// `prewarmChapter`, keyed by content-addressed `lookupKey`.
    @ObservationIgnored private var inFlightByLookupKey: [TranslationLookupKey: TranslationInFlightSlot] = [:]

    /// Generation token owning each `lookupKey`'s state and cache writes so a
    /// superseded `forceRefresh` task can never overwrite newer results or
    /// delete a newer task's in-flight slot.
    @ObservationIgnored private var generationByLookupKey: [TranslationLookupKey: UUID] = [:]

    /// Deduplicates concurrent explicit language-pack downloads per pair.
    @ObservationIgnored private var inFlightDownloads: [TranslationLanguagePair: Task<Void, Error>] = [:]

    @ObservationIgnored private var settingsObserver: NSObjectProtocol?
    @ObservationIgnored private var localeObserver: NSObjectProtocol?
    @ObservationIgnored private let cacheObserverTeardown = CoordinatorCacheObserverBox()

    /// Mirrors `TranslationSettings.isAutoTranslateEnabled`, completely
    /// decoupled from `AISettings.enabled`.
    private(set) var isAutoTranslateEnabled: Bool

    /// Mirrors `TranslationSettings.defaultEngine` (`"apple"` or `"cloudAI"`).
    /// When `.cloudAI` is chosen but cloud AI is not configured, execution
    /// falls back safely to the offline `engine` (`AppleTranslationEngine`).
    private(set) var defaultEngine: TranslationDefaultEngine

    /// Viewer's currently resolved target language.
    private(set) var targetLanguage: TranslationLanguage

    /// Latest state keyed by content-addressed lookup key
    /// `(SHA256(text), targetLanguage, glossaryHash)` so editing the source
    /// text immediately moves to a new key and drops stale state.
    private(set) var statesByLookupKey: [TranslationLookupKey: TranslationItemState] = [:]

    /// Language pairs currently running an explicit user-triggered download.
    private(set) var downloadingPairs: Set<TranslationLanguagePair> = []

    /// Monotonic revision bumped whenever an offline language pack finishes
    /// downloading (or stale `.needsLanguagePack` entries are cleared) so
    /// sibling `TranslatedTextBlock` views on the same screen retry automatically.
    private(set) var languagePackRevision: Int = 0

    /// Changes whenever the cache is reset, invalidating late manual requests.
    private(set) var cacheGeneration = UUID()

    init(
        engine: any TranslationEngine,
        cache: TranslationCache = .shared,
        detector: any LanguageDetecting = NaturalLanguageDetector(),
        settingsDefaults: UserDefaults = TranslationSettings.store,
        targetLanguageProvider: @escaping @Sendable () -> TranslationLanguage = {
            TranslationSettings.resolveViewerTargetLanguage()
        },
        languagePackPreparer: (@Sendable (TranslationLanguage, TranslationLanguage) async throws -> Void)? = nil,
        cloudEngineProvider: @escaping @Sendable () -> any TranslationEngine = { CloudAITranslationEngine() },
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
        self.cloudEngineProvider = cloudEngineProvider
        self.transitionGate = transitionGate
        self.clock = clock
        self.isAutoTranslateEnabled = TranslationSettings.isAutoTranslateEnabled(in: settingsDefaults)
        self.defaultEngine = TranslationSettings.defaultEngine(in: settingsDefaults)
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

        localeObserver = NotificationCenter.default.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshTargetLanguage()
            }
        }

        let cacheObserverToken = cache.addChangeObserver { [weak self] event in
            guard case .cleared = event else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.clearInMemoryState()
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.clearInMemoryState()
                }
            }
        }
        cacheObserverTeardown.set(token: cacheObserverToken, on: cache)
    }

    deinit {
        cacheObserverTeardown.cleanup()
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
        }
        if let localeObserver {
            NotificationCenter.default.removeObserver(localeObserver)
        }
        let slots = Array(inFlightByLookupKey.values)
        if !slots.isEmpty {
            Task { @MainActor in
                for slot in slots {
                    slot.cancelUnderlying()
                }
            }
        }
        for download in inFlightDownloads.values {
            download.cancel()
        }
    }

    // MARK: - Settings & Language

    func setAutoTranslateEnabled(_ enabled: Bool) {
        TranslationSettings.setAutoTranslateEnabled(enabled, in: settingsDefaults)
        isAutoTranslateEnabled = enabled
    }

    func setDefaultEngine(_ engine: TranslationDefaultEngine) {
        let previous = defaultEngine
        TranslationSettings.setDefaultEngine(engine, in: settingsDefaults)
        defaultEngine = engine
        if previous != .cloudAI && engine == .cloudAI {
            clearAllNeedsLanguagePack()
        }
    }

    func reloadSettings() {
        let previousEngine = defaultEngine
        isAutoTranslateEnabled = TranslationSettings.isAutoTranslateEnabled(in: settingsDefaults)
        defaultEngine = TranslationSettings.defaultEngine(in: settingsDefaults)
        if previousEngine != .cloudAI && defaultEngine == .cloudAI {
            clearAllNeedsLanguagePack()
        }
    }

    func refreshTargetLanguage() {
        targetLanguage = targetLanguageProvider()
    }

    /// Stable content-addressed lookup key for `statesByLookupKey`.
    func lookupKey(
        for input: TranslationItemInput,
        targetLanguage overrideTarget: TranslationLanguage? = nil
    ) -> TranslationLookupKey {
        TranslationLookupKey(
            sourceText: input.text,
            sourceKind: input.sourceKind,
            targetLanguage: overrideTarget ?? targetLanguage,
            glossary: input.glossary
        )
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
            sourceKind: input.sourceKind,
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
        let key = lookupKey(for: input, targetLanguage: target)
        if let existing = statesByLookupKey[key] {
            return existing.rebindingID(input.id)
        }
        if let hit = cachedTranslation(for: input, targetLanguage: target) {
            return .translated(hit)
        }
        return .idle
    }

    // MARK: - Single-Item Translation

    /// Evaluates and translates a single item (L0 cache hit → mixed-language
    /// plan → engine batch → write cache). Deduplicates concurrent calls for
    /// the same `(text, targetLanguage, glossary)` across both `translate` and
    /// `prewarmChapter`.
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
        let key = lookupKey(for: input, targetLanguage: target)

        if !forceRefresh, let cached = cachedTranslation(for: input, targetLanguage: target) {
            let state = TranslationItemState.translated(cached)
            statesByLookupKey[key] = state
            return state
        }

        if !forceRefresh, let existingSlot = inFlightByLookupKey[key] {
            let outcome = await existingSlot.wait()
            return outcome.rebindingID(input.id)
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

        // For `forceRefresh`, cancel any older in-flight slot and advance the
        // generation token so the older task can never overwrite our state or
        // clear our dedup entry.
        if let previous = inFlightByLookupKey.removeValue(forKey: key) {
            previous.cancelUnderlying()
        }

        let generation = UUID()
        let slot = TranslationInFlightSlot(token: generation)
        inFlightByLookupKey[key] = slot
        generationByLookupKey[key] = generation
        statesByLookupKey[key] = .translating

        let workTask = Task<Void, Never> { @MainActor [weak self] in
            guard let self else {
                slot.resolve(.idle)
                return
            }
            let resolved = await self.executeSinglePlan(
                plan,
                input: input,
                target: target,
                generation: generation,
                lookupKey: key
            )
            let isCurrentGeneration = self.generationByLookupKey[key] == generation
            if self.inFlightByLookupKey[key]?.token == generation {
                self.inFlightByLookupKey.removeValue(forKey: key)
            }
            if isCurrentGeneration {
                if Task.isCancelled || resolved == .idle {
                    if self.statesByLookupKey[key] == .translating {
                        self.statesByLookupKey.removeValue(forKey: key)
                    }
                    slot.resolve(.idle)
                } else {
                    self.statesByLookupKey[key] = resolved
                    slot.resolve(resolved)
                }
            } else {
                slot.resolve(.idle)
            }
        }
        slot.setCancelUnderlying { [weak self] in
            workTask.cancel()
            guard let self else { return }
            if self.inFlightByLookupKey[key]?.token == generation {
                self.inFlightByLookupKey.removeValue(forKey: key)
            }
            if self.generationByLookupKey[key] == generation,
               self.statesByLookupKey[key] == .translating {
                self.statesByLookupKey.removeValue(forKey: key)
            }
        }

        let outcome = await slot.wait()
        return outcome.rebindingID(input.id)
    }

    // MARK: - L1 Chapter-Entry Batch Pre-Warm

    /// Pre-warms translations for every uncached foreign-language item in a
    /// chapter or page.
    ///
    /// - Respects `isAutoTranslateEnabled` per-item so `.automatic` items skip
    ///   when disabled while `.manual` retry items still run after an explicit
    ///   language-pack download.
    /// - Waits for `TransitionFreezeGate.waitUntilSettled()` when
    ///   `waitForTransition` is `true` so navigation/hero animations stay
    ///   locked at 120 Hz.
    /// - Deduplicates identical texts within the same batch and shares
    ///   in-flight slots with concurrent `translate(...)` calls.
    /// - Rolls back any `.translating` entries cleanly if cancelled.
    /// - Never triggers language-pack downloads; uninstalled `.supported`
    ///   pairs publish `.needsLanguagePack(source:target:)`.
    @discardableResult
    func prewarmChapter(
        _ items: [TranslationItemInput],
        targetLanguage overrideTarget: TranslationLanguage? = nil,
        waitForTransition: Bool = true
    ) async -> [String: TranslationItemState] {
        guard !items.isEmpty else { return [:] }

        // When the user chose cloud AI as default engine and it is configured,
        // skip chapter-wide background batch pre-warming so we never burn cloud
        // quota on off-screen items; visible views translate on demand.
        var items = items
        if defaultEngine == .cloudAI, items.contains(where: { !$0.requiresExplicitCloudApproval }) {
            let effectiveTarget = overrideTarget ?? targetLanguage
            let cloud = cloudEngineProvider()
            let probeSource: TranslationLanguage = effectiveTarget.isChinese ? .english : .chineseSimplified
            if await cloud.availability(from: probeSource, to: effectiveTarget) == .installed {
                items = items.filter(\.requiresExplicitCloudApproval)
                guard !items.isEmpty else { return [:] }
            }
        }

        let hasEligibleItem = items.contains { item in
            !(item.trigger == .automatic && (!isAutoTranslateEnabled || item.author == .own))
        }
        guard hasEligibleItem else {
            var skipped: [String: TranslationItemState] = [:]
            skipped.reserveCapacity(items.count)
            for item in items {
                skipped[item.id] = .original
            }
            return skipped
        }

        if waitForTransition, let transitionGate {
            await transitionGate.waitUntilSettled()
        }
        guard !Task.isCancelled else { return [:] }

        let target = overrideTarget ?? targetLanguage
        var resultsByItemID: [String: TranslationItemState] = [:]
        resultsByItemID.reserveCapacity(items.count)

        struct PlannedGroup {
            let representative: TranslationItemInput
            let lookupKey: TranslationLookupKey
            let generation: UUID
            let slot: TranslationInFlightSlot
            let plan: TranslationPlan
            /// Ordered mapping from `TranslationSegment.id` to engine `requestID`.
            let requestIDBySegmentID: [String: String]
            var memberInputs: [TranslationItemInput]
        }

        var plannedGroups: [PlannedGroup] = []
        var plannedIndexByLookupKey: [TranslationLookupKey: Int] = [:]
        var awaitedExisting: [(input: TranslationItemInput, slot: TranslationInFlightSlot)] = []
        var requestsBySource: [TranslationLanguage: [TranslationRequest]] = [:]
        var sourceOrder: [TranslationLanguage] = []

        // Ensure cancellation or early return never leaves any owned item stuck
        // at `.translating` or hanging a concurrent waiter.
        defer {
            for group in plannedGroups {
                if inFlightByLookupKey[group.lookupKey]?.token == group.generation {
                    inFlightByLookupKey.removeValue(forKey: group.lookupKey)
                }
                if !group.slot.isResolved {
                    if generationByLookupKey[group.lookupKey] == group.generation,
                       statesByLookupKey[group.lookupKey] == .translating
                    {
                        statesByLookupKey.removeValue(forKey: group.lookupKey)
                    }
                    group.slot.resolve(.idle)
                }
            }
        }

        // Pass 1: Per-item filtering, L0 cache hits, in-flight dedup, and
        // segmentation planning.
        for item in items {
            guard !Task.isCancelled else { return resultsByItemID }

            if item.trigger == .automatic && (!isAutoTranslateEnabled || item.author == .own) {
                resultsByItemID[item.id] = .original
                continue
            }

            let key = lookupKey(for: item, targetLanguage: target)
            if let hit = cachedTranslation(for: item, targetLanguage: target) {
                let state = TranslationItemState.translated(hit)
                statesByLookupKey[key] = state
                resultsByItemID[item.id] = state
                continue
            }

            // Duplicate item within this same prewarm call: attach to the group
            // so the engine only translates the text once.
            if let groupIndex = plannedIndexByLookupKey[key] {
                plannedGroups[groupIndex].memberInputs.append(item)
                continue
            }

            // Already being translated by a concurrent `translate` or
            // `prewarmChapter` call: share its in-flight slot instead of
            // issuing a duplicate engine request.
            if let existingSlot = inFlightByLookupKey[key] {
                awaitedExisting.append((item, existingSlot))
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

            let groupIndex = plannedGroups.count
            var requestIDBySegmentID: [String: String] = [:]
            for segment in plan.translatableSegments {
                guard let source = segment.sourceLanguage else { continue }
                let requestID = "\(groupIndex):\(segment.id)"
                requestIDBySegmentID[segment.id] = requestID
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

            let generation = UUID()
            let slot = TranslationInFlightSlot(token: generation)
            inFlightByLookupKey[key] = slot
            generationByLookupKey[key] = generation
            statesByLookupKey[key] = .translating

            plannedGroups.append(
                PlannedGroup(
                    representative: item,
                    lookupKey: key,
                    generation: generation,
                    slot: slot,
                    plan: plan,
                    requestIDBySegmentID: requestIDBySegmentID,
                    memberInputs: [item]
                )
            )
            plannedIndexByLookupKey[key] = groupIndex
        }

        // Pass 2: Availability gate & one batch call per installed source language.
        var availabilityBySource: [TranslationLanguage: TranslationAvailability] = [:]
        var translatedByRequestID: [String: TranslationResult] = [:]
        var failedSources: Set<TranslationLanguage> = []

        if !plannedGroups.isEmpty {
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
                } catch is CancellationError {
                    return resultsByItemID
                } catch {
                    MomentsLog.error(.app, "translation-chapter-batch-failed", error: error)
                    failedSources.insert(source)
                }
            }

            guard !Task.isCancelled else { return resultsByItemID }

            // Pass 3: Deterministically reassemble each planned group in
            // document order, verify every translatable segment arrived, write
            // cache, and resolve shared in-flight slots.
            let now = clock()
            for group in plannedGroups {
                let orderedSources = Self.orderedSourceLanguages(in: group.plan)
                let isCurrentGeneration = generationByLookupKey[group.lookupKey] == group.generation

                let finalState: TranslationItemState
                if let missingSource = orderedSources.first(where: { availabilityBySource[$0] == .supported }) {
                    finalState = .needsLanguagePack(source: missingSource, target: target)
                } else if let unsupportedSource = orderedSources.first(where: { availabilityBySource[$0] == .unsupported }) {
                    finalState = .unsupported(source: unsupportedSource, target: target)
                } else if orderedSources.contains(where: { failedSources.contains($0) }) {
                    finalState = .failed
                } else {
                    var segmentTranslations: [String: String] = [:]
                    var primarySource: TranslationLanguage?
                    var tier = engine.engineTier
                    var providerName = engine.providerDisplayName
                    let expectedSegments = group.plan.translatableSegments
                    var allSegmentsPresent = !expectedSegments.isEmpty

                    for segment in expectedSegments {
                        guard let requestID = group.requestIDBySegmentID[segment.id],
                              let result = translatedByRequestID[requestID]
                        else {
                            allSegmentsPresent = false
                            break
                        }
                        segmentTranslations[segment.id] = result.translatedText
                        if primarySource == nil {
                            primarySource = result.sourceLanguage
                            tier = result.engineTier
                            providerName = result.providerDisplayName
                        }
                    }

                    if allSegmentsPresent, let resolvedSource = primarySource {
                        let reassembled = group.plan.reassemble(translations: segmentTranslations)
                        let finalResult = TranslationResult(
                            id: group.representative.id,
                            translatedText: reassembled,
                            sourceLanguage: resolvedSource,
                            targetLanguage: target,
                            engineTier: tier,
                            providerDisplayName: providerName
                        )
                        if isCurrentGeneration {
                            cache.store(
                                result: finalResult,
                                sourceText: group.representative.text,
                                glossary: group.representative.glossary,
                                sourceKind: group.representative.sourceKind,
                                now: now
                            )
                        }
                        finalState = .translated(finalResult)
                    } else {
                        finalState = .failed
                    }
                }

                if inFlightByLookupKey[group.lookupKey]?.token == group.generation {
                    inFlightByLookupKey.removeValue(forKey: group.lookupKey)
                }
                if isCurrentGeneration {
                    statesByLookupKey[group.lookupKey] = finalState
                    group.slot.resolve(finalState)
                } else {
                    group.slot.resolve(.idle)
                }

                for member in group.memberInputs {
                    resultsByItemID[member.id] = finalState.rebindingID(member.id)
                }
            }
        }

        // Pass 4: Collect outcomes for items that piggybacked on already
        // in-flight translations.
        for (item, slot) in awaitedExisting {
            guard !Task.isCancelled else { return resultsByItemID }
            let outcome = await slot.wait()
            resultsByItemID[item.id] = outcome.rebindingID(item.id)
        }

        return resultsByItemID
    }

    // MARK: - Explicit User-Triggered Language Pack Download

    /// Triggers Apple's native download prompt for `(source, target)` ONLY
    /// when invoked by an explicit user tap, deduplicating concurrent taps on
    /// the same pair, then retries `retryItems` if supplied.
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
        let downloadTask: Task<Void, Error>
        if let existing = inFlightDownloads[pair] {
            downloadTask = existing
        } else {
            downloadingPairs.insert(pair)
            let created = Task<Void, Error> { @MainActor [weak self] in
                defer {
                    self?.inFlightDownloads.removeValue(forKey: pair)
                    self?.downloadingPairs.remove(pair)
                }
                try await languagePackPreparer(source, target)
            }
            inFlightDownloads[pair] = created
            downloadTask = created
        }

        try await downloadTask.value

        clearNeedsLanguagePack(from: source, to: target)

        if !retryItems.isEmpty {
            _ = await prewarmChapter(retryItems, targetLanguage: target, waitForTransition: false)
        }
    }

    /// Removes cached `.needsLanguagePack` states matching `(source, target)`
    /// and bumps `languagePackRevision` so every visible `TranslatedTextBlock`
    /// on the same page retries automatically once the pack is ready.
    func clearNeedsLanguagePack(from source: TranslationLanguage, to target: TranslationLanguage) {
        for (key, state) in statesByLookupKey {
            if case .needsLanguagePack(let s, let t) = state,
               s.isSameLanguage(as: source),
               t.isSameLanguage(as: target) {
                statesByLookupKey.removeValue(forKey: key)
            }
        }
        languagePackRevision &+= 1
    }

    private func clearAllNeedsLanguagePack() {
        var removedAny = false
        for (key, state) in statesByLookupKey {
            if case .needsLanguagePack = state {
                statesByLookupKey.removeValue(forKey: key)
                removedAny = true
            }
        }
        if removedAny {
            languagePackRevision &+= 1
        }
    }

    // MARK: - Single-Item Cloud AI Refinement

    /// Runs an explicit, user-initiated single-item Cloud AI refinement and,
    /// ONLY when the cloud engine and `AITranslationGuard` accept the output,
    /// writes it into `TranslationCache` under `.cloudAI` via `storeOverride`.
    ///
    /// Never runs in background batches and never overwrites an existing cached
    /// translation when the request fails or the guard rejects the output.
    @discardableResult
    func refineWithCloudAI(
        _ input: TranslationItemInput,
        context: TranslationContext? = nil,
        using cloudEngine: (any TranslationEngine)? = nil,
        targetLanguage overrideTarget: TranslationLanguage? = nil,
        sourceLanguage overrideSource: TranslationLanguage? = nil,
        persistOverride: Bool = true
    ) async throws -> TranslationResult {
        let requestCacheGeneration = cacheGeneration
        guard LanguageDetectionRules.hasTranslatableContent(input.text) else {
            throw TranslationEngineError.emptyInput
        }
        let target = overrideTarget ?? targetLanguage
        let source: TranslationLanguage
        if let overrideSource {
            guard !overrideSource.isSameLanguage(as: target) else {
                throw TranslationEngineError.unsupportedLanguagePair(source: overrideSource, target: target)
            }
            source = overrideSource
        } else {
            let plan = MixedLanguageSplitter.split(
                text: input.text,
                targetLanguage: target,
                author: input.author,
                trigger: .manual,
                authorPrior: input.authorPrior,
                detector: detector
            )
            if let firstForeign = plan.translatableSegments.first?.sourceLanguage {
                source = firstForeign
            } else {
                let hints = LanguageDetectionRules.defaultLanguageHints(
                    targetLanguage: target,
                    authorPrior: input.authorPrior
                )
                let raw = detector.detectLanguage(in: input.text, hints: hints)
                let decision = LanguageDetectionRules.evaluate(
                    text: input.text,
                    targetLanguage: target,
                    author: input.author,
                    trigger: .manual,
                    rawDetection: raw,
                    authorPrior: input.authorPrior
                )
                switch decision {
                case .translate(let detected, _, _):
                    source = detected
                case .skip(.sameAsTarget):
                    throw TranslationEngineError.unsupportedLanguagePair(source: target, target: target)
                case .skip(.noTranslatableText):
                    throw TranslationEngineError.emptyInput
                case .skip(.lowConfidence), .skip(.ownContentPreserved):
                    throw TranslationEngineError.unableToIdentifyLanguage
                }
            }
        }

        let request = TranslationRequest(
            id: input.id,
            text: input.text,
            sourceLanguage: source,
            targetLanguage: target,
            glossary: input.glossary,
            context: input.requiresExplicitCloudApproval ? nil : context
        )
        let activeCloudEngine = cloudEngine ?? cloudEngineProvider()
        let refined = try await activeCloudEngine.translate(request)
        if persistOverride {
            _ = storeOverride(
                refined,
                forSourceText: input.text,
                glossary: input.glossary,
                sourceKind: input.sourceKind,
                expectedCacheGeneration: requestCacheGeneration
            )
        }
        return refined
    }

    // MARK: - Override & Cache Lifecycle

    /// Stores a refined translation (such as a single-item Cloud AI override
    /// from T3) into `TranslationCache` and updates observable state immediately.
    func storeOverride(
        _ result: TranslationResult,
        forSourceText sourceText: String,
        glossary: TranslationGlossary = .empty,
        sourceKind: TranslationSourceKind = .text,
        expectedCacheGeneration: UUID? = nil
    ) -> Bool {
        if let expectedCacheGeneration, expectedCacheGeneration != cacheGeneration {
            return false
        }
        let key = TranslationLookupKey(
            sourceText: sourceText,
            sourceKind: sourceKind,
            targetLanguage: result.targetLanguage,
            glossary: glossary
        )
        let overrideGeneration = UUID()
        generationByLookupKey[key] = overrideGeneration
        if let previous = inFlightByLookupKey.removeValue(forKey: key) {
            previous.cancelUnderlying()
        }

        cache.store(
            result: result,
            sourceText: sourceText,
            glossary: glossary,
            sourceKind: sourceKind,
            now: clock()
        )
        statesByLookupKey[key] = .translated(result)
        return true
    }

    /// Clears in-memory observable state and cancels in-flight translation tasks
    /// without re-clearing the backing cache (used both by `resetCache()` and
    /// when `TranslationCache` broadcasts `.cleared` externally).
    func clearInMemoryState() {
        cacheGeneration = UUID()
        let slots = Array(inFlightByLookupKey.values)
        inFlightByLookupKey.removeAll()
        generationByLookupKey.removeAll()
        for slot in slots {
            slot.cancelUnderlying()
        }
        statesByLookupKey.removeAll()
    }

    /// Clears all cached translations and resets in-memory observable state.
    func resetCache() {
        clearInMemoryState()
        cache.clearAll()
    }

    // MARK: - Private Execution

    private func executeSinglePlan(
        _ plan: TranslationPlan,
        input: TranslationItemInput,
        target: TranslationLanguage,
        generation: UUID,
        lookupKey: TranslationLookupKey
    ) async -> TranslationItemState {
        let buckets = plan.segmentsBySourceLanguage
        let orderedSources = Self.orderedSourceLanguages(in: plan)

        // When the user selected "My AI" (`moments.translation.defaultEngine == "cloudAI"`),
        // route single-item automatic translation through the configured cloud AI
        // engine; if cloud AI is not configured or unavailable, fall back safely
        // to Apple offline translation.
        if defaultEngine == .cloudAI, !input.requiresExplicitCloudApproval, let primarySource = orderedSources.first {
            let cloud = cloudEngineProvider()
            if await cloud.availability(from: primarySource, to: target) == .installed {
                let request = TranslationRequest(
                    id: input.id,
                    text: input.text,
                    sourceLanguage: primarySource,
                    targetLanguage: target,
                    glossary: input.glossary,
                    context: nil
                )
                do {
                    let result = try await cloud.translate(request)
                    if Task.isCancelled { return .idle }
                    if generationByLookupKey[lookupKey] == generation {
                        cache.store(
                            result: result,
                            sourceText: input.text,
                            glossary: input.glossary,
                            sourceKind: input.sourceKind,
                            now: clock()
                        )
                    }
                    return .translated(result)
                } catch TranslationEngineError.cancelled {
                    return .idle
                } catch is CancellationError {
                    return .idle
                } catch let failure as AIFailure where failure.kind == .notSetUp {
                    // Cloud AI became unconfigured: fall through to Apple offline below.
                    MomentsLog.notice(.app, "translation-default-cloud-ai-unconfigured-fallback")
                } catch {
                    // Log event name only (never source/translated text) and fall through to Apple offline.
                    MomentsLog.notice(.app, "translation-default-cloud-ai-fallback")
                }
            }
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
            } catch is CancellationError {
                return .idle
            } catch {
                MomentsLog.error(.app, "translation-item-failed", error: error)
                return .failed
            }
        }

        if Task.isCancelled { return .idle }

        // Require every translatable segment to have a real translation before
        // publishing `.translated` or persisting to the 90-day cache.
        let expectedSegments = plan.translatableSegments
        guard !expectedSegments.isEmpty,
              expectedSegments.allSatisfy({ segmentTranslations[$0.id] != nil }),
              let primarySource = orderedSources.first
        else {
            return .failed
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

        if generationByLookupKey[lookupKey] == generation {
            cache.store(
                result: finalResult,
                sourceText: input.text,
                glossary: input.glossary,
                sourceKind: input.sourceKind,
                now: clock()
            )
        }
        return .translated(finalResult)
    }

    private static func orderedSourceLanguages(in plan: TranslationPlan) -> [TranslationLanguage] {
        var ordered: [TranslationLanguage] = []
        for segment in plan.translatableSegments {
            guard let source = segment.sourceLanguage, !ordered.contains(source) else { continue }
            ordered.append(source)
        }
        return ordered
    }
}

/// Thread-safe teardown holder so `TranslationCoordinator.deinit` unregisters
/// its `TranslationCache` observer from any isolation context without retaining
/// the coordinator or cache.
private final class CoordinatorCacheObserverBox: @unchecked Sendable {
    private struct State {
        weak var cache: TranslationCache?
        var token: UUID?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func set(token: UUID, on cache: TranslationCache) {
        lock.withLock { state in
            state.cache = cache
            state.token = token
        }
    }

    func cleanup() {
        let pending = lock.withLock { state -> (TranslationCache?, UUID?) in
            let result = (state.cache, state.token)
            state.cache = nil
            state.token = nil
            return result
        }
        if let cache = pending.0, let token = pending.1 {
            cache.removeChangeObserver(token)
        }
    }
}
