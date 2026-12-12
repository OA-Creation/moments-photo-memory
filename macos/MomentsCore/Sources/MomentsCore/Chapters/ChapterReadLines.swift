import Foundation

/// The Mac chapter page as one flat list of lines for its lazy stack: a
/// day's heading, each journey between places, each place's heading and each
/// of its blocks (a photo with its memories, or a grid of photos) is a line
/// of its own.
///
/// A whole day used to be one row of the lazy stack, so the first glimpse of
/// a long day built and measured every place and grid in it at once, and a
/// fast scroll through a chapter of several hundred photos stopped for a
/// tenth of a second or more at each day. With a line per block, a photo grid
/// sits directly in the lazy stack, as in the Library, and only what comes
/// into view is built.
///
/// The space above each line keeps the page looking as it did when days,
/// places and blocks were nested stacks with their own spacing.
public enum ChapterReadLines {
    /// Between one day (or long stay outing) and the next.
    public static let daySpacing: Double = 40
    /// From a month heading to the day under it.
    public static let monthToDay: Double = 16
    /// From a day's heading to its first place or journey, and between them.
    public static let eventSpacing: Double = 14
    /// From a place's heading to its first block, and between its blocks.
    public static let blockSpacing: Double = 12

    public enum Event: Equatable, Sendable {
        case travel(id: String)
        /// A place and the ids of its blocks, in order.
        case place(id: String, blockIDs: [String])
    }

    public struct Day: Equatable, Sendable {
        public let id: String
        /// A long chapter's first day of a month, under a month heading.
        public let startsMonth: Bool
        public let events: [Event]

        public init(id: String, startsMonth: Bool, events: [Event]) {
            self.id = id
            self.startsMonth = startsMonth
            self.events = events
        }
    }

    public enum Row: Equatable, Sendable {
        case outing(id: String)
        case day(Day)
    }

    public enum Kind: Equatable, Sendable {
        case outing(id: String)
        case month(dayID: String)
        case dayHeading(dayID: String)
        case travel(dayID: String, travelID: String)
        case placeHeading(dayID: String, placeID: String)
        /// The place's block at `index`.
        case block(dayID: String, placeID: String, index: Int)
    }

    public struct Line: Identifiable, Equatable, Sendable {
        /// Stable while the chapter's contents stay the same. A day's first
        /// line has the day's id, so scrolling to a day lands on its top.
        public let id: String
        public let kind: Kind
        /// Space above the line.
        public let topPadding: Double
    }

    /// The lines of `rows`, in reading order. `leadingSpace` is false when
    /// nothing comes before the first row in the stack.
    public static func lines(_ rows: [Row], leadingSpace: Bool = false) -> [Line] {
        var lines: [Line] = []
        var first = !leadingSpace
        func rowStart() -> Double {
            defer { first = false }
            return first ? 0 : daySpacing
        }
        for row in rows {
            switch row {
            case let .outing(id):
                lines.append(Line(id: "outing." + id, kind: .outing(id: id), topPadding: rowStart()))
            case let .day(day):
                let top = rowStart()
                if day.startsMonth {
                    lines.append(Line(id: day.id, kind: .month(dayID: day.id), topPadding: top))
                    lines.append(Line(id: "day|" + day.id, kind: .dayHeading(dayID: day.id), topPadding: monthToDay))
                } else {
                    lines.append(Line(id: day.id, kind: .dayHeading(dayID: day.id), topPadding: top))
                }
                for event in day.events {
                    switch event {
                    case let .travel(travelID):
                        lines.append(Line(
                            id: "travel|\(day.id)|\(travelID)",
                            kind: .travel(dayID: day.id, travelID: travelID),
                            topPadding: eventSpacing
                        ))
                    case let .place(placeID, blockIDs):
                        lines.append(Line(
                            id: "place|\(day.id)|\(placeID)",
                            kind: .placeHeading(dayID: day.id, placeID: placeID),
                            topPadding: eventSpacing
                        ))
                        for (index, blockID) in blockIDs.enumerated() {
                            lines.append(Line(
                                id: "block|\(day.id)|\(placeID)|\(blockID)",
                                kind: .block(dayID: day.id, placeID: placeID, index: index),
                                topPadding: blockSpacing
                            ))
                        }
                    }
                }
            }
        }
        return lines
    }
}
