import MomentsCore
import SwiftUI

/// Liquid Glass filter sheet rising from the Chapters and Moments pages
/// (approved mock-ups A6 and N7, consolidated in Item 85 B-07 / A-24 / A-19).
/// Includes people multi-select (when synced people exist), memory state,
/// media type, favorites only, date and place.
struct ChaptersFilterSheet: View {
    let entries: [ChapterFilterEntry]
    let people: [PhonePeople.Entry]
    let initialFilter: ChapterFilter
    let onApply: (ChapterFilter) -> Void
    let onCancel: () -> Void

    private enum Pane: Equatable {
        case main
        case people
        case date
        case place
    }

    @State private var draft: ChapterFilter
    @State private var pane: Pane = .main
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        entries: [ChapterFilterEntry],
        people: [PhonePeople.Entry] = [],
        initialFilter: ChapterFilter,
        onApply: @escaping (ChapterFilter) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.entries = entries
        self.people = people
        self.initialFilter = initialFilter
        self.onApply = onApply
        self.onCancel = onCancel
        _draft = State(initialValue: initialFilter)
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
        PhoneSheet(sheetTitle) {
            VStack(alignment: .leading, spacing: 0) {
                switch pane {
                case .main:
                    mainPane
                case .people:
                    peoplePickerPane
                case .date:
                    datePickerPane
                case .place:
                    placePickerPane
                }
            }
            .transition(.opacity)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chapters.filter.sheet")
        } leading: {
            if pane == .main {
                PhoneGlassButton("Close", symbol: "xmark", iconOnly: true) {
                    onCancel()
                }
                .accessibilityIdentifier("chapters.filter.close")
            } else {
                PhoneGlassButton("Back", symbol: "chevron.backward", iconOnly: true) {
                    withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
                        pane = .main
                    }
                }
                .accessibilityIdentifier("chapters.filter.back")
            }
        } trailing: {
            if PhoneFilterSheetMetrics.showsResetButton(isMainPane: pane == .main, hasActiveFilter: draft.isActive) {
                PhoneFilterResetButton(identifier: "chapters.filter.reset") {
                    withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                        draft.clear()
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if PhoneFilterSheetMetrics.showsApplyFooter(isMainPane: pane == .main) {
                PhoneFilterApplyFooter(
                    matchingCount: previewResult.matchingPhotoCount,
                    primaryIdentifier: "chapters.filter.show",
                    containerIdentifier: "chapters.filter.apply"
                ) {
                    onApply(draft)
                }
            }
        }
    }

    private var sheetTitle: LocalizedStringKey {
        switch pane {
        case .main: "Filter"
        case .people: "People"
        case .date: "Date"
        case .place: "Place"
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
                        withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
                            pane = .people
                        }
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
                        withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
                            pane = .date
                        }
                    }

                    Divider()
                        .padding(.leading, 16)

                    PhoneFilterPickerRow(
                        title: "Place",
                        value: draft.place ?? String(localized: "All"),
                        isSelected: draft.place != nil,
                        identifier: "chapters.filter.place"
                    ) {
                        withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
                            pane = .place
                        }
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
                    withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
                        pane = .main
                    }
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
                        withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
                            pane = .main
                        }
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
                    withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
                        pane = .main
                    }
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
                        withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
                            pane = .main
                        }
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
