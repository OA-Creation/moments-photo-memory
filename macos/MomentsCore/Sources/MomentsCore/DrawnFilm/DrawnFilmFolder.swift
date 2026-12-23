// high-risk: films the device draws itself: each film's list and the code of its segments
import Foundation

/// One drawn film on disk. The code is written first and `film.json` last and
/// whole, so quitting or losing power at any moment leaves a film that opens:
/// either the segment is in the list with its file, or it is still to be drawn.
/// One writer at a time, and always with the film the last call answered: an
/// older copy of it would take back what was added since.
public struct DrawnFilmFolder: Sendable {
    public static let manifestName = "film.json"

    public let url: URL

    public init(url: URL) { self.url = url }

    /// The film as it stands. A segment whose code is gone or does not match
    /// goes back to `planned` and is named in `faults`; the others stay. So do
    /// all of them when the cast is lost, whose fault is named "cast".
    public func open() throws -> (film: DrawnFilm, faults: [DrawnFilmFault]) {
        let manifest: Data = try Self.read(url.appendingPathComponent(Self.manifestName), limit: DrawnFilmLimits.manifestBytes, segment: nil)
        var film: DrawnFilm = try DrawnFilm.read(manifest)
        var faults: [DrawnFilmFault] = []
        var total = 0
        do {
            total += try castCode(of: film).utf8.count
        } catch let fault as DrawnFilmFault {
            faults.append(fault)
            film.state = .drawing
        }
        for index in film.segments.indices where film.segments[index].state == .ready {
            do {
                let bytes: Int = try code(of: film.segments[index]).utf8.count
                guard total + bytes <= DrawnFilmLimits.filmBytes else { throw Self.tooMuch(film.segments[index].id) }
                total += bytes
            } catch let fault as DrawnFilmFault {
                faults.append(fault)
                film.segments[index].state = .planned
                film.state = .drawing
            }
        }
        return (film, faults)
    }

    /// Writes the list. Another film's list, or one this app cannot read, is never written over.
    public func save(_ film: DrawnFilm) throws {
        let list: Data = try self.list(of: film)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try list.write(to: url.appendingPathComponent(Self.manifestName), options: .atomic)
    }

    /// The bytes of `film.json`, once it is sure that they may be written and can be read again.
    private func list(of film: DrawnFilm) throws -> Data {
        try film.check()
        let file: URL = url.appendingPathComponent(Self.manifestName)
        if (try? FileManager.default.attributesOfItem(atPath: file.path)) != nil {
            let there: DrawnFilm = try DrawnFilm.read(Self.read(file, limit: DrawnFilmLimits.manifestBytes, segment: nil))
            guard there.id == film.id else { throw DrawnFilmFault(.badManifest, detail: "another film is in this folder") }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let list: Data = try encoder.encode(film)
        guard list.count <= DrawnFilmLimits.manifestBytes else { throw DrawnFilmFault(.badManifest, detail: "the list is over 256 KB; use short titles") }
        return list
    }

    /// Adds the next shot of a film that is being drawn.
    public func append(_ code: String, title: String, start: Double, end: Double, to film: DrawnFilm) throws -> DrawnFilm {
        var film = film
        let id = String(format: "s%02d", film.segments.count + 1)
        film.segments.append(DrawnFilm.Segment(id: id, title: title, start: start, end: end))
        return try put(code, segment: id, in: film)
    }

    /// Puts a segment's new code in place and answers the film that has it.
    /// The version before stays on disk, so a change can be taken back.
    public func put(_ code: String, segment id: String, in film: DrawnFilm) throws -> DrawnFilm {
        guard let index = film.segments.firstIndex(where: { $0.id == id }) else {
            throw DrawnFilmFault(.badManifest, segment: id, detail: "no such segment")
        }
        let before: DrawnFilm.Segment = film.segments[index]
        let written: DrawnFilm.Code = try write(code, name: id, after: before.rev, limit: DrawnFilmLimits.segmentBytes, in: film)
        var film = film
        film.segments[index].state = .ready
        film.segments[index].rev = written.rev
        film.segments[index].sha256 = written.sha256
        try save(film)
        if (try? self.code(of: before)) != nil { sweep(name: id, keeping: [before.rev, written.rev]) }
        return film
    }

    public func putCast(_ code: String, in film: DrawnFilm) throws -> DrawnFilm {
        let before: DrawnFilm = film
        var film = film
        let written: DrawnFilm.Code = try write(code, name: "cast", after: film.cast?.rev, limit: DrawnFilmLimits.castBytes, in: film)
        film.cast = written
        try save(film)
        if before.cast != nil, (try? castCode(of: before)) != nil { sweep(name: "cast", keeping: [before.cast?.rev, written.rev]) }
        return film
    }

    /// Takes a segment back to an earlier version that is still on disk.
    public func restore(rev: Int, segment id: String, in film: DrawnFilm) throws -> DrawnFilm {
        guard rev >= 1, let index = film.segments.firstIndex(where: { $0.id == id }) else {
            throw DrawnFilmFault(.badManifest, segment: id, detail: "no such segment")
        }
        _ = try list(of: film)
        let data: Data = try Self.read(file(id, rev), limit: DrawnFilmLimits.segmentBytes, segment: id)
        guard bytes(of: film, without: id) + data.count <= DrawnFilmLimits.filmBytes else { throw Self.tooMuch(id) }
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
        return try text(file("cast", cast.rev), matching: cast, limit: DrawnFilmLimits.castBytes, segment: "cast")
    }

    private func file(_ name: String, _ rev: Int) -> URL {
        url.appendingPathComponent(name == "cast" ? "cast-r\(rev).js" : "seg-\(name)-r\(rev).js")
    }

    private func write(_ code: String, name: String, after rev: Int?, limit: Int, in film: DrawnFilm) throws -> DrawnFilm.Code {
        let data = Data(code.utf8)
        guard !data.isEmpty, data.count <= limit else {
            throw DrawnFilmFault(data.isEmpty ? .badCode : .tooHeavy, segment: name, detail: "code is 1 to \(limit) bytes, this is \(data.count)")
        }
        // Refused before anything is written.
        _ = try list(of: film)
        guard bytes(of: film, without: name) + data.count <= DrawnFilmLimits.filmBytes else { throw Self.tooMuch(name) }
        // Never over a file that is there, listed or not.
        var next: Int = (rev ?? 0) + 1
        while FileManager.default.fileExists(atPath: file(name, next).path) { next += 1 }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try data.write(to: file(name, next), options: .atomic)
        return DrawnFilm.Code(rev: next, sha256: FilmHash.sha256Hex(data))
    }

    /// What the listed code takes together, one piece of it left out.
    private func bytes(of film: DrawnFilm, without name: String) -> Int {
        var files: [URL] = film.segments.compactMap { segment in
            segment.id == name ? nil : segment.code.map { file(segment.id, $0.rev) }
        }
        if name != "cast", let cast = film.cast { files.append(file("cast", cast.rev)) }
        return files.reduce(0) { sum, file in
            sum + (((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.intValue ?? 0)
        }
    }

    private static func tooMuch(_ name: String) -> DrawnFilmFault {
        DrawnFilmFault(.tooHeavy, segment: name, detail: "all code together is over 2 MB")
    }

    /// Keeps the version in use and the one that was in use before it, which
    /// need not have the number before: a change may have been taken back, or
    /// written and never listed.
    private func sweep(name: String, keeping kept: [Int?]) {
        let stem: String = name == "cast" ? "cast-r" : "seg-\(name)-r"
        let names: [String] = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        let revs: [Int] = names.compactMap { entry in
            entry.hasPrefix(stem) && entry.hasSuffix(".js") ? Int(entry.dropFirst(stem.count).dropLast(3)) : nil
        }
        for old in revs where !kept.contains(old) {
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
