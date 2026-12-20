import Foundation
import MomentsCore
import Observation
import SwiftUI
import UIKit

/// Per-session off-main cache of `SHA256(sourceText) -> [translatedTexts]`
/// bridging `TranslationSearchFeeder.shared` and `TranslationCoordinator.cache`
/// without ever scanning SQLite on `@MainActor` (Product #18).
@MainActor
@Observable
final class PhoneChapterSearchTranslationCache {
    static let shared = PhoneChapterSearchTranslationCache()

    private(set) var termsBySourceHash: [String: [String]] = [:]
    private(set) var revision: Int = 0

    @ObservationIgnored private weak var attachedCache: TranslationCache?
    @ObservationIgnored private var observerToken: UUID?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var lastClearVersion: UInt64 = 0
    @ObservationIgnored private var lastVersionByHash: [String: UInt64] = [:]
    @ObservationIgnored private let snapshotLoader: @Sendable (TranslationCache) -> TranslationCache.TranslationSnapshot
    @ObservationIgnored private(set) var snapshotLoadCount: Int = 0

    init(
        snapshotLoader: @escaping @Sendable (TranslationCache) -> TranslationCache.TranslationSnapshot = {
            $0.translationSnapshotBySourceHash()
        }
    ) {
        self.snapshotLoader = snapshotLoader
    }

    deinit {
        loadTask?.cancel()
        if let cache = attachedCache, let token = observerToken {
            cache.removeChangeObserver(token)
        }
    }

    /// Loads the attached `TranslationCache` snapshot at most once off-main,
    /// keeps it current via `addChangeObserver`, and guarantees concurrent
    /// callers await the merged `@MainActor` snapshot before reading `mergedTerms()`.
    func loadOnceIfNeeded(coordinator: TranslationCoordinator?) async -> [String: [String]] {
        if let cache = coordinator?.cache {
            if attachedCache !== cache {
                detach()
                attachedCache = cache
                observerToken = cache.addChangeObserver { [weak self, weak cache] event in
                    guard let cache else { return }
                    if Thread.isMainThread {
                        MainActor.assumeIsolated { self?.applyEvent(event, from: cache) }
                    } else {
                        Task { @MainActor [weak self, weak cache] in
                            guard let self, let cache else { return }
                            self.applyEvent(event, from: cache)
                        }
                    }
                }
                snapshotLoadCount += 1
                let loader = snapshotLoader
                let task = Task { @MainActor [weak self, weak cache] in
                    let snapshot = await Task.detached(priority: .utility) {
                        cache.map(loader)
                    }.value
                    guard !Task.isCancelled, let self, let cache, let snapshot,
                          self.attachedCache === cache else { return }
                    self.applySnapshot(snapshot, from: cache)
                    self.loadTask = nil
                }
                loadTask = task
                await task.value
            } else if let inFlight = loadTask {
                await inFlight.value
            }
        }
        return mergedTerms()
    }

    func mergedTerms() -> [String: [String]] {
        var combined = TranslationSearchFeeder.shared.termsBySourceHash
        for (hash, texts) in termsBySourceHash {
            var list = combined[hash] ?? []
            for text in texts where !list.contains(text) { list.append(text) }
            combined[hash] = list
        }
        return combined
    }

    func resetForTests() {
        detach()
        snapshotLoadCount = 0
        revision = 0
    }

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
            if !accepted.isEmpty { mergeInMemory(accepted) }

        case .cleared(let version):
            guard version > lastClearVersion else { return }
            lastClearVersion = version
            loadTask?.cancel(); loadTask = nil
            var changed = false
            for (hash, hashVersion) in lastVersionByHash where hashVersion <= version {
                lastVersionByHash.removeValue(forKey: hash)
                if termsBySourceHash.removeValue(forKey: hash) != nil { changed = true }
            }
            if changed { revision &+= 1 }
        }
    }

    func applySnapshot(_ snapshot: TranslationCache.TranslationSnapshot, from cache: TranslationCache) {
        guard attachedCache === cache, snapshot.version > lastClearVersion else { return }
        var accepted: [String: [String]] = [:]
        for (hash, texts) in snapshot.translationsBySourceHash {
            guard snapshot.version > (lastVersionByHash[hash] ?? 0) else { continue }
            lastVersionByHash[hash] = snapshot.version
            accepted[hash] = texts
        }
        if !accepted.isEmpty { mergeInMemory(accepted) }
    }

    private func detach() {
        loadTask?.cancel(); loadTask = nil
        if let cache = attachedCache, let token = observerToken { cache.removeChangeObserver(token) }
        observerToken = nil; attachedCache = nil
        lastClearVersion = 0; lastVersionByHash.removeAll()
        termsBySourceHash.removeAll()
    }

    private func mergeInMemory(_ updates: [String: [String]]) {
        var changed = false
        for (hash, texts) in updates {
            let normalized: [String]? = texts.isEmpty ? nil : texts
            if termsBySourceHash[hash] != normalized { termsBySourceHash[hash] = normalized; changed = true }
        }
        if changed { revision &+= 1 }
    }
}

/// Single IT3-local lookup function matching PR #730's
/// `TranslationSearchFeeder.translatedTerms(for:in:)` signature so whichever
/// PR merges second resolves in one line with zero duplicated feeder helpers.
nonisolated func chapterSearchTranslatedTerms(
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

/// Debounced, off-main chapter search controller for `ChaptersPage` so typing
/// never runs heavy folding or document matching on `@MainActor`.
@MainActor
@Observable
final class ChaptersSearchController {
    static let debounceDelay: Duration = .milliseconds(250)

    private(set) var debouncedQuery: String = ""
    private(set) var matchingChapterIDs: Set<String>? = nil
    private(set) var resyncRevision: Int = 0

    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var matchTask: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0

    func updateQuery(_ raw: String, delay: Duration = ChaptersSearchController.debounceDelay) {
        debounceTask?.cancel(); debounceTask = nil
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            matchTask?.cancel(); matchTask = nil; generation &+= 1
            debouncedQuery = ""; matchingChapterIDs = nil
            return
        }
        guard debouncedQuery != trimmed else { return }
        debounceTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.debounceTask = nil
            self.debouncedQuery = trimmed
        }
    }

    /// Reconciles `searchText` after `.onDisappear { cancelAll() }` cancelled
    /// a pending debounce or in-flight match so returning to `ChaptersPage`
    /// never shows stale or unfiltered results.
    func resyncOnAppear(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            updateQuery("")
            return
        }
        if debouncedQuery != trimmed {
            debounceTask?.cancel(); debounceTask = nil
            debouncedQuery = trimmed
        } else if matchingChapterIDs == nil {
            resyncRevision &+= 1
        }
    }

    func evaluate(
        documents: [ChapterSearchDocument],
        query: String,
        calendar: Calendar,
        matcher: @escaping @Sendable ([ChapterSearchDocument], String, Calendar) -> Set<String> = ChaptersSearchController.defaultMatch
    ) async {
        matchTask?.cancel(); generation &+= 1
        let gen = generation
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { matchingChapterIDs = nil; return }
        let worker = Task.detached(priority: .userInitiated) { matcher(documents, trimmed, calendar) }
        let task = Task { @MainActor [weak self] in
            let ids = await worker.value
            guard let self, !Task.isCancelled, self.generation == gen else { return }
            self.matchingChapterIDs = ids
        }
        matchTask = task
        await task.value
    }

    nonisolated static func defaultMatch(
        documents: [ChapterSearchDocument],
        query: String,
        calendar: Calendar
    ) -> Set<String> {
        Set(documents.filter { $0.matches(query: query, calendar: calendar) }.map(\.chapterID))
    }

    func cancelAll() {
        debounceTask?.cancel(); debounceTask = nil
        matchTask?.cancel(); matchTask = nil
        generation &+= 1
    }
}

/// Projects one `TimelineTrip` (respecting blind-box `searchableMemories`) into
/// `Sendable` inputs and runs `ChapterSearchMatch.match` off `@MainActor`.
@MainActor
enum PhoneChapterSearchBuilder {
    static func matchAsync(
        chapter: TimelineTrip, query: String, actions: PhoneActions, people: PhonePeople?,
        placeNameByPhotoID: [String: String], translationCoordinator: TranslationCoordinator?,
        glossary: TranslationGlossary, calendar: Calendar,
        translationCache: PhoneChapterSearchTranslationCache = .shared
    ) async -> ChapterSearchMatchResult {
        guard let normalized = ChapterSearchMatch.Policy.normalizedQuery(query) else {
            return ChapterSearchMatchResult(query: "", hits: [])
        }
        let translatedTerms = await translationCache.loadOnceIfNeeded(coordinator: translationCoordinator)
        guard !Task.isCancelled else { return ChapterSearchMatchResult(query: normalized, hits: []) }
        let inputs = collectPhotoInputs(
            chapter: chapter, actions: actions, people: people,
            placeNameByPhotoID: placeNameByPhotoID,
            translationCoordinator: translationCoordinator, glossary: glossary,
            translatedTerms: translatedTerms
        )
        return await Task.detached(priority: .userInitiated) {
            ChapterSearchMatch.match(photos: inputs, query: normalized, calendar: calendar)
        }.value
    }

    /// Synchronous helper retained for direct unit tests with preloaded `translatedTerms`.
    static func match(
        chapter: TimelineTrip, query: String, actions: PhoneActions, people: PhonePeople?,
        placeNameByPhotoID: [String: String], translationCoordinator: TranslationCoordinator?,
        glossary: TranslationGlossary, calendar: Calendar,
        translatedTerms: [String: [String]] = [:]
    ) -> ChapterSearchMatchResult {
        let inputs = collectPhotoInputs(
            chapter: chapter, actions: actions, people: people,
            placeNameByPhotoID: placeNameByPhotoID,
            translationCoordinator: translationCoordinator, glossary: glossary,
            translatedTerms: translatedTerms
        )
        return ChapterSearchMatch.match(photos: inputs, query: query, calendar: calendar)
    }

    /// Pure in-memory lookup in `TranslationCoordinator.statesByLookupKey`.
    /// Never calls `coordinator.state(for:)` or `cachedTranslation(for:)` so
    /// `@MainActor` never hits SQLite on an L0 miss.
    static func inMemoryDisplayedTranslation(
        text: String,
        isOwn: Bool,
        glossary: TranslationGlossary,
        coordinator: TranslationCoordinator?
    ) -> String? {
        guard !isOwn, let coordinator, coordinator.isAutoTranslateEnabled else { return nil }
        // Ordinary text keys are content-based, so this lookup needs no item ID.
        let input = TranslationItemInput(id: "", text: text, author: .partner, glossary: glossary)
        let key = coordinator.lookupKey(for: input)
        if case .translated(let res) = coordinator.statesByLookupKey[key], !res.translatedText.isEmpty {
            return res.translatedText
        }
        return nil
    }

    private static func collectPhotoInputs(
        chapter: TimelineTrip, actions: PhoneActions, people: PhonePeople?,
        placeNameByPhotoID: [String: String], translationCoordinator: TranslationCoordinator?,
        glossary: TranslationGlossary, translatedTerms: [String: [String]]
    ) -> [ChapterSearchPhotoInput] {
        let peopleByID = Dictionary((people?.people ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func inMemoryDisplayed(_ text: String, isOwn: Bool) -> String? {
            inMemoryDisplayedTranslation(text: text, isOwn: isOwn, glossary: glossary, coordinator: translationCoordinator)
        }
        var inputs: [ChapterSearchPhotoInput] = []
        for day in chapter.days {
            for place in day.places {
                let sharedPlaces = [place.cityName, place.name].compactMap { $0 }.filter { !$0.isEmpty }
                for item in place.items {
                    var places = sharedPlaces
                    if let hint = item.placeHint, !hint.isEmpty, !places.contains(hint) { places.append(hint) }
                    var peopleNames: [String] = [], relationWords: [String] = []
                    for pid in people?.personIDs(forPhoto: item.id) ?? [] {
                        guard let entry = peopleByID[pid] else { continue }
                        peopleNames.append(entry.name)
                        if let rel = entry.relation {
                            peopleNames.append(contentsOf: rel.searchWords); relationWords.append(contentsOf: rel.wordBoundarySearchWords)
                        }
                    }
                    var memInputs: [ChapterSearchMemoryInput] = []
                    for m in item.searchableMemories {
                        let memID = m.memoryID.isEmpty ? nil : m.memoryID
                        memInputs.append(.init(id: m.id, memoryID: memID, text: m.text, displayedTranslation: inMemoryDisplayed(m.text, isOwn: m.isOwn), translatedTexts: chapterSearchTranslatedTerms(for: [m.text], in: translatedTerms), isOwn: m.isOwn))
                        for c in memID.map(actions.comments(for:)) ?? [] where !c.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            memInputs.append(.init(id: c.id, memoryID: memID, text: c.text, displayedTranslation: inMemoryDisplayed(c.text, isOwn: c.isOwn), translatedTexts: chapterSearchTranslatedTerms(for: [c.text], in: translatedTerms), isOwn: c.isOwn, isComment: true))
                        }
                    }
                    inputs.append(.init(id: item.id, date: item.date ?? day.date, placeName: placeNameByPhotoID[item.id] ?? item.placeHint ?? place.cityName, additionalPlaces: places, peopleNames: peopleNames, relationExactWords: relationWords, dayKey: item.dayKey ?? day.memoryKey, memories: memInputs))
                }
            }
        }
        return inputs
    }
}

/// Centralized trilingual copy for Product #18 (`MainWindow.xcstrings`).
enum ChapterReadSearchLocateCopy {
    static func locateHeadline(query: String, count: Int) -> String {
        count == 1 ? String(localized: "1 photo matching “\(query)”", table: "MainWindow")
                   : String(localized: "\(count) photos matching “\(query)”", table: "MainWindow")
    }
    static var showAllTitle: String { String(localized: "Show all", table: "MainWindow") }
}

/// Keyword locate bar + highlighted hit photo cards (Product #18, P-iOS-Top/04).
struct ChapterReadSearchLocateView: View {
    let result: ChapterSearchMatchResult, partnerName: String, isFilterActive: Bool
    let onClearFilter: () -> Void, onShowAll: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            locateBar
            if result.hits.isEmpty && isFilterActive {
                PaperEmptyState(symbol: "line.3.horizontal.decrease.circle", title: String(localized: "No matching photos"), message: String(localized: "Try changing your filters.")) {
                    PhoneActionButton("Clear filters", kind: .plain, size: .small, action: onClearFilter).accessibilityIdentifier("chapter.filter.clear")
                }
                .frame(maxWidth: .infinity).padding(.vertical, 32).accessibilityIdentifier("chapter.noMatches")
            } else {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(result.hits) { hit in
                        NavigationLink(value: PhoneRoute.photo(hit.photoID, memoryID: hit.snippet?.memoryID)) {
                            ChapterSearchHitRow(hit: hit, partnerName: partnerName, locale: locale)
                        }
                        .buttonStyle(.plain).accessibilityIdentifier("chapter.search.hit")
                    }
                }
            }
        }
        .padding(.horizontal, PhoneMetrics.screenInset)
    }

    private var locateBar: some View {
        let shape = RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)
        return HStack(alignment: .center, spacing: 8) {
            Text(verbatim: ChapterReadSearchLocateCopy.locateHeadline(query: result.query, count: result.count))
                .font(.footnote.weight(.medium).monospacedDigit()).foregroundStyle(Paper.ink)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("chapter.search.locateBar.title")
            Spacer(minLength: 8)
            Button(action: onShowAll) {
                Text(verbatim: ChapterReadSearchLocateCopy.showAllTitle)
                    .font(.footnote.weight(.semibold)).foregroundStyle(Paper.accent)
                    .padding(.vertical, 6).padding(.leading, 8).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityIdentifier("chapter.search.showAll")
        }
        .padding(.horizontal, 14).padding(.vertical, 6).frame(minHeight: PhoneMetrics.control)
        .background(Paper.accent.opacity(colorScheme == .dark ? 0.16 : 0.10), in: shape)
        .overlay(shape.strokeBorder(Paper.accent.opacity(0.22), lineWidth: 1))
        .accessibilityElement(children: .contain).accessibilityIdentifier("chapter.search.locateBar")
    }
}

private struct ChapterSearchHitRow: View {
    let hit: ChapterSearchPhotoHit, partnerName: String, locale: Locale
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let opacity: Double = colorScheme == .dark ? 0.24 : 0.16
        HStack(alignment: .center, spacing: 12) {
            RecentThumbnailView(photoID: hit.photoID, size: CGSize(width: 68, height: 68), cornerRadius: PhoneRadius.thumbnail)
            VStack(alignment: .leading, spacing: 4) {
                metaLine(opacity: opacity)
                if let snippet = hit.snippet {
                    Text(highlighted(snippet.segments, base: PaperType.comment, bold: PaperType.comment.weight(.semibold), opacity: opacity))
                        .font(PaperType.comment).foregroundStyle(Paper.ink).lineLimit(3).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("chapter.search.hit.snippet")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .phoneCard(padding: 12).contentShape(RoundedRectangle(cornerRadius: PhoneRadius.card, style: .continuous))
    }

    @ViewBuilder
    private func metaLine(opacity: Double) -> some View {
        let dateText = hit.date?.formatted(.dateTime.month().day().locale(locale))
        if let snippet = hit.snippet, !snippet.isOwn {
            Text(verbatim: [AuthorNames.label(isOwn: false, myName: "", partnerName: partnerName), dateText].compactMap { $0 }.joined(separator: " · "))
                .font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(Paper.partner).lineLimit(1)
        } else if let placeSegs = hit.matchedPlaceSegments {
            let prefix = dateText.map { "\($0) · " } ?? ""
            let segs = prefix.isEmpty ? placeSegs : [.init(text: prefix, isHighlighted: false)] + placeSegs
            Text(highlighted(segs, base: .caption.monospacedDigit(), bold: .caption.weight(.semibold).monospacedDigit(), opacity: opacity))
                .font(.caption.monospacedDigit()).foregroundStyle(Paper.muted).lineLimit(1)
        } else {
            let parts = [dateText, hit.placeName].compactMap { $0 }.filter { !$0.isEmpty }
            if !parts.isEmpty { Text(verbatim: parts.joined(separator: " · ")).font(.caption.monospacedDigit()).foregroundStyle(Paper.muted).lineLimit(1) }
        }
    }

    private func highlighted(_ segments: [ChapterSearchHighlightSegment], base: Font, bold: Font, opacity: Double) -> AttributedString {
        var out = AttributedString()
        for seg in segments {
            var run = AttributedString(seg.text)
            run.font = seg.isHighlighted ? bold : base
            if seg.isHighlighted { run.foregroundColor = Paper.ink; run.backgroundColor = Paper.accent.opacity(opacity) }
            out.append(run)
        }
        return out
    }
}

/// Ensures UIKit hides the system navigation bar when `ChapterReadPage` is
/// pushed directly from an active `.searchable` session on iOS 26 (including
/// title-only matches), without fighting interactive pop transitions.
struct ChapterReadSearchNavBarHider: UIViewControllerRepresentable {
    static func shouldHideNavigationBar(
        viewControllerCount: Int,
        isNavigationBarHidden: Bool,
        isTransitioning: Bool
    ) -> Bool {
        viewControllerCount > 1 && !isNavigationBarHidden && !isTransitioning
    }

    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ uiViewController: Controller, context: Context) { uiViewController.hideIfPushed() }

    final class Controller: UIViewController {
        override func loadView() {
            let container = UIView(frame: .zero)
            container.isUserInteractionEnabled = false
            container.isHidden = true
            view = container
        }

        override func didMove(toParent parent: UIViewController?) { super.didMove(toParent: parent); hideIfPushed() }
        override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); hideIfPushed() }
        override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); hideIfPushed() }

        func hideIfPushed() {
            guard let nav = navigationController,
                  ChapterReadSearchNavBarHider.shouldHideNavigationBar(
                      viewControllerCount: nav.viewControllers.count,
                      isNavigationBarHidden: nav.isNavigationBarHidden,
                      isTransitioning: nav.transitionCoordinator != nil
                  ) else { return }
            nav.setNavigationBarHidden(true, animated: false)
        }
    }
}
