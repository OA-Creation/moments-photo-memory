// high-risk: sharing: the other person's own photos of a shared trip
import Foundation

// Her own photos of a trip he shared with her.
//
// The partner imports her own photos, and her Mac groups them into a trip of
// her own next to the one he shared. These rules decide which of her photos
// belong in his shared trip (so the app can offer "You took 44 photos these
// days too · Add them") and which of them the shared trip already holds,
// because both of them have the same photo. They see only what every Mac
// knows about a photo, so the same rules give the same answer on any Mac.

/// One photo as the join rules see it.
public struct JoinPhoto: Equatable, Sendable {
    public var id: String
    /// The capture moment in absolute time.
    public var captureDate: Date
    /// The photo's own local day, `yyyy-MM-dd`, as the Trips page shows it.
    public var dayKey: String?
    public var location: GeoPoint?
    public var tripID: String?
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var isVideo: Bool
    public var duration: Double?
    /// The 64-bit difference hash of a small thumbnail, as 16 hex digits.
    public var perceptualHash: String?
    /// The checksum of the file, for a photo imported from a folder. Nil
    /// for an Apple Photos import, whose file is never read.
    public var fileChecksum: String?

    public init(
        id: String,
        captureDate: Date,
        dayKey: String? = nil,
        location: GeoPoint? = nil,
        tripID: String? = nil,
        pixelWidth: Int = 0,
        pixelHeight: Int = 0,
        isVideo: Bool = false,
        duration: Double? = nil,
        perceptualHash: String? = nil,
        fileChecksum: String? = nil
    ) {
        self.id = id
        self.captureDate = captureDate
        self.dayKey = dayKey
        self.location = location
        self.tripID = tripID
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.isVideo = isVideo
        self.duration = duration
        self.perceptualHash = perceptualHash
        self.fileChecksum = fileChecksum
    }
}

/// Decides whether two people's photos are the same photo: one of them sent
/// it to the other, or both libraries hold it (an iCloud Shared Library).
///
/// Stricter than ``CrossSourceDuplicateMatcher``, which compares one
/// person's imports: two people standing side by side can take the same
/// view in the same second with the same phone, so time, size and place
/// alone never make a match. The picture itself has to match too.
public struct SamePhotoMatcher: Sendable {
    public enum Reason: String, Sendable {
        /// The same file, or the same record.
        case sameFile
        /// Same moment, same size, the same picture.
        case lookAlike
    }

    public var timeTolerance: TimeInterval
    public var maximumHashDistance: Int
    public var distanceTolerance: Double
    public var durationTolerance: Double

    public init(
        timeTolerance: TimeInterval = 1,
        maximumHashDistance: Int = 4,
        distanceTolerance: Double = 50,
        durationTolerance: Double = 0.5
    ) {
        self.timeTolerance = max(0, timeTolerance)
        self.maximumHashDistance = max(0, maximumHashDistance)
        self.distanceTolerance = max(0, distanceTolerance)
        self.durationTolerance = max(0, durationTolerance)
    }

    public func reason(_ lhs: JoinPhoto, _ rhs: JoinPhoto) -> Reason? {
        if lhs.id == rhs.id { return .sameFile }
        if let left = lhs.fileChecksum, let right = rhs.fileChecksum, left == right { return .sameFile }
        guard lhs.isVideo == rhs.isVideo,
              abs(lhs.captureDate.timeIntervalSince(rhs.captureDate)) <= timeTolerance,
              Self.sameDimensions(lhs, rhs) else { return nil }
        let distance: Double? = lhs.location.flatMap { left in rhs.location.map { left.distance(to: $0) } }
        if let distance, distance > distanceTolerance { return nil }
        if lhs.isVideo {
            // A video has no picture hash: the same length, taken at the
            // same spot, has to stand in for it.
            guard distance != nil, let left = lhs.duration, let right = rhs.duration,
                  abs(left - right) <= durationTolerance else { return nil }
            return .lookAlike
        }
        guard let left = lhs.perceptualHash, let right = rhs.perceptualHash,
              let bits = CrossSourceDuplicateMatcher.hammingDistance(left, right),
              bits <= maximumHashDistance else { return nil }
        return .lookAlike
    }

    /// Pairs each of `incoming` with at most one of `existing`, and each of
    /// `existing` with at most one of `incoming`, closest pairs first.
    /// Returns incoming ID → existing ID.
    public func pairs(_ incoming: [JoinPhoto], in existing: [JoinPhoto]) -> [String: String] {
        guard !incoming.isEmpty, !existing.isEmpty else { return [:] }
        var buckets: [Int: [JoinPhoto]] = [:]
        var byChecksum: [String: [JoinPhoto]] = [:]
        var byID: [String: JoinPhoto] = [:]
        for photo in existing {
            buckets[bucket(photo.captureDate), default: []].append(photo)
            if let checksum = photo.fileChecksum { byChecksum[checksum, default: []].append(photo) }
            byID[photo.id] = photo
        }
        var candidates: [(score: Double, incoming: String, existing: String)] = []
        for photo in incoming {
            var seen = Set<String>()
            var others: [JoinPhoto] = []
            if let same = byID[photo.id] { others.append(same) }
            if let checksum = photo.fileChecksum { others += byChecksum[checksum] ?? [] }
            let slot = bucket(photo.captureDate)
            for neighbour in (slot - 1)...(slot + 1) { others += buckets[neighbour] ?? [] }
            for other in others where seen.insert(other.id).inserted {
                guard let reason = reason(photo, other) else { continue }
                candidates.append((score(photo, other, reason), photo.id, other.id))
            }
        }
        candidates.sort { (lhs: (score: Double, incoming: String, existing: String), rhs: (score: Double, incoming: String, existing: String)) -> Bool in
            if lhs.score != rhs.score { return lhs.score < rhs.score }
            if lhs.incoming != rhs.incoming { return lhs.incoming < rhs.incoming }
            return lhs.existing < rhs.existing
        }
        var result: [String: String] = [:]
        var taken = Set<String>()
        for candidate in candidates where result[candidate.incoming] == nil && !taken.contains(candidate.existing) {
            result[candidate.incoming] = candidate.existing
            taken.insert(candidate.existing)
        }
        return result
    }

    /// Lower is closer: the same file first, then by picture and time.
    private func score(_ lhs: JoinPhoto, _ rhs: JoinPhoto, _ reason: Reason) -> Double {
        if reason == .sameFile { return -1 }
        var bits: Double = 0
        if let left = lhs.perceptualHash, let right = rhs.perceptualHash,
           let distance = CrossSourceDuplicateMatcher.hammingDistance(left, right) {
            bits = Double(distance)
        }
        return bits + abs(lhs.captureDate.timeIntervalSince(rhs.captureDate)) / max(timeTolerance, 0.001)
    }

    private func bucket(_ date: Date) -> Int {
        Int((date.timeIntervalSinceReferenceDate / max(1, timeTolerance)).rounded(.down))
    }

    private static func sameDimensions(_ lhs: JoinPhoto, _ rhs: JoinPhoto) -> Bool {
        guard lhs.pixelWidth > 0, lhs.pixelHeight > 0 else { return false }
        return (lhs.pixelWidth == rhs.pixelWidth && lhs.pixelHeight == rhs.pixelHeight)
            || (lhs.pixelWidth == rhs.pixelHeight && lhs.pixelHeight == rhs.pixelWidth)
    }
}

/// A shared trip and the photos the other person has in it now. Her own
/// photos already in it are left out: they say nothing about where he was.
public struct SharedTripPhotos: Equatable, Sendable {
    public var tripID: String
    public var photos: [JoinPhoto]

    public init(tripID: String, photos: [JoinPhoto]) {
        self.tripID = tripID
        self.photos = photos
    }
}

/// Her photos that belong in one shared trip.
public struct JoinSuggestion: Equatable, Sendable {
    public var tripID: String
    /// Every photo of hers that would join, oldest first.
    public var photoIDs: [String]
    /// Those the shared trip already holds: her copy → the photo kept.
    public var samePhotos: [String: String]
    /// Her own trips that would be left without photos and go away.
    public var emptiedTripIDs: [String]

    /// The photos he would see for the first time.
    public var newPhotoCount: Int { photoIDs.count - samePhotos.count }

    public init(tripID: String, photoIDs: [String], samePhotos: [String: String], emptiedTripIDs: [String]) {
        self.tripID = tripID
        self.photoIDs = photoIDs
        self.samePhotos = samePhotos
        self.emptiedTripIDs = emptiedTripIDs
    }
}

/// Which of her photos belong in which shared trip.
///
/// A photo belongs when it was taken on one of the trip's days (from the
/// first to the last) and near where the trip's photos were taken around
/// then. A photo without a place borrows it from her nearest photo within a
/// few hours; failing that, it goes with the rest of her trip. When most of
/// one of her trips belongs, the whole trip joins, so her arrival a day
/// early does not leave a stub behind. Photos she already turned down for a
/// trip are never offered for it again.
public struct SharedTripJoinPlanner: Sendable {
    /// How far from the trip's photos hers may be.
    public var nearbyMeters: Double
    /// The trip's photos compared with one of hers: taken this close in time
    /// (if there are any), otherwise all of them.
    public var neighbourWindow: TimeInterval
    /// A photo without a place borrows one from her own photos this close.
    public var borrowWindow: TimeInterval
    /// When at least this share of one of her trips belongs, all of it joins.
    public var wholeTripShare: Double
    public var samePhoto: SamePhotoMatcher

    public init(
        nearbyMeters: Double = 30_000,
        neighbourWindow: TimeInterval = 12 * 3_600,
        borrowWindow: TimeInterval = 3 * 3_600,
        wholeTripShare: Double = 0.6,
        samePhoto: SamePhotoMatcher = SamePhotoMatcher()
    ) {
        self.nearbyMeters = nearbyMeters
        self.neighbourWindow = neighbourWindow
        self.borrowWindow = borrowWindow
        self.wholeTripShare = wholeTripShare
        self.samePhoto = samePhoto
    }

    /// `mine`: her own photos that could join (not deleted, not screenshots,
    /// in none of the shared trips); every photo of each of her trips should
    /// be here, or a trip looks smaller than it is. `declined`: per shared
    /// trip, photos she said no to.
    public func suggestions(
        shared: [SharedTripPhotos],
        mine: [JoinPhoto],
        declined: [String: Set<String>] = [:]
    ) -> [JoinSuggestion] {
        let sharedIDs = Set(shared.map(\.tripID))
        let own = mine.filter { (photo: JoinPhoto) -> Bool in
            photo.tripID.map { !sharedIDs.contains($0) } ?? true
        }
        let trips = shared.map { TripFacts($0) }
        let points = places(of: own)

        // Each photo goes to at most one shared trip: the one with a photo
        // closest in time. What each trip makes of it is kept for below. A
        // trip without places says nothing about where he was: it takes no
        // photo, and leaves hers to a trip of his that has them.
        var verdicts: [String: (trip: Int, verdict: Verdict)] = [:]
        var seen: [String: [Int: Verdict]] = [:]
        for photo in own {
            if Task.isCancelled { return [] }
            var best: (trip: Int, verdict: Verdict, gap: TimeInterval)?
            for (index, trip) in trips.enumerated() where !trip.located.isEmpty && trip.covers(photo) {
                let verdict = place(points[photo.id], at: photo.captureDate, in: trip)
                seen[photo.id, default: [:]][index] = verdict
                guard verdict != .far else { continue }
                let gap = trip.gap(to: photo.captureDate)
                if best == nil || verdict.rank < best!.verdict.rank || (verdict.rank == best!.verdict.rank && gap < best!.gap) {
                    best = (index, verdict, gap)
                }
            }
            if let best { verdicts[photo.id] = (best.trip, best.verdict) }
        }

        var byOwnTrip: [String: [JoinPhoto]] = [:]
        for photo in own {
            if let tripID = photo.tripID { byOwnTrip[tripID, default: []].append(photo) }
        }

        var joining: [Int: Set<String>] = [:]
        // Photos in none of her trips join on their own when near.
        for photo in own where photo.tripID == nil {
            if let found = verdicts[photo.id], found.verdict == .near { joining[found.trip, default: []].insert(photo.id) }
        }
        for (_, photos) in byOwnTrip.sorted(by: { $0.key < $1.key }) {
            if Task.isCancelled { return [] }
            let tripsHere = Set(photos.compactMap { verdicts[$0.id]?.trip })
            for trip in tripsHere.sorted() {
                var near: [JoinPhoto] = []
                var unknown: [JoinPhoto] = []
                var far = 0
                for photo in photos {
                    guard let verdict = seen[photo.id]?[trip] else { continue }
                    if verdict == .far { far += 1; continue }
                    // A photo closer in time to another shared trip goes there.
                    guard verdicts[photo.id]?.trip == trip else { continue }
                    if verdict == .near { near.append(photo) } else { unknown.append(photo) }
                }
                guard !near.isEmpty else { continue }
                // A photo with no place goes with most of her trip.
                let belonging = near.count > far ? near + unknown : near
                let share = Double(belonging.count) / Double(photos.count)
                var chosen = Set(belonging.map(\.id))
                if share >= wholeTripShare {
                    for photo in photos where verdicts[photo.id] == nil || verdicts[photo.id]?.trip == trip {
                        chosen.insert(photo.id)
                    }
                }
                joining[trip, default: []].formUnion(chosen)
            }
        }

        let byID = Dictionary(own.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [JoinSuggestion] = []
        for (index, trip) in trips.enumerated() {
            let refused = declined[trip.id] ?? []
            let ids = (joining[index] ?? []).subtracting(refused)
            guard !ids.isEmpty else { continue }
            let photos = ids.compactMap { byID[$0] }.sorted { (lhs: JoinPhoto, rhs: JoinPhoto) -> Bool in
                lhs.captureDate == rhs.captureDate ? lhs.id < rhs.id : lhs.captureDate < rhs.captureDate
            }
            let same = samePhoto.pairs(photos, in: trip.photos)
            let emptied = byOwnTrip.filter { (_, members: [JoinPhoto]) -> Bool in
                members.allSatisfy { ids.contains($0.id) }
            }.map(\.key).sorted()
            result.append(JoinSuggestion(tripID: trip.id, photoIDs: photos.map(\.id), samePhotos: same, emptiedTripIDs: emptied))
        }
        return result
    }

    enum Verdict: Equatable {
        case near
        /// No place to go by: decided with the rest of her trip.
        case unknown
        case far

        var rank: Int {
            switch self {
            case .near: return 0
            case .unknown: return 1
            case .far: return 2
            }
        }
    }

    /// Where each photo was taken: its own place, or one borrowed from her
    /// nearest photo in time within `borrowWindow`.
    private func places(of photos: [JoinPhoto]) -> [String: GeoPoint] {
        let located = photos.filter { $0.location != nil }.sorted { $0.captureDate < $1.captureDate }
        var points: [String: GeoPoint] = [:]
        points.reserveCapacity(photos.count)
        for photo in photos {
            if let point = photo.location ?? borrowedLocation(for: photo, from: located) { points[photo.id] = point }
        }
        return points
    }

    /// Near when within `nearbyMeters` of the trip's photos taken within
    /// `neighbourWindow` of it, or of all of them when none are that close
    /// in time. A trip without places says nothing: nothing of hers is near
    /// it.
    private func place(_ point: GeoPoint?, at date: Date, in trip: TripFacts) -> Verdict {
        guard !trip.located.isEmpty, let point else { return .unknown }
        // The trip's located photos are sorted by time: the first one taken
        // after the window opens.
        let opens = date.addingTimeInterval(-neighbourWindow)
        var low = 0
        var high = trip.located.count
        while low < high {
            let middle = (low + high) / 2
            if trip.located[middle].captureDate < opens { low = middle + 1 } else { high = middle }
        }
        var nearest = Double.infinity
        var index = low
        while index < trip.located.count {
            let other = trip.located[index]
            if other.captureDate.timeIntervalSince(date) > neighbourWindow { break }
            if let location = other.location { nearest = min(nearest, location.distance(to: point)) }
            index += 1
        }
        if index == low {
            nearest = trip.located.compactMap { $0.location?.distance(to: point) }.min() ?? .infinity
        }
        return nearest <= nearbyMeters ? .near : .far
    }

    /// The place of her nearest photo in time that has one, within the
    /// window. `located` is sorted by time.
    private func borrowedLocation(for photo: JoinPhoto, from located: [JoinPhoto]) -> GeoPoint? {
        guard !located.isEmpty else { return nil }
        // The first photo taken at or after this one.
        var low = 0
        var high = located.count
        while low < high {
            let middle = (low + high) / 2
            if located[middle].captureDate < photo.captureDate { low = middle + 1 } else { high = middle }
        }
        var best: (gap: TimeInterval, point: GeoPoint)?
        var index = low
        while index < located.count {
            let other = located[index]
            let gap = other.captureDate.timeIntervalSince(photo.captureDate)
            if gap > borrowWindow { break }
            if other.id != photo.id, let point = other.location, best == nil || gap < best!.gap { best = (gap, point) }
            index += 1
        }
        index = low - 1
        while index >= 0 {
            let other = located[index]
            let gap = photo.captureDate.timeIntervalSince(other.captureDate)
            if gap > borrowWindow { break }
            // On a tie the earlier photo lends its place.
            if other.id != photo.id, let point = other.location, best == nil || gap <= best!.gap { best = (gap, point) }
            index -= 1
        }
        return best?.point
    }

    /// What the rules need about one shared trip, worked out once.
    private struct TripFacts {
        let id: String
        let photos: [JoinPhoto]
        let located: [JoinPhoto]
        let firstDay: String?
        let lastDay: String?
        let first: Date?
        let last: Date?

        init(_ trip: SharedTripPhotos) {
            id = trip.tripID
            photos = trip.photos
            located = trip.photos.filter { $0.location != nil }.sorted { $0.captureDate < $1.captureDate }
            let days = trip.photos.compactMap(\.dayKey).sorted()
            firstDay = days.first
            lastDay = days.last
            let dates = trip.photos.map(\.captureDate)
            first = dates.min()
            last = dates.max()
        }

        /// Taken on one of the trip's days, from the first to the last.
        func covers(_ photo: JoinPhoto) -> Bool {
            if let day = photo.dayKey, let firstDay, let lastDay {
                return firstDay <= day && day <= lastDay
            }
            // No local day to go by: within half a day of the trip's photos.
            guard let first, let last else { return false }
            let margin: TimeInterval = 12 * 3_600
            return first.addingTimeInterval(-margin) < photo.captureDate
                && photo.captureDate < last.addingTimeInterval(margin)
        }

        /// How far in time the photo is from the trip's photos.
        func gap(to date: Date) -> TimeInterval {
            guard let first, let last else { return .infinity }
            if date < first { return first.timeIntervalSince(date) }
            if last < date { return date.timeIntervalSince(last) }
            return 0
        }
    }
}
