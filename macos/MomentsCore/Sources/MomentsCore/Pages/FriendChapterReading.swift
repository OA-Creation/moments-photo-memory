import Foundation

/// A chapter shared with friends, laid out for reading: day by day where the
/// photos were taken, large photos for the ones with words, the rest two in a row.
public struct FriendChapterReading: Equatable, Sendable {
    public enum Block: Equatable, Identifiable, Sendable {
        case large(FriendChapter.Photo, [FriendChapter.Words])
        /// One or two photos nobody wrote about.
        case small([FriendChapter.Photo])

        public var id: String {
            switch self {
            case .large(let photo, _): photo.id
            case .small(let photos): photos.first?.id ?? ""
            }
        }
    }

    public struct Day: Equatable, Identifiable, Sendable {
        public var id: String
        /// Midnight GMT of the day it was there; nil for photos without a date.
        public var date: Date?
        public var photoCount: Int
        public var blocks: [Block]
    }

    /// Words on the chapter as a whole.
    public var chapterWords: [FriendChapter.Words]
    public var days: [Day]

    public var firstDay: Date? { days.first?.date }
    public var lastDay: Date? { days.last { $0.date != nil }?.date }
    /// From the first day to the last, both counted; 0 without dates.
    public var dayCount: Int {
        guard let firstDay, let lastDay else { return 0 }
        return Int((lastDay.timeIntervalSince(firstDay) / Self.daySeconds).rounded()) + 1
    }

    static let daySeconds: TimeInterval = 86_400

    /// `timeZone` is used for photos that don't know where they were taken.
    public init(_ chapter: FriendChapter, timeZone: TimeZone = .current) {
        chapterWords = chapter.words.filter { $0.photoID == nil }
        let words: [String?: [FriendChapter.Words]] = Dictionary(grouping: chapter.words, by: \.photoID)
        let byDay: [Date?: [FriendChapter.Photo]] = Dictionary(grouping: chapter.photos) { Self.day(of: $0, timeZone: timeZone) }
        let order: [Date?] = byDay.keys.sorted { ($0 ?? .distantFuture) < ($1 ?? .distantFuture) }
        days = order.map { (date: Date?) -> Day in
            let photos: [FriendChapter.Photo] = byDay[date] ?? []
            return Day(
                id: date.map { "day-\(Int($0.timeIntervalSince1970 / Self.daySeconds))" } ?? "no-date",
                date: date, photoCount: photos.count, blocks: Self.blocks(photos, words: words)
            )
        }
    }

    /// Every photo in the order it is read, for paging through them.
    public var photos: [FriendChapter.Photo] {
        days.flatMap(\.blocks).flatMap { (block: Block) -> [FriendChapter.Photo] in
            switch block {
            case .large(let photo, _): [photo]
            case .small(let photos): photos
            }
        }
    }

    /// The time zone a photo's time is shown in.
    public static func timeZone(of photo: FriendChapter.Photo, otherwise timeZone: TimeZone = .current) -> TimeZone {
        photo.timeZoneOffset.flatMap { TimeZone(secondsFromGMT: $0 * 60) } ?? timeZone
    }

    private static func day(of photo: FriendChapter.Photo, timeZone: TimeZone) -> Date? {
        guard let takenAt = photo.takenAt else { return nil }
        let offset = Double(Self.timeZone(of: photo, otherwise: timeZone).secondsFromGMT(for: takenAt))
        return Date(timeIntervalSince1970: ((takenAt.timeIntervalSince1970 + offset) / daySeconds).rounded(.down) * daySeconds)
    }

    private static func blocks(_ photos: [FriendChapter.Photo], words: [String?: [FriendChapter.Words]]) -> [Block] {
        var blocks: [Block] = []
        var row: [FriendChapter.Photo] = []
        func closeRow() {
            if !row.isEmpty { blocks.append(.small(row)) }
            row = []
        }
        for photo in photos {
            if let written = words[photo.id] {
                closeRow()
                blocks.append(.large(photo, written))
            } else {
                row.append(photo)
                if row.count == 2 { closeRow() }
            }
        }
        closeRow()
        return blocks
    }
}
