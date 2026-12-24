import Foundation

/// A chapter a time capsule letter can be about, as the page shows it.
public struct CapsuleChapterOption: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let startDate: Date?
    public let endDate: Date?
    public let coverPhotoID: String?
    public let isShared: Bool

    public init(id: String, name: String, startDate: Date? = nil, endDate: Date? = nil, coverPhotoID: String? = nil, isShared: Bool) {
        self.id = id; self.name = name; self.startDate = startDate; self.endDate = endDate
        self.coverPhotoID = coverPhotoID; self.isShared = isShared
    }
}

/// "About a chapter" in a time capsule letter, for iPhone and Mac: which
/// chapters are offered, and which one a letter's saved chapter ID still means.
public struct CapsuleChapterPicker: Equatable, Sendable {
    public enum Sharing: Equatable, Sendable {
        /// Known not to share: every chapter is offered.
        case off
        /// Sharing or invited: only shared chapters, so the other person can open it too.
        case on
        /// Not known yet: nothing is offered, so a private chapter is never offered by mistake.
        case checking
    }

    /// How many of the newest chapters the Mac's drop-down shows before "Other Chapters…".
    public static let menuLimit = 5

    /// The chapters offered, newest first.
    public let options: [CapsuleChapterOption]
    /// Whether the page says that only shared chapters are listed.
    public let listsSharedOnly: Bool
    private let onDevice: [String: CapsuleChapterOption]

    public init(chapters: [CapsuleChapterOption], sharing: Sharing) {
        onDevice = Dictionary(chapters.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        listsSharedOnly = sharing == .on
        let offered: [CapsuleChapterOption] = switch sharing {
        case .off: Array(onDevice.values)
        case .on: onDevice.values.filter(\.isShared)
        case .checking: []
        }
        options = offered.sorted { lhs, rhs in
            let left = lhs.endDate ?? lhs.startDate ?? .distantPast, right = rhs.endDate ?? rhs.startDate ?? .distantPast
            return left != right ? right < left : lhs.id < rhs.id
        }
    }

    /// The chapter a letter is about, under its present name. Nil when none was
    /// chosen, or when it was deleted, merged away or is no longer on this
    /// device: the page then shows no chapter and no error.
    public func chapter(_ id: String?) -> CapsuleChapterOption? {
        id.flatMap { onDevice[$0] }
    }

    /// Whether the letter being written has the row. A letter whose chapter is
    /// not offered any more keeps it, so the choice can still be taken back.
    public func showsRow(selectedID: String?) -> Bool {
        !options.isEmpty || chapter(selectedID) != nil
    }

    /// The offered chapters whose name holds every word of `query`.
    public func options(matching query: String) -> [CapsuleChapterOption] {
        let words = SearchFolding.words(of: query)
        guard !words.isEmpty else { return options }
        return options.filter { option in
            let name = SearchFolding.fold(option.name)
            return words.allSatisfy { name.contains($0) }
        }
    }
}
