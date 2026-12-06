import Foundation
import MomentsCore
import SwiftData

/// What kind of stretch of life a chapter is. Trips are stored as `Trip`
/// (one trip per photo, with route maps and the import's trip finding);
/// every other kind is a `UserGroup` of kind `.chapter`, whose photos may
/// also be in a trip or another chapter.
enum ChapterType: Hashable, Identifiable {
    case trip
    /// Time away for work; set by the chapter judge.
    case businessTrip
    /// Time back home with family; set by the chapter judge.
    case homeVisit
    case event
    case celebration
    case period
    /// A tag someone typed, like "Moving house".
    case custom(String)

    static let presets: [ChapterType] = [.trip, .event, .celebration, .period]
    /// Every built-in kind, in the order they are listed.
    static let builtIn: [ChapterType] = [.trip, .businessTrip, .homeVisit, .event, .celebration, .period]

    /// Kinds that are time away, drawn with their route.
    var isAway: Bool {
        switch self {
        case .trip, .businessTrip, .homeVisit: true
        default: false
        }
    }

    var id: String { raw }

    var raw: String {
        switch self {
        case .trip: "trip"
        case .businessTrip: "businessTrip"
        case .homeVisit: "homeVisit"
        case .event: "event"
        case .celebration: "celebration"
        case .period: "period"
        case let .custom(label): "custom:" + label
        }
    }

    init(raw: String) {
        switch raw {
        case "trip": self = .trip
        case "businessTrip": self = .businessTrip
        case "homeVisit": self = .homeVisit
        case "event": self = .event
        case "celebration": self = .celebration
        case "period": self = .period
        default:
            let label = raw.hasPrefix("custom:") ? String(raw.dropFirst("custom:".count)) : raw
            self = label.isEmpty ? .period : .custom(label)
        }
    }

    var label: String {
        switch self {
        case .trip: String(localized: "Trip")
        case .businessTrip: String(localized: "Business trip")
        case .homeVisit: String(localized: "Home visit")
        case .event: String(localized: "Event")
        case .celebration: String(localized: "Celebration")
        case .period: String(localized: "A stretch of time")
        case let .custom(label): label
        }
    }

    /// The plural, for the filter above the cards.
    var filterLabel: String {
        switch self {
        case .trip: String(localized: "Trips")
        case .businessTrip: String(localized: "Business trips")
        case .homeVisit: String(localized: "Home visits")
        case .event: String(localized: "Events")
        case .celebration: String(localized: "Celebrations")
        case .period: String(localized: "Stretches of time")
        case let .custom(label): label
        }
    }

    var defaultSymbol: String {
        switch self {
        case .trip: "airplane.departure"
        case .businessTrip: "briefcase"
        case .homeVisit: "house"
        case .event: "music.mic"
        case .celebration: "gift"
        case .period: "sun.horizon"
        case .custom: "tag"
        }
    }

    /// Symbols offered for a custom tag.
    static let customSymbols = ["tag", "heart", "house", "graduationcap", "leaf", "pawprint", "star", "figure.2.and.child.holdinghands", "fork.knife", "camera"]
}

/// A chapter's own details, kept in its group's `rulesData` under a
/// `chapter` key so it can never be read as smart-group rules.
struct ChapterInfo: Codable, Equatable {
    var type: String
    var symbol: String?
    var startDate: Date?
    var endDate: Date?

    private struct Envelope: Codable {
        var chapter: ChapterInfo
    }

    static func decode(_ data: Data) -> ChapterInfo? {
        (try? JSONDecoder().decode(Envelope.self, from: data))?.chapter
    }

    func encoded() -> Data {
        (try? JSONEncoder().encode(Envelope(chapter: self))) ?? Data()
    }
}

extension UserGroup {
    var isChapter: Bool { kindRaw == UserGroup.Kind.chapter.rawValue }

    var chapterInfo: ChapterInfo {
        get { ChapterInfo.decode(rulesData) ?? ChapterInfo(type: ChapterType.period.raw) }
        set { rulesData = newValue.encoded() }
    }

    var chapterType: ChapterType { ChapterType(raw: chapterInfo.type) }

    var chapterSymbol: String { chapterInfo.symbol ?? chapterType.defaultSymbol }

    /// The id of a chapter that is not a trip on the Chapters page, and the
    /// key its memories are written under: "chapter.<group id>".
    var chapterPageID: String { "chapter." + id }
}
