// not-high-risk: a stand-in that keeps nothing
import Foundation
import Observation

/// Draws nothing: a film maker for tests and the app's UI tests that moves
/// one step each time it is told to, with no AI, no network and no files.
@MainActor
@Observable
public final class DrawnFilmStandIn: DrawnFilmMaking {
    /// How the app starts it: `-MomentsDrawnFilmStandIn <name>`.
    public enum Scene: Equatable, Sendable {
        /// Nothing drawn yet; `-first` has no AI, `-blind` one that cannot see.
        case fresh, first, blind, empty, away
        case thinking, drawing, revising, done
        /// Done, but for one part that came out broken.
        case broken
        case stopped(DrawnFilmStop)

        public init?(_ name: String) {
            switch name {
            case "fresh": self = .fresh
            case "first": self = .first
            case "blind": self = .blind
            case "empty": self = .empty
            case "away": self = .away
            case "thinking": self = .thinking
            case "drawing": self = .drawing
            case "revising": self = .revising
            case "done": self = .done
            case "broken": self = .broken
            default:
                guard name.hasPrefix("stopped-"), let reason = DrawnFilmStop(rawValue: String(name.dropFirst(8))) else { return nil }
                self = .stopped(reason)
            }
        }
    }

    private let scene: Scene
    private var films: [String: DrawnFilmStatus] = [:]
    private var working: Set<String> = []
    /// What was going on when a film stopped, to go on with it.
    private var halted: [String: DrawnFilmStatus.Phase] = [:]
    /// The time between two steps; nil waits for `step`.
    private let pace: Duration?

    public init(_ scene: Scene = .fresh, pace: Duration? = nil) {
        self.scene = scene
        self.pace = pace
    }

    public func offer(for chapterID: String) async -> DrawnFilmOffer {
        let readiness: DrawnFilmOffer.Readiness
        switch scene {
        case .first: readiness = .noAI
        case .blind: readiness = .blindModel("text-only")
        case .empty: readiness = .nothingToDraw
        case .away: readiness = .picturesAway
        default: readiness = .ready
        }
        return DrawnFilmOffer(readiness: readiness, photos: 9, memories: 3, minutes: 6...7, dollars: 1...2)
    }

    public func status(for chapterID: String) -> DrawnFilmStatus {
        films[chapterID] ?? Self.opening(scene)
    }

    public func start(_ chapterID: String) {
        films[chapterID] = DrawnFilmStatus(phase: .thinking)
        goOn(chapterID)
    }

    public func resume(_ chapterID: String) {
        var film = status(for: chapterID)
        guard case .stopped = film.phase else { return }
        film.phase = halted.removeValue(forKey: chapterID) ?? (film.parts.isEmpty ? .thinking : .drawing)
        films[chapterID] = film
        goOn(chapterID)
    }

    @discardableResult
    public func comeBack(_ chapterID: String) -> Bool {
        guard status(for: chapterID).phase == .stopped(.interrupted), halted[chapterID] != nil else { return false }
        resume(chapterID)
        return true
    }

    public func stop(_ chapterID: String) {
        halt(chapterID, for: .byPerson)
    }

    /// Stops the film as if something went wrong.
    public func halt(_ chapterID: String, for reason: DrawnFilmStop) {
        var film = status(for: chapterID)
        guard DrawnFilmScreen(film)?.canStop == true else { return }
        if reason == .byPerson, film.parts.isEmpty {
            film = DrawnFilmStatus()
        } else {
            halted[chapterID] = film.phase
            film.phase = .stopped(reason)
        }
        films[chapterID] = film
    }

    public func revise(_ chapterID: String, saying words: String) {
        var film = status(for: chapterID)
        guard DrawnFilmScreen(film)?.canRevise == true else { return }
        film.phase = .revising([])
        films[chapterID] = film
        goOn(chapterID)
    }

    public func redraw(_ chapterID: String, part id: String) {
        var film = status(for: chapterID)
        guard DrawnFilmScreen(film)?.canRevise == true, film.parts.contains(where: { $0.id == id }) else { return }
        film.phase = .revising([id])
        films[chapterID] = film
        goOn(chapterID)
    }

    public func undoRevision(_ chapterID: String) {
        var film = status(for: chapterID)
        film.canUndo = false
        films[chapterID] = film
    }

    public func setStyle(_ chapterID: String, to style: String) {
        var film = status(for: chapterID)
        film.style = style
        films[chapterID] = film
    }

    /// The next thing that would happen; false when nothing is going on.
    @discardableResult
    public func step(_ chapterID: String) -> Bool {
        var film = status(for: chapterID)
        switch film.phase {
        case .thinking:
            film.phase = .drawing
        case .drawing:
            film.parts = Self.parts(film.parts.count + 1)
            if film.parts.count == Self.titles.count {
                film.phase = .done
                film.isWhole = true
            }
        case .revising(let ids):
            for index in film.parts.indices where ids.contains(film.parts[index].id) { film.parts[index].state = .ready }
            film.phase = ids.isEmpty ? .revising(["s02", "s04"]) : .done
            film.canUndo = !ids.isEmpty
        case .none, .stopped, .done:
            return false
        }
        films[chapterID] = film
        return true
    }

    private func goOn(_ chapterID: String) {
        guard let pace, working.insert(chapterID).inserted else { return }
        Task { [weak self] in
            repeat { try? await Task.sleep(for: pace) } while self?.step(chapterID) == true
            self?.working.remove(chapterID)
        }
    }

    private static func opening(_ scene: Scene) -> DrawnFilmStatus {
        switch scene {
        case .fresh, .first, .blind, .empty, .away: return DrawnFilmStatus()
        case .thinking: return DrawnFilmStatus(phase: .thinking)
        case .drawing: return DrawnFilmStatus(phase: .drawing, parts: parts(3))
        case .revising: return DrawnFilmStatus(phase: .revising(["s02", "s04"]), parts: parts(6), isWhole: true)
        case .done: return DrawnFilmStatus(phase: .done, parts: parts(6), isWhole: true)
        case .broken:
            var film = DrawnFilmStatus(phase: .done, parts: parts(6), isWhole: true)
            film.parts[3].state = .failed
            return film
        case .stopped(let reason): return DrawnFilmStatus(phase: .stopped(reason), parts: parts(3))
        }
    }

    private static let titles = ["坐火车", "窗外的海", "帽子飞走", "落在猫头上", "包子升起来", "变成月亮"]

    private static func parts(_ count: Int) -> [DrawnFilm.Segment] {
        titles.prefix(count).enumerated().map { index, title in
            DrawnFilm.Segment(id: "s0\(index + 1)", title: title, start: Double(index) * 3, end: Double(index + 1) * 3, state: .ready)
        }
    }
}
