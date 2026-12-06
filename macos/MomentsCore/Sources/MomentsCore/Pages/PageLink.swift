import Foundation

/// Where a tap from outside the pages leads: a notification about a new
/// memory or comment, and later a widget or a link. The app turns it into
/// the pages to open; a memory is opened on its photo.
public enum PageLink: Hashable, Sendable {
    case chapter(String)
    case photo(String)
    case memory(String)

    /// The key a notification about a memory or comment carries the
    /// memory's id under (`PartnerNotifier`).
    public static let notificationMemoryKey = "memoryID"
    /// The key a notification about a photo carries its id under.
    public static let notificationPhotoKey = "photoID"

    /// The link a notification carries, if any: its memory, else its photo.
    public init?(notification userInfo: [AnyHashable: Any]) {
        if let memory = userInfo[Self.notificationMemoryKey] as? String, !memory.isEmpty {
            self = .memory(memory)
        } else if let photo = userInfo[Self.notificationPhotoKey] as? String, !photo.isEmpty {
            self = .photo(photo)
        } else {
            return nil
        }
    }

    /// `chapter/<id>`, `photo/<id>` or `memory/<id>`; the id may hold
    /// further slashes.
    public init?(path: String) {
        let parts = path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[1].isEmpty else { return nil }
        let id = String(parts[1])
        switch parts[0] {
        case "chapter": self = .chapter(id)
        case "photo": self = .photo(id)
        case "memory": self = .memory(id)
        default: return nil
        }
    }

    public var path: String {
        switch self {
        case .chapter(let id): "chapter/" + id
        case .photo(let id): "photo/" + id
        case .memory(let id): "memory/" + id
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
