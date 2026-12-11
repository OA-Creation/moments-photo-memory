import MomentsCore
import SwiftUI

/// In-chapter filter sheet (mock-up A6 / N7: optional people multi-select when
/// synced people exist, memory status, favorites, date and place). Uses the
/// same warm-paper segmented bar and chevron picker panes as
/// `ChaptersFilterSheet` on the shared `PhoneSheet` shell.
struct ChapterReadFilterSheet: View {
    struct DayOption: Identifiable, Hashable {
        let key: String
        let date: Date?
        var id: String { key }
    }

    private enum Pane: Equatable {
        case main
        case date
        case place
    }

    let initialFilter: ChapterReadFilter
    let photos: [ChapterReadPhotoInput]
    let people: [PhonePeople.Entry]
    let dayOptions: [DayOption]
    let placeOptions: [String]
    let onApply: (ChapterReadFilter) -> Void

    @Environment(PhonePeople.self) private var phonePeople: PhonePeople?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .caption) private var avatarColumnWidth: CGFloat = 64
    @State private var draft: ChapterReadFilter
    @State private var pane: Pane = .main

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

    private var sheetTitle: LocalizedStringKey {
        switch pane {
        case .main: "Filter"
        case .date: "Date"
        case .place: "Place"
        }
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
        } leading: {
            if pane == .main {
                PhoneGlassButton("Close", symbol: "xmark", iconOnly: true) {
                    dismiss()
                }
                .accessibilityIdentifier("chapter.filter.close")
            } else {
                PhoneGlassButton("Back", symbol: "chevron.backward", iconOnly: true) {
                    withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
                        pane = .main
                    }
                }
                .accessibilityIdentifier("chapter.filter.back")
            }
        } trailing: {
            PhoneGlassButton("Done", symbol: "checkmark", glass: .prominent, iconOnly: true) {
                onApply(draft)
                dismiss()
            }
            .accessibilityIdentifier("chapter.filter.done")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chapter.filterSheet")
    }

    private var mainPane: some View {
        VStack(alignment: .leading, spacing: 20) {
            if !people.isEmpty {
                peopleSection
            }
            memorySection
            otherSection
            PhoneActionButton(String(localized: "Show \(matchingCount) photos")) {
                onApply(draft)
                dismiss()
            }
            .accessibilityIdentifier("chapter.filter.apply")
        }
    }

    private var peopleSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("People")
                .font(.footnote)
                .foregroundStyle(Paper.muted)
                .padding(.horizontal, 4)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(people) { (person: PhonePeople.Entry) in
                        let selected: Bool = draft.personIDs.contains(person.id)
                        Button {
                            withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                                if selected {
                                    draft.personIDs.remove(person.id)
                                } else {
                                    draft.personIDs.insert(person.id)
                                }
                            }
                        } label: {
                            VStack(spacing: 6) {
                                PhoneAvatar(
                                    face: phonePeople?.avatarSwiftUIImage(for: person.id),
                                    size: .row,
                                    selected: selected
                                )
                                .overlay(alignment: .bottomTrailing) {
                                    if selected {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(Paper.accent)
                                            .background(Circle().fill(Paper.raised))
                                            .offset(x: 2, y: 2)
                                            .accessibilityHidden(true)
                                    }
                                }
                                Text(person.name)
                                    .font(.caption)
                                    .foregroundStyle(selected ? Paper.accent : Paper.ink)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.center)
                                    .truncationMode(.tail)
                            }
                            .frame(width: min(avatarColumnWidth, 128))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(person.name)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("chapter.filter.person.\(person.id)")
                    }
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 4)
            }
            .accessibilityIdentifier("chapter.filter.people")
        }
    }

    private var memorySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Memory")
                .font(.footnote)
                .foregroundStyle(Paper.muted)
                .padding(.horizontal, 4)

            ChapterReadMemorySegmentBar(selection: $draft.memory)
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
                    pickerRow(
                        title: "Date",
                        value: dateDisplayText,
                        isSelected: draft.dayKey != nil,
                        identifier: "chapter.filter.date"
                    ) {
                        withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
                            pane = .date
                        }
                    }
                }

                if !placeOptions.isEmpty {
                    Divider()
                        .padding(.leading, 16)
                    pickerRow(
                        title: "Place",
                        value: draft.placeName ?? String(localized: "All"),
                        isSelected: draft.placeName != nil,
                        identifier: "chapter.filter.place"
                    ) {
                        withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
                            pane = .place
                        }
                    }
                }
            }
            .phoneGroup()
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
                Image(systemName: "chevron.forward")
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

    private var datePickerPane: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 0) {
                choiceRow(
                    label: String(localized: "All"),
                    selected: draft.dayKey == nil,
                    identifier: "chapter.filter.choice.all"
                ) {
                    draft.dayKey = nil
                    withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
                        pane = .main
                    }
                }

                ForEach(dayOptions) { (option: DayOption) in
                    Divider()
                        .padding(.leading, 16)
                    choiceRow(
                        label: formatDay(option),
                        selected: draft.dayKey == option.key,
                        identifier: "chapter.filter.choice.date.\(option.key)"
                    ) {
                        draft.dayKey = option.key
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
                    selected: draft.placeName == nil,
                    identifier: "chapter.filter.choice.all"
                ) {
                    draft.placeName = nil
                    withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
                        pane = .main
                    }
                }

                ForEach(placeOptions, id: \.self) { (place: String) in
                    Divider()
                        .padding(.leading, 16)
                    choiceRow(
                        label: place,
                        selected: draft.placeName == place,
                        identifier: "chapter.filter.choice.place"
                    ) {
                        draft.placeName = place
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
}

/// Warm-paper three-segment control matching `ChaptersFilterSheet` (A6 / N7).
private struct ChapterReadMemorySegmentBar: View {
    @Binding var selection: ChapterReadFilter.MemoryMode
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let isAccessibility: Bool = dynamicTypeSize.isAccessibilitySize
        Group {
            if isAccessibility {
                VStack(spacing: 4) {
                    segmentButtons(isAccessibility: true)
                }
                .padding(4)
                .background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
            } else {
                HStack(spacing: 4) {
                    segmentButtons(isAccessibility: false)
                }
                .padding(4)
                .background(Paper.well, in: Capsule())
            }
        }
    }

    @ViewBuilder
    private func segmentButtons(isAccessibility: Bool) -> some View {
        ForEach(ChapterReadFilter.MemoryMode.allCases, id: \.self) { (option: ChapterReadFilter.MemoryMode) in
            let selected: Bool = selection == option
            Button {
                withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                    selection = option
                }
            } label: {
                Text(label(for: option))
                    .font(.subheadline.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Paper.ink : Paper.muted)
                    .lineLimit(isAccessibility ? nil : 2)
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.8)
                    .fixedSize(horizontal: false, vertical: isAccessibility)
                    .frame(maxWidth: .infinity, minHeight: PhoneMetrics.control)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background {
                        if selected {
                            if isAccessibility {
                                RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous)
                                    .fill(Paper.raised)
                                    .shadow(color: Paper.shadow.opacity(0.10), radius: 3, y: 1)
                            } else {
                                Capsule()
                                    .fill(Paper.raised)
                                    .shadow(color: Paper.shadow.opacity(0.10), radius: 3, y: 1)
                            }
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }

    private func label(for option: ChapterReadFilter.MemoryMode) -> LocalizedStringKey {
        switch option {
        case .all: "All memories"
        case .notWrittenYet: "Not written yet"
        case .written: "Written"
        }
    }
}
