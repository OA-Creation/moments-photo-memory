import SwiftUI

/// Inline avatar multi-select section for the Mac filter popover (P-FilterCal Q1 A).
struct LibraryFilterPeopleSection: View {
    let partition: LibraryFilterPeoplePartition
    let selectedIDs: Set<String>
    let policy: MacLibraryFilterPolicy
    @Binding var showingMorePeople: Bool
    let onToggle: (String) -> Void
    let onClearPeople: () -> Void
    let onOpenMore: () -> Void

    private var overflowSelectedCount: Int { partition.overflowSelectedCount(in: selectedIDs) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(String(localized: "People"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Paper.muted)
                Spacer(minLength: 8)
                if selectedIDs.count >= 2 {
                    Text(String(format: String(localized: "%lld selected (together)", table: "MainWindow"), selectedIDs.count))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Paper.muted)
                        .accessibilityIdentifier("filter.person.summary")
                }
                if !selectedIDs.isEmpty {
                    Button(String(localized: "All people"), action: onClearPeople)
                        .buttonStyle(.link)
                        .font(.caption)
                        .foregroundStyle(Paper.accent)
                        .accessibilityIdentifier("filter.person.all")
                } else if policy.showsPeopleHeaderHint {
                    Text(String(localized: "Pick one or more", table: "MainWindow"))
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                }
            }
            FlowLayout(spacing: 7) {
                ForEach(partition.inline) { person in
                    LibraryFilterPersonChipButton(person: person, isSelected: selectedIDs.contains(person.id)) {
                        onToggle(person.id)
                    }
                }
                if partition.hasMore {
                    moreButton
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("filter.person")
    }

    private var moreButton: some View {
        let active = overflowSelectedCount > 0
        let labelText = active
            ? String(format: String(localized: "More (%lld)", table: "MainWindow"), overflowSelectedCount)
            : String(localized: "More")
        return Button(action: onOpenMore) {
            HStack(spacing: 4) {
                Text(labelText).font(.callout.monospacedDigit()).fontWeight(active ? .semibold : .regular)
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).accessibilityHidden(true)
            }
            .foregroundStyle(active ? Paper.accent : Paper.ink)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(active ? Paper.accent.opacity(0.10) : Paper.well, in: Capsule())
            .overlay { if active { Capsule().strokeBorder(Paper.accent.opacity(0.45), lineWidth: 1) } }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).fixedSize()
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("filter.person.more")
        .popover(isPresented: $showingMorePeople, arrowEdge: .bottom) {
            LibraryFilterMorePeoplePopover(
                people: partition.all, selectedIDs: selectedIDs, policy: policy,
                onToggle: onToggle, onClearPeople: onClearPeople
            )
        }
    }
}

/// One inline person avatar chip: round face crop, name, and checkmark when active.
struct LibraryFilterPersonChipButton: View {
    let person: LibraryFilterPersonChip
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovering = false

    private var tint: Color { person.isPartner ? Paper.partner : Paper.accent }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                PersonFace(face: person.cover, size: 22).accessibilityHidden(true)
                Text(LibraryFilterChips.chipTitle(person.name))
                    .font(.callout).fontWeight(isSelected ? .semibold : .regular).lineLimit(1)
                if isSelected {
                    Image(systemName: "checkmark.circle.fill").font(.caption).foregroundStyle(tint).accessibilityHidden(true)
                }
            }
            .foregroundStyle(isSelected ? tint : Paper.ink)
            .padding(.leading, 4).padding(.trailing, isSelected ? 8 : 10).padding(.vertical, 4)
            .background(
                isSelected ? tint.opacity(isHovering ? 0.16 : 0.10) : (isHovering ? Paper.wellHover : Paper.well),
                in: Capsule()
            )
            .overlay { if isSelected { Capsule().strokeBorder(tint.opacity(0.65), lineWidth: 1) } }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).fixedSize()
        .onHover { isHovering = $0 }
        .accessibilityLabel(person.name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("filter.person.\(person.id)")
    }
}

/// All-people multi-select popover behind "More ›"; clicking toggles without closing.
private struct LibraryFilterMorePeoplePopover: View {
    let people: [LibraryFilterPersonChip]
    let selectedIDs: Set<String>
    let policy: MacLibraryFilterPolicy
    let onToggle: (String) -> Void
    let onClearPeople: () -> Void
    @State private var query = ""

    private var filteredPeople: [LibraryFilterPersonChip] {
        LibraryFilterPeoplePartition.matching(people, query: query)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(String(localized: "All people")).font(.headline).foregroundStyle(Paper.ink)
                Spacer(minLength: 8)
                if !selectedIDs.isEmpty {
                    Button(String(localized: "Clear"), action: onClearPeople)
                        .buttonStyle(.link)
                        .font(.caption)
                        .foregroundStyle(Paper.accent)
                        .accessibilityIdentifier("filter.person.more.clear")
                }
            }
            if people.count >= policy.morePeopleSearchThreshold {
                TextField(String(localized: "Search people", table: "MainWindow"), text: $query)
                    .textFieldStyle(.paper)
                    .accessibilityIdentifier("filter.person.more.search")
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(filteredPeople) { person in
                        MorePersonRow(person: person, isSelected: selectedIDs.contains(person.id)) {
                            onToggle(person.id)
                        }
                    }
                }
            }
            .frame(maxHeight: 280)
        }
        .padding(14)
        .frame(width: policy.morePeoplePopoverWidth)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("filter.person.more.popover")
    }
}

private struct MorePersonRow: View {
    let person: LibraryFilterPersonChip
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovering = false

    private var tint: Color { person.isPartner ? Paper.partner : Paper.accent }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                PersonFace(face: person.cover, size: 24).accessibilityHidden(true)
                Text(person.name)
                    .font(.callout)
                    .fontWeight(isSelected ? .semibold : .regular)
                    .foregroundStyle(isSelected ? tint : Paper.ink)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if person.photoCount > 0 {
                    Text("\(person.photoCount)").font(.caption.monospacedDigit()).foregroundStyle(Paper.muted)
                }
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.callout)
                    .foregroundStyle(isSelected ? tint : Paper.muted.opacity(0.45))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                isSelected ? tint.opacity(0.08) : (isHovering ? Paper.well : Color.clear),
                in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityLabel(person.name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("filter.person.more.\(person.id)")
    }
}
