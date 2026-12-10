import Foundation

/// The time zone an import reads a camera's wall-clock time in: an EXIF time
/// without an offset, held as if it were UTC until a zone is chosen. The
/// app's `ImportOrganizer.resolveCaptureDates` gathers what is known (each
/// photo's own offset, the lookups' answers, the built-in map's) and stores
/// what this chooses; the hold-out exam runs the same rules offline.
///
/// A photo with a wall-clock time takes, in this order:
/// 1. a zone known for it (a lookup's answer, say), for certain;
/// 2. the built-in map's zone at its own position, as a guess, unless the
///    photo nearest in time with a known zone lends a zone with the same
///    clock, which then stands for certain;
/// 3. the zone the photo nearest in time with a known zone lends, for certain;
/// 4. out at sea, the nautical zone of its longitude, as a guess;
/// 5. the fallback (this Mac's zone), as a guess.
///
/// Review item 15 (`lendsPlacedZones`, with the switch that reads the map):
/// a photo with no place of its own (no location, or the map unreadable
/// there) takes, as a guess, the zone of the photo nearest in time that its
/// own position placed (2 or 4) when no photo whose zone is certain is as
/// near; both gaps are measured between wall-clock times. A placed photo
/// that took a lent zone for certain counts as certain. Without any placed
/// guess in the import, the photo is chosen as before (the nearest known
/// zone by `captureDate`); with one, however far, the certain zone it is
/// weighed against is also the one it takes.
public enum WallClockZones {
    /// One photo of an import, as far as its zone goes.
    public struct Photo: Sendable {
        public let id: String
        /// Its date as the import holds it: the moment, for a photo with a
        /// zone of its own; the wall-clock time stored as UTC, for one without.
        public let captureDate: Date
        /// The wall-clock time, while its zone is still to be chosen.
        public let wallClock: Date?
        /// A zone known for certain: its own offset, or a lookup's answer.
        public let knownZone: String?
        /// The built-in map's zone at its own position.
        public let mapZone: String?
        /// Out at sea (a lookup or the map answered without a zone), the
        /// nautical zone of its longitude.
        public let seaZone: String?

        public init(id: String, captureDate: Date, wallClock: Date?, knownZone: String?, mapZone: String?, seaZone: String?) {
            self.id = id
            self.captureDate = captureDate
            self.wallClock = wallClock
            self.knownZone = knownZone
            self.mapZone = mapZone
            self.seaZone = seaZone
        }
    }

    /// The zone chosen for a photo, and whether it is only a guess.
    public struct Choice: Equatable, Sendable {
        public let identifier: String
        public let isGuess: Bool

        public init(identifier: String, isGuess: Bool) {
            self.identifier = identifier
            self.isGuess = isGuess
        }
    }

    /// The zone for every photo with a wall-clock time, by id.
    public static func choose(_ photos: [Photo], fallback: String, lendsPlacedZones: Bool) -> [String: Choice] {
        let candidates: [(date: Date, identifier: String)] = sorted(photos.compactMap { (photo: Photo) -> (date: Date, identifier: String)? in
            guard let zone: String = photo.knownZone else { return nil }
            return (date: photo.captureDate, identifier: zone)
        })
        var choices: [String: Choice] = [:]
        var unplaced: [Photo] = []
        // From wall-clock times: the photos whose own position placed them,
        // and the photos whose zone is certain.
        var placed: [(date: Date, identifier: String)] = []
        var certain: [(date: Date, identifier: String)] = []
        for photo in photos {
            if lendsPlacedZones, let zone: String = photo.knownZone,
               let wallClock: Date = photo.wallClock ?? wallClockTime(of: photo.captureDate, in: zone) {
                certain.append((date: wallClock, identifier: zone))
            }
            guard let wallClock: Date = photo.wallClock else { continue }
            if lendsPlacedZones, photo.knownZone == nil, photo.mapZone == nil, photo.seaZone == nil {
                unplaced.append(photo)
                continue
            }
            let found: String? = photo.knownZone
            let borrowed: String? = found == nil ? nearestEntry(in: candidates, to: photo.captureDate)?.identifier : nil
            let mapZone: String? = found == nil ? photo.mapZone : nil
            let builtIn: String? = mapZone.flatMap { (zone: String) -> String? in
                guard let borrowed else { return zone }
                return sameClock(zone, borrowed, wallClock: wallClock) ? nil : zone
            }
            let identifier: String? = found ?? builtIn ?? borrowed
            let isGuess: Bool = found == nil && (builtIn != nil || borrowed == nil)
            let chosen: String = identifier ?? photo.seaZone ?? fallback
            choices[photo.id] = Choice(identifier: chosen, isGuess: isGuess)
            guard lendsPlacedZones, found == nil else { continue }
            // A guess here came from the photo's own position (the map's zone
            // or the nautical one); a zone lent for certain stands as certain.
            if isGuess {
                placed.append((date: wallClock, identifier: chosen))
            } else {
                certain.append((date: wallClock, identifier: chosen))
            }
        }
        guard !unplaced.isEmpty else { return choices }

        let lenders: [(date: Date, identifier: String)] = sorted(placed)
        let known: [(date: Date, identifier: String)] = sorted(certain)
        for photo in unplaced {
            guard let wallClock: Date = photo.wallClock else { continue }
            if let lender = nearestEntry(in: lenders, to: wallClock) {
                let nearestKnown = nearestEntry(in: known, to: wallClock)
                if let nearestKnown, nearestKnown.gap <= lender.gap {
                    choices[photo.id] = Choice(identifier: nearestKnown.identifier, isGuess: false)
                } else {
                    choices[photo.id] = Choice(identifier: lender.identifier, isGuess: true)
                }
            } else {
                // Nothing placed by its own position: as before.
                let borrowed: String? = nearestEntry(in: candidates, to: photo.captureDate)?.identifier
                choices[photo.id] = Choice(identifier: borrowed ?? fallback, isGuess: borrowed == nil)
            }
        }
        return choices
    }

    /// The entry closest in time and how far it is (ties go to the smaller
    /// identifier), found by binary search in `sorted` (by date, then
    /// identifier).
    public static func nearestEntry(in sorted: [(date: Date, identifier: String)], to date: Date) -> (gap: TimeInterval, identifier: String)? {
        guard !sorted.isEmpty else { return nil }
        var low = 0
        var high = sorted.count
        while low < high {
            let mid = (low + high) / 2
            if sorted[mid].date < date { low = mid + 1 } else { high = mid }
        }
        // The nearest entries are the run of equal dates just before `low`
        // and the run starting at `low`; the first of each run has the
        // smallest identifier.
        var options: [(gap: TimeInterval, identifier: String)] = []
        if low < sorted.count {
            options.append((gap: sorted[low].date.timeIntervalSince(date), identifier: sorted[low].identifier))
        }
        if low > 0 {
            var start = low - 1
            while start > 0, sorted[start - 1].date == sorted[low - 1].date { start -= 1 }
            options.append((gap: date.timeIntervalSince(sorted[start].date), identifier: sorted[start].identifier))
        }
        return options.min { (lhs: (gap: TimeInterval, identifier: String), rhs: (gap: TimeInterval, identifier: String)) -> Bool in
            lhs.gap == rhs.gap ? lhs.identifier < rhs.identifier : lhs.gap < rhs.gap
        }
    }

    /// The same clock time read in `zone`: 22:30 read in Tokyo becomes the
    /// moment of 22:30 Tokyo time.
    public static func read(_ wallClock: Date, in zone: TimeZone) -> Date {
        var source = Calendar(identifier: .gregorian)
        source.timeZone = TimeZone(secondsFromGMT: 0) ?? zone
        let components: DateComponents = source.dateComponents([.year, .month, .day, .hour, .minute, .second], from: wallClock)
        var target = Calendar(identifier: .gregorian)
        target.timeZone = zone
        return target.date(from: components) ?? wallClock
    }

    /// Whether two zones put the same clock on a moment.
    public static func sameClock(_ first: String, _ second: String, at moment: Date) -> Bool {
        guard let one = TimeZone(identifier: first), let other = TimeZone(identifier: second) else { return false }
        return one.secondsFromGMT(for: moment) == other.secondsFromGMT(for: moment)
    }

    /// Whether two zones read a wall-clock time as the same moment.
    public static func sameClock(_ first: String, _ second: String, wallClock: Date) -> Bool {
        guard let zone = TimeZone(identifier: first) else { return false }
        return sameClock(first, second, at: read(wallClock, in: zone))
    }

    /// A moment's wall-clock time in a zone, stored as UTC.
    static func wallClockTime(of moment: Date, in identifier: String) -> Date? {
        guard let zone = TimeZone(identifier: identifier) else { return nil }
        return moment.addingTimeInterval(TimeInterval(zone.secondsFromGMT(for: moment)))
    }

    /// By date, then identifier.
    static func sorted(_ entries: [(date: Date, identifier: String)]) -> [(date: Date, identifier: String)] {
        entries.sorted { (lhs: (date: Date, identifier: String), rhs: (date: Date, identifier: String)) -> Bool in
            lhs.date == rhs.date ? lhs.identifier < rhs.identifier : lhs.date < rhs.date
        }
    }
}
