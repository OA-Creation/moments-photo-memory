import MomentsCore
import SwiftUI

/// Liquid Glass filter sheet rising from the Chapters page (approved mock-ups
/// A6 and N7). Stage 1 includes memory state, favorites only, date and place;
/// people filtering arrives in stage 2.
struct ChaptersFilterSheet: View {
    let entries: [ChapterFilterEntry]
    let initialFilter: ChapterFilter
    let onApply: (ChapterFilter) -> Void
    let onCancel: () -> Void

    private enum Pane: Equatable {
        case main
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
        initialFilter: ChapterFilter,
        onApply: @escaping (ChapterFilter) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.entries = entries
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
                PhoneGlassButton("Back", symbol: "chevron.left", iconOnly: true) {
                    withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
                        pane = .main
                    }
                }
                .accessibilityIdentifier("chapters.filter.back")
            }
        } trailing: {
            PhoneGlassButton("Done", symbol: "checkmark", glass: .prominent, iconOnly: true) {
                onApply(draft)
            }
            .accessibilityIdentifier("chapters.filter.apply")
        }
    }

    private var sheetTitle: LocalizedStringKey {
        switch pane {
        case .main: "Filter"
        case .date: "Date"
        case .place: "Place"
        }
    }

    // MARK: Main pane

    private var mainPane: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Memory")
                    .font(.footnote)
                    .foregroundStyle(Paper.muted)
                    .padding(.horizontal, 4)

                MemorySegmentBar(selection: $draft.memory)
            }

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

                    pickerRow(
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

                    pickerRow(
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

            PhoneActionButton(String(localized: "Show \(previewResult.matchingPhotoCount) photos")) {
                onApply(draft)
            }
            .accessibilityIdentifier("chapters.filter.show")
        }
    }

    private func pickerRow(
        title: LocalizedStringKey,
        value: String,
        isSelected: Bool,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(Paper.ink)
                Spacer(minLength: 8)
                Text(value)
                    .font(.body)
                    .foregroundStyle(isSelected ? Paper.accent : Paper.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Paper.muted)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }

    // MARK: Date & place choice panes

    private var datePickerPane: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 0) {
                choiceRow(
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
                    choiceRow(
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
                choiceRow(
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
                    choiceRow(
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

    private func choiceRow(
        label: String,
        selected: Bool,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(label)
                    .font(.body)
                    .foregroundStyle(Paper.ink)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Paper.accent)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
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
}

/// Warm-paper three-segment control for the Memory filter row (A6 / N7).
private struct MemorySegmentBar: View {
    @Binding var selection: ChapterMemoryFilter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 4) {
            ForEach(ChapterMemoryFilter.allCases, id: \.self) { (option: ChapterMemoryFilter) in
                let selected: Bool = selection == option
                Button {
                    withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                        selection = option
                    }
                } label: {
                    Text(label(for: option))
                        .font(.subheadline.weight(selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Paper.ink : Paper.muted)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background {
                            if selected {
                                Capsule()
                                    .fill(Paper.raised)
                                    .shadow(color: Paper.shadow.opacity(0.10), radius: 3, y: 1)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("chapters.filter.memory.\(option.rawValue)")
            }
        }
        .padding(4)
        .background(Paper.well, in: Capsule())
    }

    private func label(for option: ChapterMemoryFilter) -> LocalizedStringKey {
        switch option {
        case .all: "All memories"
        case .unwritten: "Not written yet"
        case .written: "Written"
        }
    }
}
