// high-risk: sharing: what the page of a chapter with friends says about its photos and words
import Foundation

/// A chapter with friends as its page shows it: the words about the whole
/// chapter, then the photos by day and time with their words. Built from one
/// complete read, so what isn't in it was really taken out. It holds names
/// and record names: to show, never to store, log or send on.
public struct FriendChapterPage: Equatable, Sendable {
    public enum Writer: Equatable, Sendable {
        case me
        case named(String)
        /// iCloud doesn't say.
        case unknown
    }

    public struct Words: Equatable, Sendable, Identifiable {
        public let id: String
        public let writer: Writer
        public let text: String

        public init(id: String, writer: Writer, text: String) {
            self.id = id
            self.writer = writer
            self.text = text
        }
    }

    public struct Photo: Equatable, Sendable, Identifiable {
        public enum Look: Equatable, Sendable {
            case picture
            /// It is in the chapter, but can't be shown now.
            case notLoaded
            /// Made by a newer Moments.
            case newerVersion
            /// Only its words are left.
            case removed
        }

        public let id: String
        /// Nil if words stand under a photo that can't be told.
        public let photo: FriendPhotoID?
        public let look: Look
        /// The clock time at the place, to be written in GMT.
        public let taken: Date?
        /// Nil unless the photo itself is shown.
        public let addedBy: Writer?
        public let words: [Words]
    }

    /// What stands side by side: one photo, or two without words.
    public struct Row: Equatable, Sendable, Identifiable {
        public let photos: [Photo]
        public var id: String { photos[0].id }
    }

    public struct Day: Equatable, Sendable, Identifiable {
        /// `20261129`, or `undated`.
        public let id: String
        /// Noon of the day in GMT; nil for the photos without a date.
        public let date: Date?
        public let photos: [Photo]
        /// The photos that are in the chapter, also those that can't be
        /// shown. Those that were taken out don't count.
        public let count: Int

        /// Photos without words go in pairs while the text is not too large
        /// for that; one with words, or without its picture, has the width.
        /// - Parameter alone: photos with something else under them.
        public func rows(inPairs: Bool, alone: Set<FriendPhotoID> = []) -> [Row] {
            var rows: [Row] = []
            var waiting: Photo?
            for photo in photos {
                guard inPairs, photo.look == .picture, photo.words.isEmpty, photo.photo.map(alone.contains) != true else {
                    if let alone = waiting { rows.append(Row(photos: [alone])) }
                    waiting = nil
                    rows.append(Row(photos: [photo]))
                    continue
                }
                if let first = waiting {
                    rows.append(Row(photos: [first, photo]))
                    waiting = nil
                } else {
                    waiting = photo
                }
            }
            if let alone = waiting { rows.append(Row(photos: [alone])) }
            return rows
        }
    }

    /// What this app can't show of the chapter.
    public enum Missing: Equatable, Sendable { case nothing, partly, newerVersion }

    /// Nil if the heading can't be read: the card's title stands then.
    public let title: String?
    public let starter: Writer
    public let opening: [Words]
    /// In order, the photos without a date last.
    public let days: [Day]
    public let photoCount: Int
    public let missing: Missing

    /// The first photo that can be shown, for the top of the page.
    public var cover: FriendPhotoID? { pictures.first?.photo }
    /// In the order of the page.
    public var pictures: [Photo] { days.flatMap(\.photos).filter { $0.look == .picture } }
    /// From the first day with a photo in the chapter to the last, in GMT.
    public var range: ChapterDays? {
        let dates: [Date] = days.filter { $0.count > 0 }.compactMap(\.date)
        return ChapterDays(start: nil, end: nil, photoDays: dates, calendar: Self.calendar)
    }

    /// Clock times have no zone, so they are kept and written in GMT.
    public static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    /// - Parameters:
    ///   - names: what iCloud calls whoever is in, by account.
    ///   - keeping: photos with this person's unsent words, which have their
    ///     place also once they were taken out.
    public init(_ reading: FriendChapterReading, names: [String: String], keeping: Set<FriendPhotoID> = []) {
        func writer(_ account: String) -> Writer {
            if account == reading.me { return .me }
            guard let name = names[account]?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return .unknown }
            return .named(name)
        }
        func words(_ entry: FriendChapterReading.Entry) -> Words {
            Words(id: entry.name, writer: writer(entry.writer), text: entry.text)
        }
        title = reading.title
        starter = writer(reading.starter)

        var opening: [Words] = [], under: [FriendPhotoID: [Words]] = [:], unclear: [Photo] = []
        for entry in reading.entries {
            switch entry.place {
            case .chapter: opening.append(words(entry))
            case .photo(let id): under[id, default: []].append(words(entry))
            case .unreadablePhoto:
                unclear.append(Photo(id: entry.name, photo: nil, look: .notLoaded, taken: nil, addedBy: nil, words: [words(entry)]))
            }
        }
        self.opening = opening

        var placed: [(id: FriendPhotoID, photo: Photo)] = []
        func place(_ id: FriendPhotoID, _ look: Photo.Look, _ addedBy: Writer?) {
            placed.append((id, Photo(
                id: id.name, photo: id, look: look, taken: Self.date(id.time), addedBy: addedBy, words: under.removeValue(forKey: id) ?? []
            )))
        }
        for photo in reading.photos { place(photo.id, .picture, writer(photo.writer)) }
        var nameless = 0
        for record in reading.unavailable {
            guard case .photo(let id) = record.kind else { continue }
            let look: Photo.Look = record.reason == .newerVersion ? .newerVersion : .notLoaded
            if let id {
                place(id, look, nil)
            } else {
                nameless += 1
                unclear.append(Photo(id: record.name, photo: nil, look: look, taken: nil, addedBy: nil, words: []))
            }
        }
        photoCount = placed.count + nameless
        // What is left stands under a photo that the read didn't name.
        let placedIDs = Set(placed.map(\.id))
        for id in Set(under.keys).union(keeping.subtracting(placedIDs)) { place(id, .removed, nil) }
        placed.sort { $0.id < $1.id }

        var days: [Day] = []
        var open: (day: String?, photos: [Photo]) = (nil, [])
        func close() {
            guard let day = open.day else { return }
            days.append(Day(
                id: day, date: Self.date(.taken(day + "T120000")), photos: open.photos, count: open.photos.count { $0.look != .removed }
            ))
        }
        for (id, photo) in placed {
            guard let day = id.time.day else { continue }
            if day != open.day { close(); open = (day, []) }
            open.photos.append(photo)
        }
        close()
        let undated: [Photo] = placed.filter { $0.id.time.day == nil }.map(\.photo)
        if !undated.isEmpty || !unclear.isEmpty {
            days.append(Day(
                id: "undated", date: nil, photos: undated + unclear, count: undated.count { $0.look != .removed } + nameless
            ))
        }
        self.days = days
        missing = Self.missing(reading.unavailable)
    }

    /// A writer's own record says who may post; without it nothing is hidden
    /// here. A photo says in its own place that a newer app is needed.
    private static func missing(_ records: [FriendChapterReading.Unavailable]) -> Missing {
        var newer = false
        for record in records where record.kind != .writer {
            guard record.reason == .newerVersion else { return .partly }
            if case .photo = record.kind { continue }
            newer = true
        }
        return newer ? .newerVersion : .nothing
    }

    /// On `calendar`; nil without one.
    public static func date(_ time: FriendPhotoTime) -> Date? {
        guard case .taken(let text) = time, text.count == 15 else { return nil }
        func number(_ from: Int, _ length: Int) -> Int? { Int(text.dropFirst(from).prefix(length)) }
        return calendar.date(from: DateComponents(
            year: number(0, 4), month: number(4, 2), day: number(6, 2), hour: number(9, 2), minute: number(11, 2), second: number(13, 2)
        ))
    }
}
