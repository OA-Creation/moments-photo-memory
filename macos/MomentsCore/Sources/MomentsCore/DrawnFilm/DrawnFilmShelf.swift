// high-risk: the drawn films the person had their AI make, kept beside the library
import Foundation

/// Where drawn films are kept: in a folder beside the store, one folder for
/// each film, so there is no table to migrate and a film travels as files.
///
///     Drawn Films/<chapter>/<film>/film.json, cast-r1.js, seg-s01-r1.js, …
///     Drawn Films/<chapter>/<film>/making.json
///
/// `film.json` is what is played (`DrawnFilm`). `making.json` is what only
/// this device knows of it: which photo each code stands for, and what the AI
/// counted. A file from a newer app, or one that cannot be read, is left
/// where it is and not shown.
public struct DrawnFilmShelf: Sendable {
    public static let folderName = "Drawn Films"
    /// Finished films kept of a chapter: the one on show and the one before.
    public static let keptFilms = 2

    /// `making.json`. A field added later is optional, so older files open.
    public struct Making: Codable, Equatable, Sendable {
        public static let format = 1

        public var format: Int
        public var chapterID: String
        public var filmID: UUID
        public var startedAt: Date
        /// Nil until the whole film was drawn once.
        public var finishedAt: Date?
        /// Which photo of the library each code stands for.
        public var photoIDs: [String: String]
        /// The model that drew it, by the name the person set up.
        public var model: String
        /// Everything the film used so far, tries and changes included.
        public var usage: AIUsage
        /// How far a film got: `drawn` once the AI wrote its last shot,
        /// `looked` once it saw its own pictures. Nil before.
        public var stage: Stage?
        /// The film this one changes, and what the person asked for.
        public var revises: UUID?
        public var saying: String?
        /// The shots a change has redrawn so far.
        public var changed: [String]?
        /// Which of `DrawnFilmLook.photoWays` brings the photos in.
        public var photoWay: Int?
        /// Why it stopped (`DrawnFilmStop`); nil when the app was closed.
        public var stopped: String?
        /// Every text sent for this film, to tell later what may no longer go.
        public var told: [String]?

        public enum Stage: String, Codable, Sendable { case drawn, looked }

        public init(chapterID: String, filmID: UUID, startedAt: Date, finishedAt: Date? = nil, photoIDs: [String: String], model: String, usage: AIUsage = AIUsage()) {
            format = Self.format
            self.chapterID = chapterID
            self.filmID = filmID
            self.startedAt = startedAt
            self.finishedAt = finishedAt
            self.photoIDs = photoIDs
            self.model = model
            self.usage = usage
        }
    }

    public let root: URL

    /// - Parameter library: the folder the store is in.
    public init(library: URL) {
        root = library.appendingPathComponent(Self.folderName, isDirectory: true)
        TestDataIsolationGuard.assertSafeFileURL(root, purpose: "DrawnFilmShelf")
    }

    public func folder(chapterID: String, filmID: UUID) -> URL {
        chapterFolder(chapterID).appendingPathComponent(filmID.uuidString, isDirectory: true)
    }

    /// The chapter's films that can be read, the newest first.
    public func films(of chapterID: String) -> [Making] {
        let folder = chapterFolder(chapterID)
        return names(in: folder).compactMap { name -> Making? in
            guard let making = making(in: folder.appendingPathComponent(name)), making.filmID.uuidString == name,
                  making.chapterID == chapterID else { return nil }
            return making
        }.sorted { ($0.startedAt, $0.filmID.uuidString) > ($1.startedAt, $1.filmID.uuidString) }
    }

    /// The film to show: the newest finished one, or the one being drawn when
    /// none is. A new film takes the old one's place only once it is whole.
    public func shown(for chapterID: String) -> Making? {
        let films = films(of: chapterID)
        return films.first { $0.finishedAt != nil } ?? films.first
    }

    /// The film still being drawn, if there is one newer than any finished.
    public func unfinished(for chapterID: String) -> Making? {
        films(of: chapterID).first.flatMap { $0.finishedAt == nil ? $0 : nil }
    }

    /// Every film on this device.
    public func all() -> [Making] {
        Self.filmFolders(in: root).compactMap { making(in: $0.url) }
    }

    /// A copy to change, so the film stays as it is until the change is whole.
    public func copy(_ making: Making, saying: String, now: Date) throws -> Making {
        var new = Making(chapterID: making.chapterID, filmID: UUID(), startedAt: now, photoIDs: making.photoIDs, model: making.model)
        new.revises = making.filmID
        new.saying = saying
        new.photoWay = making.photoWay
        new.told = making.told
        let old = DrawnFilmFolder(url: folder(chapterID: making.chapterID, filmID: making.filmID))
        var film = try old.open().film
        let folder = DrawnFilmFolder(url: folder(chapterID: new.chapterID, filmID: new.filmID))
        film.id = new.filmID
        do {
            try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
            for file in Self.files(in: old.url) where file.hasSuffix(".js") {
                try FileManager.default.copyItem(at: old.url.appendingPathComponent(file), to: folder.url.appendingPathComponent(file))
            }
            try folder.save(film)
            // Last: without it the copy is not a film yet.
            try save(new)
        } catch {
            try? FileManager.default.removeItem(at: folder.url)
            throw error
        }
        return new
    }

    public func save(_ making: Making) throws {
        let folder = folder(chapterID: making.chapterID, filmID: making.filmID)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(making).write(to: folder.appendingPathComponent("making.json"), options: .atomic)
    }

    /// Lets go of what a finished film replaces: finished ones past
    /// `keptFilms`, and older ones that never got finished.
    public func tidy(_ chapterID: String) {
        let films = films(of: chapterID)
        guard let newest = films.first(where: { $0.finishedAt != nil }) else { return }
        let finished = films.filter { $0.finishedAt != nil }.dropFirst(Self.keptFilms)
        let abandoned = films.filter { $0.finishedAt == nil && $0.startedAt < newest.startedAt }
        for making in finished + abandoned { remove(making) }
    }

    /// The person deleted the chapter for good: its films hold its words. A
    /// chapter that is only missing (a phone that fetches again) keeps them.
    /// Deleting a photo for good leaves the film, with an empty print where
    /// the photo was; a film's code never holds the picture itself.
    ///
    /// Also what this app cannot read, a newer app's film or a half-made copy:
    /// nothing would ever show or remove it again. Only where two chapters
    /// share a folder does one that names neither of them stay.
    public func removeAll(of chapterID: String) {
        struct Head: Decodable { var chapterID: String }
        let folder = chapterFolder(chapterID)
        let entries: [String] = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let found: [(url: URL, chapterID: String?)] = entries.map { name in
            let url = folder.appendingPathComponent(name)
            let data = try? Data(contentsOf: url.appendingPathComponent("making.json"))
            return (url, data.flatMap { try? JSONDecoder().decode(Head.self, from: $0) }?.chapterID)
        }
        let isShared: Bool = found.contains { $0.chapterID != nil && $0.chapterID != chapterID }
        for film in found where film.chapterID == chapterID || (film.chapterID == nil && !isShared) {
            try? FileManager.default.removeItem(at: film.url)
        }
    }

    /// Lets go of the films of chapters that have been gone for `retention`.
    /// A chapter can come back until then: its deletion undone, a library
    /// fetched again. So the first time one is missed only the day is kept,
    /// and a chapter that is there again starts anew. Nobody looked between
    /// two calls, so the time from one to the next counts for `longestGap` at
    /// most: a library that was half fetched a month ago removes nothing.
    /// - Parameter present: every chapter of the library. None at all is a
    ///   library that is not there yet, and says nothing.
    /// - Returns: the chapters whose films were removed.
    @discardableResult
    public func removeFilms(ofChaptersNotIn present: Set<String>, goneFor retention: TimeInterval, now: Date) -> [String] {
        guard !present.isEmpty else { return [] }
        struct Head: Decodable { var chapterID: String }
        let kept: Set<String> = Set(Self.filmFolders(in: root).compactMap { film in
            (try? Data(contentsOf: film.url.appendingPathComponent("making.json"))).flatMap { try? JSONDecoder().decode(Head.self, from: $0) }?.chapterID
        })
        let file = root.appendingPathComponent(Self.missedName)
        let before: [String: Missed] = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: Missed].self, from: $0) } ?? [:]
        var missed: [String: Missed] = [:]
        var removed: [String] = []
        for chapterID in kept.subtracting(present).sorted() {
            var gone: Missed = before[chapterID] ?? Missed(seconds: 0, seen: now)
            // Nothing for a clock that was ahead the last time.
            gone.seconds += min(max(0, now.timeIntervalSince(gone.seen)), Self.longestGap)
            gone.seen = now
            if gone.seconds >= retention {
                removeAll(of: chapterID)
                removed.append(chapterID)
            } else {
                missed[chapterID] = gone
            }
        }
        if missed != before { try? JSONEncoder().encode(missed).write(to: file, options: .atomic) }
        return removed
    }

    private static let longestGap: TimeInterval = 3 * 86_400

    /// How long a chapter has been gone, and when that was last looked at.
    private struct Missed: Codable, Equatable {
        var seconds: TimeInterval
        var seen: Date
    }

    /// The chapters with films that are gone. No film, so no backup takes it.
    private static let missedName = ".missed.json"

    /// Removes one film: one stopped before it had a single segment.
    public func remove(_ making: Making) {
        try? FileManager.default.removeItem(at: folder(chapterID: making.chapterID, filmID: making.filmID))
    }

    // MARK: Backup

    /// Copies every film into `destination` that is not there yet, each one
    /// whole: a film already there, perhaps changed since, is left alone.
    /// The list goes first, so what it names is still there to be copied;
    /// anything but a film's own files stays behind. One that cannot be copied
    /// does not keep the others: the first error is thrown at the end.
    public static func copyFilms(from source: URL, to destination: URL) throws {
        var failure: (any Error)?
        for film in filmFolders(in: source) {
            let target = destination.appendingPathComponent(film.path, isDirectory: true)
            guard !FileManager.default.fileExists(atPath: target.path) else { continue }
            do { try copy(film.url, to: target) } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    private static func copy(_ film: URL, to target: URL) throws {
        let manager = FileManager.default
        let staging = target.deletingLastPathComponent().appendingPathComponent(".incoming-\(UUID().uuidString)", isDirectory: true)
        // Gone already once it was moved into place.
        defer { try? manager.removeItem(at: staging) }
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        for file in files(in: film) {
            do {
                try manager.copyItem(at: film.appendingPathComponent(file), to: staging.appendingPathComponent(file))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                // An older version let go of meanwhile; the list no longer names it.
            }
        }
        // Without its list it is no film (nothing drawn yet, or removed just
        // now), and an empty one here would keep the whole one from coming back.
        guard manager.fileExists(atPath: staging.appendingPathComponent("film.json").path) else { return }
        try manager.moveItem(at: staging, to: target)
    }

    /// The bytes `copyFilms` takes.
    public static func size(of source: URL) -> Int64 {
        filmFolders(in: source).reduce(0) { total, film in
            total + files(in: film.url).reduce(0) { sum, file in
                let attributes = try? FileManager.default.attributesOfItem(atPath: film.url.appendingPathComponent(file).path)
                return sum + ((attributes?[.size] as? NSNumber)?.int64Value ?? 0)
            }
        }
    }

    private static func filmFolders(in root: URL) -> [(path: String, url: URL)] {
        names(in: root).flatMap { chapter in
            names(in: root.appendingPathComponent(chapter)).filter { UUID(uuidString: $0) != nil }.map { film in
                (chapter + "/" + film, root.appendingPathComponent(chapter).appendingPathComponent(film, isDirectory: true))
            }
        }
    }

    private static func files(in film: URL) -> [String] {
        let own = names(in: film).filter { name in
            guard name == "film.json" || name == "making.json" || name.hasSuffix(".js") else { return false }
            let type = (try? FileManager.default.attributesOfItem(atPath: film.appendingPathComponent(name).path))?[.type]
            return type as? FileAttributeType == .typeRegular
        }
        return own.filter { $0 == "film.json" } + own.filter { $0 != "film.json" }
    }

    // MARK: Files

    private func chapterFolder(_ chapterID: String) -> URL {
        root.appendingPathComponent(FilmFolder.safeName(chapterID), isDirectory: true)
    }

    private func making(in folder: URL) -> Making? {
        struct Head: Decodable { var format: Int }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("making.json")),
              let head = try? decoder.decode(Head.self, from: data), head.format <= Making.format else { return nil }
        return try? decoder.decode(Making.self, from: data)
    }

    private func names(in folder: URL) -> [String] { Self.names(in: folder) }

    private static func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }
}
