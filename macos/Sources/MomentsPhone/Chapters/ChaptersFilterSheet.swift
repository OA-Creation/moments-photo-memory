import MomentsCore
import SwiftUI

/// Liquid Glass filter sheet rising from the Chapters and Moments pages
/// (approved mock-ups A6 and N7, consolidated in Item 85 B-07 / A-24 / A-19).
/// Includes people multi-select (when synced people exist), memory state,
/// media type, favorites only, date and place. People, Date and Place push in
/// as subpages of the sheet's own navigation stack and swipe back (maple
/// 2026-12-12).
struct ChaptersFilterSheet: View {
    let entries: [ChapterFilterEntry]
    let people: [PhonePeople.Entry]
    let initialFilter: ChapterFilter
    let onApply: (ChapterFilter) -> Void
    let onCancel: () -> Void

    enum Subpage: Hashable {
        case people
        case date
        case place
    }

    @State private var draft: ChapterFilter
    @State private var path: [Subpage]
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        entries: [ChapterFilterEntry],
        people: [PhonePeople.Entry] = [],
        initialFilter: ChapterFilter,
        initialSubpage: Subpage? = nil,
        onApply: @escaping (ChapterFilter) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.entries = entries
        self.people = people
        self.initialFilter = initialFilter
        self.onApply = onApply
        self.onCancel = onCancel
        _draft = State(initialValue: initialFilter)
        _path = State(initialValue: Self.initialPath(for: initialSubpage))
    }

    static func initialPath(for subpage: Subpage?) -> [Subpage] {
        subpage.map { [$0] } ?? []
    }

    private var previewResult: ChapterFilterResult {
        draft.evaluate(entries: entries, calendar: calendar)
    }

    private var availableDates: [ChapterDateScope] {
        ChapterFilter.availableDates(in: entries, calendar: calendar)
    }

    private var availablePlaces: [String] {
        ChapterFilter.availablePlaces(in: entries)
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
                        onCancel()
                    }
                    .accessibilityIdentifier("chapters.filter.close")
                }
                if PhoneFilterSheetMetrics.showsResetButton(isMainPane: true, hasActiveFilter: draft.isActive) {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Reset") {
                            withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                                draft.clear()
                            }
                        }
                        .accessibilityIdentifier("chapters.filter.reset")
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                PhoneFilterApplyFooter(
                    matchingCount: previewResult.matchingPhotoCount,
                    primaryIdentifier: "chapters.filter.show",
                    containerIdentifier: "chapters.filter.apply"
                ) {
                    onApply(draft)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chapters.filter.sheet")
        } destination: { (subpage: Subpage) in
            switch subpage {
            case .people:
                PhoneSheetPage { peoplePickerPane }
                    .navigationTitle("People")
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button(String(localized: "Done")) {
                                onApply(draft)
                            }
                            .fontWeight(.semibold)
                            .accessibilityIdentifier("chapters.filter.people.done")
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("chapters.filter.people.subpage")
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
                    identifierPrefix: "chapters.filter",
                    onToggle: togglePerson(_:),
                    onOpenMore: {
                        path.append(.people)
                    }
                )
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("Memory")
                    .font(.footnote)
                    .foregroundStyle(Paper.muted)
                    .padding(.horizontal, 4)

                PhoneFilterSegmentBar(
                    options: ChapterMemoryFilter.allCases,
                    selection: $draft.memory,
                    label: Self.memoryLabel(for:),
                    identifier: { (option: ChapterMemoryFilter) -> String in
                        "chapters.filter.memory.\(option.rawValue)"
                    }
                )
            }

            PhoneFilterMediaTypeSection(
                selection: $draft.mediaType,
                identifierPrefix: "chapters.filter"
            )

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
                        .accessibilityIdentifier("chapters.filter.favorites")

                    Divider()
                        .padding(.leading, 16)

                    PhoneFilterPickerRow(
                        title: "Date",
                        value: dateDisplayText,
                        isSelected: draft.date != nil,
                        identifier: "chapters.filter.date"
                    ) {
                        path.append(.date)
                    }

                    Divider()
                        .padding(.leading, 16)

                    PhoneFilterPickerRow(
                        title: "Place",
                        value: draft.place ?? String(localized: "All"),
                        isSelected: draft.place != nil,
                        identifier: "chapters.filter.place"
                    ) {
                        path.append(.place)
                    }
                }
                .phoneGroup()
            }
        }
    }

    // MARK: Subpages

    private var peoplePickerPane: some View {
        PhoneFilterPeoplePickerPane(
            people: people,
            selectedIDs: draft.personIDs,
            identifierPrefix: "chapters.filter",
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
                    selected: draft.date == nil,
                    identifier: "chapters.filter.choice.all"
                ) {
                    draft.date = nil
                    returnToMain()
                }

                ForEach(availableDates) { (scope: ChapterDateScope) in
                    Divider()
                        .padding(.leading, 16)
                    PhoneFilterChoiceRow(
                        label: format(scope),
                        selected: draft.date == scope,
                        identifier: "chapters.filter.choice.date.\(scope.id)"
                    ) {
                        draft.date = scope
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
                    selected: draft.place == nil,
                    identifier: "chapters.filter.choice.all"
                ) {
                    draft.place = nil
                    returnToMain()
                }

                ForEach(availablePlaces, id: \.self) { (place: String) in
                    Divider()
                        .padding(.leading, 16)
                    PhoneFilterChoiceRow(
                        label: place,
                        selected: draft.place == place,
                        identifier: "chapters.filter.choice.place"
                    ) {
                        draft.place = place
                        returnToMain()
                    }
                }
            }
            .phoneGroup()
        }
    }

    private var dateDisplayText: String {
        guard let scope = draft.date else { return String(localized: "All") }
        return format(scope)
    }

    private func format(_ scope: ChapterDateScope) -> String {
        guard let date = scope.referenceDate(in: calendar) else {
            return "\(scope.year)-\(scope.month)"
        }
        return date.formatted(.dateTime.year().month(.wide).locale(locale))
    }

    private static func memoryLabel(for option: ChapterMemoryFilter) -> LocalizedStringKey {
        switch option {
        case .all: "All memories"
        case .unwritten: "Not written yet"
        case .written: "Written"
        }
    }
}
