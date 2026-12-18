import Foundation
import MomentsCore
import SwiftUI

/// Top-level segment on iPhone Chapters: the chapter shelf or permanent Recap (P-Recap R4).
enum PhoneChaptersMode: String, CaseIterable, Identifiable, Sendable {
    case shelf, recap
    var id: String { rawValue }
    var label: String {
        self == .shelf ? String(localized: "Shelf", table: "Review") : String(localized: "Recap", table: "Review")
    }
}

/// Compact native segmented switch (`Shelf | Recap`) for iPhone Chapters.
struct PhoneChaptersModePicker: View {
    @Binding var selection: PhoneChaptersMode
    var body: some View {
        Picker(String(localized: "Chapters view", table: "Review"), selection: $selection) {
            ForEach(PhoneChaptersMode.allCases) { mode in Text(mode.label).tag(mode) }
        }
        .pickerStyle(.segmented).labelsHidden()
        .accessibilityLabel(String(localized: "Chapters view", table: "Review"))
        .accessibilityIdentifier("chapters.modePicker")
    }
}

/// Top header row placing `Shelf | Recap` cleanly above Chapters content.
struct PhoneChaptersModeRow: View {
    @Binding var selection: PhoneChaptersMode
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack {
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
            PhoneChaptersModePicker(selection: $selection)
                .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : 168)
        }
        .padding(.horizontal, PhoneMetrics.screenInset)
    }
}

/// Bridges `MomentsCore.YearRecapHintPolicy` with `LibraryDecisions` so the
/// Dec–Jan shelf hint window, surface rule, and warm copy live in one place.
enum PhoneYearRecapHintStore {
    static let testDateArgument = "-MomentsUITestRecapHintDate"

    static func dismissedYears(from store: any DecisionStore = LibraryDecisions.shared) -> Set<Int> {
        Set((store.stringArray(forKey: YearRecapHintPolicy.dismissalDecisionKey) ?? []).compactMap(Int.init))
    }

    @discardableResult
    static func dismiss(year: Int, in store: any DecisionStore = LibraryDecisions.shared) -> Set<Int> {
        let updated = YearRecapHintPolicy.recordDismissal(year: year, into: dismissedYears(from: store))
        store.set(updated.sorted().map(String.init), forKey: YearRecapHintPolicy.dismissalDecisionKey)
        return updated
    }

    static func referenceDate(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Date {
        #if DEBUG
        if let i = arguments.firstIndex(of: testDateArgument), i + 1 < arguments.count,
           let parsed = parseDay(arguments[i + 1], calendar: calendar) { return parsed }
        #endif
        return Date()
    }

    static func activeHint(
        availableYears: Set<Int>, surface: YearRecapHintSurface = .chaptersShelf, date: Date? = nil,
        calendar: Calendar = .autoupdatingCurrent, policy: YearRecapHintPolicy = .default,
        dismissedYears: Set<Int>? = nil, store: any DecisionStore = LibraryDecisions.shared
    ) -> YearRecapShelfHint? {
        policy.hint(
            for: surface, on: date ?? referenceDate(calendar: calendar),
            availableYears: availableYears, dismissedYears: dismissedYears ?? self.dismissedYears(from: store),
            calendar: calendar
        )
    }

    @MainActor
    static func availableYears(in shelf: ChapterShelf, calendar: Calendar = .autoupdatingCurrent) -> [Int] {
        var inputs: [RecapMomentInput] = []
        for card in shelf.cards {
            if let chapter = shelf.chapter(id: card.id), !chapter.days.isEmpty {
                inputs.append(contentsOf: chapter.days.map {
                    RecapMomentInput(id: $0.id, captureDate: $0.date, localDayKey: $0.places.first?.items.first?.dayKey)
                })
            } else if let date = card.startDate ?? card.endDate {
                inputs.append(RecapMomentInput(id: card.id, captureDate: date))
            }
        }
        return YearRecapBuilder.availableYears(from: inputs, calendar: calendar)
    }

    static func localized(
        _ key: String, table: String = YearRecapHintPolicy.default.stringTable,
        year: Int? = nil, bundle: Bundle = .main
    ) -> String {
        let template = bundle.localizedString(forKey: key, value: nil, table: table)
        return year.map { String(format: template, Int64($0)) } ?? template
    }

    private static func parseDay(_ raw: String, calendar: Calendar) -> Date? {
        let p = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "-")
        guard p.count == 3, let y = Int(p[0]), let m = Int(p[1]), let d = Int(p[2]) else { return nil }
        var g = Calendar(identifier: .gregorian); g.timeZone = calendar.timeZone
        guard let date = g.date(from: DateComponents(year: y, month: m, day: d, hour: 12)) else { return nil }
        let c = g.dateComponents([.year, .month, .day], from: date)
        return (c.year == y && c.month == m && c.day == d) ? date : nil
    }
}

/// Quiet collapsible warm-paper hint strip shown at the top of Chapters › Shelf in Dec–Jan only.
struct PhoneYearRecapHintBar: View {
    let hint: YearRecapShelfHint
    let onOpen: (Int) -> Void
    let onDismiss: (Int) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let policy = hint.policy, night = colorScheme == .dark
        let dismissLabel = PhoneYearRecapHintStore.localized(policy.dismissActionKey, table: policy.stringTable)
        let shape = RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)
        HStack(spacing: 8) {
            Image(systemName: "sparkles").font(.subheadline).foregroundStyle(Paper.accent).accessibilityHidden(true)
            Text(PhoneYearRecapHintStore.localized(policy.shelfHintKey, table: policy.stringTable, year: hint.year))
                .font(.footnote).foregroundStyle(Paper.ink).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            Button { onOpen(hint.year) } label: {
                HStack(spacing: 2) {
                    Text(PhoneYearRecapHintStore.localized(policy.openRecapActionKey, table: policy.stringTable)).lineLimit(1)
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).accessibilityHidden(true)
                }
                .font(.footnote.weight(.semibold)).foregroundStyle(Paper.accent).fixedSize()
            }
            .buttonStyle(.plain).accessibilityIdentifier("chapters.recapHint.open")
            Button { onDismiss(hint.year) } label: {
                Image(systemName: "xmark").font(.caption.weight(.semibold)).foregroundStyle(Paper.muted)
                    .frame(width: 28, height: 28).contentShape(Circle())
            }
            .buttonStyle(.plain).accessibilityLabel(dismissLabel).accessibilityIdentifier("chapters.recapHint.dismiss")
        }
        .padding(.horizontal, 14).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
        .background(Paper.raised, in: shape)
        .overlay(shape.strokeBorder(Paper.ink.opacity(night ? 0.06 : 0), lineWidth: 0.5))
        .shadow(color: Paper.shadow.opacity(night ? 0.28 : 0.06), radius: night ? 8 : 6, y: night ? 4 : 3)
        .accessibilityElement(children: .contain).accessibilityIdentifier("chapters.recapHint")
    }
}

extension SmartCollectionKind {
    var symbol: String {
        switch self { case .bothOfUsInFrame: "person.2"; case .bothFavorited: "heart"; case .fullOfStories: "text.bubble" }
    }
    var tint: Color {
        switch self { case .bothOfUsInFrame: Paper.accent; case .bothFavorited: Paper.partner; case .fullOfStories: Paper.positive }
    }
}

struct PhoneRecapBuildInput: Sendable {
    let moments: [RecapMomentInput]; let couple: RecapCouplePeople
    let calendar: Calendar; let policy: SmartCollectionsPolicy
    init(moments: [RecapMomentInput], couple: RecapCouplePeople = RecapCouplePeople(),
         calendar: Calendar = .autoupdatingCurrent, policy: SmartCollectionsPolicy = .default) {
        self.moments = moments; self.couple = couple; self.calendar = calendar; self.policy = policy
    }
}

struct PhoneRecapSnapshot: Equatable, Sendable {
    let availableYears: [Int]; let selectedYear: Int?; let recap: YearRecap?
    let collections: [SmartCollectionResult]; let momentByID: [String: RecapMomentInput]
    static let empty = PhoneRecapSnapshot(availableYears: [], selectedYear: nil, recap: nil, collections: [], momentByID: [:])
}

/// Collects shelf signals and builds year recap + three automatic collections
/// off `@MainActor`, reusing `MomentsCore.YearRecapBuilder` and `SmartCollectionsBuilder`.
enum PhoneRecapBuilder {
    #if DEBUG
    static let syntheticSamplesArgument = "-MomentsPhoneUITestRecapSamples"
    #endif

    @MainActor
    static func collectInput(
        shelf: ChapterShelf, actions: PhoneActions, people: PhonePeople?,
        partnerFavoritePhotoIDs: Set<String>? = nil, calendar: Calendar = .autoupdatingCurrent,
        policy: SmartCollectionsPolicy = .default
    ) -> PhoneRecapBuildInput {
        let entries = people?.people ?? [], facesByPhoto = people?.personIDsByPhoto ?? [:]
        var couple = RecapCouplePeople(
            mePersonID: entries.first(where: { $0.relation?.role == .me })?.id,
            partnerPersonID: entries.first(where: { $0.relation?.role == .partner })?.id
        )
        let ownFavs = actions.favoritePhotoIDs()
        let resolvedPartnerFavs = partnerFavoritePhotoIDs ?? actions.partnerFavoritePhotoIDs()
        let commentsByMemory = actions.commentsByMemoryID()
        let offline = OfflinePlaces.shipped
        var countryCache: [Int: String?] = [:], seen = Set<String>(), moments: [RecapMomentInput] = []

        for card in shelf.cards {
            let covers = Set(card.coverPhotoIDs)
            guard let chapter = shelf.chapter(id: card.id) else { continue }
            for day in chapter.days {
                for place in day.places {
                    let placeCity = cleaned(place.cityName) ?? cleaned(place.name)
                    for item in place.items where seen.insert(item.id).inserted {
                        let folded = shelf.foldedPhotoIDs(for: item.id)
                        let isOwnFav = shelf.isMergedFavorite(photoID: item.id) || folded.contains(where: ownFavs.contains)
                        let isPartnerFav = folded.contains(where: resolvedPartnerFavs.contains)
                        var hasOwn = false, hasPartner = false, ownR = 0, partnerR = 0, snippet: String?
                        for mem in item.memories {
                            let trimmed = mem.text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty { if mem.isOwn { hasOwn = true } else { hasPartner = true }; if snippet == nil { snippet = trimmed } }
                            for reply in commentsByMemory[mem.memoryID] ?? [] { if reply.isOwn { ownR += 1 } else { partnerR += 1 } }
                        }
                        var country: String?
                        if let lat = item.latitude, let lon = item.longitude, lat.isFinite, lon.isFinite, let offline {
                            let key = (Int((lat * 100).rounded()) &* 100_003) ^ Int((lon * 100).rounded())
                            country = countryCache[key] ?? {
                                let resolved = offline.place(at: GeoPoint(latitude: lat, longitude: lon))?.countryCode
                                countryCache[key] = resolved; return resolved
                            }()
                        }
                        moments.append(RecapMomentInput(
                            id: item.id, captureDate: item.date, localDayKey: item.dayKey,
                            isVideo: item.kindRaw == MediaKind.video.rawValue,
                            isOwnFavorite: isOwnFav, isPartnerFavorite: isPartnerFav,
                            hasOwnMemory: hasOwn, hasPartnerMemory: hasPartner,
                            ownReplyCount: ownR, partnerReplyCount: partnerR, featuredMemoryText: snippet,
                            countryKey: country, cityName: placeCity ?? cleaned(item.placeHint), chapterID: card.id,
                            personIDs: facesByPhoto[item.id] ?? [], isChapterCover: covers.contains(item.id),
                            isPortrait: (shelf.aspectRatio(for: item.id) ?? 1.33) < 1.0
                        ))
                    }
                }
            }
        }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains(syntheticSamplesArgument) {
            let me = couple.mePersonID ?? "ui-recap-me", partner = couple.partnerPersonID ?? "ui-recap-partner"
            couple = RecapCouplePeople(mePersonID: me, partnerPersonID: partner)
            for i in moments.indices {
                if i < 4 { moments[i].personIDs.formUnion([me, partner]) }
                if i < 3 { moments[i].isOwnFavorite = true; moments[i].isPartnerFavorite = true }
                if i < 2 {
                    moments[i].hasOwnMemory = true; moments[i].hasPartnerMemory = true
                    moments[i].ownReplyCount = max(1, moments[i].ownReplyCount); moments[i].partnerReplyCount = max(1, moments[i].partnerReplyCount)
                }
            }
        }
        #endif
        return PhoneRecapBuildInput(moments: moments, couple: couple, calendar: calendar, policy: policy)
    }

    static func taskKey(shelfRev: Int, decisionRev: Int, favRev: Int, commentsRev: Int, peopleRev: Int, year: Int?) -> Int {
        var h = Hasher()
        h.combine(shelfRev); h.combine(decisionRev); h.combine(favRev); h.combine(commentsRev); h.combine(peopleRev); h.combine(year)
        return h.finalize()
    }

    static func buildAsync(input: PhoneRecapBuildInput, requestedYear: Int?) async -> PhoneRecapSnapshot {
        await Task.detached(priority: .userInitiated) { build(input: input, requestedYear: requestedYear) }.value
    }

    nonisolated static func build(input: PhoneRecapBuildInput, requestedYear: Int?) -> PhoneRecapSnapshot {
        let years = YearRecapBuilder.availableYears(from: input.moments, calendar: input.calendar)
        let targetYear = requestedYear.flatMap { years.contains($0) ? $0 : nil } ?? years.first
        let recap = targetYear.flatMap { YearRecapBuilder.build(year: $0, from: input.moments, couple: input.couple, calendar: input.calendar) }
        let collections = SmartCollectionsBuilder.buildAll(from: input.moments, couple: input.couple, year: nil, calendar: input.calendar, policy: input.policy)
        let byID = Dictionary(input.moments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return PhoneRecapSnapshot(availableYears: years, selectedYear: targetYear, recap: recap, collections: collections, momentByID: byID)
    }

    static func momentCountText(_ count: Int, locale: Locale = .current) -> String {
        String(localized: LocalizedStringResource("\(count) moments", table: "Review", locale: locale))
    }

    static func monthLabel(_ month: Int, locale: Locale = .current) -> String {
        var cal = Calendar(identifier: .gregorian); cal.locale = locale
        return (1...cal.shortMonthSymbols.count).contains(month) ? cal.shortMonthSymbols[month - 1] : "\(month)"
    }

    static func summarySentence(_ summary: YearRecapSummary, locale: Locale = .current) -> String {
        let moments = summary.photoCount + summary.videoCount, memories = summary.memoryCount, cities = summary.cityCount
        if let first = summary.firstHighlightCity, let last = summary.lastHighlightCity, first != last, cities > 0 {
            return memories > 0
                ? String(localized: LocalizedStringResource("From \(first) to \(last), \(moments) moments and \(memories) memories across \(cities) cities.", table: "Review", locale: locale))
                : String(localized: LocalizedStringResource("From \(first) to \(last), \(moments) moments across \(cities) cities.", table: "Review", locale: locale))
        }
        if cities > 0 {
            return memories > 0
                ? String(localized: LocalizedStringResource("\(moments) moments and \(memories) memories across \(cities) cities this year.", table: "Review", locale: locale))
                : String(localized: LocalizedStringResource("\(moments) moments across \(cities) cities this year.", table: "Review", locale: locale))
        }
        return memories > 0
            ? String(localized: LocalizedStringResource("\(moments) moments and \(memories) memories this year.", table: "Review", locale: locale))
            : String(localized: LocalizedStringResource("\(moments) moments this year.", table: "Review", locale: locale))
    }

    private static func cleaned(_ raw: String?) -> String? {
        guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }
}

/// Flicker-free thumbnail loader for recap prints and smart-collection tiles.
struct PhoneRecapThumbnail: View {
    let photoID: String
    let targetSize: CGSize
    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(ChapterShelf.self) private var shelf: ChapterShelf?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var slot = ThumbnailSlot<ThumbnailImage>()

    var body: some View {
        let picture = slot.shown(
            for: photoID,
            exact: thumbnails.cachedImage(for: photoID, size: targetSize, scale: displayScale),
            best: thumbnails.bestCachedImage(for: photoID)
        )
        let loadKey = "\(photoID)|\(thumbnails.edition(of: photoID))|\(Int(targetSize.width))|\(Int(displayScale))"
        ZStack {
            Paper.well
            if let picture { PhoneFocusedFill(image: picture, focus: shelf?.photoFocus(for: photoID)).transition(.opacity) }
        }
        .clipped()
        .task(id: loadKey) {
            let id = photoID
            slot.begin(id)
            if let immediate = thumbnails.cachedImage(for: id, size: targetSize, scale: displayScale) {
                slot.finish(id, loaded: immediate); return
            }
            guard let fetched = await thumbnails.image(for: id, size: targetSize, scale: displayScale), !Task.isCancelled else { return }
            withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) { slot.finish(id, loaded: fetched) }
        }
    }
}
