import Foundation
import MomentsCore
import os

/// Background silent pre-warming bridge for newly synced partner memories and
/// comments, plus bounded-latency translation lookup for `PartnerNotifier`.
///
/// Guarantees:
/// - Offline Apple engine only (`engine.engineTier.isOnDevice`); never calls cloud AI.
/// - Installed language packs only (`availability == .installed`); never triggers downloads.
/// - Respects `TranslationSettings.isAutoTranslateEnabled` and only translates `.partner`.
/// - Protects person names, nicknames (`AuthorNames`), and private place aliases.
/// - Waits for `TransitionFreezeGate` to settle and runs off the main thread.
final class TranslationSyncBridge: @unchecked Sendable {
    static let shared = TranslationSyncBridge()

    struct PrewarmOutcome: Equatable, Sendable {
        var translatedCount = 0
        var cacheHitCount = 0
        var skippedCount = 0
        var missingPackCount = 0
        var failedCount = 0
        var translationsByID: [String: String] = [:]
    }

    let engine: any TranslationEngine
    let cache: TranslationCache
    let detector: any LanguageDetecting

    private let settingsDefaults: UserDefaults
    private let targetLanguageProvider: @Sendable () -> TranslationLanguage
    private let transitionGate: TransitionFreezeGate?
    private let clock: @Sendable () -> Date

    private let stateLock = NSLock()
    private var baseGlossary: TranslationGlossary
    private var pendingPrewarmTasks: [UUID: Task<Void, Never>] = [:]
    private var inFlightLookupKeys: Set<String> = []

    init(
        engine: any TranslationEngine = AppleTranslationEngine(preferHighFidelity: true, hostBridge: nil),
        cache: TranslationCache = .shared,
        detector: any LanguageDetecting = NaturalLanguageDetector(),
        settingsDefaults: UserDefaults = TranslationSettings.store,
        targetLanguageProvider: @escaping @Sendable () -> TranslationLanguage = { TranslationSettings.resolveViewerTargetLanguage() },
        transitionGate: TransitionFreezeGate? = .shared,
        glossary: TranslationGlossary = .empty,
        clock: @escaping @Sendable () -> Date = { .now }
    ) {
        self.engine = engine; self.cache = cache; self.detector = detector
        self.settingsDefaults = settingsDefaults; self.targetLanguageProvider = targetLanguageProvider
        self.transitionGate = transitionGate; self.baseGlossary = glossary; self.clock = clock
    }

    deinit { cancelPendingPrewarms() }

    func updateProtectedGlossary(_ glossary: TranslationGlossary) { stateLock.lock(); baseGlossary = glossary; stateLock.unlock() }

    /// Merges configured person names/aliases with `AuthorNames` from `defaults`
    /// and explicit `extraNicknames`, excluding generic fallback labels.
    func effectiveGlossary(defaults: UserDefaults = .standard, extraNicknames: [String] = [], override: TranslationGlossary? = nil) -> TranslationGlossary {
        let base: TranslationGlossary = override ?? { stateLock.lock(); defer { stateLock.unlock() }; return baseGlossary }()
        var nicknames = base.nicknames
        for key in [AuthorNames.myNameKey, AuthorNames.partnerNameKey] {
            let trimmed = (defaults.string(forKey: key) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { nicknames.append(trimmed) }
        }
        let fallbacks: Set<String> = [
            "me", "partner",
            String(localized: "Me").trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            String(localized: "Partner").trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
        ]
        for raw in extraNicknames {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !fallbacks.contains(trimmed.lowercased()) { nicknames.append(trimmed) }
        }
        return TranslationGlossary(personNames: base.personNames, nicknames: nicknames, privatePlaceAliases: base.privatePlaceAliases)
    }

    static func itemInputs(from arrivals: [SyncArrival], glossary: TranslationGlossary = .empty) -> [TranslationItemInput] {
        var seen: Set<String> = []
        return arrivals.compactMap { arrival in
            guard seen.insert(arrival.recordID).inserted else { return nil }
            let trimmed = arrival.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return TranslationItemInput(id: arrival.recordID, text: trimmed, author: .partner, glossary: glossary, trigger: .automatic)
        }
    }

    func enqueuePrewarm(arrivals: [SyncArrival], defaults: UserDefaults = .standard, glossary: TranslationGlossary? = nil) {
        guard !arrivals.isEmpty, engine.engineTier.isOnDevice, TranslationSettings.isAutoTranslateEnabled(in: settingsDefaults) else { return }
        let inputs = Self.itemInputs(from: arrivals, glossary: effectiveGlossary(defaults: defaults, override: glossary))
        guard !inputs.isEmpty else { return }

        let taskID = UUID()
        let task = Task.detached(priority: .utility) { [weak self] in
            defer { self?.removePendingTask(id: taskID) }
            guard let self else { return }
            _ = await self.prewarm(inputs, waitForTransition: true)
        }
        stateLock.lock()
        pendingPrewarmTasks[taskID] = task
        stateLock.unlock()
    }

    func cancelPendingPrewarms() {
        stateLock.lock()
        let tasks = Array(pendingPrewarmTasks.values)
        pendingPrewarmTasks.removeAll()
        stateLock.unlock()
        for task in tasks { task.cancel() }
    }

    @discardableResult
    func prewarm(
        arrivals: [SyncArrival],
        defaults: UserDefaults = .standard,
        glossary: TranslationGlossary? = nil,
        targetLanguage overrideTarget: TranslationLanguage? = nil,
        waitForTransition: Bool = true
    ) async -> PrewarmOutcome {
        let resolvedGlossary = effectiveGlossary(defaults: defaults, override: glossary)
        return await prewarm(Self.itemInputs(from: arrivals, glossary: resolvedGlossary), targetLanguage: overrideTarget, waitForTransition: waitForTransition)
    }

    @discardableResult
    func prewarm(
        _ items: [TranslationItemInput],
        targetLanguage overrideTarget: TranslationLanguage? = nil,
        waitForTransition: Bool = true
    ) async -> PrewarmOutcome {
        guard !items.isEmpty else { return PrewarmOutcome() }
        guard engine.engineTier.isOnDevice, TranslationSettings.isAutoTranslateEnabled(in: settingsDefaults) else {
            return PrewarmOutcome(skippedCount: items.count)
        }
        if waitForTransition, let transitionGate { await transitionGate.waitUntilSettled() }
        guard !Task.isCancelled else { return PrewarmOutcome() }
        guard TranslationSettings.isAutoTranslateEnabled(in: settingsDefaults) else { return PrewarmOutcome(skippedCount: items.count) }
        let target = overrideTarget ?? targetLanguageProvider()
        let task = Task.detached(priority: .utility) { [self] in
            await self.executeBatchOffMain(items, target: target, logTag: "translation-sync-prewarm-failed")
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// Resolves a notification body from L0 cache (0 ms) or off-main offline
    /// translation within `timeout` (default 1 s); returns `nil` on timeout,
    /// own content, disabled switch, missing language pack, or error.
    func translateForNotification(
        text: String,
        id: String = "",
        author: TranslationContentAuthor = .partner,
        glossary: TranslationGlossary = .empty,
        targetLanguage overrideTarget: TranslationLanguage? = nil,
        timeout: Duration = .seconds(1)
    ) async -> String? {
        guard author == .partner, engine.engineTier.isOnDevice, TranslationSettings.isAutoTranslateEnabled(in: settingsDefaults) else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, LanguageDetectionRules.hasTranslatableContent(trimmed) else { return nil }

        let target = overrideTarget ?? targetLanguageProvider()
        let now = clock()
        if let hit = cache.bestEntry(sourceText: text, targetLanguage: target, glossary: glossary, now: now) {
            return hit.translatedText
        }
        if trimmed != text,
           let trimmedHit = cache.bestEntry(sourceText: trimmed, targetLanguage: target, glossary: glossary, now: now) {
            return trimmedHit.translatedText
        }
        guard timeout > .zero else { return nil }

        let itemID = id.isEmpty ? "notice-\(TranslationCacheKey.hashText(text).prefix(12))" : id
        let item = TranslationItemInput(id: itemID, text: text, author: .partner, glossary: glossary, trigger: .automatic)
        return await Self.raceWithTimeout(timeout) { [self] in
            await self.executeBatchOffMain([item], target: target, logTag: "translation-notification-failed").translationsByID[itemID]
        }
    }

    // MARK: - Shared Off-Main Batch Execution

    private func executeBatchOffMain(
        _ items: [TranslationItemInput],
        target: TranslationLanguage,
        logTag: StaticString
    ) async -> PrewarmOutcome {
        struct PlannedGroup {
            let representative: TranslationItemInput
            let plan: TranslationPlan
            let requestIDBySegmentID: [String: String]
            var memberIDs: [String]
        }

        var outcome = PrewarmOutcome()
        var plannedGroups: [PlannedGroup] = []
        var groupIndexByKey: [String: Int] = [:]
        var claimedKeys: [String] = []
        var requestsBySource: [TranslationLanguage: [TranslationRequest]] = [:]
        var sourceOrder: [TranslationLanguage] = []
        let now = clock()

        defer {
            if !claimedKeys.isEmpty {
                stateLock.lock()
                for key in claimedKeys { inFlightLookupKeys.remove(key) }
                stateLock.unlock()
            }
        }

        for item in items {
            guard !Task.isCancelled else { return outcome }
            let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard item.author == .partner, item.trigger == .automatic,
                  !trimmed.isEmpty, LanguageDetectionRules.hasTranslatableContent(trimmed)
            else { outcome.skippedCount += 1; continue }
            if let hit = cache.bestEntry(sourceText: item.text, targetLanguage: target, glossary: item.glossary, now: now) {
                outcome.cacheHitCount += 1; outcome.translationsByID[item.id] = hit.translatedText; continue
            }
            let key = "\(TranslationCacheKey.hashText(item.text))|\(target.canonicalCode)|\(item.glossary.fingerprint)"
            if let existing = groupIndexByKey[key] { plannedGroups[existing].memberIDs.append(item.id); continue }
            let plan = MixedLanguageSplitter.split(
                text: item.text, targetLanguage: target, author: .partner,
                trigger: .automatic, authorPrior: item.authorPrior, detector: detector
            )
            guard plan.needsTranslation, claimInFlightKey(key) else { outcome.skippedCount += 1; continue }
            claimedKeys.append(key)

            let groupIndex = plannedGroups.count
            var requestIDBySegmentID: [String: String] = [:]
            for segment in plan.translatableSegments {
                guard let source = segment.sourceLanguage else { continue }
                let requestID = "\(groupIndex):\(segment.id)"
                requestIDBySegmentID[segment.id] = requestID
                if requestsBySource[source] == nil { sourceOrder.append(source) }
                requestsBySource[source, default: []].append(
                    TranslationRequest(id: requestID, text: segment.text, sourceLanguage: source, targetLanguage: target, glossary: item.glossary)
                )
            }
            plannedGroups.append(PlannedGroup(representative: item, plan: plan, requestIDBySegmentID: requestIDBySegmentID, memberIDs: [item.id]))
            groupIndexByKey[key] = groupIndex
        }
        guard !plannedGroups.isEmpty else { return outcome }

        var availabilityBySource: [TranslationLanguage: TranslationAvailability] = [:]
        var translatedByRequestID: [String: TranslationResult] = [:]
        var failedSources: Set<TranslationLanguage> = []
        for source in sourceOrder {
            guard !Task.isCancelled else { return outcome }
            let status = await engine.availability(from: source, to: target)
            availabilityBySource[source] = status
            guard status == .installed, let batch = requestsBySource[source], !batch.isEmpty else { continue }
            do {
                for result in try await engine.translateBatch(batch) { translatedByRequestID[result.id] = result }
            } catch TranslationEngineError.languagePackNotInstalled { availabilityBySource[source] = .supported }
            catch TranslationEngineError.unsupportedLanguagePair { availabilityBySource[source] = .unsupported }
            catch TranslationEngineError.cancelled, is CancellationError { return outcome }
            catch { MomentsLog.error(.app, logTag, error: error); failedSources.insert(source) }
        }
        guard !Task.isCancelled else { return outcome }

        let storeTime = clock()
        for group in plannedGroups {
            let sources = Self.orderedSourceLanguages(in: group.plan)
            if sources.contains(where: { availabilityBySource[$0] == .supported }) { outcome.missingPackCount += group.memberIDs.count; continue }
            if sources.contains(where: { availabilityBySource[$0] == .unsupported }) { outcome.skippedCount += group.memberIDs.count; continue }
            if sources.contains(where: { failedSources.contains($0) }) { outcome.failedCount += group.memberIDs.count; continue }

            var segmentTranslations: [String: String] = [:]
            var primarySource: TranslationLanguage?
            var tier = engine.engineTier
            var providerName = engine.providerDisplayName
            let expected = group.plan.translatableSegments
            var allPresent = !expected.isEmpty
            for segment in expected {
                guard let reqID = group.requestIDBySegmentID[segment.id], let res = translatedByRequestID[reqID] else { allPresent = false; break }
                segmentTranslations[segment.id] = res.translatedText
                if primarySource == nil { primarySource = res.sourceLanguage; tier = res.engineTier; providerName = res.providerDisplayName }
            }
            guard allPresent, let resolvedSource = primarySource else { outcome.failedCount += group.memberIDs.count; continue }
            let reassembled = group.plan.reassemble(translations: segmentTranslations)
            let result = TranslationResult(
                id: group.representative.id, translatedText: reassembled, sourceLanguage: resolvedSource,
                targetLanguage: target, engineTier: tier, providerDisplayName: providerName
            )
            cache.store(result: result, sourceText: group.representative.text, glossary: group.representative.glossary, now: storeTime)
            outcome.translatedCount += group.memberIDs.count
            for memberID in group.memberIDs { outcome.translationsByID[memberID] = reassembled }
        }
        return outcome
    }

    private func claimInFlightKey(_ key: String) -> Bool { stateLock.lock(); defer { stateLock.unlock() }; return inFlightLookupKeys.insert(key).inserted }
    private func removePendingTask(id: UUID) { stateLock.lock(); pendingPrewarmTasks.removeValue(forKey: id); stateLock.unlock() }

    private static func raceWithTimeout<T: Sendable>(_ timeout: Duration, operation: @escaping @Sendable () async -> T?) async -> T? {
        let race = TimeoutRaceState<T>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { race.start(continuation: $0, timeout: timeout, operation: operation) }
        } onCancel: { race.finish(with: nil) }
    }

    private static func orderedSourceLanguages(in plan: TranslationPlan) -> [TranslationLanguage] {
        var ordered: [TranslationLanguage] = []
        for segment in plan.translatableSegments where segment.sourceLanguage != nil && !ordered.contains(segment.sourceLanguage!) {
            ordered.append(segment.sourceLanguage!)
        }
        return ordered
    }
}

private final class TimeoutRaceState<Value: Sendable>: @unchecked Sendable {
    private struct Protected {
        var settled = false
        var continuation: CheckedContinuation<Value?, Never>?
        var workTask: Task<Void, Never>?
        var timerTask: Task<Void, Never>?
    }

    private let lock = OSAllocatedUnfairLock(initialState: Protected())

    func start(continuation: CheckedContinuation<Value?, Never>, timeout: Duration, operation: @escaping @Sendable () async -> Value?) {
        let immediate = lock.withLock { state -> Bool in
            if state.settled || Task.isCancelled { state.settled = true; return true }
            state.continuation = continuation
            return false
        }
        if immediate { continuation.resume(returning: nil); return }
        let work = Task.detached(priority: .userInitiated) { [weak self] () -> Void in self?.finish(with: await operation()) }
        let timer = Task.detached(priority: .userInitiated) { [weak self] () -> Void in try? await Task.sleep(for: timeout); self?.finish(with: nil) }
        if lock.withLock({ state -> Bool in
            if state.settled { return true }
            state.workTask = work
            state.timerTask = timer
            return false
        }) { work.cancel(); timer.cancel() }
    }

    func finish(with value: Value?) {
        let pending = lock.withLock { state -> (CheckedContinuation<Value?, Never>?, Task<Void, Never>?, Task<Void, Never>?) in
            guard !state.settled else { return (nil, nil, nil) }
            state.settled = true
            let result = (state.continuation, state.workTask, state.timerTask)
            state.continuation = nil; state.workTask = nil; state.timerTask = nil
            return result
        }
        pending.1?.cancel(); pending.2?.cancel(); pending.0?.resume(returning: value)
    }
}
