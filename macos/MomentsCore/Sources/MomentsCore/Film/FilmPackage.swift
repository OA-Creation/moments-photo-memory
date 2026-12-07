import Foundation

/// The chapter package a film run works from (`PACKAGE.md` in the film
/// studio): `chapter.json`, a thumbnail of every photo and clear copies of
/// the few most likely to be drawn. The app fills these types from what the
/// Chapters page already shows; nothing is sorted or renamed again here.
///
/// What may go in is the owner's rule for chapter films (AGENTS.md,
/// Privacy): words both people wrote, the days, places and route as grouped
/// (coordinates rounded to about 1 km, private places left out), who is in
/// each photo, and the pictures. Never file names, paths, Photos ids, other
/// EXIF, face prints or face crops; photos are known here only by an
/// opaque number (`p001`…).
public enum FilmPackage {
    public static let format = "moments-chapter-package/1"
    /// Clear copies (2048 px) in one package.
    public static let clearCopyLimit = 60
    /// Route coordinates keep two decimals: about 1.1 km north–south.
    public static let routeDecimals = 2
    public static let thumbnailSide = 512
    public static let clearSide = 2048

    /// Who someone is, from the packing Mac's side.
    public enum Role: String, Sendable {
        case me = "我"
        case partner = "恋人"
        case friend
    }

    public struct Person: Equatable, Sendable {
        /// "我", "恋人", or a friend's name as the People page shows it.
        public var key: String
        public var role: Role
        /// Stable across both Macs: "A" is the relay's owner, "B" the partner; friends "C", "D".
        public var label: String

        public init(key: String, role: Role, label: String) {
            self.key = key
            self.role = role
            self.label = label
        }
    }

    public struct Day: Equatable, Sendable {
        public var day: Int
        public var date: Date
        public var places: [String]

        public init(day: Int, date: Date, places: [String]) {
            self.day = day
            self.date = date
            self.places = places
        }
    }

    public struct RoutePoint: Equatable, Sendable {
        public var place: String
        public var latitude: Double
        public var longitude: Double
        /// Home, work and other places the person marked as their own.
        public var isPrivate: Bool

        public init(place: String, latitude: Double, longitude: Double, isPrivate: Bool) {
            self.place = place
            self.latitude = latitude
            self.longitude = longitude
            self.isPrivate = isPrivate
        }
    }

    public struct Photo: Equatable, Sendable {
        /// The app's own id; it never leaves the Mac.
        public var sourceID: String
        public var day: Int
        public var takenAt: Date?
        public var place: String?
        public var favorite: Bool
        /// Person keys (see `Person.key`) of who is in it.
        public var people: [String]
        /// Memories under this photo (used to pick the clear copies).
        public var memoryCount: Int
        public var commentCount: Int

        public init(sourceID: String, day: Int, takenAt: Date?, place: String?, favorite: Bool, people: [String], memoryCount: Int = 0, commentCount: Int = 0) {
            self.sourceID = sourceID
            self.day = day
            self.takenAt = takenAt
            self.place = place
            self.favorite = favorite
            self.people = people
            self.memoryCount = memoryCount
            self.commentCount = commentCount
        }
    }

    public struct Comment: Equatable, Sendable {
        public var by: String
        public var text: String

        public init(by: String, text: String) {
            self.by = by
            self.text = text
        }
    }

    public struct Memory: Equatable, Sendable {
        public enum Scope: Equatable, Sendable {
            case photo(String)
            case day(Int)
            case chapter
        }

        public var scope: Scope
        /// A person key.
        public var by: String
        public var text: String
        /// In reading order.
        public var comments: [Comment]

        public init(scope: Scope, by: String, text: String, comments: [Comment] = []) {
            self.scope = scope
            self.by = by
            self.text = text
            self.comments = comments
        }
    }

    public struct PlaceNote: Equatable, Sendable {
        public var place: String
        public var by: String
        public var text: String

        public init(place: String, by: String, text: String) {
            self.place = place
            self.by = by
            self.text = text
        }
    }

    public struct RunningJoke: Equatable, Sendable {
        public var phrase: String
        public var earlierChapters: Int

        public init(phrase: String, earlierChapters: Int) {
            self.phrase = phrase
            self.earlierChapters = earlierChapters
        }
    }

    public struct Input: Equatable, Sendable {
        public var title: String
        /// The chapter's kind as the app names it (`trip`, `longStay`, …).
        public var kind: String
        public var startDate: Date?
        public var endDate: Date?
        public var people: [Person]
        public var days: [Day]
        public var route: [RoutePoint]
        /// In the order the Chapters page shows them.
        public var photos: [Photo]
        public var memories: [Memory]
        public var placeNotes: [PlaceNote]
        public var running: [RunningJoke]
        /// Approved `character.json`, as the run handed it back.
        public var character: FilmJSON?
        /// Only for synthetic test packages.
        public var fictional: Bool

        public init(title: String, kind: String, startDate: Date?, endDate: Date?, people: [Person], days: [Day], route: [RoutePoint],
                    photos: [Photo], memories: [Memory], placeNotes: [PlaceNote] = [], running: [RunningJoke] = [],
                    character: FilmJSON? = nil, fictional: Bool = false) {
            self.title = title
            self.kind = kind
            self.startDate = startDate
            self.endDate = endDate
            self.people = people
            self.days = days
            self.route = route
            self.photos = photos
            self.memories = memories
            self.placeNotes = placeNotes
            self.running = running
            self.character = character
            self.fictional = fictional
        }
    }

    public struct Plan: Equatable, Sendable {
        /// `chapter.json`.
        public var chapterJSON: Data
        /// The app's photo id → its number in the package.
        public var packageIDs: [String: String]
        /// App photo ids that get a clear copy, in package order.
        public var clearCopies: [String]
        /// Package path of each photo's thumbnail and clear copy.
        public func thumbnailPath(_ sourceID: String) -> String? { packageIDs[sourceID].map { "photos/thumb/\($0).jpg" } }
        public func clearPath(_ sourceID: String) -> String? {
            clearCopies.contains(sourceID) ? packageIDs[sourceID].map { "photos/large/\($0).jpg" } : nil
        }
    }

    /// Builds `chapter.json` and decides which photos get a clear copy.
    public static func plan(_ input: Input, timeZone: TimeZone = .current) throws -> Plan {
        var packageIDs: [String: String] = [:]
        var photos: [Photo] = []
        for photo in input.photos where packageIDs[photo.sourceID] == nil {
            packageIDs[photo.sourceID] = String(format: "p%03d", photos.count + 1)
            photos.append(photo)
        }
        let clear = clearCopies(photos)
        let clearSet = Set(clear)
        let knownPeople = Set(input.people.map(\.key))

        let day = DateFormatter()
        day.calendar = Calendar(identifier: .gregorian)
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = timeZone
        day.dateFormat = "yyyy-MM-dd"
        let time = ISO8601DateFormatter()
        time.timeZone = timeZone
        time.formatOptions = [.withInternetDateTime]

        var people: [String: FilmJSON] = [:]
        for person in input.people {
            people[person.key] = .object(["label": .string(person.label), "role": .string(person.role == .friend ? "friend" : person.role.rawValue)])
        }

        let photoObjects: [FilmJSON] = photos.map { photo in
            let id = packageIDs[photo.sourceID] ?? ""
            return .object([
                "id": .string(id),
                "day": .int(photo.day),
                "takenAt": .optional(photo.takenAt.map(time.string(from:))),
                "place": .optional(photo.place),
                "favorite": .bool(photo.favorite),
                "people": .array(photo.people.filter(knownPeople.contains).map(FilmJSON.string)),
                "thumb": .string("photos/thumb/\(id).jpg"),
                "large": clearSet.contains(photo.sourceID) ? .string("photos/large/\(id).jpg") : .null,
            ])
        }

        var memoryObjects: [FilmJSON] = []
        for memory in input.memories {
            let text = memory.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let id = "m\(memoryObjects.count + 1)"
            var object: [String: FilmJSON] = ["id": .string(id), "by": .string(memory.by), "text": .string(text), "photo": .null, "day": .null]
            switch memory.scope {
            case .photo(let source):
                guard let packageID = packageIDs[source] else { continue }
                object["photo"] = .string(packageID)
            case .day(let number):
                object["day"] = .int(number)
            case .chapter:
                break
            }
            var comments: [FilmJSON] = []
            for comment in memory.comments {
                let words = comment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !words.isEmpty else { continue }
                comments.append(.object(["id": .string("\(id)c\(comments.count + 1)"), "by": .string(comment.by), "text": .string(words)]))
            }
            object["comments"] = .array(comments)
            memoryObjects.append(.object(object))
        }

        let chapter: FilmJSON = .object([
            "format": .string(format),
            "fictional": .bool(input.fictional),
            "title": .string(input.title),
            "kind": .string(input.kind),
            "dates": .object([
                "start": .optional(input.startDate.map(day.string(from:))),
                "end": .optional(input.endDate.map(day.string(from:))),
            ]),
            "people": .object(people),
            "days": .array(input.days.map { item in
                .object(["day": .int(item.day), "date": .string(day.string(from: item.date)), "places": .array(item.places.map(FilmJSON.string))])
            }),
            "route": .array(route(input.route).map { point in
                .object(["place": .string(point.place), "lat": .number(point.latitude), "lon": .number(point.longitude)])
            }),
            "photos": .array(photoObjects),
            "memories": .array(memoryObjects),
            "placeNotes": .array(input.placeNotes.compactMap { note in
                let text = note.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : .object(["place": .string(note.place), "by": .string(note.by), "text": .string(text)])
            }),
            "running": .array(input.running.map { .object(["phrase": .string($0.phrase), "earlierChapters": .int($0.earlierChapters)]) }),
            "counts": .object([
                "photos": .int(photos.count),
                "days": .int(input.days.count),
                "places": .int(Set(input.days.flatMap(\.places)).count),
                "memories": .int(memoryObjects.count),
            ]),
            "character": input.character ?? .null,
        ])
        return Plan(chapterJSON: try chapter.encoded(pretty: true), packageIDs: packageIDs, clearCopies: clear)
    }

    /// The route as it may leave the Mac: private places dropped, each point
    /// rounded to about 1 km, and a place repeated right after itself once.
    public static func route(_ points: [RoutePoint]) -> [RoutePoint] {
        let scale = pow(10, Double(routeDecimals))
        var result: [RoutePoint] = []
        for point in points where !point.isPrivate && point.latitude.isFinite && point.longitude.isFinite {
            var rounded = point
            rounded.latitude = (point.latitude * scale).rounded() / scale
            rounded.longitude = (point.longitude * scale).rounded() / scale
            if let last = result.last, last.place == rounded.place, last.latitude == rounded.latitude, last.longitude == rounded.longitude { continue }
            result.append(rounded)
        }
        return result
    }

    /// The photos most likely to be drawn, by what was written about them,
    /// then favourites, then the two people in them; the rest of the room is
    /// spread evenly over the chapter so every day has some. In package order.
    public static func clearCopies(_ photos: [Photo], limit: Int = clearCopyLimit) -> [String] {
        guard photos.count > limit else { return photos.map(\.sourceID) }
        func score(_ photo: Photo) -> Int {
            let main = photo.people.contains(Role.me.rawValue) || photo.people.contains(Role.partner.rawValue)
            return min(photo.memoryCount, 2) * 8 + min(photo.commentCount, 3) * 2 + (photo.favorite ? 4 : 0) + (main ? 1 : 0)
        }
        var chosen: Set<String> = []
        let ranked = photos.enumerated()
            .filter { score($0.element) > 1 }
            .sorted { (score($0.element), -$0.offset) > (score($1.element), -$1.offset) }
        for (_, photo) in ranked.prefix(limit * 2 / 3) { chosen.insert(photo.sourceID) }
        let rest = photos.filter { !chosen.contains($0.sourceID) }
        let room = limit - chosen.count
        if room > 0, !rest.isEmpty {
            let step = Double(rest.count) / Double(room)
            for index in 0..<room {
                let pick = min(rest.count - 1, Int((Double(index) + 0.5) * step))
                chosen.insert(rest[pick].sourceID)
            }
        }
        return photos.map(\.sourceID).filter(chosen.contains)
    }

    /// The whole zip: `chapter.json`, then each picture the app made
    /// (thumbnails for every photo, clear copies for the chosen), plus any
    /// extra file such as an approved `script.json`.
    public static func zip(plan: Plan, thumbnails: [String: Data], clear: [String: Data], extra: [String: Data] = [:]) throws -> Data {
        var writer = FilmZipWriter()
        try writer.add("chapter.json", plan.chapterJSON)
        for name in extra.keys.sorted() { try writer.add(name, extra[name] ?? Data()) }
        for (source, id) in plan.packageIDs.sorted(by: { $0.value < $1.value }) {
            if let data = thumbnails[source] { try writer.add("photos/thumb/\(id).jpg", data) }
            if let data = clear[source], plan.clearCopies.contains(source) { try writer.add("photos/large/\(id).jpg", data) }
        }
        return try writer.finished()
    }
}
