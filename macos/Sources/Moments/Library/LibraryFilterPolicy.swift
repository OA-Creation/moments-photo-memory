import CoreGraphics
import Foundation
import MomentsCore

/// Centralized policy for the Mac filter popover (P-FilterCal Q1 A + Q2 A, #40).
struct MacLibraryFilterPolicy: Equatable, Sendable {
    var maxInlinePeople: Int = 6
    var datePresetPolicy: DateQuickPresetPolicy = .recommended
    var popoverContentWidth: CGFloat = 496
    var morePeoplePopoverWidth: CGFloat = 264
    var morePeopleSearchThreshold: Int = 12
    var showsPeopleHeaderHint: Bool = true
    var showsCustomDateHeader: Bool = true

    static let recommended = MacLibraryFilterPolicy()

    /// Runtime policy, honouring `-MomentsUITestMaxInlinePeople <N>` in DEBUG
    /// so UI tests can exercise "More ›" without altering shared fixtures.
    static var current: MacLibraryFilterPolicy {
        var policy = recommended
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "-MomentsUITestMaxInlinePeople"),
           args.indices.contains(index + 1),
           let override = Int(args[index + 1]) {
            policy.maxInlinePeople = min(max(override, 1), 24)
        }
        #endif
        return policy
    }
}

/// One named person ready for rendering in the inline filter chips or "More ›".
struct LibraryFilterPersonChip: Identifiable, Equatable {
    let id: String
    let name: String
    var photoCount: Int = 0
    var relationRank: Int = 2
    var isPartner: Bool = false
    var cover: FaceObservation? = nil

    static func == (lhs: LibraryFilterPersonChip, rhs: LibraryFilterPersonChip) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.photoCount == rhs.photoCount
            && lhs.relationRank == rhs.relationRank && lhs.isPartner == rhs.isPartner
            && lhs.cover?.id == rhs.cover?.id
    }
}

/// Ordered people split into inline chips plus overflow behind "More ›".
struct LibraryFilterPeoplePartition: Equatable {
    let inline: [LibraryFilterPersonChip]
    let overflow: [LibraryFilterPersonChip]
    let all: [LibraryFilterPersonChip]

    var hasMore: Bool { !overflow.isEmpty }

    func overflowSelectedCount(in selectedIDs: Set<String>) -> Int {
        guard !selectedIDs.isEmpty, !overflow.isEmpty else { return 0 }
        return overflow.reduce(0) { $0 + (selectedIDs.contains($1.id) ? 1 : 0) }
    }

    /// Orders by relation (Me → Partner → others), then photo count desc, then name and id.
    static func ordered(_ people: [LibraryFilterPersonChip]) -> [LibraryFilterPersonChip] {
        people.sorted { lhs, rhs in
            if lhs.relationRank != rhs.relationRank { return lhs.relationRank < rhs.relationRank }
            if lhs.photoCount != rhs.photoCount { return lhs.photoCount > rhs.photoCount }
            let nameOrder = lhs.name.localizedStandardCompare(rhs.name)
            return nameOrder != .orderedSame ? (nameOrder == .orderedAscending) : (lhs.id < rhs.id)
        }
    }

    static func partition(
        _ people: [LibraryFilterPersonChip],
        maxInline: Int = MacLibraryFilterPolicy.recommended.maxInlinePeople
    ) -> LibraryFilterPeoplePartition {
        let sorted = ordered(people)
        let cap = max(1, maxInline)
        guard sorted.count > cap else {
            return LibraryFilterPeoplePartition(inline: sorted, overflow: [], all: sorted)
        }
        return LibraryFilterPeoplePartition(inline: Array(sorted.prefix(cap)), overflow: Array(sorted.dropFirst(cap)), all: sorted)
    }

    static func matching(_ people: [LibraryFilterPersonChip], query: String) -> [LibraryFilterPersonChip] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return people }
        return people.filter { $0.name.localizedStandardContains(trimmed) }
    }
}

/// Thin Mac adapter over `MomentsCore.DateQuickPreset` (zero duplicated range math).
enum LibraryFilterDateHelper {
    static func selection(
        fromInterval: Double,
        toInterval: Double,
        relativeTo referenceDate: Date = .now,
        calendar: Calendar = .current,
        policy: DateQuickPresetPolicy = MacLibraryFilterPolicy.recommended.datePresetPolicy
    ) -> DateQuickSelection {
        DateQuickPreset.selection(
            from: fromInterval == 0 ? nil : Date(timeIntervalSince1970: fromInterval),
            to: toInterval == 0 ? nil : Date(timeIntervalSince1970: toInterval),
            relativeTo: referenceDate,
            calendar: calendar,
            policy: policy
        )
    }

    static func toggledIntervals(
        for preset: DateQuickPreset,
        currentFrom: Double,
        currentTo: Double,
        relativeTo referenceDate: Date = .now,
        calendar: Calendar = .current,
        policy: DateQuickPresetPolicy = MacLibraryFilterPolicy.recommended.datePresetPolicy
    ) -> (from: Double, to: Double, modeRaw: String) {
        let range = DateQuickPreset.toggledRange(
            for: preset,
            currentFrom: currentFrom == 0 ? nil : Date(timeIntervalSince1970: currentFrom),
            currentTo: currentTo == 0 ? nil : Date(timeIntervalSince1970: currentTo),
            relativeTo: referenceDate,
            calendar: calendar,
            policy: policy
        )
        guard let range else { return (0, 0, DateFilterMode.days.rawValue) }
        let mode: DateFilterMode = preset == .last30Days ? .days : .year
        return (range.from.timeIntervalSince1970, range.to.timeIntervalSince1970, mode.rawValue)
    }

    static func presetTitle(_ preset: DateQuickPreset) -> String {
        switch preset {
        case .last30Days: return String(localized: "Last 30 days", table: "MainWindow")
        case .thisYear: return String(localized: "This year")
        case .lastYear: return String(localized: "Last year", table: "MainWindow")
        }
    }

    static func displayLabel(
        fromInterval: Double,
        toInterval: Double,
        modeRaw: String,
        relativeTo referenceDate: Date = .now,
        calendar: Calendar = .current,
        policy: DateQuickPresetPolicy = MacLibraryFilterPolicy.recommended.datePresetPolicy
    ) -> String? {
        let fromDate = fromInterval == 0 ? nil : Date(timeIntervalSince1970: fromInterval)
        let toDate = toInterval == 0 ? nil : Date(timeIntervalSince1970: toInterval)
        if let matched = DateQuickPreset.match(from: fromDate, to: toDate, relativeTo: referenceDate, calendar: calendar, policy: policy) {
            return presetTitle(matched)
        }
        return DateFilterMode.label(from: fromDate, to: toDate, modeRaw: modeRaw)
    }
}
