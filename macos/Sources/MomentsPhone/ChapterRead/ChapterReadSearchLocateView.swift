import Foundation
import MomentsCore
import SwiftUI
import UIKit

/// Bridges cached translations (`TranslationCoordinator.cache` + `TranslationSearchFeeder.shared`)
/// into iPhone chapter search (Product #18) so original and translated text both match.
@MainActor
enum PhoneChapterSearchTranslation {
    static func termsBySourceHash(coordinator: TranslationCoordinator?) -> [String: [String]] {
        var map = TranslationSearchFeeder.shared.termsBySourceHash
        guard let snapshot = coordinator?.cache.allTranslationsBySourceHash() else { return map }
        for (hash, texts) in snapshot {
            var merged = map[hash] ?? []
            for text in texts where !merged.contains(text) { merged.append(text) }
            map[hash] = merged
        }
        return map
    }

    static func translations(for rawText: String, in map: [String: [String]]) -> [String] {
        guard !map.isEmpty else { return [] }
        var result = map[TranslationCacheKey.hashText(rawText)] ?? []
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed != rawText, let hits = map[TranslationCacheKey.hashText(trimmed)] {
            for hit in hits where !result.contains(hit) { result.append(hit) }
        }
        return result
    }
}

/// Projects one `TimelineTrip` (respecting blind-box `searchableMemories`) and
/// resolves whether keyword locate mode is active for `ChapterReadPage`.
@MainActor
enum PhoneChapterSearchBuilder {
    static func resolve(
        chapter: TimelineTrip, query: String?, matchingIDs: Set<String>?,
        actions: PhoneActions, people: PhonePeople?, placeNameByPhotoID: [String: String],
        translationCoordinator: TranslationCoordinator?, glossary: TranslationGlossary, calendar: Calendar
    ) -> ChapterSearchMatchResult? {
        guard let query = ChapterSearchMatch.Policy.normalizedQuery(query) else { return nil }
        let raw = match(
            chapter: chapter, query: query, actions: actions, people: people,
            placeNameByPhotoID: placeNameByPhotoID, translationCoordinator: translationCoordinator,
            glossary: glossary, calendar: calendar
        )
        guard ChapterSearchMatch.Policy.shouldShowLocateMode(query: query, hitCount: raw.count) else { return nil }
        return matchingIDs.map { raw.filtering(by: $0) } ?? raw
    }

    static func match(
        chapter: TimelineTrip, query: String, actions: PhoneActions, people: PhonePeople?,
        placeNameByPhotoID: [String: String], translationCoordinator: TranslationCoordinator?,
        glossary: TranslationGlossary, calendar: Calendar
    ) -> ChapterSearchMatchResult {
        let translatedTerms = PhoneChapterSearchTranslation.termsBySourceHash(coordinator: translationCoordinator)
        let peopleByID = Dictionary((people?.people ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func displayed(_ id: String, _ text: String, isOwn: Bool) -> String? {
            guard !isOwn, let coordinator = translationCoordinator, coordinator.isAutoTranslateEnabled else { return nil }
            let cached = coordinator.cachedTranslation(for: .init(id: id, text: text, author: .partner, glossary: glossary))
            return cached.flatMap { $0.translatedText.isEmpty ? nil : $0.translatedText }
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
                        memInputs.append(.init(id: m.id, memoryID: memID, text: m.text, displayedTranslation: displayed(memID ?? m.id, m.text, isOwn: m.isOwn), translatedTexts: PhoneChapterSearchTranslation.translations(for: m.text, in: translatedTerms), isOwn: m.isOwn))
                        for c in memID.map(actions.comments(for:)) ?? [] where !c.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            memInputs.append(.init(id: c.id, memoryID: memID, text: c.text, displayedTranslation: displayed(c.id, c.text, isOwn: c.isOwn), translatedTexts: PhoneChapterSearchTranslation.translations(for: c.text, in: translatedTerms), isOwn: c.isOwn, isComment: true))
                        }
                    }
                    inputs.append(.init(id: item.id, date: item.date ?? day.date, placeName: placeNameByPhotoID[item.id] ?? item.placeHint ?? place.cityName, additionalPlaces: places, peopleNames: peopleNames, relationExactWords: relationWords, dayKey: item.dayKey ?? day.memoryKey, memories: memInputs))
                }
            }
        }
        return ChapterSearchMatch.match(photos: inputs, query: query, calendar: calendar)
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
/// pushed directly from an active `.searchable` session on iOS 26.
struct ChapterReadSearchNavBarHider: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ uiViewController: Controller, context: Context) { uiViewController.hideIfPushed() }
    final class Controller: UIViewController {
        override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); hideIfPushed() }
        override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); hideIfPushed() }
        func hideIfPushed() {
            guard let nav = navigationController, nav.viewControllers.count > 1, !nav.isNavigationBarHidden else { return }
            nav.setNavigationBarHidden(true, animated: false)
        }
    }
}
