import Foundation
import MomentsCore
import Observation
import os

/// Feeds local `TranslationCache` entries incrementally into `LibrarySearchIndex`
/// and iPhone search (`ChapterSearchDocument`, `MomentsGridProjection`) so
/// cross-language search (Chinese <-> German) works without writing to
/// SwiftData, changing the schema, or entering backups. Mirrors `VisualSceneTagger`.
@MainActor
@Observable
final class TranslationSearchFeeder {
    static let shared = TranslationSearchFeeder()

    private(set) var termsBySourceHash: [String: [String]] = [:]
    /// Bumped whenever `termsBySourceHash` changes so SwiftUI search views
    /// (`ChaptersPage`, `MomentsPage`) refresh automatically.
    private(set) var revision: Int = 0

    @ObservationIgnored private weak var attachedCache: TranslationCache?
    @ObservationIgnored private var lastClearVersion: UInt64 = 0
    @ObservationIgnored private var lastVersionByHash: [String: UInt64] = [:]
    @ObservationIgnored private let teardown = FeederTeardownBox()

    /// Resolves cached translated strings for `sourceTexts` (checking both raw
    /// and trimmed SHA-256 keys, matching `LibrarySearchIndex`).
    nonisolated static func translatedTerms(
        for sourceTexts: [String],
        in termsBySourceHash: [String: [String]]
    ) -> [String] {
        guard !termsBySourceHash.isEmpty, !sourceTexts.isEmpty else { return [] }
        var seen = Set<String>()
        var results: [String] = []
        for text in sourceTexts where !text.isEmpty {
            for candidate in termsBySourceHash[TranslationCacheKey.hashText(text)] ?? []
                where seen.insert(candidate).inserted {
                results.append(candidate)
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed != text {
                for candidate in termsBySourceHash[TranslationCacheKey.hashText(trimmed)] ?? []
                    where seen.insert(candidate).inserted {
                    results.append(candidate)
                }
            }
        }
        return results
    }

    deinit {
        teardown.cleanup()
    }

    /// Unified test-host guard (matching `TranslationSettings.underUITests` +
    /// `UnitTestHostDelegate.isUnitTestHost`, covering `-MomentsUITesting`,
    /// `-MomentsUITestStoreDirectory`, and `-MomentsPhoneScenario`).
    static var skipsSharedCacheInTests: Bool {
        #if DEBUG
        return UnitTestHostDelegate.isUnitTestHost || TranslationSettings.underUITests
        #else
        return false
        #endif
    }

    var isObserving: Bool {
        teardown.hasObserver
    }

    /// Starts observing `cache` (lazily resolving `TranslationCache.shared`
    /// only after the test-host guard passes) and loads existing cached
    /// translations off the main thread.
    func start(cache: TranslationCache? = nil) {
        if let cache {
            if Self.skipsSharedCacheInTests && TranslationCache.isSharedInitialized && cache === TranslationCache.shared {
                return
            }
            if attachedCache === cache, teardown.hasObserver { return }
            attach(cache: cache, loadSynchronously: false)
            return
        }
        guard !Self.skipsSharedCacheInTests else { return }
        let shared = TranslationCache.shared
        if attachedCache === shared, teardown.hasObserver { return }
        attach(cache: shared, loadSynchronously: false)
    }

    func attach(cache: TranslationCache, loadSynchronously: Bool = false) {
        detach(clearIndex: !termsBySourceHash.isEmpty)
        attachedCache = cache

        let token = cache.addChangeObserver { [weak self, weak cache] event in
            guard let cache else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.applyEvent(event, from: cache)
                }
            } else {
                Task { @MainActor [weak self, weak cache] in
                    guard let self, let cache else { return }
                    self.applyEvent(event, from: cache)
                }
            }
        }
        teardown.setObserver(token, on: cache)

        if loadSynchronously {
            applySnapshot(cache.translationSnapshotBySourceHash(), from: cache)
        } else {
            let loadTask = Task { @MainActor [weak self, weak cache] in
                let snapshot = await Task.detached(priority: .utility) {
                    cache?.translationSnapshotBySourceHash()
                }.value
                guard !Task.isCancelled, let self, let cache, let snapshot else { return }
                self.teardown.clearLoadTask()
                self.applySnapshot(snapshot, from: cache)
            }
            teardown.setLoadTask(loadTask)
        }
    }

    func detach(clearIndex: Bool = false) {
        teardown.cleanup()
        attachedCache = nil
        lastClearVersion = 0
        lastVersionByHash.removeAll()
        let hadTerms = !termsBySourceHash.isEmpty
        termsBySourceHash.removeAll()
        if hadTerms { revision &+= 1 }
        if clearIndex && hadTerms { LibrarySearchIndex.clearTranslationTerms() }
    }

    /// Applies a single versioned `TranslationCache.ChangeEvent` uniformly for
    /// both synchronous and asynchronous observer deliveries.
    func applyEvent(_ event: TranslationCache.ChangeEvent, from cache: TranslationCache) {
        guard attachedCache === cache else { return }
        switch event {
        case .updated(let updates, let version):
            guard version > lastClearVersion else { return }
            var accepted: [String: [String]] = [:]
            for (hash, texts) in updates {
                guard version > (lastVersionByHash[hash] ?? 0) else { continue }
                lastVersionByHash[hash] = version
                accepted[hash] = texts
            }
            if !accepted.isEmpty { apply(accepted) }

        case .cleared(let version):
            guard version > lastClearVersion else { return }
            lastClearVersion = version
            teardown.cancelLoadTask()

            var clearedHashes: [String: [String]] = [:]
            for (hash, hashVersion) in lastVersionByHash where hashVersion <= version {
                lastVersionByHash.removeValue(forKey: hash)
                if termsBySourceHash.removeValue(forKey: hash) != nil {
                    clearedHashes[hash] = []
                }
            }
            if !clearedHashes.isEmpty { revision &+= 1 }
            if termsBySourceHash.isEmpty {
                if !clearedHashes.isEmpty {
                    LibrarySearchIndex.clearTranslationTerms()
                }
            } else if !clearedHashes.isEmpty {
                LibrarySearchIndex.applyTranslationTerms(clearedHashes)
            }
        }
    }

    /// Applies a versioned full snapshot without overwriting any newer per-hash
    /// mutation or resurrecting data cleared at or after `snapshot.version`.
    func applySnapshot(_ snapshot: TranslationCache.TranslationSnapshot, from cache: TranslationCache) {
        guard attachedCache === cache, snapshot.version > lastClearVersion else { return }
        var accepted: [String: [String]] = [:]
        for (hash, texts) in snapshot.translationsBySourceHash {
            guard snapshot.version > (lastVersionByHash[hash] ?? 0) else { continue }
            lastVersionByHash[hash] = snapshot.version
            accepted[hash] = texts
        }
        if !accepted.isEmpty { apply(accepted) }
    }

    private func apply(_ updates: [String: [String]]) {
        var changed: [String: [String]] = [:]
        for (hash, texts) in updates {
            let normalized: [String]? = texts.isEmpty ? nil : texts
            if termsBySourceHash[hash] != normalized {
                termsBySourceHash[hash] = normalized
                changed[hash] = texts
            }
        }
        if !changed.isEmpty {
            revision &+= 1
            LibrarySearchIndex.applyTranslationTerms(changed)
        }
    }

    #if DEBUG
    func resetForTests() { detach(clearIndex: true) }
    #endif
}

/// Thread-safe teardown holder so `TranslationSearchFeeder.deinit` can cancel
/// in-flight snapshot tasks and unregister its `TranslationCache` observer from
/// any isolation context without retaining `cache`.
private final class FeederTeardownBox: @unchecked Sendable {
    private struct State {
        weak var cache: TranslationCache?
        var observerToken: UUID?
        var loadTask: Task<Void, Never>?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    var hasObserver: Bool {
        lock.withLock { $0.observerToken != nil && $0.cache != nil }
    }

    func setObserver(_ token: UUID, on cache: TranslationCache) {
        lock.withLock { state in
            state.cache = cache
            state.observerToken = token
        }
    }

    func setLoadTask(_ task: Task<Void, Never>) {
        lock.withLock { $0.loadTask = task }
    }

    func clearLoadTask() {
        lock.withLock { $0.loadTask = nil }
    }

    func cancelLoadTask() {
        let task = lock.withLock { state -> Task<Void, Never>? in
            let current = state.loadTask
            state.loadTask = nil
            return current
        }
        task?.cancel()
    }

    func cleanup() {
        let pending = lock.withLock { state -> (TranslationCache?, UUID?, Task<Void, Never>?) in
            let result = (state.cache, state.observerToken, state.loadTask)
            state.cache = nil
            state.observerToken = nil
            state.loadTask = nil
            return result
        }
        pending.2?.cancel()
        if let cache = pending.0, let token = pending.1 {
            cache.removeChangeObserver(token)
        }
    }
}
