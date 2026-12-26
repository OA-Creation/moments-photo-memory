// high-risk: privacy: starts sending a chapter to the person's AI, only when the person asks for it
import Foundation
import Observation

/// Draws films with the AI the person set up. What is on disk is the truth:
/// after the app was closed a film is where it was left, and nothing is ever
/// sent before the person says so, going on included.
@MainActor
@Observable
public final class DrawnFilmMaker: DrawnFilmMaking {
    /// What only the app knows.
    public struct App {
        /// The AI of Settings › AI; nil when none is set up.
        public var endpoint: () -> AIEndpoint?
        /// What would go out for a chapter; throws a `DrawnFilmObstacle` when
        /// it has no photo to draw from.
        public var packet: (String) async throws -> DrawnFilmPacket
        /// `changed` is the maker's own and is replaced.
        public var tools: (String, AIEndpoint) -> DrawnFilmDrawing.Tools
        /// A film is done or stopped by itself: for the system notification.
        public var ended: (String, DrawnFilmStatus) -> Void
        /// Where the models that turned pictures down are kept.
        public var defaults: UserDefaults

        public init(
            endpoint: @escaping () -> AIEndpoint?, packet: @escaping (String) async throws -> DrawnFilmPacket,
            tools: @escaping (String, AIEndpoint) -> DrawnFilmDrawing.Tools, ended: @escaping (String, DrawnFilmStatus) -> Void, defaults: UserDefaults
        ) {
            self.endpoint = endpoint
            self.packet = packet
            self.tools = tools
            self.ended = ended
            self.defaults = defaults
        }
    }

    private enum Job { case run, redraw(String) }

    private struct Run {
        var id = UUID()
        var task: Task<Void, Never>?
        var film: UUID
        var redrawing: String?
        /// Why it is being cancelled.
        var reason = DrawnFilmStop.byPerson
        var allowance: DrawnFilmAllowance
    }

    /// The trial films took 357 to 397 seconds, before their second look.
    static let minutes = 6...9
    static let blindKey = "moments.drawnFilm.blindModels"

    private let shelf: DrawnFilmShelf
    private let app: App
    private let now: @Sendable () -> Date
    private var known: [String: DrawnFilmStatus] = [:]
    @ObservationIgnored private var runs: [String: Run] = [:]
    /// The part whose redraw stopped, by chapter: nothing on disk is unfinished then.
    @ObservationIgnored private var redraws: [String: String] = [:]
    /// The chapters whose drawing `interrupt` stopped, which go on by
    /// themselves, each with the AI that drew it, the only one to get more,
    /// and with what is left of that press.
    @ObservationIgnored private var away: [String: (endpoint: AIEndpoint, allowance: DrawnFilmAllowance)] = [:]

    /// The upper number each chapter's page shows, which its next start keeps to.
    @ObservationIgnored private var said: [String: Double] = [:]

    public init(shelf: DrawnFilmShelf, app: App, now: @escaping @Sendable () -> Date = { Date() }) {
        self.shelf = shelf
        self.app = app
        self.now = now
    }

    // MARK: What the page reads

    public func offer(for chapterID: String) async -> DrawnFilmOffer {
        var packet: DrawnFilmPacket?
        var obstacle = DrawnFilmOffer.Readiness.nothingToDraw
        do {
            packet = try await app.packet(chapterID)
        } catch {
            obstacle = (error as? DrawnFilmObstacle)?.readiness ?? .unreadable
        }
        let endpoint = app.endpoint()
        let readiness: DrawnFilmOffer.Readiness
        if packet?.facts.photos.isEmpty != false {
            readiness = obstacle
        } else if let endpoint {
            readiness = blind.contains(Self.name(endpoint)) ? .blindModel(endpoint.model) : .ready
        } else {
            readiness = .noAI
        }
        let dollars: ClosedRange<Double>? = endpoint.flatMap { DrawnFilmPrice.range(endpoint: $0, films: shelf.all()) }
        said[chapterID] = dollars?.upperBound
        return DrawnFilmOffer(
            readiness: readiness, photos: packet?.facts.photos.count ?? 0, memories: packet?.facts.words.count ?? 0,
            minutes: Self.minutes, dollars: dollars
        )
    }

    public func status(for chapterID: String) -> DrawnFilmStatus { known[chapterID] ?? read(chapterID) }

    /// The parts are those of the film on show, which is the one being drawn
    /// only while the chapter has no whole one.
    private func read(_ chapterID: String) -> DrawnFilmStatus {
        guard let shown = shelf.shown(for: chapterID) else { return DrawnFilmStatus() }
        let film = try? folder(shown).open().film
        let isWhole: Bool = shown.finishedAt != nil
        var status = DrawnFilmStatus(
            parts: film?.segments ?? [], isWhole: isWhole, style: film?.style.base ?? "flat", canUndo: before(shown) != nil
        )
        let open = shelf.unfinished(for: chapterID)
        if let run = runs[chapterID] {
            if let id = run.redrawing {
                status.phase = .revising([id])
            } else if let open, open.revises != nil {
                status.phase = .revising(open.changed ?? [])
            } else {
                status.phase = isWhole || status.parts.isEmpty ? .thinking : .drawing
                if isWhole, let open, let drawn = try? folder(open).open().film, !drawn.segments.isEmpty { status.phase = .drawing }
            }
        } else if let open {
            status.phase = .stopped(open.stopped.flatMap(DrawnFilmStop.init(rawValue:)) ?? .interrupted)
        } else {
            status.phase = .done
        }
        return status
    }

    // MARK: What the person does

    public func start(_ chapterID: String) {
        guard runs[chapterID] == nil else { return }
        guard let endpoint = app.endpoint() else { return }
        let style: String = status(for: chapterID).style
        do {
            let making = try DrawnFilmDrawing(shelf: shelf, tools: app.tools(chapterID, endpoint), now: now).begin(chapterID, model: endpoint.model)
            run(making, .run, endpoint, style: style, with: DrawnFilmAllowance(endpoint: endpoint, films: shelf.all(), said: said[chapterID]))
        } catch {
            known[chapterID] = failed(chapterID)
        }
    }

    public func resume(_ chapterID: String) { resume(chapterID, with: nil) }

    /// `allowance`: what is left of the press before; nil for a new press.
    private func resume(_ chapterID: String, with allowance: DrawnFilmAllowance?) {
        guard runs[chapterID] == nil else { return }
        if let id = redraws[chapterID] {
            redraw(chapterID, part: id, with: allowance)
            return
        }
        guard let making = shelf.unfinished(for: chapterID) else {
            // It never began: back to where the person can begin.
            known[chapterID] = read(chapterID)
            return
        }
        guard let endpoint = app.endpoint() else {
            stopped(making, .noAI)
            return
        }
        run(making, .run, endpoint, style: status(for: chapterID).style, with: allowance)
    }

    @discardableResult
    public func comeBack(_ chapterID: String) -> Bool {
        guard let left = away.removeValue(forKey: chapterID), runs[chapterID] == nil, app.endpoint() == left.endpoint else { return false }
        resume(chapterID, with: left.allowance)
        return true
    }

    public func stop(_ chapterID: String) {
        runs[chapterID]?.reason = .byPerson
        runs[chapterID]?.task?.cancel()
    }

    /// The app is about to be suspended: every film stops where it is.
    public func interrupt() {
        // One the person stopped may still take a moment to end: it stays stopped.
        for (id, run) in runs where run.task?.isCancelled != true {
            runs[id]?.reason = .interrupted
            runs[id]?.task?.cancel()
        }
    }

    public func revise(_ chapterID: String, saying words: String) {
        let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard runs[chapterID] == nil, !words.isEmpty, let shown = shelf.shown(for: chapterID), shown.finishedAt != nil else { return }
        guard let endpoint = app.endpoint() else {
            known[chapterID] = failed(chapterID, .noAI)
            return
        }
        let half = shelf.unfinished(for: chapterID)
        do {
            let change = try shelf.copy(shown, saying: String(words.prefix(500)), now: now())
            // A change that was left halfway makes room for this one.
            if let half { shelf.remove(half) }
            run(change, .run, endpoint)
        } catch {
            known[chapterID] = failed(chapterID)
        }
    }

    public func redraw(_ chapterID: String, part id: String) { redraw(chapterID, part: id, with: nil) }

    private func redraw(_ chapterID: String, part id: String, with allowance: DrawnFilmAllowance?) {
        guard runs[chapterID] == nil, let shown = shelf.shown(for: chapterID), shown.finishedAt != nil else { return }
        guard let endpoint = app.endpoint() else {
            known[chapterID] = failed(chapterID, .noAI)
            redraws[chapterID] = id
            return
        }
        run(shown, .redraw(id), endpoint, with: allowance)
    }

    public func undoRevision(_ chapterID: String) {
        guard runs[chapterID] == nil, let shown = shelf.shown(for: chapterID), before(shown) != nil else { return }
        if let half = shelf.unfinished(for: chapterID) { shelf.remove(half) }
        shelf.remove(shown)
        redraws[chapterID] = nil
        away[chapterID] = nil
        known[chapterID] = read(chapterID)
    }

    public func setStyle(_ chapterID: String, to style: String) {
        guard DrawnFilm.styles.contains(style) else { return }
        for making in shelf.films(of: chapterID) { try? DrawnFilmWork.restyle(folder(making), to: style) }
        known[chapterID] = read(chapterID)
    }

    /// The chapter was deleted for good: its films hold its words.
    public func forget(_ chapterID: String) {
        runs[chapterID]?.task?.cancel()
        runs[chapterID] = nil
        redraws[chapterID] = nil
        away[chapterID] = nil
        shelf.removeAll(of: chapterID)
        known[chapterID] = nil
    }

    // MARK: Running

    private func run(
        _ making: DrawnFilmShelf.Making, _ job: Job, _ endpoint: AIEndpoint, style: String = "flat", with left: DrawnFilmAllowance? = nil
    ) {
        let chapterID: String = making.chapterID
        redraws[chapterID] = nil
        away[chapterID] = nil
        var tools = app.tools(chapterID, endpoint)
        let allowance: DrawnFilmAllowance = left ?? DrawnFilmAllowance(endpoint: endpoint, films: shelf.all())
        var run = Run(film: making.filmID, allowance: allowance)
        if case .redraw(let id) = job { run.redrawing = id }
        let runID: UUID = run.id
        tools.changed = { [weak self] _, _ in
            Task { @MainActor in self?.refresh(chapterID, runID) }
        }
        let drawing = DrawnFilmDrawing(shelf: shelf, tools: tools, allowance: allowance, now: now)
        run.task = Task { [weak self] in
            var stop: DrawnFilmStop?
            var isCancelled = false
            do {
                switch job {
                case .run: stop = try await drawing.run(making, style: style)
                case .redraw(let id): stop = try await drawing.redraw(id, of: making)
                }
            } catch { isCancelled = true }
            self?.end(making, runID, stop, isCancelled: isCancelled, endpoint)
        }
        runs[chapterID] = run
        known[chapterID] = read(chapterID)
    }

    private func refresh(_ chapterID: String, _ runID: UUID) {
        guard runs[chapterID]?.id == runID else { return }
        known[chapterID] = read(chapterID)
    }

    private func end(_ making: DrawnFilmShelf.Making, _ runID: UUID, _ stop: DrawnFilmStop?, isCancelled: Bool, _ endpoint: AIEndpoint) {
        let chapterID: String = making.chapterID
        // Forgotten meanwhile: what the last moment still wrote goes too.
        guard let run = runs[chapterID], run.id == runID else {
            if !shelf.films(of: chapterID).isEmpty, runs[chapterID] == nil { shelf.removeAll(of: chapterID) }
            return
        }
        runs[chapterID] = nil
        let reason: DrawnFilmStop? = isCancelled ? run.reason : stop
        if reason == .blindModel { app.defaults.set(blind.filter { $0 != Self.name(endpoint) } + [Self.name(endpoint)], forKey: Self.blindKey) }
        if let reason, run.redrawing == nil {
            stopped(making, reason)
        } else {
            known[chapterID] = read(chapterID)
            // The film itself is whole; only the shot is still broken.
            if let reason, reason != .byPerson {
                known[chapterID]?.phase = .stopped(reason)
                redraws[chapterID] = run.redrawing
            }
        }
        if isCancelled, reason == .interrupted { away[chapterID] = (endpoint, run.allowance) }
        if reason != .byPerson { app.ended(chapterID, status(for: chapterID)) }
    }

    private func stopped(_ making: DrawnFilmShelf.Making, _ reason: DrawnFilmStop) {
        let chapterID: String = making.chapterID
        if var kept = shelf.films(of: chapterID).first(where: { $0.filmID == making.filmID }) {
            // One that cannot be read is not empty, and is kept.
            var isEmpty = false
            do { isEmpty = try DrawnFilmWork.openIfBegun(folder(kept))?.segments.isEmpty ?? true } catch {}
            if reason == .byPerson, isEmpty {
                // Stopped before there was anything to see.
                shelf.remove(kept)
            } else {
                kept.stopped = reason.rawValue
                try? shelf.save(kept)
            }
        }
        known[chapterID] = read(chapterID)
    }

    /// Nothing could be written, or there is no AI: nothing was sent.
    private func failed(_ chapterID: String, _ reason: DrawnFilmStop = .unknown) -> DrawnFilmStatus {
        var status = read(chapterID)
        status.phase = .stopped(reason)
        return status
    }

    private func folder(_ making: DrawnFilmShelf.Making) -> DrawnFilmFolder {
        DrawnFilmFolder(url: shelf.folder(chapterID: making.chapterID, filmID: making.filmID))
    }

    private func before(_ making: DrawnFilmShelf.Making) -> DrawnFilmShelf.Making? {
        guard let id = making.revises else { return nil }
        return shelf.films(of: making.chapterID).first { $0.filmID == id && $0.finishedAt != nil }
    }

    private var blind: [String] { app.defaults.stringArray(forKey: Self.blindKey) ?? [] }
    private static func name(_ endpoint: AIEndpoint) -> String { (endpoint.url.host ?? "") + " " + endpoint.model }
}
