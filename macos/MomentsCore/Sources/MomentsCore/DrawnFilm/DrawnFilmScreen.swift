// not-high-risk: what a page shows; keeps nothing
import Foundation

/// What the film page shows and allows for a status: the same on the Mac and
/// the iPhone, so the two pages only lay it out.
public struct DrawnFilmScreen: Equatable, Sendable {
    /// The line at the foot of the page.
    public enum Line: Equatable, Sendable {
        case thinking
        case drawing(ready: Int)
        /// Nil while the AI still works out which parts the words are about.
        case redrawing(Int?)
        case stopped(DrawnFilmStop)
        case done
    }

    public let line: Line
    public let readyCount: Int
    /// The parts being redrawn right now.
    public let redrawing: Set<String>
    /// The parts that came out broken and can be drawn again.
    public let broken: Set<String>
    public let canRevise: Bool
    public let canSave: Bool
    public let canUndo: Bool
    public let canStop: Bool
    /// The film stopped, and can go on where it was.
    public let canResume: Bool
    /// Going on will only help after a change in Settings › AI.
    public let offersSettings: Bool

    /// Nil when there is no film: the page before "Start drawing" shows.
    public init?(_ status: DrawnFilmStatus) {
        let ready = status.parts.count(where: { $0.state == .ready })
        let complete = status.isWhole && ready > 0 && !status.parts.contains { $0.state == .planned }
        readyCount = ready
        switch status.phase {
        case .none:
            return nil
        case .thinking:
            line = .thinking
        case .drawing:
            line = ready == 0 ? .thinking : .drawing(ready: ready)
        case .revising(let ids):
            line = .redrawing(ids.isEmpty ? nil : ids.count)
        case .stopped(let reason):
            line = .stopped(reason)
        case .done:
            line = .done
        }
        if case .revising(let ids) = status.phase { redrawing = Set(ids) } else { redrawing = [] }
        switch status.phase {
        case .thinking, .drawing, .revising: canStop = true
        default: canStop = false
        }
        // A change that stopped halfway leaves the whole film as it was.
        let rests = !canStop && complete
        broken = rests ? Set(status.parts.filter { $0.state == .failed }.map(\.id)) : []
        canRevise = rests
        canSave = rests
        canUndo = rests && status.canUndo
        if case .stopped(let reason) = status.phase {
            canResume = true
            offersSettings = [.badKey, .noAI, .blindModel, .outOfCredit].contains(reason)
        } else {
            canResume = false
            offersSettings = false
        }
    }
}
