import Foundation

/// Plain-value chapter option for the "+ Keep in Chapter" picker on iPhone and Mac.
public struct DailyPromotionChapterOption: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let startDate: Date?
    public let endDate: Date?
    public let isSharedWithPartner: Bool
    public let matchesCaptureDate: Bool
    public let coverPhotoID: String?

    public var tripID: String { id }

    public init(
        id: String, name: String, startDate: Date? = nil, endDate: Date? = nil,
        isSharedWithPartner: Bool = false, matchesCaptureDate: Bool = false, coverPhotoID: String? = nil
    ) {
        self.id = id; self.name = name; self.startDate = startDate; self.endDate = endDate
        self.isSharedWithPartner = isSharedWithPartner; self.matchesCaptureDate = matchesCaptureDate
        self.coverPhotoID = coverPhotoID
    }
}

public enum DailyPromotionPickerChoice: Equatable, Hashable, Sendable {
    case existingChapter(tripID: String)
    case newChapter
}

public enum DailyPromotionPickerSubmission: Equatable, Hashable, Sendable {
    case existingChapter(tripID: String)
    case newChapter(name: String)
}

public enum DailyPromotionPickerCTA: Equatable, Hashable, Sendable {
    /// Displays `Keep in “%@”`.
    case keepInChapter(name: String)
    /// Fallback `Keep in Chapter` when no valid chapter name is active yet.
    case keepInGeneric
}

public enum DailyPromotionNewChapterValidation: Equatable, Hashable, Sendable {
    case valid(String)
    case empty
    case tooLong(maxLength: Int)
}

/// Pure, Linux-testable state machine for the "+ Keep in Chapter" picker shared
/// by iPhone and Mac: date-suggested/recent grouping, new-chapter validation, and dynamic CTA.
public struct DailyPromotionPickerModel: Equatable, Hashable, Sendable {
    public static let maxNewChapterNameLength = 120

    public private(set) var suggestedByDate: [DailyPromotionChapterOption]
    public private(set) var recentChapters: [DailyPromotionChapterOption]
    public private(set) var selection: DailyPromotionPickerChoice
    public var newChapterName: String
    public var isSubmitting: Bool

    public init(
        options: [DailyPromotionChapterOption],
        initialSelection: DailyPromotionPickerChoice? = nil,
        newChapterName: String = "",
        isSubmitting: Bool = false
    ) {
        let grouped = Self.group(options)
        self.suggestedByDate = grouped.suggested
        self.recentChapters = grouped.recent
        self.newChapterName = newChapterName
        self.isSubmitting = isSubmitting
        self.selection = Self.resolveSelection(requested: initialSelection, suggested: grouped.suggested, recent: grouped.recent)
    }

    public var allOptions: [DailyPromotionChapterOption] { suggestedByDate + recentChapters }
    public var hasChapters: Bool { !suggestedByDate.isEmpty || !recentChapters.isEmpty }
    public var isNewChapterExpanded: Bool { selection == .newChapter }
    public var trimmedNewChapterName: String { Self.normalizeChapterName(newChapterName) }

    public var newChapterValidation: DailyPromotionNewChapterValidation {
        let normalized = trimmedNewChapterName
        if normalized.isEmpty { return .empty }
        if normalized.count > Self.maxNewChapterNameLength { return .tooLong(maxLength: Self.maxNewChapterNameLength) }
        return .valid(normalized)
    }

    public var selectedChapter: DailyPromotionChapterOption? {
        guard case .existingChapter(let tripID) = selection else { return nil }
        return allOptions.first { $0.id == tripID }
    }

    public var resolvedSubmission: DailyPromotionPickerSubmission? {
        switch selection {
        case .existingChapter(let tripID):
            return allOptions.contains(where: { $0.id == tripID }) ? .existingChapter(tripID: tripID) : nil
        case .newChapter:
            guard case .valid(let name) = newChapterValidation else { return nil }
            return .newChapter(name: name)
        }
    }

    public var canSubmit: Bool { !isSubmitting && resolvedSubmission != nil }

    public var cta: DailyPromotionPickerCTA {
        switch selection {
        case .existingChapter:
            guard let chapter = selectedChapter else { return .keepInGeneric }
            let display = Self.normalizeChapterName(chapter.name)
            return display.isEmpty ? .keepInGeneric : .keepInChapter(name: display)
        case .newChapter:
            if case .valid(let name) = newChapterValidation { return .keepInChapter(name: name) }
            return .keepInGeneric
        }
    }

    public mutating func selectChapter(id: String) {
        guard allOptions.contains(where: { $0.id == id }) else { return }
        selection = .existingChapter(tripID: id)
    }

    public mutating func selectNewChapter() { selection = .newChapter }

    public mutating func updateNewChapterName(_ name: String) {
        newChapterName = name
        if !Self.normalizeChapterName(name).isEmpty { selection = .newChapter }
    }

    public mutating func updateOptions(_ options: [DailyPromotionChapterOption]) {
        let grouped = Self.group(options)
        suggestedByDate = grouped.suggested
        recentChapters = grouped.recent
        selection = Self.resolveSelection(requested: selection, suggested: grouped.suggested, recent: grouped.recent)
    }

    public static func group(_ options: [DailyPromotionChapterOption]) -> (suggested: [DailyPromotionChapterOption], recent: [DailyPromotionChapterOption]) {
        var seen: Set<String> = []
        var suggested: [DailyPromotionChapterOption] = []
        var recent: [DailyPromotionChapterOption] = []
        for option in options where seen.insert(option.id).inserted {
            if option.matchesCaptureDate { suggested.append(option) } else { recent.append(option) }
        }
        suggested.sort(by: Self.recencyOrder)
        recent.sort(by: Self.recencyOrder)
        return (suggested, recent)
    }

    private static func recencyOrder(_ lhs: DailyPromotionChapterOption, _ rhs: DailyPromotionChapterOption) -> Bool {
        let leftDate = lhs.endDate ?? lhs.startDate ?? .distantPast
        let rightDate = rhs.endDate ?? rhs.startDate ?? .distantPast
        return leftDate != rightDate ? rightDate < leftDate : lhs.id < rhs.id
    }

    private static func resolveSelection(
        requested: DailyPromotionPickerChoice?,
        suggested: [DailyPromotionChapterOption],
        recent: [DailyPromotionChapterOption]
    ) -> DailyPromotionPickerChoice {
        let all = suggested + recent
        if let requested {
            switch requested {
            case .newChapter: return .newChapter
            case .existingChapter(let tripID): if all.contains(where: { $0.id == tripID }) { return .existingChapter(tripID: tripID) }
            }
        }
        return (suggested.first ?? recent.first).map { .existingChapter(tripID: $0.id) } ?? .newChapter
    }

    private static func normalizeChapterName(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
