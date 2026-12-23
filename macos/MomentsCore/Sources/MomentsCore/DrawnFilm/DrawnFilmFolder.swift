// high-risk: films the device draws itself: each film's list and the code of its segments
import Foundation

/// One drawn film on disk. The code is written first and `film.json` last and
/// whole, so quitting or losing power at any moment leaves a film that opens:
/// either the segment is in the list with its file, or it is still to be drawn.
public struct DrawnFilmFolder: Sendable {
    public static let manifestName = "film.json"

    public let url: URL

    public init(url: URL) { self.url = url }

    /// The film as it stands. A segment whose code is gone or does not match
    /// goes back to `planned` and is named in `faults`; the others stay.
    public func open() throws -> (film: DrawnFilm, faults: [DrawnFilmFault]) {
        let manifest: Data = try Self.read(url.appendingPathComponent(Self.manifestName), limit: DrawnFilmLimits.manifestBytes, segment: nil)
        var film: DrawnFilm = try DrawnFilm.read(manifest)
        var faults: [DrawnFilmFault] = []
        var total = 0
        if film.cast != nil { total += try castCode(of: film).utf8.count }
        for index in film.segments.indices where film.segments[index].state == .ready {
            do {
                total += try code(of: film.segments[index]).utf8.count
                guard total <= DrawnFilmLimits.filmBytes else {
                    throw DrawnFilmFault(.tooHeavy, segment: film.segments[index].id, detail: "all code together is over 2 MB")
                }
            } catch let fault as DrawnFilmFault {
                faults.append(fault)
                film.segments[index].state = .planned
                film.state = .drawing
            }
        }
        return (film, faults)
    }

    public func save(_ film: DrawnFilm) throws {
        try film.check()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(film).write(to: url.appendingPathComponent(Self.manifestName), options: .atomic)
    }

    /// Adds the next shot of a film that is being drawn.
    public func append(_ code: String, title: String, start: Double, end: Double, to film: DrawnFilm) throws -> DrawnFilm {
        var film = film
        let id = String(format: "s%02d", film.segments.count + 1)
        film.segments.append(DrawnFilm.Segment(id: id, title: title, start: start, end: end))
        // Refused before anything is written.
        try film.check()
        return try put(code, segment: id, in: film)
    }

    /// Puts a segment's new code in place and answers the film that has it.
    /// The version before stays on disk, so a change can be taken back.
    public func put(_ code: String, segment id: String, in film: DrawnFilm) throws -> DrawnFilm {
        guard let index = film.segments.firstIndex(where: { $0.id == id }) else {
            throw DrawnFilmFault(.badManifest, segment: id, detail: "no such segment")
        }
        let written: DrawnFilm.Code = try write(code, name: id, after: film.segments[index].rev, limit: DrawnFilmLimits.segmentBytes)
        var film = film
        film.segments[index].state = .ready
        film.segments[index].rev = written.rev
        film.segments[index].sha256 = written.sha256
        try save(film)
        sweep(name: id, keeping: written.rev)
        return film
    }

    public func putCast(_ code: String, in film: DrawnFilm) throws -> DrawnFilm {
        var film = film
        let written: DrawnFilm.Code = try write(code, name: "cast", after: film.cast?.rev, limit: DrawnFilmLimits.castBytes)
        film.cast = written
        try save(film)
        sweep(name: "cast", keeping: written.rev)
        return film
    }

    /// Takes a segment back to an earlier version that is still on disk.
    public func restore(rev: Int, segment id: String, in film: DrawnFilm) throws -> DrawnFilm {
        guard rev >= 1, let index = film.segments.firstIndex(where: { $0.id == id }) else {
            throw DrawnFilmFault(.badManifest, segment: id, detail: "no such segment")
        }
        let data: Data = try Self.read(file(id, rev), limit: DrawnFilmLimits.segmentBytes, segment: id)
        var film = film
        film.segments[index].state = .ready
        film.segments[index].rev = rev
        film.segments[index].sha256 = FilmHash.sha256Hex(data)
        try save(film)
        return film
    }

    public func code(of segment: DrawnFilm.Segment) throws -> String {
        guard let code = segment.code else { throw DrawnFilmFault(.missing, segment: segment.id, detail: "not drawn yet") }
        return try text(file(segment.id, code.rev), matching: code, limit: DrawnFilmLimits.segmentBytes, segment: segment.id)
    }

    public func castCode(of film: DrawnFilm) throws -> String {
        guard let cast = film.cast else { return "" }
        return try text(file("cast", cast.rev), matching: cast, limit: DrawnFilmLimits.castBytes, segment: nil)
    }

    private func file(_ name: String, _ rev: Int) -> URL {
        url.appendingPathComponent(name == "cast" ? "cast-r\(rev).js" : "seg-\(name)-r\(rev).js")
    }

    private func write(_ code: String, name: String, after rev: Int?, limit: Int) throws -> DrawnFilm.Code {
        let data = Data(code.utf8)
        guard !data.isEmpty, data.count <= limit else {
            throw DrawnFilmFault(data.isEmpty ? .badCode : .tooHeavy, segment: name, detail: "code is 1 to \(limit) bytes, this is \(data.count)")
        }
        // Never over a file that is there: after going back to version 1,
        // the next one is 3 and version 2 can still be taken again.
        var next: Int = (rev ?? 0) + 1
        while FileManager.default.fileExists(atPath: file(name, next).path) { next += 1 }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try data.write(to: file(name, next), options: .atomic)
        return DrawnFilm.Code(rev: next, sha256: FilmHash.sha256Hex(data))
    }

    /// Keeps the version in use and the one before it.
    private func sweep(name: String, keeping rev: Int) {
        let stem: String = name == "cast" ? "cast-r" : "seg-\(name)-r"
        let names: [String] = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        let revs: [Int] = names.compactMap { entry in
            entry.hasPrefix(stem) && entry.hasSuffix(".js") ? Int(entry.dropFirst(stem.count).dropLast(3)) : nil
        }
        for old in revs.filter({ $0 < rev }).sorted().dropLast() {
            try? FileManager.default.removeItem(at: file(name, old))
        }
    }

    private func text(_ file: URL, matching code: DrawnFilm.Code, limit: Int, segment: String?) throws -> String {
        let data: Data = try Self.read(file, limit: limit, segment: segment)
        guard FilmHash.sha256Hex(data) == code.sha256, let text = String(data: data, encoding: .utf8) else {
            throw DrawnFilmFault(.damaged, segment: segment, detail: "the code does not match the list")
        }
        return text
    }

    /// Only a plain file of a sane size: a film may one day come from another device.
    private static func read(_ file: URL, limit: Int, segment: String?) throws -> Data {
        let facts = try? FileManager.default.attributesOfItem(atPath: file.path)
        guard let facts, facts[.type] as? FileAttributeType == .typeRegular else {
            throw DrawnFilmFault(.missing, segment: segment, detail: "\(file.lastPathComponent) is not there")
        }
        guard let size = (facts[.size] as? NSNumber)?.intValue, size <= limit, let data = try? Data(contentsOf: file) else {
            throw DrawnFilmFault(.damaged, segment: segment, detail: "\(file.lastPathComponent) cannot be read")
        }
        return data
    }
}
