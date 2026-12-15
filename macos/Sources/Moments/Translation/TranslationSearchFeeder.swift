import Foundation
import MomentsCore

/// Feeds local `TranslationCache` entries incrementally into `LibrarySearchIndex`
/// so cross-language search (Chinese <-> German) works without writing to
/// SwiftData, changing the schema, or entering backups. Mirrors `VisualSceneTagger`.
@MainActor
final class TranslationSearchFeeder {
    static let shared = TranslationSearchFeeder()

    private(set) var termsBySourceHash: [String: [String]] = [:]

    private weak var attachedCache: TranslationCache?
    private var observerToken: UUID?
    private var loadTask: Task<Void, Never>?
    private var mutatedDuringLoad: Set<String> = []

    /// Starts observing `cache` and loads existing cached translations off the
    /// main thread; skips the live shared cache under unit/UI test hosts.
    func start(cache: TranslationCache = .shared) {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if cache === TranslationCache.shared
            && (UnitTestHostDelegate.isUnitTestHost
                || arguments.contains("-MomentsUITesting")
                || arguments.contains("-MomentsUITestStoreDirectory"))
        { return }
        #endif
        if attachedCache === cache, observerToken != nil { return }
        attach(cache: cache, loadSynchronously: false)
    }

    func attach(cache: TranslationCache, loadSynchronously: Bool = false) {
        detach(clearIndex: !termsBySourceHash.isEmpty)
        attachedCache = cache
        observerToken = cache.addChangeObserver { [weak self] event in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handle(event, from: cache) }
            } else {
                Task { @MainActor [weak self] in self?.handle(event, from: cache) }
            }
        }

        if loadSynchronously {
            apply(cache.allTranslationsBySourceHash())
        } else {
            mutatedDuringLoad.removeAll()
            loadTask = Task { @MainActor [weak self, weak cache] in
                let snapshot = await Task.detached(priority: .utility) { cache?.allTranslationsBySourceHash() ?? [:] }.value
                guard !Task.isCancelled, let self, let cache, self.attachedCache === cache else { return }
                let mutated = self.mutatedDuringLoad
                self.mutatedDuringLoad.removeAll()
                self.loadTask = nil
                var merged = snapshot
                for hash in mutated { merged.removeValue(forKey: hash) }
                if !merged.isEmpty { self.apply(merged) }
            }
        }
    }

    func detach(clearIndex: Bool = false) {
        loadTask?.cancel(); loadTask = nil
        mutatedDuringLoad.removeAll()
        if let token = observerToken, let cache = attachedCache { cache.removeChangeObserver(token) }
        observerToken = nil; attachedCache = nil
        let hadTerms = !termsBySourceHash.isEmpty
        termsBySourceHash.removeAll()
        if clearIndex && hadTerms { LibrarySearchIndex.clearTranslationTerms() }
    }

    private func handle(_ event: TranslationCache.ChangeEvent, from cache: TranslationCache) {
        guard attachedCache === cache else { return }
        switch event {
        case .updated(let sourceHash, let translatedTexts):
            if loadTask != nil { mutatedDuringLoad.insert(sourceHash) }
            apply([sourceHash: translatedTexts])
        case .cleared:
            loadTask?.cancel(); loadTask = nil
            mutatedDuringLoad.removeAll()
            if !termsBySourceHash.isEmpty {
                termsBySourceHash.removeAll()
                LibrarySearchIndex.clearTranslationTerms()
            }
        }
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
        if !changed.isEmpty { LibrarySearchIndex.applyTranslationTerms(changed) }
    }

    #if DEBUG
    func resetForTests() { detach(clearIndex: true) }
    #endif
}
