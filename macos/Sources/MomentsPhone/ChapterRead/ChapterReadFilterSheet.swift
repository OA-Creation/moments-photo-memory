import MomentsCore
import SwiftUI

/// In-chapter filter sheet (mock-up A6, stage 1: memory status, favorites,
/// date and place; people filtering arrives in stage 2). Built on the shared
/// `PhoneSheet` shell and `phoneGroup()` styling.
struct ChapterReadFilterSheet: View {
    struct DayOption: Identifiable, Hashable {
        let key: String
        let date: Date?
        var id: String { key }
    }

    let initialFilter: ChapterReadFilter
    let photos: [ChapterReadPhotoInput]
    let dayOptions: [DayOption]
    let placeOptions: [String]
    let onApply: (ChapterReadFilter) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var draft: ChapterReadFilter

    init(
        initialFilter: ChapterReadFilter,
        photos: [ChapterReadPhotoInput],
        dayOptions: [DayOption],
        placeOptions: [String],
        onApply: @escaping (ChapterReadFilter) -> Void
    ) {
        self.initialFilter = initialFilter
        self.photos = photos
        self.dayOptions = dayOptions
        self.placeOptions = placeOptions
        self.onApply = onApply
        _draft = State(initialValue: initialFilter)
    }

    private var matchingCount: Int {
        draft.matchingIDs(in: photos).count
    }

    var body: some View {
        PhoneSheet("Filter") {
            VStack(alignment: .leading, spacing: 20) {
                memorySection
                otherSection
                PhoneActionButton(String(localized: "Show \(matchingCount) photos")) {
                    onApply(draft)
                    dismiss()
                }
                .accessibilityIdentifier("chapter.filter.apply")
            }
        } leading: {
            PhoneGlassButton("Close", symbol: "xmark", iconOnly: true) {
                dismiss()
            }
            .accessibilityIdentifier("chapter.filter.close")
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

    private var memorySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Memory")
                .font(.footnote)
                .foregroundStyle(Paper.muted)
                .padding(.horizontal, 4)

            Picker("Memory", selection: $draft.memory) {
                Text("All memories").tag(ChapterReadFilter.MemoryMode.all)
                Text("Not written yet").tag(ChapterReadFilter.MemoryMode.notWrittenYet)
                Text("Written").tag(ChapterReadFilter.MemoryMode.written)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("chapter.filter.memory")
        }
    }

    private var otherSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Other")
                .font(.footnote)
                .foregroundStyle(Paper.muted)
                .padding(.horizontal, 4)

            VStack(alignment: .leading, spacing: 0) {
                Toggle("Favorites only", isOn: $draft.favoritesOnly)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .accessibilityIdentifier("chapter.filter.favorites")

                if !dayOptions.isEmpty {
                    Divider()
                        .padding(.leading, 16)
                    HStack {
                        Text("Date")
                            .foregroundStyle(Paper.ink)
                        Spacer(minLength: 8)
                        Picker("Date", selection: $draft.dayKey) {
                            Text("All").tag(String?.none)
                            ForEach(dayOptions) { (option: DayOption) in
                                if let date = option.date {
                                    Text(date, format: .dateTime.month().day().locale(locale))
                                        .tag(Optional(option.key))
                                } else {
                                    Text(verbatim: option.key)
                                        .tag(Optional(option.key))
                                }
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .tint(Paper.muted)
                        .accessibilityIdentifier("chapter.filter.date")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }

                if !placeOptions.isEmpty {
                    Divider()
                        .padding(.leading, 16)
                    HStack {
                        Text("Place")
                            .foregroundStyle(Paper.ink)
                        Spacer(minLength: 8)
                        Picker("Place", selection: $draft.placeName) {
                            Text("All").tag(String?.none)
                            ForEach(placeOptions, id: \.self) { (place: String) in
                                Text(verbatim: place)
                                    .tag(Optional(place))
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .tint(Paper.muted)
                        .accessibilityIdentifier("chapter.filter.place")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
            }
            .phoneGroup()
        }
    }
}
