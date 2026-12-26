// high-risk: privacy: sends a chapter to the person's AI for a drawn film, and changes films on disk
import Foundation

/// Has one film drawn, or changed, by the person's AI. Every shot is on disk
/// as soon as it is written, so whatever stops the drawing, going on asks
/// only for what is missing. Before each request the chapter is read again:
/// what was deleted, unshared or sealed since is not sent any more.
public struct DrawnFilmDrawing: Sendable {
    /// What may go now, and a small picture for each of its photos.
    public struct Material: Sendable {
        public var packet: DrawnFilmPacket
        public var pictures: [String: DrawnFilmPicture]

        public init(packet: DrawnFilmPacket, pictures: [String: DrawnFilmPicture]) {
            self.packet = packet
            self.pictures = pictures
        }
    }

    public struct Tools: Sendable {
        /// Reads the chapter afresh; given the codes of a film already begun.
        public var gather: @Sendable ([String: String]?) async throws -> Material
        public var ask: @Sendable (DrawnFilmRequest, @escaping @Sendable (AIUsage) -> Void, @escaping @Sendable (String) throws -> Void) async throws -> AIStreamReader.End
        /// Runs these shots shut in: what is wrong with them, and how they
        /// look, with blank prints for photos.
        public var look: @Sendable ([String], DrawnFilm, DrawnFilmFolder) async throws -> (faults: [DrawnFilmFault], pictures: [DrawnFilmPicture])
        /// Waits before a busy service is asked again.
        public var pause: @Sendable (Int) async throws -> Void
        /// The film on disk changed; the shots a change has redrawn so far.
        public var changed: @Sendable (DrawnFilm, [String]) -> Void

        public init(
            gather: @escaping @Sendable ([String: String]?) async throws -> Material,
            ask: @escaping @Sendable (DrawnFilmRequest, @escaping @Sendable (AIUsage) -> Void, @escaping @Sendable (String) throws -> Void) async throws -> AIStreamReader.End,
            look: @escaping @Sendable ([String], DrawnFilm, DrawnFilmFolder) async throws -> (faults: [DrawnFilmFault], pictures: [DrawnFilmPicture]),
            pause: @escaping @Sendable (Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
            changed: @escaping @Sendable (DrawnFilm, [String]) -> Void
        ) {
            self.gather = gather
            self.ask = ask
            self.look = look
            self.pause = pause
            self.changed = changed
        }
    }

    /// Requests for one film before giving up on an AI that never finishes it.
    static let rounds = 5
    static let mends = 2
    /// Whether the AI sees stills of the finished film once, to put right what
    /// looks wrong. False sends none, and the page no longer says so.
    public static let showsStills = true

    let shelf: DrawnFilmShelf
    let tools: Tools
    let now: @Sendable () -> Date
    /// What the person's press may cost; nil for no limit.
    let allowance: DrawnFilmAllowance?
    let showsStills: Bool

    public init(
        shelf: DrawnFilmShelf, tools: Tools, allowance: DrawnFilmAllowance? = nil, showsStills: Bool = DrawnFilmDrawing.showsStills,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.shelf = shelf
        self.tools = tools
        self.allowance = allowance
        self.showsStills = showsStills
        self.now = now
    }

    /// A new film. The one before stays on show until this one is whole.
    public func begin(_ chapterID: String, model: String) throws -> DrawnFilmShelf.Making {
        var making = DrawnFilmShelf.Making(chapterID: chapterID, filmID: UUID(), startedAt: now(), photoIDs: [:], model: model)
        making.photoWay = DrawnFilmBrief.photoWay(after: shelf.all())
        try shelf.save(making)
        return making
    }

    /// Draws what is still missing of a film or of a change, from wherever it
    /// stopped. Nil when it is whole; cancelling throws.
    public func run(_ making: DrawnFilmShelf.Making, style: String = "flat") async throws -> DrawnFilmStop? {
        let work = DrawnFilmWork(making: making, folder: folder(making), shelf: shelf)
        defer { work.keepOnlyQuotedWords() }
        return try await stopping {
            if making.revises == nil {
                try await draw(work, style: style)
            } else {
                try await change(work)
            }
            try work.finish(now())
        }
    }

    /// Draws one broken shot of a whole film again.
    public func redraw(_ id: String, of making: DrawnFilmShelf.Making) async throws -> DrawnFilmStop? {
        let work = DrawnFilmWork(making: making, folder: folder(making), shelf: shelf)
        defer { work.keepOnlyQuotedWords() }
        return try await stopping {
            let film = try work.open()
            guard film.segments.contains(where: { $0.id == id }) else { return }
            var faults: [DrawnFilmFault] = []
            if film.segments.contains(where: { $0.id == id && $0.state == .ready }) { faults = try await look([id], film, work).faults }
            if faults.isEmpty { faults = [DrawnFilmFault(.badDrawing, segment: id, detail: "the person says this shot came out wrong")] }
            // This is the film on show: a redraw that breaks off or does not
            // come out leaves no trace.
            let old = try work.moment()
            do {
                guard try await mend(work, faults, marks: false) else { throw DrawnFilmHalt(.badDrawing) }
            } catch {
                tools.changed(try work.goBack(to: old), [])
                throw error
            }
        }
    }

    /// Tries shots out. Only what the AI can put right counts as a fault: when
    /// this device cannot open its page, the drawing is not to blame, and
    /// having it redrawn would cost money for nothing.
    private func look(_ ids: [String], _ film: DrawnFilm, _ work: DrawnFilmWork) async throws -> (faults: [DrawnFilmFault], pictures: [DrawnFilmPicture]) {
        let report = try await tools.look(ids, film, work.folder)
        return (report.faults.filter(\.code.isMendedByRedrawing), showsStills ? report.pictures : [])
    }

    private func folder(_ making: DrawnFilmShelf.Making) -> DrawnFilmFolder {
        DrawnFilmFolder(url: shelf.folder(chapterID: making.chapterID, filmID: making.filmID))
    }

    private func stopping(_ steps: () async throws -> Void) async throws -> DrawnFilmStop? {
        do {
            try await steps()
            return nil
        } catch let halt as DrawnFilmHalt {
            return halt.stop
        } catch let failure as AIFailure {
            try Task.checkCancellation()
            return Self.stop(failure)
        } catch {
            try Task.checkCancellation()
            if error is CancellationError { throw error }
            return .unknown
        }
    }

    // MARK: A new film

    private func draw(_ work: DrawnFilmWork, style: String) async throws {
        var trouble: String?
        var round = 0
        while work.making.stage == nil {
            round += 1
            // Before anything is sent: an answer could not be kept there.
            let film = try work.openIfBegun()
            let rest: String? = work.unfinished
            let before: Int = Self.written(film)
            guard round <= Self.rounds else { throw DrawnFilmHalt(.badDrawing) }
            let answer = try await send(work, .drawing(style: style), sendsPhotos: true) { packet in
                guard let film else { return (nil, DrawnFilmBrief.start) }
                if rest != nil { return (film, DrawnFilmBrief.goOnInside) }
                guard before > 0 else { return (nil, DrawnFilmBrief.start) }
                return (film, DrawnFilmBrief.goOn(from: film.segments.last?.end ?? 0, trouble: trouble.map { blotted($0, work, packet) }))
            }
            let drawn = try? work.open()
            if answer.fault == nil, answer.end == .finished {
                // Words instead of a film: it will not draw this one.
                guard drawn?.segments.isEmpty == false else { throw DrawnFilmHalt(.refused) }
                try work.note { $0.stage = .drawn }
                break
            }
            guard Self.written(drawn) > before || (work.unfinished?.count ?? 0) > (rest?.count ?? 0) else { throw DrawnFilmHalt(answer.fault == nil && answer.end == .cut ? .offline : .badDrawing) }
            trouble = answer.fault?.detail
        }
        try await check(work)
    }

    /// The cast counts: it is a third of a film's writing.
    private static func written(_ film: DrawnFilm?) -> Int {
        (film?.segments.count ?? 0) + (film?.cast == nil ? 0 : 1)
    }

    /// The AI sees its own film once; what does not run is drawn again.
    private func check(_ work: DrawnFilmWork) async throws {
        var film = try work.open()
        let report = try await look(film.segments.filter { $0.state == .ready }.map(\.id), film, work)
        var faults: [DrawnFilmFault] = report.faults + Self.missing(film)
        // Nothing to mend and nothing to show: the AI would be paid to look at nothing.
        if work.making.stage == .drawn, !(faults.isEmpty && report.pictures.isEmpty) {
            let before = try work.moment()
            do {
                let good = Set(film.segments.filter { segment in segment.state == .ready && !faults.contains { $0.segment == segment.id } }.map(\.id))
                let old = film
                let answer = try await amend(work, faults, pictures: report.pictures) { packet in
                    let written = try DrawnFilmBrief.film(old, in: work.folder)
                    let isClean: Bool = DrawnFilmBrief.blot(written, told: work.making.told ?? [], now: packet.facts.texts) == written
                    let hasPictures: Bool = isClean && !report.pictures.isEmpty
                    guard hasPictures || !faults.isEmpty else { throw NothingToShow() }
                    return (old, DrawnFilmBrief.look(at: old, faults: blotted(faults, work, packet), hasPictures: hasPictures))
                }
                if answer.end == .finished { try work.note { $0.stage = .looked } }
                film = try work.open()
                let again = try await look(film.segments.filter { $0.state == .ready }.map(\.id), film, work)
                faults = again.faults + Self.missing(film)
                // A shot that was fine before the AI touched it goes back.
                let worse = Set(faults.compactMap(\.segment)).filter { id in
                    good.contains(id) && film.segments.first { $0.id == id } != old.segments.first { $0.id == id }
                }
                if !worse.isEmpty { film = try work.goBack(to: before, only: worse) }
                faults.removeAll { fault in fault.segment.map(worse.contains) ?? false }
                tools.changed(film, work.making.changed ?? [])
            } catch is NothingToShow {
                // Not asked: the film stays as it is.
            } catch let halt as DrawnFilmHalt where halt.stop == .allowance && faults.isEmpty {
                // Not asked either: the film is whole and runs, and a second
                // look is not worth stopping it.
            } catch let failure as AIFailure where faults.isEmpty && !Task.isCancelled {
                // The film is whole and runs; a second look was only a bonus.
                // What it had changed by then was never tried out.
                _ = failure
                tools.changed(try work.goBack(to: before), work.making.changed ?? [])
            }
        }
        guard !faults.isEmpty else { return }
        _ = try await mend(work, faults)
    }

    private static func missing(_ film: DrawnFilm) -> [DrawnFilmFault] {
        film.segments.filter { $0.state != .ready }.map { DrawnFilmFault(.missing, segment: $0.id, detail: "this shot has no code") }
    }

    /// Asks again for the shots that do not run; false when some never did.
    /// `marks` them as broken then, for a film that was just drawn.
    private func mend(_ work: DrawnFilmWork, _ first: [DrawnFilmFault], marks: Bool = true) async throws -> Bool {
        var faults: [DrawnFilmFault] = first
        for _ in 0..<Self.mends where !faults.isEmpty {
            let film = try work.open()
            let asked = faults
            _ = try await amend(work, asked) { packet in (film, DrawnFilmBrief.look(at: film, faults: blotted(asked, work, packet), hasPictures: false)) }
            let new = try work.open()
            let ids: [String] = asked.compactMap(\.segment)
            let revs = Dictionary(uniqueKeysWithValues: film.segments.map { ($0.id, $0.rev) })
            // Not written again: still as broken as it was.
            let untouched = asked.filter { fault in new.segments.contains { $0.id == fault.segment && ($0.state != .ready || $0.rev == revs[$0.id] ?? nil) } }
            let fresh = ids.filter { id in !untouched.contains { $0.segment == id } }
            faults = untouched + (fresh.isEmpty ? [] : try await look(fresh, new, work).faults)
        }
        guard !faults.isEmpty else { return true }
        guard marks else { return false }
        var film = try work.open()
        for index in film.segments.indices where faults.contains(where: { $0.segment == film.segments[index].id }) { film.segments[index].state = .failed }
        try work.folder.save(film)
        tools.changed(film, work.making.changed ?? [])
        return false
    }

    // MARK: A change

    private func change(_ work: DrawnFilmWork) async throws {
        var trouble: String?
        for _ in 0..<Self.mends where work.making.stage == nil {
            let film = try work.open()
            let done: [String] = work.making.changed ?? []
            let saying: String = work.making.saying ?? ""
            let why = trouble
            let answer = try await amend(work, [], sendsPhotos: true) { packet in
                (film, DrawnFilmBrief.change(saying, done: done, in: film, trouble: why.map { blotted($0, work, packet) }))
            }
            trouble = answer.fault?.detail
            if trouble != nil { continue }
            guard answer.end == .finished else { throw DrawnFilmHalt(answer.end == .cut ? .offline : .badDrawing) }
            guard work.making.changed?.isEmpty == false || work.castChanged else { throw DrawnFilmHalt(.badDrawing) }
            try work.note { $0.stage = .looked }
        }
        guard work.making.stage != nil else { throw DrawnFilmHalt(.badDrawing) }
        let film = try work.open()
        let faults = try await look(film.segments.filter { $0.state == .ready }.map(\.id), film, work).faults
        // The film before stays on show, so a change is taken whole or not at all.
        // Nothing is marked: going on would take a marked shot for settled.
        guard try await mend(work, faults, marks: false) else { throw DrawnFilmHalt(.badDrawing) }
    }

    /// Has shots changed. The cast belongs to every shot: when what was added
    /// to it breaks one that ran before and was not touched, the whole answer
    /// is taken back.
    private func amend(
        _ work: DrawnFilmWork, _ faults: [DrawnFilmFault], sendsPhotos: Bool = false, pictures: [DrawnFilmPicture] = [],
        _ talk: (DrawnFilmPacket) throws -> (film: DrawnFilm?, words: String)
    ) async throws -> Answer {
        let old = try work.open()
        let before = try work.moment()
        let changed = work.making.changed
        work.castChanged = false
        var answer = Answer(end: .cut)
        var lost: AIFailure?
        do {
            answer = try await send(work, .changing, sendsPhotos: sendsPhotos, pictures: pictures, talk)
        } catch let failure as AIFailure where work.castChanged {
            // What came is still tried out: going on could not take it back.
            lost = failure
        }
        guard work.castChanged else { return answer }
        let new = try work.open()
        let untouched = old.segments.filter { segment in
            segment.state == .ready && new.segments.contains(segment) && !faults.contains { $0.segment == segment.id }
        }
        guard let broken = try await look(untouched.map(\.id), new, work).faults.first else {
            if let lost { throw lost }
            return answer
        }
        let back = try work.goBack(to: before)
        try work.note { $0.changed = changed }
        work.castChanged = false
        tools.changed(back, changed ?? [])
        if let lost { throw lost }
        answer.fault = broken
        return answer
    }

    // MARK: One request

    /// What is wrong quotes the AI's own lines, and those quote the chapter.
    private func blotted(_ words: String, _ work: DrawnFilmWork, _ packet: DrawnFilmPacket) -> String {
        DrawnFilmBrief.blot(words, told: work.making.told ?? [], now: packet.facts.texts)
    }

    private func blotted(_ faults: [DrawnFilmFault], _ work: DrawnFilmWork, _ packet: DrawnFilmPacket) -> [DrawnFilmFault] {
        faults.map { DrawnFilmFault($0.code, segment: $0.segment, detail: blotted($0.detail, work, packet)) }
    }

    private struct NothingToShow: Error {}
    private struct Answer { var end: AIStreamReader.End; var fault: DrawnFilmFault? }

    private func send(
        _ work: DrawnFilmWork, _ job: DrawnFilmTaker.Job, sendsPhotos: Bool = false, pictures: [DrawnFilmPicture] = [],
        _ talk: (DrawnFilmPacket) throws -> (film: DrawnFilm?, words: String)
    ) async throws -> Answer {
        var tries = 0
        while true {
            try Task.checkCancellation()
            // Read again before every single request, a second try included.
            let known: [String: String] = work.making.photoIDs
            let material = try await tools.gather(known.isEmpty ? nil : known)
            let packet = material.packet
            let texts: [String] = packet.facts.texts
            let told: [String] = work.making.told ?? []
            let said = try talk(packet)
            // Nothing is drawn yet and no photo can go: not begun, and not paid
            // for. As if never pressed, so the page says what is in the way.
            if sendsPhotos, said.film == nil, packet.facts.photos.isEmpty { throw DrawnFilmHalt(.byPerson) }
            var first: [DrawnFilmRequest.Part] = [.text(DrawnFilmBrief.chapter(try packet.json()))]
            if sendsPhotos { first += packet.facts.photos.compactMap { material.pictures[$0.code] }.map { .picture($0) } }
            var second: [DrawnFilmRequest.Part] = [.text(said.words)]
            var turns: [DrawnFilmRequest.Turn] = [.person(first + second)]
            if let film = said.film {
                var written = try DrawnFilmBrief.film(film, in: work.folder)
                if case .drawing = job, let rest = work.unfinished { written += "\n" + rest }
                let clean: String = DrawnFilmBrief.blot(written, told: told, now: texts)
                // Words that may no longer go are drawn into the stills too.
                if clean == written { second += pictures.map { .picture($0) } }
                turns = [.person(first), .model(clean), .person(second)]
            }
            var request = DrawnFilmRequest(system: DrawnFilmBrief.rules(photoWay: work.making.photoWay ?? 0), turns: turns)
            if let allowance {
                var least = DrawnFilmAllowance.leastChanging
                if case .drawing = job { least = DrawnFilmAllowance.leastDrawing }
                guard let longest = allowance.longestAnswer(to: request, atLeast: least) else { throw DrawnFilmHalt(.allowance) }
                request.longest = longest
            }
            // On disk before it is sent: whatever happens, it is known what went.
            try work.note { making in
                if known.isEmpty { making.photoIDs = packet.photoIDs }
                making.told = told + texts.filter { !told.contains($0) }
            }
            let taker = DrawnFilmTaker(job: job, work: work, changed: tools.changed)
            do {
                var isCounted = false
                defer {
                    work.count(taker.usage)
                    // Turned down before any answer: nothing was paid for.
                    if taker.hasText || taker.usage != AIUsage() || isCounted || Task.isCancelled
                        || allowance?.countsEveryRequest == true {
                        allowance?.spend(request, used: taker.usage, isCounted: isCounted)
                    }
                }
                let end = try await tools.ask(request, { taker.count($0) }, { try taker.take($0) })
                isCounted = end != .cut
                try taker.finish(isWhole: end == .finished)
                // Broken off, however politely, is a lost connection: it is paid
                // for so far, and going on costs again, so the person decides.
                if end == .cut, taker.fault == nil { throw AIFailure(.offline) }
                return Answer(end: end, fault: taker.fault)
            } catch {
                try? taker.finish(isWhole: false)
                try Task.checkCancellation()
                if let broken = taker.error { throw broken }
                // A shot that cannot be used: the rest would not fit after it.
                if let fault = taker.fault { return Answer(end: .cut, fault: fault) }
                guard let failure = error as? AIFailure else { throw error }
                // Nothing came, so nothing was paid for: a busy service is
                // asked again. Once it counted something, thinking included,
                // only the person decides.
                guard !taker.hasText, taker.usage == AIUsage(), tries < 2, [.overloaded, .rateLimited, .serverError].contains(failure.kind),
                      let wait = failure.pauseBeforeAskingAgain() else { throw failure }
                tries += 1
                try await tools.pause(wait)
            }
        }
    }

    static func stop(_ failure: AIFailure) -> DrawnFilmStop {
        if DrawnFilmRequest.isBlind(failure) { return .blindModel }
        switch failure.kind {
        case .offline, .cannotConnect, .timedOut: return .offline
        case .overloaded, .rateLimited, .serverError, .periodQuotaExhausted: return .busy
        case .noBalance, .quotaUsedUp: return .outOfCredit
        case .badKey, .forbidden: return .badKey
        case .notSetUp: return .noAI
        case .refused: return .refused
        default: return .unknown
        }
    }
}

struct DrawnFilmHalt: Error {
    var stop: DrawnFilmStop
    init(_ stop: DrawnFilmStop) { self.stop = stop }
}

extension DrawnFilmPacket.Facts {
    /// Everything in here that a film can quote and that may be taken away
    /// later: what a person wrote, the friends' names and the towns.
    var texts: [String] {
        let written: [String] = [title] + words.flatMap { [$0.text] + ($0.replies ?? []).map(\.text) }
        let named: [String] = people.compactMap(\.name) + days.flatMap(\.towns) + photos.compactMap(\.town)
        var seen: Set<String> = []
        return (written + named).filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}
