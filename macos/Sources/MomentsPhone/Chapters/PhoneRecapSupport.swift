import Foundation
import MomentsCore
import SwiftUI

/// Top-level segment on iPhone Chapters: the chapter shelf or permanent Recap (P-Recap R4).
enum PhoneChaptersMode: String, CaseIterable, Identifiable, Sendable {
    case shelf, recap
    var id: String { rawValue }
    var label: String { self == .shelf ? String(localized: "Shelf", table: "Review") : String(localized: "Recap", table: "Review") }
}

/// Compact native segmented switch (`Shelf | Recap`) for iPhone Chapters.
struct PhoneChaptersModePicker: View {
    @Binding var selection: PhoneChaptersMode
    var body: some View {
        Picker(String(localized: "Chapters view", table: "Review"), selection: $selection) {
            ForEach(PhoneChaptersMode.allCases) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented).labelsHidden()
        .accessibilityLabel(String(localized: "Chapters view", table: "Review")).accessibilityIdentifier("chapters.modePicker")
    }
}

/// Top header row placing `Shelf | Recap` cleanly above Chapters content.
struct PhoneChaptersModeRow: View {
    @Binding var selection: PhoneChaptersMode
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var body: some View {
        HStack {
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
            PhoneChaptersModePicker(selection: $selection).frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : 168)
        }.padding(.horizontal, PhoneMetrics.screenInset)
    }
}

/// Shared warm-paper capsule surface for Recap back/switcher/year pills.
struct PhoneRecapPillSurface: ViewModifier {
    var fill: Color = Paper.raised
    @Environment(\.colorScheme) private var colorScheme
    func body(content: Content) -> some View {
        content.background(fill, in: Capsule())
            .overlay(Capsule().strokeBorder(Paper.ink.opacity(colorScheme == .dark ? 0.08 : 0.06), lineWidth: 0.5))
            .contentShape(Capsule())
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

    static func referenceDate(arguments: [String] = ProcessInfo.processInfo.arguments, calendar: Calendar = .autoupdatingCurrent) -> Date {
        #if DEBUG
        if let i = arguments.firstIndex(of: testDateArgument), i + 1 < arguments.count, let parsed = parseDay(arguments[i + 1], calendar: calendar) { return parsed }
        #endif
        return Date()
    }

    static func activeHint(
        availableYears: Set<Int>, surface: YearRecapHintSurface = .chaptersShelf, date: Date? = nil,
        calendar: Calendar = .autoupdatingCurrent, policy: YearRecapHintPolicy = .default,
        dismissedYears: Set<Int>? = nil, store: any DecisionStore = LibraryDecisions.shared
    ) -> YearRecapShelfHint? {
        policy.hint(for: surface, on: date ?? referenceDate(calendar: calendar), availableYears: availableYears, dismissedYears: dismissedYears ?? self.dismissedYears(from: store), calendar: calendar)
    }

    @MainActor
    static func availableYears(in shelf: ChapterShelf, calendar: Calendar = .autoupdatingCurrent) -> [Int] {
        let inputs: [RecapMomentInput] = shelf.cards.flatMap { card -> [RecapMomentInput] in
            if let chapter = shelf.chapter(id: card.id), !chapter.days.isEmpty {
                return chapter.days.map { RecapMomentInput(id: $0.id, captureDate: $0.date, localDayKey: $0.places.first?.items.first?.dayKey) }
            }
            return (card.startDate ?? card.endDate).map { [RecapMomentInput(id: card.id, captureDate: $0)] } ?? []
        }
        return YearRecapBuilder.availableYears(from: inputs, calendar: calendar)
    }

    static func localized(_ key: String, table: String = YearRecapHintPolicy.default.stringTable, year: Int? = nil, bundle: Bundle = .main) -> String {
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
    let hint: YearRecapShelfHint; let onOpen: (Int) -> Void; let onDismiss: (Int) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let p = hint.policy, night = colorScheme == .dark, shape = RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)
        HStack(spacing: 8) {
            Image(systemName: "sparkles").font(.subheadline).foregroundStyle(Paper.accent).accessibilityHidden(true)
            Text(PhoneYearRecapHintStore.localized(p.shelfHintKey, table: p.stringTable, year: hint.year))
                .font(.footnote).foregroundStyle(Paper.ink).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            Button { onOpen(hint.year) } label: {
                HStack(spacing: 2) {
                    Text(PhoneYearRecapHintStore.localized(p.openRecapActionKey, table: p.stringTable)).lineLimit(1)
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).accessibilityHidden(true)
                }.font(.footnote.weight(.semibold)).foregroundStyle(Paper.accent).fixedSize()
            }.buttonStyle(.plain).accessibilityIdentifier("chapters.recapHint.open")
            Button { onDismiss(hint.year) } label: {
                Image(systemName: "xmark").font(.caption.weight(.semibold)).foregroundStyle(Paper.muted).frame(width: 28, height: 28).contentShape(Circle())
            }.buttonStyle(.plain).accessibilityLabel(PhoneYearRecapHintStore.localized(p.dismissActionKey, table: p.stringTable)).accessibilityIdentifier("chapters.recapHint.dismiss")
        }
        .padding(.horizontal, 14).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
        .background(Paper.raised, in: shape)
        .overlay(shape.strokeBorder(Paper.ink.opacity(night ? 0.06 : 0), lineWidth: 0.5))
        .shadow(color: Paper.shadow.opacity(night ? 0.28 : 0.06), radius: night ? 8 : 6, y: night ? 4 : 3)
        .accessibilityElement(children: .contain).accessibilityIdentifier("chapters.recapHint")
    }
}

extension SmartCollectionKind {
    var symbol: String { switch self { case .bothOfUsInFrame: "person.2"; case .bothFavorited: "heart"; case .fullOfStories: "text.bubble" } }
    var tint: Color { switch self { case .bothOfUsInFrame: Paper.accent; case .bothFavorited: Paper.partner; case .fullOfStories: Paper.positive } }
}

/// Lightweight `Sendable` snapshot captured O(chapters) on `@MainActor`; all item iteration,
/// blind-box masking, and `OfflinePlaces.shipped` lookups run off-main in `PhoneRecapBuilder`.
struct PhoneRecapRawInput: Sendable {
    struct ChapterEntry: Sendable { let id: String; let coverIDs: Set<String>; let chapter: TimelineTrip }
    var chapters: [ChapterEntry]; var couple: RecapCouplePeople = RecapCouplePeople()
    var ownFavorites: Set<String> = []; var partnerFavorites: Set<String> = []
    var commentsByMemory: [String: [PhoneComment]] = [:]; var facesByPhoto: [String: Set<String>] = [:]
    var aspectRatios: [String: Double] = [:]; var duplicateResolution: CrossPartnerDuplicateResolution = .empty
    var calendar: Calendar = .autoupdatingCurrent; var policy: SmartCollectionsPolicy = .default
    var ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled; var applySyntheticSamples: Bool = false
}

struct PhoneRecapBuildInput: Sendable {
    var moments: [RecapMomentInput]; var couple: RecapCouplePeople = RecapCouplePeople()
    var calendar: Calendar = .autoupdatingCurrent; var policy: SmartCollectionsPolicy = .default
}

/// Cached revision-scoped recap base so switching years only runs `YearRecapBuilder`.
struct PhoneRecapBaseSnapshot: Equatable, Sendable {
    let moments: [RecapMomentInput]; let couple: RecapCouplePeople; let calendar: Calendar
    let availableYears: [Int]; let collections: [SmartCollectionResult]; let momentByID: [String: RecapMomentInput]
    static let empty = PhoneRecapBaseSnapshot(moments: [], couple: RecapCouplePeople(), calendar: .autoupdatingCurrent, availableYears: [], collections: [], momentByID: [:])
}

struct PhoneRecapSnapshot: Equatable, Sendable {
    let base: PhoneRecapBaseSnapshot; let selectedYear: Int?; let recap: YearRecap?
    var availableYears: [Int] { base.availableYears }; var collections: [SmartCollectionResult] { base.collections }; var momentByID: [String: RecapMomentInput] { base.momentByID }
    static let empty = PhoneRecapSnapshot(base: .empty, selectedYear: nil, recap: nil)
}

/// Captures O(chapters) inputs on `@MainActor` and builds year recap + three automatic collections
/// off-main with task cancellation propagation, reusing `MomentsCore` builders directly.
enum PhoneRecapBuilder {
    #if DEBUG
    static let syntheticSamplesArgument = "-MomentsPhoneUITestRecapSamples"
    #endif

    @MainActor
    static func captureRawInput(
        shelf: ChapterShelf, actions: PhoneActions, people: PhonePeople?,
        partnerFavoritePhotoIDs: Set<String>? = nil, calendar: Calendar = .autoupdatingCurrent,
        policy: SmartCollectionsPolicy = .default, ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> PhoneRecapRawInput {
        let entries = people?.people ?? []
        let couple = RecapCouplePeople(
            mePersonID: entries.first(where: { $0.relation?.role == .me })?.id,
            partnerPersonID: entries.first(where: { $0.relation?.role == .partner })?.id
        )
        let chapters: [PhoneRecapRawInput.ChapterEntry] = shelf.cards.compactMap { card in
            shelf.chapter(id: card.id).map { .init(id: card.id, coverIDs: Set(card.coverPhotoIDs), chapter: $0) }
        }
        #if DEBUG
        let synthetic = ProcessInfo.processInfo.arguments.contains(syntheticSamplesArgument)
        #else
        let synthetic = false
        #endif
        return PhoneRecapRawInput(
            chapters: chapters, couple: couple, ownFavorites: actions.favoritePhotoIDs(),
            partnerFavorites: partnerFavoritePhotoIDs ?? actions.partnerFavoritePhotoIDs(),
            commentsByMemory: actions.commentsByMemoryID(), facesByPhoto: people?.personIDsByPhoto ?? [:],
            aspectRatios: shelf.aspectRatiosSnapshot, duplicateResolution: shelf.duplicateResolutionSnapshot,
            calendar: calendar, policy: policy, ritualsEnabled: ritualsEnabled, applySyntheticSamples: synthetic
        )
    }

    nonisolated static func assembleInput(from raw: PhoneRecapRawInput) -> PhoneRecapBuildInput? {
        let offline = OfflinePlaces.shipped
        var couple = raw.couple, countryCache: [Int: String?] = [:], seen = Set<String>(), moments: [RecapMomentInput] = []
        for entry in raw.chapters {
            if Task.isCancelled { return nil }
            for day in entry.chapter.days {
                if Task.isCancelled { return nil }
                for place in day.places {
                    let placeCity = cleaned(place.cityName) ?? cleaned(place.name)
                    for item in place.items where seen.insert(item.id).inserted {
                        let folded = raw.duplicateResolution.allIDs(for: item.id)
                        var hasOwn = false, hasPartner = false, ownR = 0, partnerR = 0, snippet: String?
                        for mem in item.memories {
                            let trimmed = mem.text.trimmingCharacters(in: .whitespacesAndNewlines)
                            let isMasked = item.isMasked(mem, surface: .chapterRead, enabled: raw.ritualsEnabled)
                            if !trimmed.isEmpty { if mem.isOwn { hasOwn = true } else { hasPartner = true }; if snippet == nil, !isMasked { snippet = trimmed } }
                            if !isMasked { for reply in raw.commentsByMemory[mem.memoryID] ?? [] { if reply.isOwn { ownR += 1 } else { partnerR += 1 } } }
                        }
                        var country: String?
                        if let lat = item.latitude, let lon = item.longitude, lat.isFinite, lon.isFinite, let offline {
                            let key = (Int((lat * 100).rounded()) &* 100_003) ^ Int((lon * 100).rounded())
                            country = countryCache[key] ?? { let r = offline.place(at: GeoPoint(latitude: lat, longitude: lon))?.countryCode; countryCache[key] = r; return r }()
                        }
                        moments.append(RecapMomentInput(
                            id: item.id, captureDate: item.date, localDayKey: item.dayKey,
                            isVideo: item.kindRaw == MediaKind.video.rawValue,
                            isOwnFavorite: folded.contains(where: raw.ownFavorites.contains),
                            isPartnerFavorite: folded.contains(where: raw.partnerFavorites.contains),
                            hasOwnMemory: hasOwn, hasPartnerMemory: hasPartner, ownReplyCount: ownR, partnerReplyCount: partnerR,
                            featuredMemoryText: snippet, countryKey: country, cityName: placeCity ?? cleaned(item.placeHint),
                            chapterID: entry.id, personIDs: folded.reduce(into: Set<String>()) { $0.formUnion(raw.facesByPhoto[$1] ?? []) },
                            isChapterCover: entry.coverIDs.contains(item.id), isPortrait: (raw.aspectRatios[item.id] ?? 1.33) < 1.0
                        ))
                    }
                }
            }
        }
        if raw.applySyntheticSamples {
            let me = couple.mePersonID ?? "ui-recap-me", partner = couple.partnerPersonID ?? "ui-recap-partner"
            couple = RecapCouplePeople(mePersonID: me, partnerPersonID: partner)
            for i in moments.indices {
                if i < 4 { moments[i].personIDs.formUnion([me, partner]) }
                if i < 3 { moments[i].isOwnFavorite = true; moments[i].isPartnerFavorite = true }
                if i < 2 { moments[i].hasOwnMemory = true; moments[i].hasPartnerMemory = true; moments[i].ownReplyCount = max(1, moments[i].ownReplyCount); moments[i].partnerReplyCount = max(1, moments[i].partnerReplyCount) }
            }
        }
        return PhoneRecapBuildInput(moments: moments, couple: couple, calendar: raw.calendar, policy: raw.policy)
    }

    static func dataTaskKey(shelfRev: Int, decisionRev: Int, favRev: Int, commentsRev: Int, peopleRev: Int, ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled) -> Int {
        var h = Hasher(); h.combine(shelfRev); h.combine(decisionRev); h.combine(favRev); h.combine(commentsRev); h.combine(peopleRev); h.combine(ritualsEnabled)
        return h.finalize()
    }

    private static func runOffMain<T: Sendable>(_ work: @escaping @Sendable () -> T?) async -> T? {
        let task = Task.detached(priority: .userInitiated) { () -> T? in Task.isCancelled ? nil : work() }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    static func buildRawAsync(raw: PhoneRecapRawInput, requestedYear: Int?) async -> PhoneRecapSnapshot? {
        await runOffMain { assembleInput(from: raw).flatMap { Task.isCancelled ? nil : build(input: $0, requestedYear: requestedYear) } }
    }

    static func buildYearAsync(year: Int, from base: PhoneRecapBaseSnapshot) async -> YearRecap? {
        await runOffMain { YearRecapBuilder.build(year: year, from: base.moments, couple: base.couple, calendar: base.calendar) }
    }

    static func buildAsync(input: PhoneRecapBuildInput, requestedYear: Int?) async -> PhoneRecapSnapshot? {
        await runOffMain { build(input: input, requestedYear: requestedYear) }
    }

    nonisolated static func build(input: PhoneRecapBuildInput, requestedYear: Int?) -> PhoneRecapSnapshot {
        let years = YearRecapBuilder.availableYears(from: input.moments, calendar: input.calendar)
        let target = requestedYear.flatMap { years.contains($0) ? $0 : nil } ?? years.first
        let recap = target.flatMap { YearRecapBuilder.build(year: $0, from: input.moments, couple: input.couple, calendar: input.calendar) }
        let collections = SmartCollectionsBuilder.buildAll(from: input.moments, couple: input.couple, year: nil, calendar: input.calendar, policy: input.policy)
        let base = PhoneRecapBaseSnapshot(
            moments: input.moments, couple: input.couple, calendar: input.calendar, availableYears: years,
            collections: collections, momentByID: Dictionary(input.moments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        )
        return PhoneRecapSnapshot(base: base, selectedYear: target, recap: recap)
    }

    static func momentCountText(_ count: Int, locale: Locale = .current) -> String {
        String(localized: LocalizedStringResource("\(count) moments", table: "Review", locale: locale))
    }

    static func monthLabel(_ month: Int, locale: Locale = .current) -> String {
        var cal = Calendar(identifier: .gregorian); cal.locale = locale
        return (1...cal.shortMonthSymbols.count).contains(month) ? cal.shortMonthSymbols[month - 1] : "\(month)"
    }

    static func summarySentence(_ s: YearRecapSummary, locale: Locale = .current) -> String {
        let m = s.photoCount + s.videoCount, mem = s.memoryCount, c = s.cityCount
        if let f = s.firstHighlightCity, let l = s.lastHighlightCity, f != l, c > 0 {
            return String(localized: mem > 0
                ? LocalizedStringResource("From \(f) to \(l), \(m) moments and \(mem) memories across \(c) cities.", table: "Review", locale: locale)
                : LocalizedStringResource("From \(f) to \(l), \(m) moments across \(c) cities.", table: "Review", locale: locale))
        }
        if c > 0 {
            return String(localized: mem > 0
                ? LocalizedStringResource("\(m) moments and \(mem) memories across \(c) cities this year.", table: "Review", locale: locale)
                : LocalizedStringResource("\(m) moments across \(c) cities this year.", table: "Review", locale: locale))
        }
        return String(localized: mem > 0
            ? LocalizedStringResource("\(m) moments and \(mem) memories this year.", table: "Review", locale: locale)
            : LocalizedStringResource("\(m) moments this year.", table: "Review", locale: locale))
    }

    nonisolated private static func cleaned(_ raw: String?) -> String? {
        guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }; return t
    }
}

/// Flicker-free thumbnail loader for recap prints and smart-collection tiles.
struct PhoneRecapThumbnail: View {
    let photoID: String; let targetSize: CGSize
    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(ChapterShelf.self) private var shelf: ChapterShelf?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var slot = ThumbnailSlot<ThumbnailImage>()

    var body: some View {
        let picture = slot.shown(for: photoID, exact: thumbnails.cachedImage(for: photoID, size: targetSize, scale: displayScale), best: thumbnails.bestCachedImage(for: photoID))
        let loadKey = "\(photoID)|\(thumbnails.edition(of: photoID))|\(Int(targetSize.width))|\(Int(displayScale))"
        ZStack {
            Paper.well
            if let picture { PhoneFocusedFill(image: picture, focus: shelf?.photoFocus(for: photoID)).transition(.opacity) }
        }
        .clipped()
        .task(id: loadKey) {
            let id = photoID; slot.begin(id)
            if let immediate = thumbnails.cachedImage(for: id, size: targetSize, scale: displayScale) { slot.finish(id, loaded: immediate); return }
            guard let fetched = await thumbnails.image(for: id, size: targetSize, scale: displayScale), !Task.isCancelled else { return }
            withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) { slot.finish(id, loaded: fetched) }
        }
    }
}
