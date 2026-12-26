// high-risk: privacy: decides everything about a chapter that is sent to the person's AI for a drawn film
import Foundation

/// What a chapter looks like in the library, before anything is left out.
/// It never leaves the device: `DrawnFilmPacket.make` is the only reader and
/// decides what may go ("Drawn chapter films" in docs/architecture.md).
/// It has no field for a file name, a path, a time of day or a letter, so
/// those cannot be passed on by mistake.
public struct DrawnFilmSource: Sendable {
    public enum Who: Hashable, Sendable {
        case me, partner
        case friend(id: String, name: String)
    }

    public struct Reply: Sendable {
        public var isOwn: Bool
        public var text: String

        public init(isOwn: Bool, text: String) {
            self.isOwn = isOwn
            self.text = text
        }
    }

    public struct Words: Sendable {
        public var isOwn: Bool
        public var text: String
        /// Written to be opened together, once both have written.
        public var opensTogether: Bool
        public var replies: [Reply]

        public init(isOwn: Bool, text: String, opensTogether: Bool = false, replies: [Reply] = []) {
            self.isOwn = isOwn
            self.text = text
            self.opensTogether = opensTogether
            self.replies = replies
        }
    }

    public struct Photo: Sendable {
        /// The app's own id; only `DrawnFilmPacket.photoIDs` keeps it.
        public var id: String
        public var isOwn: Bool
        public var isDeleted: Bool
        /// False for a video or a screenshot: its words count, its picture never goes.
        public var isPicture: Bool
        /// `yyyy-MM-dd`.
        public var dayKey: String?
        /// Only to keep near-identical shots apart.
        public var takenAt: Date?
        /// Only to recognise the person's own places.
        public var coordinate: GeoPoint?
        /// The town's name.
        public var town: String?
        public var isFavorite: Bool
        public var people: [Who]
        public var words: [Words]

        public init(id: String, isOwn: Bool = true, isDeleted: Bool = false, isPicture: Bool = true, dayKey: String?, takenAt: Date? = nil,
                    coordinate: GeoPoint? = nil, town: String? = nil, isFavorite: Bool = false, people: [Who] = [], words: [Words] = []) {
            self.id = id
            self.isOwn = isOwn
            self.isDeleted = isDeleted
            self.isPicture = isPicture
            self.dayKey = dayKey
            self.takenAt = takenAt
            self.coordinate = coordinate
            self.town = town
            self.isFavorite = isFavorite
            self.people = people
            self.words = words
        }
    }

    /// Only a name one of the two people typed. Empty for a name the app made:
    /// those carry the names of spots and of the town around home.
    public var title: String
    /// False when the partner typed it.
    public var titleIsOwn: Bool
    /// Shared with the partner, for certain. When the app cannot tell, false:
    /// then nothing the partner wrote or took goes.
    public var isShared: Bool
    /// In the order the chapter shows them.
    public var photos: [Photo]
    /// Written on a day, by its `yyyy-MM-dd` key.
    public var dayWords: [(day: String, words: Words)]
    public var chapterWords: [Words]
    /// Home, work and the other places the person marked as their own.
    public var ownPlaces: [GeoPoint]

    public init(title: String, titleIsOwn: Bool = true, isShared: Bool, photos: [Photo], dayWords: [(day: String, words: Words)] = [], chapterWords: [Words] = [],
                ownPlaces: [GeoPoint] = []) {
        self.title = title
        self.titleIsOwn = titleIsOwn
        self.isShared = isShared
        self.photos = photos
        self.dayWords = dayWords
        self.chapterWords = chapterWords
        self.ownPlaces = ownPlaces
    }

    /// Why the packet has no photo, when it has none.
    public var obstacle: DrawnFilmObstacle {
        let pictures: [Photo] = photos.filter { $0.isPicture && !$0.isDeleted }
        if pictures.isEmpty { return DrawnFilmObstacle(.nothingToDraw) }
        return DrawnFilmObstacle(isShared || pictures.contains(where: \.isOwn) ? .picturesAway : .onlyTheirs)
    }
}

/// Everything about a chapter that goes to the person's AI for a drawn
/// film: `facts` as JSON and one small picture for each of `facts.photos`.
/// Owner, 2026-12-23: at most 12 small photos, the words both people wrote,
/// the dates, the rough places and who is in each photo; never originals,
/// videos or exact places.
public struct DrawnFilmPacket: Equatable, Sendable {
    public static let photoLimit = 12
    /// The longest side of a picture that may be sent.
    public static let maximumPixels = 512
    static let friendLimit = 6
    /// Characters of one piece of writing, and of all of them.
    static let wordsLimit = 1_500
    static let wordsBudget = 24_000

    public struct Person: Codable, Equatable, Sendable {
        /// "A" is the person making the film, "B" the partner, then friends.
        public var code: String
        public var role: String
        public var name: String?
    }

    public struct Day: Codable, Equatable, Sendable {
        public var date: String
        public var towns: [String]
    }

    public struct Photo: Codable, Equatable, Sendable {
        /// `p1`, `p2`, … as a drawn film names its photos.
        public var code: String
        public var date: String?
        public var town: String?
        public var people: [String]
    }

    public struct Reply: Codable, Equatable, Sendable {
        public var by: String
        public var text: String
    }

    public struct Words: Codable, Equatable, Sendable {
        public var by: String
        public var text: String
        public var date: String?
        public var photo: String?
        public var replies: [Reply]?
    }

    public struct Facts: Codable, Equatable, Sendable {
        public var title: String
        public var people: [Person]
        public var days: [Day]
        public var photos: [Photo]
        public var words: [Words]
    }

    public var facts: Facts
    /// Photo code → the app's photo id. Stays on the device.
    public var photoIDs: [String: String]

    /// The facts as they are sent.
    public func json() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(facts), as: UTF8.self)
    }

    /// `unreadable`: photos whose small picture could not be made here; the
    /// next best ones take their place. `keeping`: the codes a film that is
    /// already begun gave its photos. Those that may still go keep their code;
    /// no other photo joins them.
    public static func make(_ source: DrawnFilmSource, unreadable: Set<String> = [], keeping known: [String: String]? = nil) -> DrawnFilmPacket {
        let photos = source.photos.filter { !$0.isDeleted && (source.isShared || $0.isOwn) }
        // A town with one of the person's own places in or near it is not named.
        let hiddenTowns = Set(photos.compactMap { photo -> String? in
            guard let town = photo.town, let point = photo.coordinate else { return nil }
            return source.ownPlaces.contains { $0.distance(to: point) <= KnownPlaceBook.samePlaceMeters } ? town : nil
        })
        func town(_ photo: DrawnFilmSource.Photo) -> String? {
            // Without a coordinate nobody can tell whose place it is.
            guard photo.coordinate != nil, let town = trimmed(photo.town), let raw = photo.town, !hiddenTowns.contains(raw) else { return nil }
            return town
        }

        var chosen = photos.filter { $0.isPicture && !unreadable.contains($0.id) }
        var codes: [String: String] = [:]
        if let known {
            for (code, id) in known { codes[id] = code }
            chosen = Array(chosen.filter { codes[$0.id] != nil }.prefix(photoLimit))
            codes = codes.filter { id, _ in chosen.contains { $0.id == id } }
        } else {
            chosen = choose(chosen)
            for photo in chosen { codes[photo.id] = "p\(codes.count + 1)" }
        }

        var personCodes: [DrawnFilmSource.Who: String] = [.me: "A", .partner: "B"]
        var people = [Person(code: "A", role: "me", name: nil), Person(code: "B", role: "partner", name: nil)]
        for who in chosen.flatMap(\.people) {
            guard case .friend(_, let raw) = who, personCodes[who] == nil, people.count < 2 + friendLimit, let name = trimmed(raw) else { continue }
            let code = String(UnicodeScalar(UInt8(65 + people.count)))
            personCodes[who] = code
            people.append(Person(code: code, role: "friend", name: name))
        }

        var days: [Day] = []
        for photo in photos {
            guard let date = photo.dayKey else { continue }
            let index = days.firstIndex { $0.date == date } ?? days.count
            if index == days.count { days.append(Day(date: date, towns: [])) }
            if let town = town(photo), !days[index].towns.contains(town) { days[index].towns.append(town) }
        }

        return DrawnFilmPacket(
            facts: Facts(
                title: source.isShared || source.titleIsOwn ? trimmed(source.title).map(cut) ?? "" : "",
                people: people,
                days: days.sorted { $0.date < $1.date },
                photos: chosen.map { photo in
                    var seen: Set<String> = []
                    return Photo(code: codes[photo.id] ?? "", date: photo.dayKey, town: town(photo),
                                 people: photo.people.compactMap { personCodes[$0] }.filter { seen.insert($0).inserted })
                },
                words: words(source, photos: photos, codes: codes)
            ),
            photoIDs: Dictionary(uniqueKeysWithValues: codes.map { ($0.value, $0.key) })
        )
    }

    // MARK: Words

    /// The words that may go: none still sealed from either side, and none
    /// of the partner's from a chapter that is not shared.
    private static func words(_ source: DrawnFilmSource, photos: [DrawnFilmSource.Photo], codes: [String: String]) -> [Words] {
        func sendable(_ words: DrawnFilmSource.Words, date: String?, photo: String?) -> Words? {
            guard source.isShared || words.isOwn, let text = trimmed(words.text) else { return nil }
            let replies = words.replies.compactMap { reply -> Reply? in
                guard source.isShared || reply.isOwn, let text = trimmed(reply.text) else { return nil }
                return Reply(by: reply.isOwn ? "A" : "B", text: cut(text))
            }
            return Words(by: words.isOwn ? "A" : "B", text: cut(text), date: date, photo: photo, replies: replies.isEmpty ? nil : replies)
        }

        var all = source.chapterWords.compactMap { sendable($0, date: nil, photo: nil) }
        all += source.dayWords.compactMap { sendable($0.words, date: $0.day, photo: nil) }
        for photo in photos {
            let written = photo.words.filter { trimmed($0.text) != nil }
            // Opened only once both have written; until then neither side's
            // words on this photo go, so the film gives nothing away.
            let sealed = written.contains(where: \.opensTogether) && !(written.contains(where: \.isOwn) && written.contains { !$0.isOwn })
            if sealed { continue }
            all += written.compactMap { sendable($0, date: photo.dayKey, photo: codes[photo.id]) }
        }

        // A chapter with very much writing: what goes with the chapter, its
        // days and the pictures sent first, then the rest spread evenly.
        func size(_ words: Words) -> Int { words.text.count + (words.replies ?? []).reduce(0) { $0 + $1.text.count } }
        guard all.reduce(0, { $0 + size($1) }) > wordsBudget else { return all }
        let first = all.indices.filter { all[$0].photo != nil || all[$0].date == nil }
        let rest = all.indices.filter { all[$0].photo == nil && all[$0].date != nil }
        let stride = max(1, Int(Double(rest.count).squareRoot()))
        let spread = (0..<stride).flatMap { start in Swift.stride(from: start, to: rest.count, by: stride).map { rest[$0] } }
        var kept: Set<Int> = []
        var used = 0
        for index in first + spread where used + size(all[index]) <= wordsBudget {
            used += size(all[index])
            kept.insert(index)
        }
        return all.indices.filter(kept.contains).map { all[$0] }
    }

    private static func trimmed(_ text: String?) -> String? {
        let text = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    private static func cut(_ text: String) -> String {
        text.count > wordsLimit ? String(text.prefix(wordsLimit)) + "…" : text
    }

    // MARK: Pictures

    /// The photos to send, in the chapter's order: those with words, hearts
    /// and the two people in them, a little less for each one already taken
    /// from the same day, never two taken within a minute while others are left.
    private static func choose(_ photos: [DrawnFilmSource.Photo]) -> [DrawnFilmSource.Photo] {
        var left = Array(photos.indices)
        var chosen: [Int] = []
        while chosen.count < photoLimit, !left.isEmpty {
            func score(_ index: Int) -> Int {
                let photo = photos[index]
                var score = min(photo.words.count, 2) * 6 + (photo.isFavorite ? 4 : 0)
                for who in [DrawnFilmSource.Who.me, .partner] where photo.people.contains(who) {
                    // The film has to know what the two look like.
                    score += chosen.filter { photos[$0].people.contains(who) }.count < 2 ? 8 : 1
                }
                score -= 5 * chosen.filter { photos[$0].dayKey == photo.dayKey }.count
                if let taken = photo.takenAt, chosen.contains(where: { photos[$0].takenAt.map { abs($0.timeIntervalSince(taken)) < 60 } ?? false }) {
                    score -= 1_000
                }
                return score
            }
            let scores = left.map(score)
            guard let best = left.indices.max(by: { (scores[$0], -left[$0]) < (scores[$1], -left[$1]) }) else { break }
            chosen.append(left.remove(at: best))
        }
        return chosen.sorted().map { photos[$0] }
    }
}
