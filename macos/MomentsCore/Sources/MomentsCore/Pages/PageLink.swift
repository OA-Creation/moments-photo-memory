import Foundation

/// Where a tap from outside the pages leads: a notification about a new
/// memory or comment, and later a widget or a link. The app turns it into
/// the pages to open; a memory is opened on its photo.
public enum PageLink: Hashable, Sendable {
    case chapter(String)
    case photo(String)
    case memory(String)
    /// Opens the Daily feed, optionally scrolling to a specific `DailyMoment` id.
    case daily(String?)

    /// The key a notification about a memory or comment carries the
    /// memory's id under (`PartnerNotifier`).
    public static let notificationMemoryKey = "memoryID"
    /// The key a notification about a photo carries its id under.
    public static let notificationPhotoKey = "photoID"
    /// The key a notification about a chapter's film carries the chapter's id under.
    public static let notificationChapterKey = "chapterID"
    /// The key a notification about a daily share or daily reply carries its moment id under.
    public static let notificationDailyMomentKey = "dailyMomentID"
    /// The key a daily summary notification sets to `true` to open the Daily feed without targeting one card.
    public static let notificationDailyFeedKey = "openDailyFeed"
    /// Maximum accepted length for a `DailyMoment` identifier in deep links.
    public static let maxDailyMomentIDLength = 128

    /// Validates a flat `DailyMoment` identifier: rejects empty strings, leading/trailing
    /// or interior whitespace, control characters (including newlines/NUL), path separators
    /// (`/` or `\`), traversal (`..`), and overlong strings (> 128 characters).
    public static func validatedDailyMomentID(_ raw: String) -> String? {
        guard !raw.isEmpty,
              raw.count <= maxDailyMomentIDLength,
              !raw.contains("/"),
              !raw.contains("\\"),
              !raw.contains("..") else {
            return nil
        }
        guard raw.unicodeScalars.allSatisfy({ scalar in
            !scalar.properties.isWhitespace
                && scalar.properties.generalCategory != .control
                && scalar.value != 0
        }) else {
            return nil
        }
        return raw
    }

    /// The link a notification carries, if any: its daily moment/feed, else its memory, else its photo, else its chapter.
    public init?(notification userInfo: [AnyHashable: Any]) {
        if let rawDailyID = userInfo[Self.notificationDailyMomentKey] as? String,
           let dailyID = Self.validatedDailyMomentID(rawDailyID) {
            self = .daily(dailyID)
        } else if (userInfo[Self.notificationDailyFeedKey] as? Bool) == true {
            self = .daily(nil)
        } else if let memory = userInfo[Self.notificationMemoryKey] as? String, !memory.isEmpty {
            self = .memory(memory)
        } else if let photo = userInfo[Self.notificationPhotoKey] as? String, !photo.isEmpty {
            self = .photo(photo)
        } else if let chapter = userInfo[Self.notificationChapterKey] as? String, !chapter.isEmpty {
            self = .chapter(chapter)
        } else {
            return nil
        }
    }

    /// `chapter/<id>`, `photo/<id>`, `memory/<id>`, `daily`, or `daily/<id>`;
    /// non-daily ids may hold further slashes.
    public init?(path: String) {
        if path == "daily" {
            self = .daily(nil)
            return
        }
        let parts = path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[1].isEmpty else { return nil }
        let id = String(parts[1])
        switch parts[0] {
        case "chapter": self = .chapter(id)
        case "photo": self = .photo(id)
        case "memory": self = .memory(id)
        case "daily":
            guard let validID = Self.validatedDailyMomentID(id) else { return nil }
            self = .daily(validID)
        default: return nil
        }
    }

    public var path: String {
        switch self {
        case .chapter(let id): "chapter/" + id
        case .photo(let id): "photo/" + id
        case .memory(let id): "memory/" + id
        case .daily(let id): id.flatMap(Self.validatedDailyMomentID).map { "daily/" + $0 } ?? "daily"
        }
    }

    /// `-MomentsPhoneOpen <path>` at launch (Debug builds): the link to
    /// open once the pages are up, as a tap on a notification would.
    public static let launchArgument = "-MomentsPhoneOpen"

    public static func requested(in arguments: [String]) -> PageLink? {
        guard let index = arguments.firstIndex(of: launchArgument), index + 1 < arguments.count else { return nil }
        return PageLink(path: arguments[index + 1])
    }
}
