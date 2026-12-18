import Foundation
import MomentsCore
import SwiftData
import SwiftUI

extension SmartCollectionKind {
    var symbol: String {
        switch self {
        case .bothOfUsInFrame: "person.2"
        case .bothFavorited: "heart"
        case .fullOfStories: "text.bubble"
        }
    }

    var tint: Color {
        switch self {
        case .bothOfUsInFrame: Paper.accent
        case .bothFavorited: Paper.partner
        case .fullOfStories: Paper.positive
        }
    }
}

/// Three automatic collection cards shown below the year recap on `Chapters › Recap`.
struct SmartCollectionsSection: View {
    let collections: [SmartCollectionResult]
    let itemByID: [String: MediaItem]
    let onOpen: (SmartCollectionKind) -> Void
    @Environment(LibraryStore.self) private var store
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(String(localized: "Three automatic collections", table: "Review"))
                    .font(PaperType.heading).foregroundStyle(Paper.ink).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Text(String(localized: "Click a card to open all photos", table: "Review"))
                    .font(.caption).foregroundStyle(Paper.muted)
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(collections) { card($0).frame(minWidth: 185, maxWidth: .infinity) }
                }
                .fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 12) {
                    ForEach(collections) { card($0) }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recap.smartCollections")
    }

    private func card(_ result: SmartCollectionResult) -> some View {
        let title = YearRecapHintStore.localized(result.copy.titleKey, table: result.copy.stringTable)
        let subtitle = YearRecapHintStore.localized(result.copy.subtitleKey, table: result.copy.stringTable)
        let countText = YearRecapView.momentCountText(result.count, locale: locale)
        return Button { onOpen(result.kind) } label: {
            VStack(alignment: .leading, spacing: 10) {
                Color.clear
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay {
                        if let coverID = result.coverPhotoID, let item = itemByID[coverID] ?? store.liveItem(id: coverID) {
                            ThumbnailView(item: item, width: 480, height: 270)
                        } else {
                            ZStack {
                                Paper.well
                                Image(systemName: result.kind.symbol)
                                    .font(.headline).foregroundStyle(result.kind.tint.opacity(0.65)).accessibilityHidden(true)
                            }
                        }
                    }
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
                HStack(alignment: .center, spacing: 8) {
                    Text(title).font(PaperType.heading).foregroundStyle(Paper.ink).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(countText)
                        .font(.caption.weight(.medium)).monospacedDigit().foregroundStyle(result.kind.tint)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(result.kind.tint.opacity(0.12), in: Capsule()).fixedSize()
                }
                Text(subtitle).font(.caption).foregroundStyle(Paper.muted)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .paperCard(padding: 12)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("recap.smart.\(result.kind.rawValue)")
    }
}

/// Native grid view for browsing and switching the three automatic collections.
struct SmartCollectionsDetailView: View {
    @Binding var selectedKind: SmartCollectionKind
    let coverIDs: Set<String>
    let itemByID: [String: MediaItem]
    let onBack: () -> Void
    @Environment(LibraryStore.self) private var store
    @Environment(\.modelContext) private var modelContext
    @Environment(\.locale) private var locale
    @State private var loadedCollections: [SmartCollectionResult] = []
    @State private var loadedMoments: [String: RecapMomentInput] = [:]
    @State private var hasLoaded = false

    private var refreshKey: Int { YearRecapLoader.refreshKey(for: store) }
    private var collections: [SmartCollectionResult] { YearRecapLoader.cachedSmartCollections(refreshKey: refreshKey) ?? loadedCollections }
    private var momentByID: [String: RecapMomentInput] { YearRecapLoader.cachedMomentByID(refreshKey: refreshKey) ?? loadedMoments }
    private var activeCollection: SmartCollectionResult? { collections.first { $0.kind == selectedKind } ?? collections.first }

    var body: some View {
        let current = activeCollection
        let byKind = Dictionary(uniqueKeysWithValues: collections.map { ($0.kind, $0) })
        VStack(spacing: 0) {
            Picker(String(localized: "Automatic collections", table: "Review"), selection: $selectedKind) {
                ForEach(SmartCollectionsPolicy.default.order) { kind in
                    Text(Self.segmentLabel(for: kind, count: byKind[kind]?.count ?? 0))
                        .tag(kind).accessibilityIdentifier("smartCollections.tab.\(kind.rawValue)")
                }
            }
            .pickerStyle(.segmented).labelsHidden()
            .frame(maxWidth: 640)
            .padding(.horizontal, PaperMetrics.screenInset).padding(.top, 12).padding(.bottom, 8)
            .accessibilityIdentifier("smartCollections.picker")

            if let current, !current.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(YearRecapHintStore.localized(current.copy.titleKey, table: current.copy.stringTable))
                                .font(PaperType.hero).foregroundStyle(Paper.ink)
                                .accessibilityAddTraits(.isHeader).accessibilityIdentifier("smartCollections.heading")
                            Text(YearRecapHintStore.localized(current.copy.subtitleKey, table: current.copy.stringTable))
                                .font(.callout).foregroundStyle(Paper.muted)
                        }
                        ForEach(current.yearSections) { yearSection($0, in: current) }
                    }
                    .frame(maxWidth: 880, alignment: .leading).frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal, PaperMetrics.screenInset).padding(.top, 12).padding(.bottom, 32)
                }
                .scrollIndicators(.automatic)
                .accessibilityElement(children: .contain).accessibilityIdentifier("smartCollections.page")
            } else if current != nil || hasLoaded {
                let copy = current?.copy ?? SmartCollectionsPolicy.default.copy(for: selectedKind)
                let messageKey = current?.emptyMessageKey ?? copy.emptyMessageKey
                PaperEmptyState(
                    symbol: (current?.kind ?? selectedKind).symbol,
                    title: YearRecapHintStore.localized(copy.titleKey, table: copy.stringTable),
                    message: YearRecapHintStore.localized(messageKey, table: copy.stringTable)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("smartCollections.empty")
            } else {
                ZStack { Paper.canvas; WaitingIndicator() }
                    .frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityIdentifier("smartCollections.loading")
            }
        }
        .background(Paper.canvas)
        .navigationTitle(String(localized: "Automatic collections", table: "Review"))
        .navigationSubtitle("")
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button(action: onBack) {
                    Label(String(localized: "Back to Recap", table: "Review"), systemImage: "chevron.left")
                }
                .help(String(localized: "Back to Recap", table: "Review"))
                .keyboardShortcut("[", modifiers: .command)
                .accessibilityLabel(String(localized: "Back to Recap", table: "Review"))
                .accessibilityIdentifier("smartCollections.back")
            }
        }
        .task(id: refreshKey) {
            let result = await YearRecapLoader.loadPage(
                refreshKey: refreshKey, requestedYear: nil, store: store,
                container: modelContext.container, coverIDs: coverIDs
            )
            guard !Task.isCancelled else { return }
            loadedCollections = result.smartCollections
            loadedMoments = result.momentByID
            hasLoaded = true
        }
    }

    private func yearSection(_ section: SmartCollectionYearSection, in collection: SmartCollectionResult) -> some View {
        let countText = YearRecapView.momentCountText(section.photoIDs.count, locale: locale)
        return VStack(alignment: .leading, spacing: 12) {
            Text(Self.sectionHeading(year: section.year, countText: countText))
                .font(PaperType.heading).foregroundStyle(Paper.ink).accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 185, maximum: 260), spacing: 14)], spacing: 14) {
                ForEach(section.photoIDs, id: \.self) { photoCard(photoID: $0, in: collection) }
            }
        }
    }

    private func photoCard(photoID: String, in collection: SmartCollectionResult) -> some View {
        let moment = momentByID[photoID]
        let item = itemByID[photoID] ?? store.liveItem(id: photoID)
        let dateText = moment?.captureDate.map { $0.formatted(.dateTime.month(.abbreviated).day().locale(locale)) }
        let meta = [dateText, moment?.cityName].compactMap { $0 }.joined(separator: " · ")
        let fallbackTitle = item?.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return RecapPrintCard(
            photoID: photoID, itemByID: itemByID, size: (480, 360), order: collection.photoIDs,
            overlay: {
                if collection.kind == .bothFavorited {
                    HStack(spacing: 3) {
                        Image(systemName: "heart.fill").foregroundStyle(Paper.accent)
                        Image(systemName: "heart.fill").foregroundStyle(Paper.partner)
                    }
                    .font(.caption2).padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Paper.raised.opacity(0.92), in: Capsule()).padding(6)
                    .accessibilityLabel(String(localized: "Both Favorited", table: "Review"))
                }
            },
            caption: {
                if let snippet = moment?.featuredMemoryText, !snippet.isEmpty {
                    Text(snippet).font(PaperType.comment).foregroundStyle(Paper.ink).lineLimit(1)
                } else if let fallbackTitle, !fallbackTitle.isEmpty {
                    Text(fallbackTitle).font(.callout).foregroundStyle(Paper.ink).lineLimit(1)
                } else if !meta.isEmpty {
                    Text(meta).font(.callout).foregroundStyle(Paper.ink).lineLimit(1)
                }
                if !meta.isEmpty && (moment?.featuredMemoryText != nil || !(fallbackTitle?.isEmpty ?? true)) {
                    Text(meta).font(.caption).foregroundStyle(Paper.muted).lineLimit(1)
                }
            }
        )
        .accessibilityIdentifier("smartCollections.photo.\(photoID)")
    }

    static func segmentLabel(for kind: SmartCollectionKind, count: Int, bundle: Bundle = .main) -> String {
        let copy = SmartCollectionsPolicy.default.copy(for: kind)
        return "\(YearRecapHintStore.localized(copy.titleKey, table: copy.stringTable, bundle: bundle)) · \(count)"
    }

    static func sectionHeading(year: Int?, countText: String, bundle: Bundle = .main) -> String {
        guard let year else { return "\(YearRecapHintStore.localized("Undated", table: "Review", bundle: bundle)) · \(countText)" }
        return String(format: bundle.localizedString(forKey: "%lld · %@", value: nil, table: "Review"), Int64(year), countText)
    }
}

// MARK: - Product #22 Phase 1: Quiet Single-Slot Trip Share Suggestion

/// Centralized show-condition, warm-copy, and `LocalDecision` store for #22 Phase 1.
enum SmartShareSuggestionStore {
    static let policy = SmartShareSuggestionPolicy.default

    static func dismissedChapterIDs(from store: any DecisionStore = LibraryDecisions.shared) -> Set<String> {
        Set(store.stringArray(forKey: SmartShareSuggestionPolicy.dismissalDecisionKey) ?? [])
    }

    @discardableResult
    static func dismiss(chapterID: String, in store: any DecisionStore = LibraryDecisions.shared) -> Set<String> {
        let updated = SmartShareSuggestionEvaluator.recordDismissal(chapterID: chapterID, into: dismissedChapterIDs(from: store))
        store.set(updated.sorted(), forKey: SmartShareSuggestionPolicy.dismissalDecisionKey)
        return updated
    }

    static func isSharingAvailable(canOfferSharing: Bool, arguments: [String] = ProcessInfo.processInfo.arguments) -> Bool {
        if canOfferSharing { return true }
        #if DEBUG
        if arguments.contains(SmartRecapUITestFixture.launchArgument) { return true }
        #endif
        return false
    }

    /// Handles explicit user confirmation on the #22 banner (never syncs silently).
    /// Returns `true` only when a debug UI-test build needs local dismissal fallback.
    @MainActor
    static func confirmShare(chapterID: String, sharing: SharingController?, openSettings: () -> Void) -> Bool {
        guard let sharing else { return false }
        switch sharing.phase {
        case .invited, .shared(isOwner: true):
            sharing.setTrip(chapterID, shared: true)
            return false
        case .notShared, .signedOut, .checking:
            sharing.preselect(tripID: chapterID)
            SettingsJump.request(SettingsJump.sharing)
            openSettings()
            return false
        case .unavailable, .shared(isOwner: false):
            #if DEBUG
            return ProcessInfo.processInfo.arguments.contains(SmartRecapUITestFixture.launchArgument)
            #else
            return false
            #endif
        }
    }

    static func bannerCopy(
        for suggestion: SmartShareSuggestion, bundle: Bundle = .main
    ) -> (title: String, detail: String, confirm: String, dismiss: String) {
        let table = suggestion.policy.stringTable
        let title = String(format: bundle.localizedString(forKey: suggestion.promptKey, value: nil, table: table), suggestion.chapterTitle)
        return (
            title: title,
            detail: bundle.localizedString(forKey: suggestion.policy.privacyNoteKey, value: nil, table: table),
            confirm: bundle.localizedString(forKey: suggestion.policy.confirmActionKey, value: nil, table: table),
            dismiss: bundle.localizedString(forKey: suggestion.policy.dismissActionKey, value: nil, table: table)
        )
    }
}

/// Off-main-thread cached evaluator for the #22 single-slot trip share suggestion banner.
enum SmartShareSuggestionLoader {
    struct ChapterCandidate: Sendable, Hashable {
        let id: String, title: String, isShared: Bool
        let startDate: Date?, endDate: Date?, photoIDs: [String]
    }

    @MainActor private static var cache: (key: Int, suggestion: SmartShareSuggestion?)?
    @MainActor static func resetCache() { cache = nil }

    static func candidates(
        from trips: [TimelineTrip], knownTripIDs: Set<String>,
        sharedTripIDs: Set<String>, isShared: (String) -> Bool
    ) -> [ChapterCandidate] {
        trips.compactMap { trip in
            guard !trip.isUnsorted, knownTripIDs.contains(trip.id) else { return nil }
            let realTitle = ChapterDisplayTitleResolver.realTitleForSharing(
                ChapterTitleTarget(tripID: trip.id, realTitle: trip.name)
            )
            return ChapterCandidate(
                id: trip.id, title: realTitle, isShared: sharedTripIDs.contains(trip.id) || isShared(trip.id),
                startDate: trip.startDate, endDate: trip.endDate, photoIDs: trip.orderedItems.map(\.id)
            )
        }
    }

    @MainActor
    static func evaluate(
        key: Int, candidates: [ChapterCandidate], store: LibraryStore,
        dismissedChapterIDs: Set<String>, isSharingAvailable: Bool,
        policy: SmartShareSuggestionPolicy = SmartShareSuggestionStore.policy
    ) async -> SmartShareSuggestion? {
        if let cache, cache.key == key { return cache.suggestion }
        let relations = store.relations
        let couple = RecapCouplePeople(mePersonID: relations.personID(for: .me), partnerPersonID: relations.personID(for: .partner))
        guard isSharingAvailable, couple.hasValidPartner, !candidates.isEmpty else {
            cache = (key, nil); return nil
        }
        let our = ChapterCoverRunner.ourPhotos(index: await store.peopleIndex(), relations: relations)
        guard !Task.isCancelled else { return nil }
        let suggestion = await Task.detached(priority: .utility) {
            select(candidates: candidates, couple: couple, myPhotoIDs: our.mine, partnerPhotoIDs: our.theirs,
                   dismissedChapterIDs: dismissedChapterIDs, isSharingAvailable: isSharingAvailable, policy: policy)
        }.value
        if !Task.isCancelled { cache = (key, suggestion) }
        return suggestion
    }

    nonisolated static func select(
        candidates: [ChapterCandidate], couple: RecapCouplePeople,
        myPhotoIDs: Set<String>, partnerPhotoIDs: Set<String>,
        dismissedChapterIDs: Set<String>, isSharingAvailable: Bool,
        policy: SmartShareSuggestionPolicy = SmartShareSuggestionStore.policy
    ) -> SmartShareSuggestion? {
        let inputs = candidates.map { chapter in
            ShareSuggestionChapterInput(
                id: chapter.id, title: chapter.title, kind: .trip, isShared: chapter.isShared, isDeleted: false,
                startDate: chapter.startDate, endDate: chapter.endDate,
                photos: chapter.photoIDs.map { id in
                    var people = Set<String>()
                    if let me = couple.mePersonID, myPhotoIDs.contains(id) { people.insert(me) }
                    if let partner = couple.partnerPersonID, partnerPhotoIDs.contains(id) { people.insert(partner) }
                    return ShareSuggestionPhotoInput(id: id, personIDs: people)
                }
            )
        }
        return SmartShareSuggestionEvaluator.selectSuggestion(
            from: inputs, couple: couple, dismissedChapterIDs: dismissedChapterIDs,
            isSharingAvailable: isSharingAvailable, policy: policy
        )
    }
}

/// Quiet `PaperBanner` suggesting to share an unshared trip where both people appear.
struct SmartShareSuggestionBanner: View {
    let suggestion: SmartShareSuggestion
    let onShare: (String) -> Void
    let onDismiss: (String) -> Void

    var body: some View {
        let copy = SmartShareSuggestionStore.bannerCopy(for: suggestion)
        PaperBanner(symbol: "person.2", title: copy.title, detail: copy.detail) {
            HStack(spacing: 8) {
                Button(copy.dismiss) { onDismiss(suggestion.chapterID) }
                    .accessibilityIdentifier("trips.shareSuggestion.dismiss")
                Button(copy.confirm) { onShare(suggestion.chapterID) }
                    .buttonStyle(.borderedProminent).tint(Paper.accent)
                    .accessibilityIdentifier("trips.shareSuggestion.share")
            }
            .fixedSize()
        }
        .frame(maxWidth: 880)
        .accessibilityIdentifier("trips.shareSuggestion")
    }
}

#if DEBUG
/// UI-test-only synthetic couple, favorites, and story fixture for `-MomentsUITestSmartRecap`.
enum SmartRecapUITestFixture {
    static let launchArgument = "-MomentsUITestSmartRecap"
    @MainActor private static var appliedSerial: Int?

    @MainActor
    static func applyIfRequested(store: LibraryStore, context: ModelContext) {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains(launchArgument), args.contains("-MomentsUITesting"), appliedSerial != store.serial else { return }
        let items = store.regularItems.filter { $0.tripID == "journeyA" }
        guard items.count >= 2 else { return }
        appliedSerial = store.serial
        let people = (try? context.fetch(FetchDescriptor<Person>())) ?? []
        let me = people.first { $0.id == "demo-person-alex" } ?? { let p = Person(id: "demo-person-alex", name: "Alex"); context.insert(p); return p }()
        let partner = people.first { $0.id == "demo-person-sam" } ?? { let p = Person(id: "demo-person-sam", name: "Sam"); context.insert(p); return p }()
        store.setRelation(.kind(.me), for: me.id)
        store.setRelation(.kind(.partner), for: partner.id)
        let existingFaces = Set(((try? context.fetch(FetchDescriptor<FaceObservation>())) ?? []).map(\.id))
        for (idx, item) in items.prefix(2).enumerated() {
            if !existingFaces.contains("smart-ui-me-\(idx)") {
                context.insert(FaceObservation(id: "smart-ui-me-\(idx)", mediaID: item.id, rect: (0.2, 0.3, 0.2, 0.2), embedding: Data(), cropData: Data(), quality: 1, personID: me.id, confirmed: true))
            }
            if !existingFaces.contains("smart-ui-partner-\(idx)") {
                context.insert(FaceObservation(id: "smart-ui-partner-\(idx)", mediaID: item.id, rect: (0.55, 0.3, 0.2, 0.2), embedding: Data(), cropData: Data(), quality: 1, personID: partner.id, confirmed: true))
            }
            context.insert(Favorite(mediaID: item.id, accountID: MomentsAccount.localID, isFavorite: true, mediaItem: item))
            context.insert(Favorite(mediaID: item.id, accountID: "partner-ui-test", isFavorite: true, mediaItem: item))
        }
        let partnerMemory = Memory(id: "smart-ui-partner-mem", text: "Wind by the harbour and warm tea on the way back.", author: .partner, mediaItem: items[0])
        context.insert(partnerMemory)
        context.insert(Comment(id: "smart-ui-reply-own", memoryID: partnerMemory.id, text: "Let's go back next autumn.", authorAccountID: MomentsAccount.localID))
        context.saveOrReport()
    }
}
#endif
