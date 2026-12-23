import Foundation

/// How the slideshow last changed photos.
public struct SlideshowTurn: Equatable, Sendable {
    public let goesBack: Bool
    /// The photo that left keeps what it showed: how far its slow zoom had
    /// come, its number and the number of photos.
    public let leftAt: Double
    public let leftNumber: Int
    public let leftCount: Int

    public init(goesBack: Bool = false, leftAt: Double = 0, leftNumber: Int = 1, leftCount: Int = 1) {
        self.goesBack = goesBack
        self.leftAt = leftAt
        self.leftNumber = leftNumber
        self.leftCount = leftCount
    }
}

/// The prints of a chapter slideshow that are on screen, top one first.
///
/// The next photo already lies under the one shown, which is drawn away; the
/// one before comes back from where it went and lands on top. A print still
/// moving when the direction changes just turns around.
public struct SlideshowPile: Equatable, Sendable {
    public enum Place: Equatable, Sendable {
        case out, on, under
    }

    public struct Print: Identifiable, Equatable, Sendable {
        public let id: String
        /// Where it goes, and where it first appears.
        public fileprivate(set) var place: Place
        public let start: Place
        /// What it keeps showing once it is no longer the one shown.
        public fileprivate(set) var held: SlideshowTurn?
    }

    /// Someone holding the arrow key does not get a sky full of photos.
    public static let mostOut = 3

    /// The size of a print `width` wide while it lies under others: smaller
    /// than the narrowest of them, which may itself still be growing.
    public static func underScale(width: Double, covers: [Double]) -> Double {
        guard width >= 1 else { return MotionTiming.slidePrintUnder }
        return MotionTiming.slidePrintUnder * min(1, (covers.min() ?? width) / width)
    }

    public private(set) var prints: [Print] = []

    public init(showing id: String? = nil) {
        if let id { prints = [Print(id: id, place: .on, start: .on)] }
    }

    public var shownID: String? { prints.first { $0.place == .on }?.id }

    public mutating func show(_ id: String, turn: SlideshowTurn) {
        guard let shown = prints.firstIndex(where: { $0.place == .on }) else {
            self = SlideshowPile(showing: id)
            return
        }
        guard prints[shown].id != id else { return }
        prints[shown].held = turn
        let target: Int
        if let known = prints.firstIndex(where: { $0.id == id }) {
            target = known
        } else if turn.goesBack {
            prints.insert(Print(id: id, place: .on, start: .out), at: shown)
            target = shown
        } else {
            prints.removeSubrange((shown + 1)...)
            prints.append(Print(id: id, place: .on, start: .under))
            target = shown + 1
        }
        for index in prints.indices {
            prints[index].place = index < target ? .out : (index == target ? .on : .under)
        }
        prints[target].held = nil
        if target > Self.mostOut { prints.removeFirst(target - Self.mostOut) }
    }

    /// A print has come to rest where it was going: one that went out is gone,
    /// and what the shown one covers is no longer needed.
    public mutating func landed(_ id: String) {
        guard let index = prints.firstIndex(where: { $0.id == id }) else { return }
        switch prints[index].place {
        case .out: prints.remove(at: index)
        case .on: prints.removeSubrange((index + 1)...)
        case .under: break
        }
    }
}
