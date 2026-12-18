import MomentsCore
import SwiftData
import SwiftUI

/// The Library's filter chips (type, place, trip, date, memory, person) and
/// the row of active filters. The Library shows them over the photos; the
/// large map and Chapters open the same chips from a Filter button. The
/// filters live in shared app storage, so changing one screen changes the
/// others.
struct LibraryFilterChips: View {
    /// False in a popover, which sizes itself to the chips.
    var scrolls = true

    @Environment(LibraryStore.self) private var store
    @Query(sort: \Person.name) private var people: [Person]
    @Query(sort: \Trip.id) private var allTrips: [Trip]

    /// The Library's photos: the menus offer nothing only screenshots have.
    private var allItems: [MediaItem] { store.regularItems }
    private var allPlaces: [Place] { store.places }

    @Bindable private var filters = LibraryFilterState.shared
    private var typeRaw: String {
        get { filters.typeRaw }
        nonmutating set { filters.typeRaw = newValue }
    }
    private var fromDateInterval: Double {
        get { filters.fromDateInterval }
        nonmutating set { filters.fromDateInterval = newValue }
    }
    private var toDateInterval: Double {
        get { filters.toDateInterval }
        nonmutating set { filters.toDateInterval = newValue }
    }
    private var placeFilterID: String {
        get { filters.placeFilterID }
        nonmutating set { filters.placeFilterID = newValue }
    }
    private var tripFilterKey: String {
        get { filters.tripFilterKey }
        nonmutating set { filters.tripFilterKey = newValue }
    }
    private var memoryFilterRaw: String {
        get { filters.memoryFilterRaw }
        nonmutating set { filters.memoryFilterRaw = newValue }
    }
    private var personFilterID: String {
        get { filters.personFilterID }
        nonmutating set { filters.personFilterID = newValue }
    }
    private var dateModeRaw: String {
        get { filters.dateModeRaw }
        nonmutating set { filters.dateModeRaw = newValue }
    }
    @State private var showingDatePicker = false
    @State private var showingMorePeople = false
    /// Face covers and photo counts for inline person chips; hydrated from
    /// `store.currentPeopleIndex` synchronously when warm, otherwise off-main.
    @State private var peopleStripEntries: [PeopleStripEntry] = []
    /// The menus' options, rebuilt only when items, trips or places change:
    /// this view's body runs on every Library update, including scrolling.
    @State private var options = LibraryFilterOptionSet()

    private var policy: MacLibraryFilterPolicy { MacLibraryFilterPolicy.current }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !peoplePartition.all.isEmpty {
                LibraryFilterPeopleSection(
                    partition: peoplePartition,
                    selectedIDs: selectedPersonIDs,
                    policy: policy,
                    showingMorePeople: $showingMorePeople,
                    onToggle: { personID in
                        filters.togglePerson(personID)
                    },
                    onClearPeople: {
                        personFilterID = ""
                    },
                    onOpenMore: {
                        showingDatePicker = false
                        showingMorePeople.toggle()
                    }
                )
            }

            dateFilterSection

            otherFiltersSection

            if hasActiveFilters {
                Rectangle()
                    .fill(Paper.line)
                    .frame(height: 1)

                let personRelations = selectedPeople.isEmpty ? PersonRelations(stored: [:]) : PeopleRelationStore.relations()
                FlowLayout(spacing: 7) {
                    if selectedType != .all {
                        filterChip(Self.typeLabel(selectedType)) {
                            typeRaw = LibraryFilterKeys.encodeType(mediaType: .all, favoritesOnly: favoritesOnly)
                        }
                        .accessibilityIdentifier("filter.type-chip")
                    }
                    if favoritesOnly {
                        filterChip(String(localized: "Favorites")) {
                            typeRaw = LibraryFilterKeys.encodeType(mediaType: selectedType, favoritesOnly: false)
                        }
                        .accessibilityIdentifier("filter.favorites-chip")
                    }
                    if let selectedPlaceName {
                        filterChip("\(String(localized: "Place:")) \(selectedPlaceName)") { placeFilterID = "" }
                    }
                    if let selectedTripName {
                        filterChip("\(String(localized: "Chapter:")) \(selectedTripName)") { tripFilterKey = "" }
                    }
                    if let dateLabel = dateFilterLabel {
                        filterChip(dateLabel) {
                            fromDateInterval = 0
                            toDateInterval = 0
                        }
                        .accessibilityIdentifier("filter.date-chip")
                    }
                    if selectedMemoryFilter != .all {
                        filterChip(Self.memoryFilterLabel(selectedMemoryFilter)) { memoryFilterRaw = LibraryMemoryFilter.all.rawValue }
                            .accessibilityIdentifier("filter.memory-chip")
                    }
                    ForEach(selectedPeople, id: \.id) { (person: Person) in
                        let isPartner = personRelations.relation(of: person.id)?.role == .partner
                        filterChip(
                            "\(String(localized: "Person:")) \(person.name ?? String(localized: "Unnamed person"))",
                            tint: isPartner ? Paper.partner : LibraryPalette.accent
                        ) {
                            var remaining: Set<String> = selectedPersonIDs
                            remaining.remove(person.id)
                            personFilterID = LibraryFilterKeys.encodePersonIDs(remaining)
                        }
                    }
                    Button(String(localized: "Clear filters")) { clearFilters() }
                        .buttonStyle(.link)
                        .foregroundStyle(Paper.accent)
                        .font(.caption)
                        .accessibilityIdentifier("filter.clear")
                }
            }
        }
        .frame(width: scrolls ? nil : policy.popoverContentWidth, alignment: .leading)
        .onChange(of: optionsKey, initial: true) { options = buildOptions() }
        .onChange(of: peopleRevisionKey, initial: true) { hydrateWarmPeopleEntriesIfAvailable() }
        .task(id: peopleRevisionKey) {
            guard !visiblePeople.isEmpty else {
                peopleStripEntries = []
                return
            }
            if store.currentPeopleIndex != nil && !peopleStripEntries.isEmpty { return }
            peopleStripEntries = await PeopleStrip.row(store: store, people: people)
        }
        .onChange(of: people.map(\.id), initial: true) { _, ids in
            let validIDs = Set(ids)
            let current = selectedPersonIDs
            let filtered = current.intersection(validIDs)
            if filtered != current {
                personFilterID = LibraryFilterKeys.encodePersonIDs(filtered)
            }
        }
        .onAppear {
            // A place filter saved by id before places were listed by name.
            if let migrated = PlaceNames.optionID(forLegacy: placeFilterID, items: allItems) { placeFilterID = migrated }
        }
    }

    private var places: [LibraryPlaceOption] { options.places }
    private var trips: [String] { options.trips }

    /// The same key the Library grid uses, so both share one build.
    private var optionsKey: Int {
        _ = PrivateChapterNameStore.shared.revision
        return LibraryFilterOptionsCache.key(revision: store.revision, trips: allTrips)
    }

    /// The photos' key: a place-only save leaves it alone, so the options are
    /// rebuilt from the cached counts instead of reading every photo again.
    private var sourceKey: Int {
        _ = PrivateChapterNameStore.shared.revision
        return LibraryFilterOptionsCache.sourceKey(photoFaceRevision: store.photoFaceRevision, trips: allTrips)
    }

    private func buildOptions() -> LibraryFilterOptionSet {
        LibraryFilterOptionsCache.options(store: store, trips: allTrips, key: optionsKey, sourceKey: sourceKey)
    }

    private var selectedPlaceName: String? {
        guard !placeFilterID.isEmpty else { return nil }
        return places.first(where: { $0.id == placeFilterID })?.name
    }

    private var selectedTripName: String? {
        guard !tripFilterKey.isEmpty else { return nil }
        return selectedTripName(for: tripFilterKey)
    }

    private func selectedTripName(for tripID: String) -> String {
        options.tripNames[tripID] ?? tripID
    }

    private var selectedMemoryFilter: LibraryMemoryFilter {
        LibraryMemoryFilter(rawValue: memoryFilterRaw) ?? .all
    }

    private var visiblePeople: [Person] {
        people.filter { !$0.hidden && ($0.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) }
    }

    private var peopleRevisionKey: Int {
        var hasher = Hasher()
        hasher.combine(store.photoFaceRevision); hasher.combine(store.keyFaceRevision); hasher.combine(store.relationRevision)
        for person in visiblePeople { hasher.combine(person.id); hasher.combine(person.name) }
        return hasher.finalize()
    }

    private var peoplePartition: LibraryFilterPeoplePartition {
        let visible = visiblePeople
        guard !visible.isEmpty else { return LibraryFilterPeoplePartition(inline: [], overflow: [], all: []) }
        let relations = PeopleRelationStore.relations()
        let entryByID = Dictionary(peopleStripEntries.compactMap { e in e.personID.map { ($0, e) } }, uniquingKeysWith: { first, _ in first })
        let chips = visible.map { person in
            let entry = entryByID[person.id]
            return LibraryFilterPersonChip(
                id: person.id,
                name: person.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                photoCount: entry?.photoCount ?? 0,
                relationRank: relations.rank(of: person.id),
                isPartner: relations.relation(of: person.id)?.role == .partner,
                cover: entry?.cover
            )
        }
        return LibraryFilterPeoplePartition.partition(chips, maxInline: policy.maxInlinePeople)
    }

    private func hydrateWarmPeopleEntriesIfAvailable() {
        guard !visiblePeople.isEmpty else { peopleStripEntries = []; return }
        guard let index = store.currentPeopleIndex else { return }
        let found = index.row(
            names: PeopleStrip.names(people), keyFaces: PeopleStrip.keyFaces(),
            minimumGroupFaces: PeopleStoreActions.minimumCardFaces, minimumUnnamedPhotos: PeopleStrip.minimumUnnamedPhotos
        )
        peopleStripEntries = found.map { e in
            PeopleStripEntry(id: e.id, personID: e.personID, clusterID: e.clusterID, name: e.name, cover: e.coverFaceID.flatMap { store.face(id: $0) }, mediaIDs: e.mediaIDs)
        }
    }

    private var selectedPersonIDs: Set<String> {
        LibraryFilterKeys.decodePersonIDs(personFilterID)
    }

    private var selectedPeople: [Person] {
        let ids: Set<String> = selectedPersonIDs
        guard !ids.isEmpty else { return [] }
        return people.filter { ids.contains($0.id) }
    }

    private var dateFilterLabel: String? {
        Self.rawDateLabel(from: fromDateInterval, to: toDateInterval, modeRaw: dateModeRaw)
            .map { "\(String(localized: "Date:")) \($0)" }
    }

    static func rawDateLabel(from: Double, to: Double, modeRaw: String) -> String? {
        LibraryFilterDateHelper.displayLabel(
            fromInterval: from,
            toInterval: to,
            modeRaw: modeRaw
        )
    }

    /// Days with photos, for the dots in the date picker.
    private var photoDays: Set<Date> {
        LibraryFilterOptionsCache.photoDays(store: store)
    }

    private var hasActiveFilters: Bool {
        selectedType != .all
            || favoritesOnly
            || !placeFilterID.isEmpty
            || !tripFilterKey.isEmpty
            || dateFilterLabel != nil
            || selectedMemoryFilter != .all
            || !selectedPersonIDs.isEmpty
    }

    static func memoryFilterLabel(_ filter: LibraryMemoryFilter) -> String {
        switch filter {
        case .all: return String(localized: "All memories")
        case .hasMemory: return String(localized: "Written")
        case .noMemory: return String(localized: "Not written yet")
        case .partnerWrote: return String(localized: "Partner wrote a few words", table: "MainWindow")
        case .bothWrote: return String(localized: "Both wrote", table: "MainWindow")
        }
    }

    /// Clears the chips; the search stays, as it has its own field.
    private func clearFilters() {
        filters.clearFilters()
    }

    /// The kinds the Library can show in the Type menu; screenshots stay out
    /// of it, and Favorites has its own dedicated one-click toggle chip.
    static let typeChoices: [LibraryMediaTypeFilter] = [.all, .photo, .video, .live]

    private var decodedType: (mediaType: LibraryMediaTypeFilter, favoritesOnly: Bool) {
        LibraryFilterKeys.decodeType(typeRaw)
    }

    private var selectedType: LibraryMediaTypeFilter {
        decodedType.mediaType
    }

    private var favoritesOnly: Bool {
        decodedType.favoritesOnly
    }

    static func typeLabel(_ type: LibraryMediaTypeFilter) -> String {
        switch type {
        case .photo: return String(localized: "Photos")
        case .video: return String(localized: "Videos")
        case .live: return String(localized: "Live Photos")
        default: return String(localized: "All types")
        }
    }

    private var typeFilterMenu: some View {
        let selected = selectedType != .all
        return TrailingMenuButton(
            identifier: "filter.type",
            alignment: .leadingClamped,
            style: .plain
        ) {
            Self.typeChoices.map { type in
                TrailingMenuItem.action(
                    title: Self.typeLabel(type),
                    isSelected: type == selectedType
                ) {
                    typeRaw = LibraryFilterKeys.encodeType(mediaType: type, favoritesOnly: favoritesOnly)
                }
            }
        } label: {
            filterMenuTitle(
                selected ? Self.typeLabel(selectedType) : String(localized: "Type"),
                systemImage: "photo.on.rectangle",
                selected: selected
            )
            .paperChip(selected: selected)
        }
    }

    private var favoritesFilterToggle: some View {
        let selected = favoritesOnly
        return Button {
            typeRaw = LibraryFilterKeys.encodeType(mediaType: selectedType, favoritesOnly: !selected)
        } label: {
            filterMenuTitle(
                String(localized: "Favorites"),
                systemImage: selected ? "heart.fill" : "heart",
                selected: selected,
                showsChevron: false
            )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .paperChip(selected: selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("filter.favorites")
    }

    private var dateFilterSection: some View {
        let currentSelection = LibraryFilterDateHelper.selection(fromInterval: fromDateInterval, toInterval: toDateInterval, policy: policy.datePresetPolicy)
        return VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Date")).font(.caption.weight(.semibold)).foregroundStyle(Paper.muted)
            FlowLayout(spacing: 7) {
                if policy.datePresetPolicy.showsInlinePresets {
                    ForEach(policy.datePresetPolicy.orderedPresets) { preset in
                        let selected = currentSelection == .preset(preset)
                        Button {
                            showingDatePicker = false
                            filters.applyDateQuickPreset(preset, policy: policy.datePresetPolicy)
                        } label: {
                            Text(LibraryFilterDateHelper.presetTitle(preset))
                                .font(.callout)
                                .fontWeight(selected ? .semibold : .regular)
                                .foregroundStyle(selected ? Color.white : LibraryPalette.ink)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(selected ? LibraryPalette.accent : Paper.well, in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("filter.date.\(preset.rawValue)")
                    }
                }
                customDateButton(isCustomActive: currentSelection == .custom)
            }
        }
    }

    private var otherFiltersSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Other filters", table: "MainWindow"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(Paper.muted)
            if scrolls {
                ScrollView(.horizontal) { otherChipsRow }
                    .scrollIndicators(.hidden)
            } else {
                FlowLayout(spacing: 7) {
                    otherChipsContent
                }
            }
        }
    }

    private var otherChipsRow: some View {
        HStack(spacing: 8) {
            otherChipsContent
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var otherChipsContent: some View {
        typeFilterMenu

        filterMenu(label: String(localized: "Place"), systemImage: "mappin.and.ellipse", identifier: "filter.place", selected: selectedPlaceName) {
            TrailingMenuItem.action(
                title: String(localized: "All places"),
                isSelected: placeFilterID.isEmpty
            ) {
                placeFilterID = ""
            }
            if !places.isEmpty { TrailingMenuItem.divider }
            places.map { place in
                TrailingMenuItem.action(
                    title: place.name,
                    isSelected: place.id == placeFilterID
                ) {
                    placeFilterID = place.id
                }
            }
        }

        filterMenu(label: String(localized: "Chapter"), systemImage: "airplane.departure", identifier: "filter.trip", selected: selectedTripName) {
            TrailingMenuItem.action(
                title: String(localized: "All chapters"),
                isSelected: tripFilterKey.isEmpty
            ) {
                tripFilterKey = ""
            }
            if !trips.isEmpty { TrailingMenuItem.divider }
            trips.map { trip in
                TrailingMenuItem.action(
                    title: selectedTripName(for: trip),
                    isSelected: trip == tripFilterKey
                ) {
                    tripFilterKey = trip
                }
            }
        }

        memoryFilterMenu
        favoritesFilterToggle
    }

    private func filterMenu(
        label: String,
        systemImage: String,
        identifier: String,
        selected: String?,
        @TrailingMenuBuilder items: @escaping () -> [TrailingMenuItem]
    ) -> some View {
        TrailingMenuButton(
            identifier: identifier,
            alignment: .leadingClamped,
            style: .plain,
            items: items
        ) {
            filterMenuTitle(
                selected.map(Self.chipTitle) ?? label,
                systemImage: systemImage,
                selected: selected != nil
            )
            .paperChip(selected: selected != nil)
        }
    }

    /// A long place or trip name would push the other chips out of the row;
    /// the full name stays in the menu and in the active-filter chip below.
    static func chipTitle(_ name: String) -> String {
        name.count > 22 ? String(name.prefix(21)) + "…" : name
    }

    /// Opens the 5-mode custom date picker popover beside the filter panel;
    /// picking a day does not apply until clicked.
    private func customDateButton(isCustomActive: Bool) -> some View {
        Button {
            showingMorePeople = false
            showingDatePicker.toggle()
        } label: {
            HStack(spacing: 5) {
                Text(String(localized: "Custom…", table: "MainWindow"))
                    .font(.callout)
                    .fontWeight(isCustomActive ? .semibold : .regular)
                if isCustomActive || showingDatePicker {
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .accessibilityHidden(true)
                }
            }
            .foregroundStyle(isCustomActive ? Color.white : LibraryPalette.ink)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(isCustomActive ? LibraryPalette.accent : Paper.well, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityAddTraits(isCustomActive ? .isSelected : [])
        .accessibilityIdentifier("filter.date")
        .popover(isPresented: $showingDatePicker, arrowEdge: .bottom) {
            DateFilterPicker(
                fromInterval: $filters.fromDateInterval,
                toInterval: $filters.toDateInterval,
                modeRaw: $filters.dateModeRaw,
                photoDays: photoDays
            )
        }
    }

    private var memoryFilterMenu: some View {
        let selected = selectedMemoryFilter != .all
        return TrailingMenuButton(
            identifier: "filter.memory",
            alignment: .leadingClamped,
            style: .plain
        ) {
            TrailingMenuItem.action(
                title: String(localized: "All memories"),
                isSelected: selectedMemoryFilter == .all
            ) {
                memoryFilterRaw = LibraryMemoryFilter.all.rawValue
            }
            TrailingMenuItem.action(
                title: String(localized: "Written"),
                isSelected: selectedMemoryFilter == .hasMemory
            ) {
                memoryFilterRaw = LibraryMemoryFilter.hasMemory.rawValue
            }
            TrailingMenuItem.action(
                title: String(localized: "Not written yet"),
                isSelected: selectedMemoryFilter == .noMemory
            ) {
                memoryFilterRaw = LibraryMemoryFilter.noMemory.rawValue
            }
            TrailingMenuItem.divider
            TrailingMenuItem.action(
                title: String(localized: "Partner wrote a few words", table: "MainWindow"),
                isSelected: selectedMemoryFilter == .partnerWrote
            ) {
                memoryFilterRaw = LibraryMemoryFilter.partnerWrote.rawValue
            }
            TrailingMenuItem.action(
                title: String(localized: "Both wrote", table: "MainWindow"),
                isSelected: selectedMemoryFilter == .bothWrote
            ) {
                memoryFilterRaw = LibraryMemoryFilter.bothWrote.rawValue
            }
        } label: {
            filterMenuTitle(String(localized: "Memory"), systemImage: "quote.bubble", selected: selected)
                .paperChip(selected: selected)
        }
    }

    private func filterMenuTitle(_ label: String, systemImage: String, selected: Bool, showsChevron: Bool = true) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .imageScale(.small)
                .accessibilityHidden(true)
            Text(label)
                .fontWeight(selected ? .semibold : .regular)
            if showsChevron {
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(selected ? LibraryPalette.accent : LibraryPalette.ink)
    }

    private func filterChip(_ text: String, tint: Color = LibraryPalette.accent, remove: @escaping () -> Void) -> some View {
        Button(action: remove) {
            HStack(spacing: 5) {
                Text(text)
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(tint, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "Remove filter: \(text)", table: "MainWindow"))
    }

}

/// Quiet bar at the top of the Moments grid while one or more filters are on,
/// showing each active condition as a removable pill (`×`) plus a one-click
/// Clear action. Renders nothing while no filter is active so the home grid
/// stays completely uncluttered.
struct LibraryActiveFiltersBar: View {
    private let filters = LibraryFilterState.shared

    private var hasActiveFilters: Bool {
        LibraryFilterKeys.activeFilterCount(
            typeRaw: filters.typeRaw,
            fromDateInterval: filters.fromDateInterval,
            toDateInterval: filters.toDateInterval,
            placeFilterID: filters.placeFilterID,
            tripFilterKey: filters.tripFilterKey,
            memoryFilterRaw: filters.memoryFilterRaw,
            personFilterID: filters.personFilterID
        ) > 0
    }

    var body: some View {
        if hasActiveFilters {
            LibraryActiveFiltersBarContent()
        }
    }
}

private struct LibraryActiveFiltersBarContent: View {
    @Environment(LibraryStore.self) private var store
    @Query(sort: \Person.name) private var people: [Person]
    @Query(sort: \Trip.id) private var allTrips: [Trip]
    @Bindable private var filters = LibraryFilterState.shared
    @State private var options = LibraryFilterOptionSet()

    private var optionsKey: Int {
        _ = PrivateChapterNameStore.shared.revision
        return LibraryFilterOptionsCache.key(revision: store.revision, trips: allTrips)
    }
    private var sourceKey: Int {
        _ = PrivateChapterNameStore.shared.revision
        return LibraryFilterOptionsCache.sourceKey(photoFaceRevision: store.photoFaceRevision, trips: allTrips)
    }

    var body: some View {
        let decoded = LibraryFilterKeys.decodeType(filters.typeRaw)
        let personIDs = LibraryFilterKeys.decodePersonIDs(filters.personFilterID)
        let selectedPeople = personIDs.isEmpty ? [] : people.filter { personIDs.contains($0.id) }
        let selectedMemory = LibraryMemoryFilter(rawValue: filters.memoryFilterRaw) ?? .all
        let placeName = filters.placeFilterID.isEmpty ? nil : options.places.first(where: { $0.id == filters.placeFilterID })?.name
        let tripName = filters.tripFilterKey.isEmpty ? nil : (options.tripNames[filters.tripFilterKey] ?? filters.tripFilterKey)
        let dateLabel = LibraryFilterChips.rawDateLabel(from: filters.fromDateInterval, to: filters.toDateInterval, modeRaw: filters.dateModeRaw)

        let personRelations = selectedPeople.isEmpty ? PersonRelations(stored: [:]) : PeopleRelationStore.relations()

        HStack(alignment: .center, spacing: 12) {
            FlowLayout(spacing: 8) {
                ForEach(selectedPeople, id: \.id) { person in
                    let isPartner = personRelations.relation(of: person.id)?.role == .partner
                    ActiveFilterPill(
                        label: person.name ?? String(localized: "Unnamed person"),
                        systemImage: "person.fill",
                        tint: isPartner ? Paper.partner : Paper.accent
                    ) {
                        var remaining = personIDs
                        remaining.remove(person.id)
                        filters.personFilterID = LibraryFilterKeys.encodePersonIDs(remaining)
                    }
                    .accessibilityIdentifier("library.activeFilters.person.\(person.id)")
                }
                if decoded.favoritesOnly {
                    ActiveFilterPill(label: String(localized: "Favorites"), systemImage: "heart.fill", tint: Paper.accent) {
                        filters.typeRaw = LibraryFilterKeys.encodeType(mediaType: decoded.mediaType, favoritesOnly: false)
                    }
                    .accessibilityIdentifier("library.activeFilters.favorites")
                }
                if decoded.mediaType != .all {
                    ActiveFilterPill(label: LibraryFilterChips.typeLabel(decoded.mediaType), systemImage: "photo.on.rectangle", tint: Paper.accent) {
                        filters.typeRaw = LibraryFilterKeys.encodeType(mediaType: .all, favoritesOnly: decoded.favoritesOnly)
                    }
                    .accessibilityIdentifier("library.activeFilters.type")
                }
                if let placeName {
                    ActiveFilterPill(label: placeName, systemImage: "mappin.and.ellipse", tint: Paper.accent) {
                        filters.placeFilterID = ""
                    }
                    .accessibilityIdentifier("library.activeFilters.place")
                }
                if let tripName {
                    ActiveFilterPill(label: tripName, systemImage: "airplane.departure", tint: Paper.accent) {
                        filters.tripFilterKey = ""
                    }
                    .accessibilityIdentifier("library.activeFilters.trip")
                }
                if let dateLabel {
                    ActiveFilterPill(label: dateLabel, systemImage: "calendar", tint: Paper.accent) {
                        filters.fromDateInterval = 0
                        filters.toDateInterval = 0
                    }
                    .accessibilityIdentifier("library.activeFilters.date")
                }
                if selectedMemory != .all {
                    ActiveFilterPill(
                        label: LibraryFilterChips.memoryFilterLabel(selectedMemory),
                        systemImage: "quote.bubble",
                        tint: selectedMemory == .partnerWrote ? Paper.partner : Paper.accent
                    ) {
                        filters.memoryFilterRaw = LibraryMemoryFilter.all.rawValue
                    }
                    .accessibilityIdentifier("library.activeFilters.memory")
                }
            }
            Spacer(minLength: 8)
            Button(String(localized: "Clear filters")) { filters.clearFilters() }
                .buttonStyle(.link)
                .foregroundStyle(Paper.muted)
                .font(.callout)
                .accessibilityIdentifier("library.activeFilters.clear")
        }
        .padding(.horizontal, PaperMetrics.screenInset)
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Paper.line).frame(height: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library.activeFilters")
        .onChange(of: optionsKey, initial: true) {
            options = LibraryFilterOptionsCache.options(store: store, trips: allTrips, key: optionsKey, sourceKey: sourceKey)
        }
    }
}

private struct ActiveFilterPill: View {
    let label: String
    let systemImage: String
    let tint: Color
    let remove: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: remove) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.caption)
                    .accessibilityHidden(true)
                Text(label)
                    .font(.callout)
                    .lineLimit(1)
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(tint.opacity(0.75))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(tint.opacity(isHovering ? 0.16 : 0.10), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityLabel(String(localized: "Remove filter: \(label)", table: "MainWindow"))
    }
}

/// Where the Library filters are kept. Every screen that filters by them
/// reads the same keys, so they stay in step.
enum LibraryFilterKeys {
    static let type = "moments.library.type"
    static let fromDate = "moments.library.fromDate"
    static let toDate = "moments.library.toDate"
    static let place = "moments.library.place"
    static let trip = "moments.library.trip"
    static let memory = "moments.library.memory"
    static let person = "moments.library.person"
    /// Date filter as picked: a day, a range, after/before a day, a month or a
    /// year. The engine only reads fromDate/toDate; this names the choice.
    static let dateMode = "moments.library.dateMode"
    static let query = "moments.library.query"

    /// Clears every filter, the media type and the search on every screen.
    static func clearAll(_ defaults: UserDefaults = .standard) {
        for key in [type, fromDate, toDate, place, trip, memory, person, dateMode, query] {
            defaults.removeObject(forKey: key)
        }
    }

    private static let favoritesSuffix = "+favorites"
    private static let personSeparator = "\n"

    /// Decodes the stored media-type string into `(mediaType, favoritesOnly)`.
    /// Retired bare values (`"favorite"`, `"screenshot"`) still count as All
    /// without favorites so older defaults never unexpectedly hide photos.
    static func decodeType(_ raw: String) -> (mediaType: LibraryMediaTypeFilter, favoritesOnly: Bool) {
        if raw.hasSuffix(favoritesSuffix) {
            let baseRaw = String(raw.dropLast(favoritesSuffix.count))
            let parsed = LibraryMediaTypeFilter(rawValue: baseRaw) ?? .all
            let type: LibraryMediaTypeFilter = LibraryFilterChips.typeChoices.contains(parsed) ? parsed : .all
            return (type, true)
        }
        let storedType: LibraryMediaTypeFilter = LibraryMediaTypeFilter(rawValue: raw) ?? .all
        let type: LibraryMediaTypeFilter = LibraryFilterChips.typeChoices.contains(storedType) ? storedType : .all
        return (type, false)
    }

    /// Encodes `(mediaType, favoritesOnly)` into `LibraryFilterKeys.type` so
    /// all screens observing `LibraryFilterKeys.type` react together.
    static func encodeType(mediaType: LibraryMediaTypeFilter, favoritesOnly: Bool) -> String {
        let normalized: LibraryMediaTypeFilter = LibraryFilterChips.typeChoices.contains(mediaType) ? mediaType : .all
        return favoritesOnly ? normalized.rawValue + favoritesSuffix : normalized.rawValue
    }

    /// Decodes one or more newline-separated person IDs from `LibraryFilterKeys.person`.
    static func decodePersonIDs(_ raw: String) -> Set<String> {
        guard !raw.isEmpty else { return [] }
        return Set(
            raw.split(separator: "\n", omittingEmptySubsequences: true)
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
    }

    /// Encodes selected person IDs into `LibraryFilterKeys.person`; a single ID
    /// encodes as itself for full backward compatibility.
    static func encodePersonIDs(_ ids: Set<String>) -> String {
        ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .sorted()
            .joined(separator: personSeparator)
    }

    /// Toggles `personID` in the stored multi-person string.
    static func togglingPerson(_ personID: String, in raw: String) -> String {
        var ids: Set<String> = decodePersonIDs(raw)
        if ids.contains(personID) {
            ids.remove(personID)
        } else {
            ids.insert(personID)
        }
        return encodePersonIDs(ids)
    }

    /// Counts active filter dimensions shown on the toolbar Filter badge.
    static func activeFilterCount(
        typeRaw: String,
        fromDateInterval: Double,
        toDateInterval: Double,
        placeFilterID: String,
        tripFilterKey: String,
        memoryFilterRaw: String,
        personFilterID: String
    ) -> Int {
        let decoded = decodeType(typeRaw)
        let memory: LibraryMemoryFilter = LibraryMemoryFilter(rawValue: memoryFilterRaw) ?? .all
        return [
            decoded.mediaType != .all,
            decoded.favoritesOnly,
            fromDateInterval != 0 || toDateInterval != 0,
            !placeFilterID.isEmpty,
            !tripFilterKey.isEmpty,
            memory != .all,
            !decodePersonIDs(personFilterID).isEmpty,
        ].filter { $0 }.count
    }

    /// The criteria the stored choices stand for. A retired bare media type
    /// (`favorite`, `screenshot`) still counts as All.
    static func criteria(
        query: String,
        typeRaw: String,
        fromDateInterval: Double,
        toDateInterval: Double,
        placeFilterID: String,
        tripFilterKey: String,
        memoryFilterRaw: String,
        personFilterID: String
    ) -> LibraryFilterCriteria {
        let decoded = decodeType(typeRaw)
        return LibraryFilterCriteria(
            fromDate: fromDateInterval == 0 ? nil : Date(timeIntervalSince1970: fromDateInterval),
            toDate: toDateInterval == 0 ? nil : Date(timeIntervalSince1970: toDateInterval),
            placeID: placeFilterID.isEmpty ? nil : placeFilterID,
            mediaType: decoded.mediaType,
            favoritesOnly: decoded.favoritesOnly,
            tripKey: tripFilterKey.isEmpty ? nil : tripFilterKey,
            memoryFilter: LibraryMemoryFilter(rawValue: memoryFilterRaw) ?? .all,
            personIDs: decodePersonIDs(personFilterID),
            searchText: query
        )
    }
}

/// Publishes the ids that pass the Library filters into `SelectionModel`
/// for screens other than the Library (the Library publishes its own while
/// it is open), or `nil` while no filter or search is on. Put it in the
/// background of a screen that reads them.
struct LibraryFilterPublisher: View {
    @Environment(SelectionModel.self) private var selection
    @Environment(LibraryStore.self) private var store
    @Environment(\.modelContext) private var modelContext

    /// The view is dropped when the page is left, so keep the last result across visits.
    @MainActor private static var lastPublished: (key: Int, visible: Set<String>?)?

    private var items: [MediaItem] { store.items }
    @Query(sort: \Person.name) private var people: [Person]
    /// What the photo facts are kept up to date by, as on the Library page.
    @Query(sort: \Memory.updatedAt) private var memoryRecords: [Memory]
    @Query(sort: \PlaceOverride.id) private var placeOverrides: [PlaceOverride]

    private let filters = LibraryFilterState.shared
    private var typeRaw: String { filters.typeRaw }
    private var fromDateInterval: Double { filters.fromDateInterval }
    private var toDateInterval: Double { filters.toDateInterval }
    private var placeFilterID: String { filters.placeFilterID }
    private var tripFilterKey: String { filters.tripFilterKey }
    private var memoryFilterRaw: String { filters.memoryFilterRaw }
    private var personFilterID: String { filters.personFilterID }
    private var query: String { filters.query }
    /// A page with the Filter button but no search field (a chapter's page)
    /// leaves the search out, which nothing there would show or clear.
    var ignoresSearch = false
    private var searchQuery: String { ignoresSearch ? "" : query }

    private var criteria: LibraryFilterCriteria {
        LibraryFilterKeys.criteria(
            query: searchQuery,
            typeRaw: typeRaw,
            fromDateInterval: fromDateInterval,
            toDateInterval: toDateInterval,
            placeFilterID: placeFilterID,
            tripFilterKey: tripFilterKey,
            memoryFilterRaw: memoryFilterRaw,
            personFilterID: personFilterID
        )
    }

    private var key: Int {
        var hasher = Hasher()
        hasher.combine(searchQuery)
        hasher.combine(typeRaw)
        hasher.combine(fromDateInterval)
        hasher.combine(toDateInterval)
        hasher.combine(placeFilterID)
        hasher.combine(tripFilterKey)
        hasher.combine(memoryFilterRaw)
        hasher.combine(personFilterID)
        // Search and the memory filter read notes and trip names, which change
        // without touching the item; only follow them when they matter.
        let readsText = !searchQuery.isEmpty || memoryFilterRaw != LibraryMemoryFilter.all.rawValue
        if !searchQuery.isEmpty { hasher.combine(PrivateChapterNameStore.shared.revision) }
        hasher.combine(store.photoFaceRevision)
        // A place filter and search read place names.
        if !placeFilterID.isEmpty || !searchQuery.isEmpty { hasher.combine(store.placeRevision) }
        if !searchQuery.isEmpty {
            // A search reads people's names and relations too.
            for person in people {
                hasher.combine(person.id)
                hasher.combine(person.name)
                hasher.combine(person.hidden)
            }
            hasher.combine(store.relationRevision)
            // And everything written: comments, notes, day, trip and place memories.
            hasher.combine(store.writtenTextRevision)
            hasher.combine(store.groupSourcesRevision)
        }
        if readsText {
            // A save of a memory or a chapter moves this; the photos are not
            // read. The memory rows' stamps are what the photo facts forget
            // a photo by, so an edit seen there is seen here too.
            hasher.combine(store.writtenTextRevision)
            for memory in memoryRecords {
                hasher.combine(memory.id)
                hasher.combine(memory.mediaID)
                hasher.combine(memory.updatedAt)
                hasher.combine(memory.revision)
            }
        }
        return hasher.finalize()
    }

    var body: some View {
        Color.clear
            .accessibilityHidden(true)
            .task(id: key) {
                // Taken before anything is read: these are the inputs this run
                // uses, and a change during the work must not be stored under
                // a newer key.
                let taskKey: Int = key
                if let cached = Self.lastPublished, cached.key == taskKey {
                    if selection.visibleItemIDs != cached.visible { selection.visibleItemIDs = cached.visible }
                    if selection.libraryFiltersActive != (cached.visible != nil) { selection.libraryFiltersActive = cached.visible != nil }
                    #if DEBUG
                    PageProbe.tally("filter publisher reused last result")
                    #endif
                    return
                }
                // Nothing picked: nothing to narrow, so every photo shows.
                let visible: Set<String>?
                if criteria.isFiltered {
                    let personIndex: [String: Set<String>] = store.personIDsByPhoto()
                    let searchMatches: Set<String>? = LibrarySearchIndex.matchingIDs(
                        query: criteria.searchText,
                        store: store,
                        people: people,
                        personIndex: personIndex,
                        context: modelContext
                    )
                    let currentCriteria: LibraryFilterCriteria = criteria
                    // Kept facts may not show an edit not saved yet; the
                    // models do, so while one waits the models are read.
                    if LibraryRegroupEngine.canRun(criteria: currentCriteria, searchMatches: searchMatches), !store.hasUnsavedEdits {
                        // Each photo's facts, kept across pages and read from
                        // the photo replica's records where it has them; the
                        // filters then run off the main thread.
                        guard let facts = await LibraryPhotoFactsCache.shared.facts(
                            store: store,
                            memories: memoryRecords,
                            overrides: placeOverrides,
                            favoritesMatter: currentCriteria.favoritesOnly
                        ) else { return }
                        // An edit made during the read: the next key change
                        // (its save) runs this again.
                        let authorIDs = currentCriteria.memoryFilter.needsAuthorSplit
                            ? LibraryRegroupEngine.authorMemoryMediaIDs(from: memoryRecords)
                            : nil
                        let input = LibraryRegroupEngine.Input(
                            items: facts.regular,
                            screenshots: [],
                            scopeIDs: nil,
                            criteria: currentCriteria,
                            editingItemID: nil,
                            personIDsByMediaID: personIndex,
                            searchMatches: searchMatches,
                            places: LibraryPhotoFactsCache.shared.places,
                            tripNames: [:],
                            stackIndex: .empty,
                            calendar: .current,
                            ownMemoryMediaIDs: authorIDs?.own,
                            partnerMemoryMediaIDs: authorIDs?.partner
                        )
                        let passed: Set<String>? = await Task.detached(priority: .userInitiated) { () -> Set<String>? in
                            LibraryRegroupEngine.publishedIDs(input)
                        }.value
                        guard let passed, !Task.isCancelled else { return }
                        visible = passed
                    } else {
                        let passed: [MediaItem] = LibraryFilterEngine.publishedItems(items, by: currentCriteria, personIDsByMediaID: personIndex, searchMatches: searchMatches)
                        visible = Set(passed.map(\.id))
                    }
                } else {
                    visible = nil
                }
                if selection.visibleItemIDs != visible { selection.visibleItemIDs = visible }
                if selection.libraryFiltersActive != (visible != nil) { selection.libraryFiltersActive = visible != nil }
                Self.lastPublished = (taskKey, visible)
                #if DEBUG
                PageProbe.tally("filter publisher filtered")
                #endif
            }
    }
}

/// The one way into the filters, on every page: a Filter button in the
/// toolbar, right of the page's +. It opens the chips in a popover and shows
/// how many are on.
struct LibraryFilterToolbarButton: View {
    var compact = false
    private let filters = LibraryFilterState.shared
    @Environment(ClampedPopoverState.self) private var filterPopover: ClampedPopoverState?

    private var activeCount: Int {
        LibraryFilterKeys.activeFilterCount(
            typeRaw: filters.typeRaw,
            fromDateInterval: filters.fromDateInterval,
            toDateInterval: filters.toDateInterval,
            placeFilterID: filters.placeFilterID,
            tripFilterKey: filters.tripFilterKey,
            memoryFilterRaw: filters.memoryFilterRaw,
            personFilterID: filters.personFilterID
        )
    }

    var body: some View {
        Button {
            filterPopover?.toggle(triggerIdentifier: "toolbar.filter")
        } label: {
            if compact && activeCount == 0 {
                Image(systemName: "line.3.horizontal.decrease")
                    .foregroundStyle(Paper.ink)
            } else {
                Label(
                    compact
                        ? "\(activeCount)"
                        : (activeCount == 0 ? String(localized: "Filter") : String(format: String(localized: "Filter (%lld)"), activeCount)),
                    systemImage: "line.3.horizontal.decrease"
                )
                .labelStyle(.titleAndIcon)
                .foregroundStyle(activeCount == 0 ? Paper.ink : Paper.accent)
            }
        }
        .help(String(localized: "Filter by place, chapter, date, memory or person"))
        .accessibilityLabel(activeCount == 0 ? String(localized: "Filter") : String(format: String(localized: "Filter (%lld)"), activeCount))
        .accessibilityValue(String(activeCount))
        .accessibilityIdentifier("toolbar.filter")
    }
}

/// Hosts the center-first, window-clamped Filter bar popover inside the main
/// window so it stays at least 16pt inside the window's edges while keeping
/// its pointer arrow aimed straight at the toolbar Filter button.
struct LibraryFilterPopoverOverlay: View {
    @Environment(ClampedPopoverState.self) private var filterPopover
    @Environment(SelectionModel.self) private var selection
    @Environment(LibraryStore.self) private var store
    @Environment(\.modelContext) private var modelContext
    @Environment(\.locale) private var locale

    var body: some View {
        ClampedPopoverOverlay(state: filterPopover) {
            LibraryFilterChips(scrolls: false)
                .fixedSize(horizontal: false, vertical: true)
                .padding(16)
                .environment(store)
                .modelContext(modelContext)
                .environment(\.locale, locale)
        }
        .onChange(of: selection.viewerRequest != nil) { _, opened in
            if opened { filterPopover.dismiss() }
        }
        .onChange(of: selection.mapScope != nil) { _, _ in
            filterPopover.dismiss()
        }
    }
}

/// The shared search and the Filter button for pages other than the
/// Library, which narrow to what the filters leave.
struct CompactLibraryFilters: ViewModifier {
    @Bindable private var filters = LibraryFilterState.shared

    func body(content: Content) -> some View {
        content
            .background { LibraryFilterPublisher() }
            .modifier(LibrarySearchField(query: $filters.query))
            .toolbar {
                ToolbarItem(placement: .primaryAction) { LibraryFilterToolbarButton() }
            }
    }
}

/// The toolbar's search field, on the Library and the pages that share its
/// filters. It says "Search", as search fields do everywhere on the Mac: the
/// list of what it finds did not fit, cut to "Search people, places," in a
/// small window. Once clicked, a line under it says what it finds.
struct LibrarySearchField: ViewModifier {
    @Binding var query: String

    func body(content: Content) -> some View {
        content
            .searchable(text: $query, placement: .toolbar)
            .searchSuggestions {
                // Not a suggestion to pick: a line without a completion
                // takes no clicks. Gone once something is typed.
                if query.isEmpty {
                    Text(String(localized: "Search people, places, chapters, years, memories and replies"))
                        .foregroundStyle(Paper.muted)
                        .accessibilityIdentifier("search.hint")
                }
            }
    }
}

extension View {
    func compactLibraryFilters() -> some View {
        modifier(CompactLibraryFilters())
    }
}
