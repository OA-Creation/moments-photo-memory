// high-risk: writes an AI's answer into a drawn film on disk while it arrives
import Foundation

/// The film being worked on. One run at a time uses it; the lock is there
/// because the answer arrives on the network's own thread.
final class DrawnFilmWork: @unchecked Sendable {
    let folder: DrawnFilmFolder
    private let shelf: DrawnFilmShelf
    private let lock = NSLock()
    private var kept: DrawnFilmShelf.Making
    private var newCast = false

    init(making: DrawnFilmShelf.Making, folder: DrawnFilmFolder, shelf: DrawnFilmShelf) {
        kept = making
        self.folder = folder
        self.shelf = shelf
    }

    var making: DrawnFilmShelf.Making { lock.withLock { kept } }
    var castChanged: Bool {
        get { lock.withLock { newCast } }
        set { lock.withLock { newCast = newValue } }
    }

    func open() throws -> DrawnFilm { try folder.open().film }

    /// Nil when nothing is drawn yet. A list that is there and cannot be read,
    /// such as a newer app's, throws: it is not an empty film.
    func openIfBegun() throws -> DrawnFilm? { try Self.openIfBegun(folder) }

    static func openIfBegun(_ folder: DrawnFilmFolder) throws -> DrawnFilm? {
        do { return try folder.open().film } catch let fault as DrawnFilmFault where fault.code == .missing { return nil }
    }

    /// Held while a list is read, changed and written: the person can choose
    /// another style while a shot arrives.
    static let list = NSLock()

    static func restyle(_ folder: DrawnFilmFolder, to style: String) throws {
        try list.withLock {
            var film = try folder.open().film
            film.style.base = style
            try folder.save(film)
        }
    }

    func note(_ change: (inout DrawnFilmShelf.Making) -> Void) throws {
        try lock.withLock {
            var new = kept
            change(&new)
            try shelf.save(new)
            kept = new
        }
    }

    // MARK: Going back

    /// The film as it was, with its code: a version that was written over
    /// twice is no longer on disk.
    struct Moment {
        var film: DrawnFilm
        var cast: String
        var codes: [String: String]
    }

    func moment() throws -> Moment {
        let film = try open()
        var codes: [String: String] = [:]
        for segment in film.segments where segment.state == .ready { codes[segment.id] = try? folder.code(of: segment) }
        return Moment(film: film, cast: try folder.castCode(of: film), codes: codes)
    }

    /// Takes these shots back, or the whole film with its cast. The style
    /// stays: the person may have chosen another one meanwhile.
    func goBack(to moment: Moment, only ids: Set<String>? = nil) throws -> DrawnFilm {
        try Self.list.withLock {
            var film = try open()
            if ids == nil, film.cast != moment.film.cast {
                if moment.film.cast == nil || (try? folder.castCode(of: moment.film)) != nil {
                    film.cast = moment.film.cast
                } else {
                    film = try folder.putCast(moment.cast, in: film)
                }
            }
            for old in moment.film.segments where ids?.contains(old.id) ?? true {
                guard let index = film.segments.firstIndex(where: { $0.id == old.id }), film.segments[index] != old else { continue }
                if let code = moment.codes[old.id], (try? folder.code(of: old)) == nil {
                    film = try folder.put(code, segment: old.id, in: film)
                } else {
                    film.segments[index] = old
                }
            }
            try folder.save(film)
            return film
        }
    }

    // MARK: The part that broke off

    /// Not one of the film's own files: no backup takes it, nothing plays it.
    private var unfinishedFile: URL { folder.url.appendingPathComponent("unfinished.txt") }

    var unfinished: String? {
        guard let data = try? Data(contentsOf: unfinishedFile), !data.isEmpty, data.count <= DrawnFilmLimits.castBytes else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func keep(unfinished text: String?) {
        if let text {
            try? Data(text.utf8).write(to: unfinishedFile, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: unfinishedFile)
        }
    }

    /// Of the words that were sent, keeps only what the film quotes: the
    /// others may be deleted later, and would stay here and in every backup.
    /// Only when nobody can go back to a `Moment` any more, which may quote others.
    func keepOnlyQuotedWords() {
        guard let told = making.told, let film = try? open(), let code = try? DrawnFilmBrief.film(film, in: folder) else { return }
        let quoted = DrawnFilmBrief.quoted(told, in: code + "\n" + (unfinished ?? ""))
        if quoted != told { try? note { $0.told = quoted } }
    }

    /// Never stops the film: a full disk is told by the next shot.
    func count(_ usage: AIUsage) {
        guard usage != AIUsage() else { return }
        try? note { $0.usage = $0.usage + usage }
    }

    func finish(_ now: Date) throws {
        try Self.list.withLock {
            var film = try open()
            film.state = .done
            try folder.save(film)
        }
        keep(unfinished: nil)
        keepOnlyQuotedWords()
        try note { $0.finishedAt = $0.finishedAt ?? now }
        shelf.tidy(making.chapterID)
    }
}

/// Puts one answer on disk, shot by shot, as it comes.
final class DrawnFilmTaker: @unchecked Sendable {
    enum Job { case drawing(style: String), changing }

    private let job: Job
    private let work: DrawnFilmWork
    private let changed: @Sendable (DrawnFilm, [String]) -> Void
    private let lock = NSLock()
    private var reader = DrawnFilmReader()
    private var state = State()
    /// The answer goes on with a part that broke off, and has not begun yet.
    private var isGoingOn = false
    private var opening = ""
    /// What broke off, while the answer writes it again from its beginning.
    private var half: String?
    /// A part was put in place since the rest was last kept.
    private var hasNewPart = false
    private var unkept = 0

    private struct State {
        var usage = AIUsage()
        var hasText = false
        /// A shot the film cannot take, told to the AI in the next request.
        var fault: DrawnFilmFault?
        /// The disk's: nothing the AI could put right.
        var error: (any Error)?
    }

    init(job: Job, work: DrawnFilmWork, changed: @escaping @Sendable (DrawnFilm, [String]) -> Void) {
        self.job = job
        self.work = work
        self.changed = changed
        if case .drawing = job, let text = work.unfinished {
            isGoingOn = true
            _ = try? reader.take(text)
        }
    }

    var usage: AIUsage { lock.withLock { state.usage } }
    var hasText: Bool { lock.withLock { state.hasText } }
    var fault: DrawnFilmFault? { lock.withLock { state.fault } }
    var error: (any Error)? { lock.withLock { state.error } }

    func count(_ usage: AIUsage) { lock.withLock { state.usage = usage } }

    func take(_ text: String) throws {
        try lock.withLock {
            if !text.isEmpty { state.hasText = true }
            var text = text
            if isGoingOn {
                opening += text
                var first = ""
                while first.isEmpty {
                    guard let end = opening.firstIndex(where: \.isNewline) else { return }
                    first = opening[..<end].trimmingCharacters(in: .whitespaces)
                    // A fence here would make the code before it look like talk.
                    if first.isEmpty || first.hasPrefix("```") {
                        opening.removeSubrange(...end)
                        first = ""
                    }
                }
                if reader.beginsAgain(with: first) {
                    half = reader.unfinished
                    reader = DrawnFilmReader()
                }
                text = opening
                isGoingOn = false
            }
            try put { try reader.take(text) }
            unkept += text.utf8.count
            // The app may be closed at any moment; what came is paid for.
            if hasNewPart || unkept > 2_000 { keep() }
        }
    }

    /// The answer is over. A whole one gives its last shot; of one that broke
    /// off, what it had written of the next is kept.
    func finish(isWhole: Bool) throws {
        try lock.withLock {
            if isWhole {
                if isGoingOn { try put { try reader.take(opening) } }
                try put { reader.finish() }
                if case .drawing = job { work.keep(unfinished: nil) }
            } else {
                keep()
            }
        }
    }

    private func keep() {
        guard case .drawing = job else { return }
        unkept = 0
        hasNewPart = false
        let rest: String? = state.fault == nil ? reader.unfinished : nil
        // Until as much has come again, what was there before is worth more.
        if let half, state.fault == nil, (rest?.utf8.count ?? 0) < half.utf8.count { return }
        half = nil
        work.keep(unfinished: rest)
    }

    private func put(_ parts: () throws -> [DrawnFilmReader.Part]) throws {
        do {
            for part in try parts() {
                try put(part)
                half = nil
                hasNewPart = true
            }
        } catch let fault as DrawnFilmFault {
            state.fault = fault
            throw fault
        } catch {
            state.error = error
            throw error
        }
    }

    private func put(_ part: DrawnFilmReader.Part) throws {
        try DrawnFilmWork.list.withLock {
            switch job {
            case .drawing(let style): try draw(part, style: style)
            case .changing: try change(part)
            }
        }
    }

    private func draw(_ part: DrawnFilmReader.Part, style: String) throws {
        func begun(_ title: String = "") throws -> DrawnFilm {
            if FileManager.default.fileExists(atPath: work.folder.url.appendingPathComponent(DrawnFilmFolder.manifestName).path) { return try work.open() }
            let film = DrawnFilm(id: work.making.filmID, title: title, style: DrawnFilm.Style(base: style), photos: work.making.photoIDs.keys.sorted { ($0.count, $0) < ($1.count, $1) })
            try work.folder.save(film)
            return film
        }
        var film: DrawnFilm
        switch part {
        case .film(let title, _):
            film = try begun(title)
        case .cast(let code):
            film = try begun()
            // Going on, it was asked not to write it again.
            guard film.cast == nil else { return }
            film = try work.folder.putCast(code, in: film)
        case .shot(let title, let start, let end, let code):
            film = try begun()
            let last: Double = film.segments.last?.end ?? 0
            // One that is there already.
            if end <= last + 0.001, !film.segments.isEmpty { return }
            film = try work.folder.append(code, title: title, start: abs(start - last) < 0.05 ? last : start, end: end, to: film)
        case .unreadable(let fault):
            throw fault
        }
        changed(film, [])
    }

    /// A name the new code declares that the old one has as a constant, or
    /// the other way round.
    static func declaredTwice(_ old: String, _ new: String) -> String? {
        func names(_ code: String, _ kinds: String) -> Set<String> {
            guard let pattern = try? NSRegularExpression(pattern: "^(?:\(kinds))\\s+([A-Za-z_$][\\w$]*)", options: .anchorsMatchLines) else { return [] }
            return Set(pattern.matches(in: code, range: NSRange(code.startIndex..., in: code)).compactMap { Range($0.range(at: 1), in: code).map { String(code[$0]) } })
        }
        let fixed = "const|let|class"
        let clash = names(old, fixed).intersection(names(new, fixed + "|var|function")).union(names(new, fixed).intersection(names(old, "var|function")))
        return clash.min()
    }

    private func change(_ part: DrawnFilmReader.Part) throws {
        var film = try work.open()
        switch part {
        case .film:
            return
        case .cast(let code):
            let old = try work.folder.castCode(of: film)
            // Declared twice, the whole cast is broken and every shot with it.
            if let name = Self.declaredTwice(old, code) {
                throw DrawnFilmFault(.badCode, detail: "\(name) has already been declared in the cast; only a function may be written again")
            }
            film = try work.folder.putCast(old.isEmpty ? code : old + "\n" + code, in: film)
            work.castChanged = true
        case .shot(_, let start, let end, let code):
            // The shots keep their times, so a time is as good as a name.
            guard let id = film.segments.first(where: { abs($0.start - start) < 0.05 && abs($0.end - end) < 0.05 })?.id else { return }
            film = try work.folder.put(code, segment: id, in: film)
            try work.note { $0.changed = ($0.changed ?? []).filter { $0 != id } + [id] }
        case .unreadable:
            // Whatever it was for is still as it was, and is looked at after.
            return
        }
        changed(film, work.making.changed ?? [])
    }
}
