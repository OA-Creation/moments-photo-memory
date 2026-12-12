import MomentsCore
import SwiftUI

/// Shared layout rules and deduplicated subviews for the iPhone filter sheets
/// (`ChaptersFilterSheet` and `ChapterReadFilterSheet`, Item 85 B-07 / A-24 / A-19).
enum PhoneFilterSheetMetrics {
    /// Maximum total slots (avatars + optional "More") that fit comfortably
    /// inside a 390pt iPhone sheet without horizontal overflow.
    static let maxInlinePeopleSlots = 5

    /// Whether the top-right `Reset` button should appear on the filter sheet.
    static func showsResetButton(isMainPane: Bool, hasActiveFilter: Bool) -> Bool {
        isMainPane && hasActiveFilter
    }

    /// Whether the pinned bottom `"Show N photos"` CTA should appear.
    static func showsApplyFooter(isMainPane: Bool) -> Bool {
        isMainPane
    }

    /// Number of inline people avatars to show before an optional `"More"` button.
    static func inlinePeopleVisibleCount(totalCount: Int) -> (visibleCount: Int, hasMore: Bool) {
        let hasMore: Bool = totalCount > maxInlinePeopleSlots
        let visibleCount: Int = hasMore ? max(1, maxInlinePeopleSlots - 1) : totalCount
        return (visibleCount, hasMore)
    }
}

/// Top-right `Reset` action shown only on the main filter pane while at least
/// one filter criterion is active (Item 85 B-07).
struct PhoneFilterResetButton: View {
    let identifier: String
    let action: () -> Void

    var body: some View {
        PhoneGlassButton("Reset") {
            action()
        }
        .accessibilityIdentifier(identifier)
    }
}

/// Bottom-pinned `"Show N photos"` CTA hosted via `.safeAreaInset(edge: .bottom)`
/// so it stays visible and tappable in half-sheet detents and at AX3/AX5
/// Dynamic Type sizes (Item 85 A-24 Option 1).
struct PhoneFilterApplyFooter: View {
    let matchingCount: Int
    let primaryIdentifier: String
    let containerIdentifier: String?
    let action: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(Paper.line)
                .frame(height: 0.5)
                .accessibilityHidden(true)

            applyButton
                .padding(.horizontal, PhoneMetrics.screenInset)
                .padding(.top, 10)
                .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity)
        .background(Paper.raised.opacity(0.92))
    }

    @ViewBuilder
    private var applyButton: some View {
        let button = PhoneActionButton(String(localized: "Show \(matchingCount) photos")) {
            action()
        }
        .accessibilityIdentifier(primaryIdentifier)

        if let containerIdentifier {
            VStack(spacing: 0) {
                button
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(containerIdentifier)
        } else {
            button
        }
    }
}

/// The system segmented control shared by the Memory and Media Type filter
/// rows (maple 2026-12-12: native, not the drawn warm-paper capsule). At
/// Accessibility Dynamic Type sizes, where the system control would clip its
/// labels, the options stack vertically as warm-paper buttons instead.
struct PhoneFilterSegmentBar<Option: Hashable>: View {
    let options: [Option]
    @Binding var selection: Option
    let label: (Option) -> LocalizedStringKey
    let identifier: ((Option) -> String)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(
        options: [Option],
        selection: Binding<Option>,
        label: @escaping (Option) -> LocalizedStringKey,
        identifier: ((Option) -> String)? = nil
    ) {
        self.options = options
        self._selection = selection
        self.label = label
        self.identifier = identifier
    }

    var body: some View {
        let isAccessibility: Bool = dynamicTypeSize.isAccessibilitySize
        if isAccessibility {
            VStack(spacing: 4) {
                segmentButtons(isAccessibility: true)
            }
            .padding(4)
            .background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
        } else {
            Picker(selection: $selection) {
                ForEach(options, id: \.self) { (option: Option) in
                    Text(label(option))
                        .tag(option)
                }
            } label: {
                EmptyView()
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    @ViewBuilder
    private func segmentButtons(isAccessibility: Bool) -> some View {
        ForEach(options, id: \.self) { (option: Option) in
            let selected: Bool = selection == option
            let button = Button {
                withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                    selection = option
                }
            } label: {
                Text(label(option))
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

            if let identifier {
                button.accessibilityIdentifier(identifier(option))
            } else {
                button
            }
        }
    }
}

/// Shared `"Type"` (`All types` / `Photos` / `Videos`) filter section (Item 85 A-19).
struct PhoneFilterMediaTypeSection: View {
    @Binding var selection: ChapterMediaTypeFilter
    let identifierPrefix: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Type")
                .font(.footnote)
                .foregroundStyle(Paper.muted)
                .padding(.horizontal, 4)

            PhoneFilterSegmentBar(
                options: ChapterMediaTypeFilter.allCases,
                selection: $selection,
                label: Self.label(for:),
                identifier: { (option: ChapterMediaTypeFilter) -> String in
                    "\(identifierPrefix).mediaType.\(option.rawValue)"
                }
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("\(identifierPrefix).mediaType")
        }
    }

    private static func label(for option: ChapterMediaTypeFilter) -> LocalizedStringKey {
        switch option {
        case .all: "All types"
        case .photos: "Photos"
        case .videos: "Videos"
        }
    }
}

/// Shared horizontal people multi-select row with automatic `"More"` overflow.
struct PhoneFilterPeopleSection: View {
    let people: [PhonePeople.Entry]
    let selectedIDs: Set<String>
    let identifierPrefix: String
    let onToggle: (String) -> Void
    let onOpenMore: () -> Void

    @Environment(PhonePeople.self) private var phonePeople: PhonePeople?
    @ScaledMetric(relativeTo: .caption) private var avatarColumnWidth: CGFloat = 64

    var body: some View {
        let layout = PhoneFilterSheetMetrics.inlinePeopleVisibleCount(totalCount: people.count)
        let visiblePeople: [PhonePeople.Entry] = Array(people.prefix(layout.visibleCount))
        return VStack(alignment: .leading, spacing: 10) {
            Text("People")
                .font(.footnote)
                .foregroundStyle(Paper.muted)
                .padding(.horizontal, 4)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(visiblePeople) { (person: PhonePeople.Entry) in
                        let selected: Bool = selectedIDs.contains(person.id)
                        Button {
                            onToggle(person.id)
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
                        .accessibilityIdentifier("\(identifierPrefix).person.\(person.id)")
                    }

                    if layout.hasMore {
                        Button(action: onOpenMore) {
                            VStack(spacing: 6) {
                                ZStack {
                                    Circle()
                                        .fill(Paper.well)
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
                        .accessibilityIdentifier("\(identifierPrefix).people.more")
                    }
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 4)
            }
            .accessibilityIdentifier("\(identifierPrefix).people")
        }
    }
}

/// Shared `"People"` multi-select subpage used when more than 5 people exist.
struct PhoneFilterPeoplePickerPane: View {
    let people: [PhonePeople.Entry]
    let selectedIDs: Set<String>
    let identifierPrefix: String
    let onClearAll: () -> Void
    let onToggle: (String) -> Void

    @Environment(PhonePeople.self) private var phonePeople: PhonePeople?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 0) {
                PhoneFilterChoiceRow(
                    label: String(localized: "All"),
                    selected: selectedIDs.isEmpty,
                    identifier: "\(identifierPrefix).choice.all",
                    action: onClearAll
                )

                ForEach(people) { (person: PhonePeople.Entry) in
                    Divider()
                        .padding(.leading, 16)
                    let selected: Bool = selectedIDs.contains(person.id)
                    Button {
                        onToggle(person.id)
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
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("\(identifierPrefix).choice.person.\(person.id)")
                }
            }
            .phoneGroup()
        }
    }
}

/// Shared disclosure row (`Date`, `Place`) inside a filter sheet group.
struct PhoneFilterPickerRow: View {
    let title: LocalizedStringKey
    let value: String
    let isSelected: Bool
    let identifier: String
    let action: () -> Void

    var body: some View {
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
}

/// Shared single-choice checkmark row for Date and Place picker subpages.
struct PhoneFilterChoiceRow: View {
    let label: String
    let selected: Bool
    let identifier: String
    let action: () -> Void

    var body: some View {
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
}
