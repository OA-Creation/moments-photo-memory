import MomentsCore
import SwiftUI

/// In-chapter filter sheet (mock-up A6 / N7, consolidated on shared
/// `PhoneFilterComponents` in Item 85 B-07 / A-24 / A-19): people multi-select
/// with `"More"` overflow, memory status, media type, favorites, date and place.
/// People, Date and Place push in as subpages of the sheet's own navigation
/// stack and swipe back (maple 2026-12-12).
struct ChapterReadFilterSheet: View {
    struct DayOption: Identifiable, Hashable {
        let key: String
        let date: Date?
        var id: String { key }
    }

    private enum Subpage: Hashable {
        case people
        case date
        case place
    }

    let initialFilter: ChapterReadFilter
    let photos: [ChapterReadPhotoInput]
    let people: [PhonePeople.Entry]
    let dayOptions: [DayOption]
    let placeOptions: [String]
    let onApply: (ChapterReadFilter) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draft: ChapterReadFilter
    @State private var path: [Subpage] = []

    init(
        initialFilter: ChapterReadFilter,
        photos: [ChapterReadPhotoInput],
        people: [PhonePeople.Entry] = [],
        dayOptions: [DayOption],
        placeOptions: [String],
        onApply: @escaping (ChapterReadFilter) -> Void
    ) {
        self.initialFilter = initialFilter
        self.photos = photos
        self.people = people
        self.dayOptions = dayOptions
        self.placeOptions = placeOptions
        self.onApply = onApply
        _draft = State(initialValue: initialFilter)
    }

    private var matchingCount: Int {
        draft.matchingIDs(in: photos).count
    }

    var body: some View {
        PhoneNavigationSheet(path: $path) {
            PhoneSheetPage {
                mainPane
            }
            .navigationTitle("Filter")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .close) {
                        dismiss()
                    }
                    .accessibilityIdentifier("chapter.filter.close")
                }
                if PhoneFilterSheetMetrics.showsResetButton(isMainPane: true, hasActiveFilter: !draft.isEmpty) {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Reset") {
                            withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                                draft.clear()
                            }
                        }
                        .accessibilityIdentifier("chapter.filter.reset")
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                PhoneFilterApplyFooter(
                    matchingCount: matchingCount,
                    primaryIdentifier: "chapter.filter.apply",
                    containerIdentifier: nil
                ) {
                    onApply(draft)
                    dismiss()
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chapter.filterSheet")
        } destination: { (subpage: Subpage) in
            switch subpage {
            case .people:
                PhoneSheetPage { peoplePickerPane }
                    .navigationTitle("People")
            case .date:
                PhoneSheetPage { datePickerPane }
                    .navigationTitle("Date")
            case .place:
                PhoneSheetPage { placePickerPane }
                    .navigationTitle("Place")
            }
        }
    }

    /// Back to the main page after a single choice, as the system's back
    /// button would.
    private func returnToMain() {
        if !path.isEmpty {
            path.removeLast()
        }
    }

    // MARK: Main pane

    private var mainPane: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !people.isEmpty {
                PhoneFilterPeopleSection(
                    people: people,
                    selectedIDs: draft.personIDs,
                    identifierPrefix: "chapter.filter",
                    onToggle: togglePerson(_:),
                    onOpenMore: {
                        path.append(.people)
                    }
                )
            }
            memorySection
            PhoneFilterMediaTypeSection(
                selection: $draft.mediaType,
                identifierPrefix: "chapter.filter"
            )
            otherSection
        }
    }

    private var memorySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Memory")
                .font(.footnote)
                .foregroundStyle(Paper.muted)
                .padding(.horizontal, 4)

            PhoneFilterSegmentBar(
                options: ChapterReadFilter.MemoryMode.allCases,
                selection: $draft.memory,
                label: Self.memoryLabel(for:)
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chapter.filter.memory")
        }
    }

    private var otherSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Other")
                .font(.footnote)
                .foregroundStyle(Paper.muted)
                .padding(.horizontal, 4)

            VStack(alignment: .leading, spacing: 0) {
                Toggle("Favorites only", isOn: $draft.favoritesOnly)
                    .font(.body)
                    .foregroundStyle(Paper.ink)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .accessibilityIdentifier("chapter.filter.favorites")

                if !dayOptions.isEmpty {
                    Divider()
                        .padding(.leading, 16)
                    PhoneFilterPickerRow(
                        title: "Date",
                        value: dateDisplayText,
                        isSelected: draft.dayKey != nil,
                        identifier: "chapter.filter.date"
                    ) {
                        path.append(.date)
                    }
                }

                if !placeOptions.isEmpty {
                    Divider()
                        .padding(.leading, 16)
                    PhoneFilterPickerRow(
                        title: "Place",
                        value: draft.placeName ?? String(localized: "All"),
                        isSelected: draft.placeName != nil,
                        identifier: "chapter.filter.place"
                    ) {
                        path.append(.place)
                    }
                }
            }
            .phoneGroup()
        }
    }

    // MARK: Subpages

    private var peoplePickerPane: some View {
        PhoneFilterPeoplePickerPane(
            people: people,
            selectedIDs: draft.personIDs,
            identifierPrefix: "chapter.filter",
            onClearAll: {
                withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                    draft.personIDs.removeAll()
                }
            },
            onToggle: togglePerson(_:)
        )
    }

    private func togglePerson(_ id: String) {
        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
            if draft.personIDs.contains(id) {
                draft.personIDs.remove(id)
            } else {
                draft.personIDs.insert(id)
            }
        }
    }

    private var datePickerPane: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 0) {
                PhoneFilterChoiceRow(
                    label: String(localized: "All"),
                    selected: draft.dayKey == nil,
                    identifier: "chapter.filter.choice.all"
                ) {
                    draft.dayKey = nil
                    returnToMain()
                }

                ForEach(dayOptions) { (option: DayOption) in
                    Divider()
                        .padding(.leading, 16)
                    PhoneFilterChoiceRow(
                        label: formatDay(option),
                        selected: draft.dayKey == option.key,
                        identifier: "chapter.filter.choice.date.\(option.key)"
                    ) {
                        draft.dayKey = option.key
                        returnToMain()
                    }
                }
            }
            .phoneGroup()
        }
    }

    private var placePickerPane: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 0) {
                PhoneFilterChoiceRow(
                    label: String(localized: "All"),
                    selected: draft.placeName == nil,
                    identifier: "chapter.filter.choice.all"
                ) {
                    draft.placeName = nil
                    returnToMain()
                }

                ForEach(placeOptions, id: \.self) { (place: String) in
                    Divider()
                        .padding(.leading, 16)
                    PhoneFilterChoiceRow(
                        label: place,
                        selected: draft.placeName == place,
                        identifier: "chapter.filter.choice.place"
                    ) {
                        draft.placeName = place
                        returnToMain()
                    }
                }
            }
            .phoneGroup()
        }
    }

    private var dateDisplayText: String {
        guard let key = draft.dayKey else { return String(localized: "All") }
        guard let option = dayOptions.first(where: { (entry: DayOption) -> Bool in entry.key == key }) else {
            return key
        }
        return formatDay(option)
    }

    private func formatDay(_ option: DayOption) -> String {
        guard let date = option.date else { return option.key }
        return date.formatted(.dateTime.month().day().locale(locale))
    }

    private static func memoryLabel(for option: ChapterReadFilter.MemoryMode) -> LocalizedStringKey {
        switch option {
        case .all: "All memories"
        case .notWrittenYet: "Not written yet"
        case .written: "Written"
        }
    }
}
