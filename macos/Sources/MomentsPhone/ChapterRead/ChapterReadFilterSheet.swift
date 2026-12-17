import MomentsCore
import SwiftUI

/// In-chapter filter sheet (mock-up A6 / N7, native `List(.insetGrouped)` in
/// Line 2-C C3): people multi-select with `"More"` overflow, memory status
/// (including Mac parity filters `"Partner wrote a few words"` and `"Both
/// wrote"`), media type, favorites, date and place. People, Date and Place push
/// in as subpages of the sheet's own navigation stack and swipe back.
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
    @Environment(PhonePeople.self) private var phonePeople: PhonePeople?
    @ScaledMetric(relativeTo: .caption) private var avatarColumnWidth: CGFloat = 64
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
            mainList
                .accessibilityIdentifier("chapter.filterSheet")
                .navigationTitle("Filter")
                .navigationBarTitleDisplayMode(.inline)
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
                    .background {
                        Paper.raised.ignoresSafeArea(edges: .bottom)
                    }
                }
        } destination: { (subpage: Subpage) in
            switch subpage {
            case .people:
                peoplePickerList
                    .navigationTitle("People")
                    .navigationBarTitleDisplayMode(.inline)
            case .date:
                datePickerList
                    .navigationTitle("Date")
                    .navigationBarTitleDisplayMode(.inline)
            case .place:
                placePickerList
                    .navigationTitle("Place")
                    .navigationBarTitleDisplayMode(.inline)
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

    // MARK: Main grouped list

    private var mainList: some View {
        List {
            if !people.isEmpty {
                peopleSection
            }
            memorySection
            typeSection
            otherSection
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        .contentMargins(.top, 4, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .background { Paper.raised.opacity(0.75).ignoresSafeArea() }
    }

    private var peopleSection: some View {
        let layout = PhoneFilterSheetMetrics.inlinePeopleVisibleCount(totalCount: people.count)
        let visiblePeople: [PhonePeople.Entry] = Array(people.prefix(layout.visibleCount))
        return Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(visiblePeople) { (person: PhonePeople.Entry) in
                        let selected: Bool = draft.personIDs.contains(person.id)
                        Button {
                            togglePerson(person.id)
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

                    if layout.hasMore {
                        Button {
                            path.append(.people)
                        } label: {
                            VStack(spacing: 6) {
                                ZStack {
                                    Circle()
                                        .fill(Paper.raised)
                                        .frame(width: PhoneAvatar.Size.row.side, height: PhoneAvatar.Size.row.side)
                                    Image(systemName: "ellipsis")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Paper.muted)
                                }
                                Text("More")
                                    .font(.caption)
                                    .foregroundStyle(Paper.muted)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(width: min(avatarColumnWidth, 128))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("chapter.filter.people.more")
                    }
                }
                .padding(.vertical, 2)
            }
            .accessibilityIdentifier("chapter.filter.people")
            .listRowBackground(Paper.well)
            .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
        } header: {
            sectionHeader("People")
        }
    }

    private var memorySection: some View {
        Section {
            ForEach(ChapterReadFilter.MemoryMode.allCases) { (option: ChapterReadFilter.MemoryMode) in
                memoryRow(option)
            }
        } header: {
            sectionHeader("Memory")
        }
    }

    private func memoryRow(_ option: ChapterReadFilter.MemoryMode) -> some View {
        let selected: Bool = draft.memory == option
        let label: String = Self.memoryLabel(for: option)
        return Button {
            withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                draft.memory = option
            }
        } label: {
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
                        .foregroundStyle(option == .partnerWrote ? Paper.partner : Paper.accent)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .tint(Paper.ink)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("chapter.filter.memory.\(option.rawValue)")
        .listRowBackground(Paper.well)
        .listRowSeparatorTint(Paper.line)
    }

    private var typeSection: some View {
        Section {
            PhoneFilterSegmentBar(
                options: ChapterMediaTypeFilter.allCases,
                selection: $draft.mediaType,
                label: Self.mediaTypeLabel(for:),
                identifier: { (option: ChapterMediaTypeFilter) -> String in
                    "chapter.filter.mediaType.\(option.rawValue)"
                }
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chapter.filter.mediaType")
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
        } header: {
            sectionHeader("Type")
        }
    }

    private var otherSection: some View {
        Section {
            Toggle("Favorites only", isOn: $draft.favoritesOnly)
                .font(.body)
                .foregroundStyle(Paper.ink)
                .accessibilityIdentifier("chapter.filter.favorites")
                .listRowBackground(Paper.well)
                .listRowSeparatorTint(Paper.line)

            if !dayOptions.isEmpty {
                NavigationLink(value: Subpage.date) {
                    disclosureRowLabel(
                        title: "Date",
                        value: dateDisplayText,
                        isSelected: draft.dayKey != nil
                    )
                }
                .accessibilityIdentifier("chapter.filter.date")
                .listRowBackground(Paper.well)
                .listRowSeparatorTint(Paper.line)
            }

            if !placeOptions.isEmpty {
                NavigationLink(value: Subpage.place) {
                    disclosureRowLabel(
                        title: "Place",
                        value: draft.placeName ?? String(localized: "All"),
                        isSelected: draft.placeName != nil
                    )
                }
                .accessibilityIdentifier("chapter.filter.place")
                .listRowBackground(Paper.well)
                .listRowSeparatorTint(Paper.line)
            }
        } header: {
            sectionHeader("Other")
        }
    }

    // MARK: Subpages

    private var peoplePickerList: some View {
        List {
            Section {
                choiceRow(
                    label: String(localized: "All"),
                    selected: draft.personIDs.isEmpty,
                    identifier: "chapter.filter.choice.all"
                ) {
                    withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                        draft.personIDs.removeAll()
                    }
                }

                ForEach(people) { (person: PhonePeople.Entry) in
                    let selected: Bool = draft.personIDs.contains(person.id)
                    Button {
                        togglePerson(person.id)
                    } label: {
                        HStack(spacing: 12) {
                            PhoneAvatar(
                                face: phonePeople?.avatarSwiftUIImage(for: person.id),
                                size: .chip,
                                selected: selected
                            )
                            Text(person.name)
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
                        .contentShape(Rectangle())
                    }
                    .tint(Paper.ink)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("chapter.filter.choice.person.\(person.id)")
                    .listRowBackground(Paper.well)
                    .listRowSeparatorTint(Paper.line)
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        .contentMargins(.top, 4, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .background { Paper.raised.opacity(0.75).ignoresSafeArea() }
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

    private var datePickerList: some View {
        List {
            Section {
                choiceRow(
                    label: String(localized: "All"),
                    selected: draft.dayKey == nil,
                    identifier: "chapter.filter.choice.all"
                ) {
                    draft.dayKey = nil
                    returnToMain()
                }

                ForEach(dayOptions) { (option: DayOption) in
                    choiceRow(
                        label: formatDay(option),
                        selected: draft.dayKey == option.key,
                        identifier: "chapter.filter.choice.date.\(option.key)"
                    ) {
                        draft.dayKey = option.key
                        returnToMain()
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        .contentMargins(.top, 4, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .background { Paper.raised.opacity(0.75).ignoresSafeArea() }
    }

    private var placePickerList: some View {
        List {
            Section {
                choiceRow(
                    label: String(localized: "All"),
                    selected: draft.placeName == nil,
                    identifier: "chapter.filter.choice.all"
                ) {
                    draft.placeName = nil
                    returnToMain()
                }

                ForEach(placeOptions, id: \.self) { (place: String) in
                    choiceRow(
                        label: place,
                        selected: draft.placeName == place,
                        identifier: "chapter.filter.choice.place"
                    ) {
                        draft.placeName = place
                        returnToMain()
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        .contentMargins(.top, 4, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .background { Paper.raised.opacity(0.75).ignoresSafeArea() }
    }

    // MARK: Row helpers

    private func sectionHeader(_ titleKey: LocalizedStringKey) -> some View {
        Text(titleKey)
            .font(.footnote.weight(.medium))
            .foregroundStyle(Paper.muted)
            .textCase(nil)
            .accessibilityAddTraits(.isHeader)
    }

    private func disclosureRowLabel(
        title: LocalizedStringKey,
        value: String,
        isSelected: Bool
    ) -> some View {
        ViewThatFits(in: .horizontal) {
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
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(Paper.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(value)
                    .font(.subheadline)
                    .foregroundStyle(isSelected ? Paper.accent : Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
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
            .contentShape(Rectangle())
        }
        .tint(Paper.ink)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
        .listRowBackground(Paper.well)
        .listRowSeparatorTint(Paper.line)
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

    static func memoryLabel(for option: ChapterReadFilter.MemoryMode) -> String {
        switch option {
        case .all:
            String(localized: "All memories")
        case .written:
            String(localized: "Written")
        case .notWrittenYet:
            String(localized: "Not written yet")
        case .partnerWrote:
            String(localized: "Partner wrote a few words", table: "MainWindow")
        case .bothWrote:
            String(localized: "Both wrote", table: "MainWindow")
        }
    }

    private static func mediaTypeLabel(for option: ChapterMediaTypeFilter) -> LocalizedStringKey {
        switch option {
        case .all: "All types"
        case .photos: "Photos"
        case .videos: "Videos"
        }
    }
}
