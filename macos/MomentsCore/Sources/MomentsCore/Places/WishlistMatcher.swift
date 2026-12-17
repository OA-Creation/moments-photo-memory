import Foundation

/// Centralized display and matching rules for "Places to Visit" (Batch 5 P-Couple-B).
///
/// Keeping these defaults in one place lets a small PR flip any product choice
/// without hunting through Mac or iPhone views. iPhone 42 pt compact footprints bar
/// visibility (`showsWishlistCountInCompactBar`) is owned by `TogetherFootprintsPolicy`
/// and is intentionally not duplicated here.
public struct WishlistDisplayPolicy: Equatable, Hashable, Sendable {
    public static let `default` = WishlistDisplayPolicy()

    /// P-Couple-B Q1 (Option A): overlay dashed wishlist pins on the footprints map by default.
    public var showsDashedPinsByDefault: Bool
    /// P-Couple-B Q4 (Option A): include the wishlist count trigger in Mac's floating stats bar.
    public var showsCountInMacStatsBar: Bool
    /// Section 5 item 4: show wishlist counts inside the full-screen map (not the compact 42 pt bar).
    public var showsCountInFullScreenMap: Bool
    /// P-Couple-B Q2 (Option A): auto-match incoming photos (`false` = manual-only Option C).
    public var isAutoMatchingEnabled: Bool
    /// P-Couple-B Q2 (Option A): quiet prompt once before archiving (`false` = silent auto-archive Option B).
    public var promptsBeforeArchiving: Bool
    /// Minimum qualifying photos needed to trigger an arrival match.
    public var minimumMatchingPhotos: Int
    /// When a wish has `createdAt`, require photo `capturedAt` on or after `createdAt`
    /// so historical photos from an earlier trip do not immediately trigger a new wish.
    public var requiresPhotoOnOrAfterWishCreation: Bool
    /// Proximity fallback radius in metres when either side lacks a resolved city key (`0` disables).
    public var coordinateFallbackRadiusMeters: Double
    /// P-Couple-B Q3 (Option A): strictly 3 user-facing fields (place, who suggested it, optional note).
    public var maxDetailFieldCount: Int

    public init(
        showsDashedPinsByDefault: Bool = true,
        showsCountInMacStatsBar: Bool = true,
        showsCountInFullScreenMap: Bool = true,
        isAutoMatchingEnabled: Bool = true,
        promptsBeforeArchiving: Bool = true,
        minimumMatchingPhotos: Int = 1,
        requiresPhotoOnOrAfterWishCreation: Bool = true,
        coordinateFallbackRadiusMeters: Double = 25_000,
        maxDetailFieldCount: Int = 3
    ) {
        self.showsDashedPinsByDefault = showsDashedPinsByDefault
        self.showsCountInMacStatsBar = showsCountInMacStatsBar
        self.showsCountInFullScreenMap = showsCountInFullScreenMap
        self.isAutoMatchingEnabled = isAutoMatchingEnabled
        self.promptsBeforeArchiving = promptsBeforeArchiving
        self.minimumMatchingPhotos = max(1, minimumMatchingPhotos)
        self.requiresPhotoOnOrAfterWishCreation = requiresPhotoOnOrAfterWishCreation
        self.coordinateFallbackRadiusMeters = coordinateFallbackRadiusMeters.isFinite ? max(0, coordinateFallbackRadiusMeters) : 0
        self.maxDetailFieldCount = max(1, maxDetailFieldCount)
    }
}

/// Plain-value representation of one wished place ("想去的地方").
public struct WishlistEntry: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let displayName: String
    public let countryCode: String?
    public let cityName: String?
    public let coordinate: GeoPoint?
    public let createdAt: Date?
    public let visitedAt: Date?
    public let linkedTripID: String?

    public var isVisited: Bool { visitedAt != nil }

    public init(
        id: String, displayName: String, countryCode: String? = nil, cityName: String? = nil,
        coordinate: GeoPoint? = nil, createdAt: Date? = nil, visitedAt: Date? = nil,
        linkedTripID: String? = nil
    ) {
        self.id = id; self.displayName = displayName; self.countryCode = countryCode
        self.cityName = cityName; self.coordinate = coordinate; self.createdAt = createdAt
        self.visitedAt = visitedAt; self.linkedTripID = linkedTripID
    }
}

/// Plain-value input describing one photo candidate for wishlist matching.
public struct WishlistPhotoEvidence: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let capturedAt: Date?
    public let countryCode: String?
    public let cityName: String?
    public let coordinate: GeoPoint?
    public let tripID: String?
    /// Photos taken in transit (plane/train) never trigger a wishlist arrival.
    public let isInTransit: Bool

    public init(
        id: String, capturedAt: Date? = nil, countryCode: String? = nil, cityName: String? = nil,
        coordinate: GeoPoint? = nil, tripID: String? = nil, isInTransit: Bool = false
    ) {
        self.id = id; self.capturedAt = capturedAt; self.countryCode = countryCode
        self.cityName = cityName; self.coordinate = coordinate; self.tripID = tripID
        self.isInTransit = isInTransit
    }
}

/// How qualifying photos matched a wished city.
public enum WishlistMatchKind: String, Equatable, Hashable, Codable, Sendable {
    case cityKey
    case coordinateProximity
}

/// Action the footprints UI should take for a non-dismissed arrival match.
public enum WishlistArrivalAction: String, Equatable, Hashable, Sendable {
    case promptUser
    case autoArchiveQuietly
}

/// One wished city matched by qualifying photos.
public struct WishlistArrivalMatch: Equatable, Hashable, Sendable {
    public let wishID: String
    public let displayName: String
    public let matchedCityKey: String?
    public let matchKind: WishlistMatchKind
    public let photoIDs: [String]
    public let suggestedTripID: String?
    public let earliestPhotoDate: Date?
    public let latestPhotoDate: Date?

    public var photoCount: Int { photoIDs.count }

    public init(
        wishID: String, displayName: String, matchedCityKey: String?, matchKind: WishlistMatchKind,
        photoIDs: [String], suggestedTripID: String?, earliestPhotoDate: Date?, latestPhotoDate: Date?
    ) {
        self.wishID = wishID; self.displayName = displayName; self.matchedCityKey = matchedCityKey
        self.matchKind = matchKind; self.photoIDs = photoIDs; self.suggestedTripID = suggestedTripID
        self.earliestPhotoDate = earliestPhotoDate; self.latestPhotoDate = latestPhotoDate
    }
}

/// Recorded ignore/dismiss decision for one wish ("Keep for now" / "先留着").
public struct WishlistDismissalRecord: Codable, Equatable, Hashable, Sendable {
    public let wishID: String
    /// Canonical city key when dismissed; editing the wish to a different city key resumes matching.
    public let dismissedCityKey: String?
    public let dismissedAt: Date

    public init(wishID: String, dismissedCityKey: String? = nil, dismissedAt: Date) {
        self.wishID = wishID; self.dismissedCityKey = dismissedCityKey; self.dismissedAt = dismissedAt
    }
}

/// Persistent ignore/dismiss state for wishlist arrival prompts (stored in `LocalDecision` JSON).
public struct WishlistDismissalState: Codable, Equatable, Sendable {
    public static let empty = WishlistDismissalState()

    public private(set) var recordsByWishID: [String: WishlistDismissalRecord]

    public var isEmpty: Bool { recordsByWishID.isEmpty }
    public var dismissedWishIDs: Set<String> { Set(recordsByWishID.keys) }

    public init(recordsByWishID: [String: WishlistDismissalRecord] = [:]) {
        self.recordsByWishID = recordsByWishID
    }

    public func isDismissed(wishID: String, currentCityKey: String? = nil) -> Bool {
        guard let record = recordsByWishID[wishID] else { return false }
        if let dismissedKey = record.dismissedCityKey, let currentCityKey,
           !dismissedKey.isEmpty, !currentCityKey.isEmpty, dismissedKey != currentCityKey {
            return false
        }
        return true
    }

    public mutating func dismiss(wishID: String, cityKey: String? = nil, at date: Date) {
        let key = (cityKey?.isEmpty == false) ? cityKey : nil
        recordsByWishID[wishID] = WishlistDismissalRecord(wishID: wishID, dismissedCityKey: key, dismissedAt: date)
    }

    public mutating func dismiss(_ match: WishlistArrivalMatch, at date: Date) {
        dismiss(wishID: match.wishID, cityKey: match.matchedCityKey, at: date)
    }

    public mutating func clear(wishID: String) {
        recordsByWishID.removeValue(forKey: wishID)
    }

    public mutating func prune(keepingWishIDs validWishIDs: Set<String>) {
        recordsByWishID = recordsByWishID.filter { validWishIDs.contains($0.key) }
    }

    public static func decode(_ stored: String?) -> WishlistDismissalState {
        guard let data = stored?.data(using: .utf8),
              let state = try? JSONDecoder().decode(WishlistDismissalState.self, from: data) else {
            return .empty
        }
        return state
    }

    public func encoded() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Output of evaluating wishlist entries against library photos.
public struct WishlistMatchResult: Equatable, Sendable {
    public static let empty = WishlistMatchResult(pendingPrompts: [], dismissedMatches: [])

    /// Unvisited, non-dismissed matches ordered most recent arrival first.
    public let pendingPrompts: [WishlistArrivalMatch]
    /// Unvisited matches suppressed because the user previously chose "Keep for now".
    public let dismissedMatches: [WishlistArrivalMatch]

    public var primaryPrompt: WishlistArrivalMatch? { pendingPrompts.first }
    public var matchedWishIDs: Set<String> {
        Set(pendingPrompts.map(\.wishID)).union(dismissedMatches.map(\.wishID))
    }

    public init(pendingPrompts: [WishlistArrivalMatch], dismissedMatches: [WishlistArrivalMatch]) {
        self.pendingPrompts = pendingPrompts
        self.dismissedMatches = dismissedMatches
    }

    public func action(
        for match: WishlistArrivalMatch,
        policy: WishlistDisplayPolicy = .default
    ) -> WishlistArrivalAction? {
        guard policy.isAutoMatchingEnabled, pendingPrompts.contains(match) else { return nil }
        return policy.promptsBeforeArchiving ? .promptUser : .autoArchiveQuietly
    }
}

/// Pure logic for matching incoming photos against wished cities, managing
/// ignore/dismiss state, and applying centralized wishlist map display rules.
public enum WishlistMatcher {
    public typealias CityKeyResolver = (_ countryCode: String?, _ cityName: String?) -> String?
    public typealias CountryCodeResolver = (_ countryCode: String?) -> String?

    /// Matches unvisited wishes against qualifying photos.
    ///
    /// Defaults to `TogetherFootprintsFilter.canonicalCityKey` and
    /// `TogetherFootprintsFilter.normalizedCountryCode` so wishlist matching reuses
    /// the package's single canonical normalizer, while keeping both parameters
    /// injectable for unit-test stubs.
    public static func evaluate(
        wishes: [WishlistEntry],
        photos: [WishlistPhotoEvidence],
        dismissalState: WishlistDismissalState = .empty,
        policy: WishlistDisplayPolicy = .default,
        cityKey: CityKeyResolver = TogetherFootprintsFilter.canonicalCityKey,
        countryCode: CountryCodeResolver = TogetherFootprintsFilter.normalizedCountryCode
    ) -> WishlistMatchResult {
        guard policy.isAutoMatchingEnabled, !wishes.isEmpty, !photos.isEmpty else { return .empty }
        let eligible = deduplicatedEligiblePhotos(photos, cityKey: cityKey, countryCode: countryCode)
        guard !eligible.isEmpty else { return .empty }

        var byExactKey: [String: [IndexedPhoto]] = [:]
        var byCountrylessKey: [String: [IndexedPhoto]] = [:]
        var countrylessPhotosByKey: [String: [IndexedPhoto]] = [:]
        var withCoordinates: [IndexedPhoto] = []
        for item in eligible {
            if let exact = item.exactKey { byExactKey[exact, default: []].append(item) }
            if let countryless = item.countrylessKey {
                byCountrylessKey[countryless, default: []].append(item)
                if item.countryCode == nil {
                    countrylessPhotosByKey[countryless, default: []].append(item)
                }
            }
            if item.photo.coordinate != nil { withCoordinates.append(item) }
        }

        var seenWishIDs: Set<String> = []
        var pending: [WishlistArrivalMatch] = []
        var dismissed: [WishlistArrivalMatch] = []

        for wish in wishes {
            guard seenWishIDs.insert(wish.id).inserted, !wish.isVisited else { continue }
            let wishCountry = nonEmpty(countryCode(wish.countryCode))
            let wishExactKey = nonEmpty(cityKey(wishCountry, wish.cityName))
            let wishCountrylessKey = nonEmpty(cityKey(nil, wish.cityName))

            var matched: [IndexedPhoto] = []
            var seenPhotoIDs: Set<String> = []
            var hasCityKeyMatch = false

            func collectCityCandidates(_ candidates: [IndexedPhoto]?) {
                guard let candidates else { return }
                for candidate in candidates where isDateEligible(candidate.photo, for: wish, policy: policy) {
                    if seenPhotoIDs.insert(candidate.photo.id).inserted {
                        matched.append(candidate)
                        hasCityKeyMatch = true
                    }
                }
            }

            if wishCountry != nil {
                if let wishExactKey { collectCityCandidates(byExactKey[wishExactKey]) }
                if let wishCountrylessKey { collectCityCandidates(countrylessPhotosByKey[wishCountrylessKey]) }
            } else {
                if let wishCountrylessKey { collectCityCandidates(byCountrylessKey[wishCountrylessKey]) }
                if let wishExactKey, wishExactKey != wishCountrylessKey { collectCityCandidates(byExactKey[wishExactKey]) }
            }

            if policy.coordinateFallbackRadiusMeters > 0, let wishPoint = wish.coordinate {
                for candidate in withCoordinates {
                    guard !seenPhotoIDs.contains(candidate.photo.id),
                          isDateEligible(candidate.photo, for: wish, policy: policy),
                          let photoPoint = candidate.photo.coordinate else { continue }
                    // Avoid false positives across distinct named cities (e.g. Kyoto vs Uji 14 km apart).
                    if wishExactKey != nil, candidate.exactKey != nil { continue }
                    // Avoid cross-border proximity matches when both countries are known and differ.
                    if let wishCountry, let photoCountry = candidate.countryCode, wishCountry != photoCountry { continue }
                    if wishPoint.distance(to: photoPoint) <= policy.coordinateFallbackRadiusMeters {
                        seenPhotoIDs.insert(candidate.photo.id)
                        matched.append(candidate)
                    }
                }
            }

            guard matched.count >= policy.minimumMatchingPhotos else { continue }
            let arrival = buildMatch(
                for: wish, matchedCityKey: wishExactKey,
                matchKind: hasCityKeyMatch ? .cityKey : .coordinateProximity, photos: matched
            )
            if dismissalState.isDismissed(wishID: wish.id, currentCityKey: wishExactKey) {
                dismissed.append(arrival)
            } else {
                pending.append(arrival)
            }
        }

        return WishlistMatchResult(
            pendingPrompts: pending.sorted(by: isHigherPriority),
            dismissedMatches: dismissed.sorted(by: isHigherPriority)
        )
    }

    public static func activeWishes(from wishes: [WishlistEntry]) -> [WishlistEntry] {
        wishes.filter { !$0.isVisited }
    }

    public static func visitedWishes(from wishes: [WishlistEntry]) -> [WishlistEntry] {
        wishes.filter(\.isVisited)
    }

    /// Unvisited wishes with coordinates to render as dashed pins on the footprints map.
    public static func visibleMapPins(
        from wishes: [WishlistEntry],
        userShowsPins: Bool? = nil,
        policy: WishlistDisplayPolicy = .default
    ) -> [WishlistEntry] {
        guard userShowsPins ?? policy.showsDashedPinsByDefault else { return [] }
        return wishes.filter { !$0.isVisited && $0.coordinate != nil }
    }

    /// Wishlist count for the full-screen map (`nil` when hidden or empty).
    public static func fullScreenMapCount(
        from wishes: [WishlistEntry],
        policy: WishlistDisplayPolicy = .default
    ) -> Int? {
        guard policy.showsCountInFullScreenMap else { return nil }
        let count = activeWishes(from: wishes).count
        return count > 0 ? count : nil
    }

    /// Wishlist count for Mac's floating top-left footprints stats bar (`nil` when hidden or empty).
    public static func macStatsBarCount(
        from wishes: [WishlistEntry],
        policy: WishlistDisplayPolicy = .default
    ) -> Int? {
        guard policy.showsCountInMacStatsBar else { return nil }
        let count = activeWishes(from: wishes).count
        return count > 0 ? count : nil
    }

    // MARK: Private helpers

    private struct IndexedPhoto {
        let photo: WishlistPhotoEvidence
        let exactKey: String?
        let countrylessKey: String?
        let countryCode: String?
    }

    private static func deduplicatedEligiblePhotos(
        _ photos: [WishlistPhotoEvidence],
        cityKey: CityKeyResolver,
        countryCode: CountryCodeResolver
    ) -> [IndexedPhoto] {
        var seenIDs: Set<String> = []
        var result: [IndexedPhoto] = []
        result.reserveCapacity(photos.count)
        for photo in photos where !photo.isInTransit {
            guard seenIDs.insert(photo.id).inserted else { continue }
            let normalizedCountry = nonEmpty(countryCode(photo.countryCode))
            result.append(IndexedPhoto(
                photo: photo,
                exactKey: nonEmpty(cityKey(normalizedCountry, photo.cityName)),
                countrylessKey: nonEmpty(cityKey(nil, photo.cityName)),
                countryCode: normalizedCountry
            ))
        }
        return result
    }

    private static func validDate(_ date: Date?) -> Date? {
        guard let date,
              date != .distantPast,
              date != .distantFuture,
              date.timeIntervalSinceReferenceDate.isFinite else { return nil }
        return date
    }

    private static func isDateEligible(
        _ photo: WishlistPhotoEvidence,
        for wish: WishlistEntry,
        policy: WishlistDisplayPolicy
    ) -> Bool {
        guard policy.requiresPhotoOnOrAfterWishCreation, let createdAt = validDate(wish.createdAt) else { return true }
        guard let capturedAt = validDate(photo.capturedAt) else { return false }
        return !(capturedAt < createdAt)
    }

    private static func buildMatch(
        for wish: WishlistEntry, matchedCityKey: String?,
        matchKind: WishlistMatchKind, photos: [IndexedPhoto]
    ) -> WishlistArrivalMatch {
        let ordered = photos.sorted { lhs, rhs in
            let leftDate = validDate(lhs.photo.capturedAt)
            let rightDate = validDate(rhs.photo.capturedAt)
            switch (leftDate, rightDate) {
            case let (l?, r?) where l != r: return l < r
            case (nil, _?): return true
            case (_?, nil): return false
            default: return lhs.photo.id < rhs.photo.id
            }
        }

        var earliest: Date?
        var latest: Date?
        var tripStats: [String: (count: Int, latest: Date?)] = [:]

        for entry in ordered {
            let captureDate = validDate(entry.photo.capturedAt)
            if let date = captureDate {
                if earliest == nil { earliest = date }
                latest = date
            }
            if let trimmed = entry.photo.tripID?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                var stat = tripStats[trimmed] ?? (0, nil)
                stat.count += 1
                if let date = captureDate {
                    if let prev = stat.latest { if prev < date { stat.latest = date } } else { stat.latest = date }
                }
                tripStats[trimmed] = stat
            }
        }

        let suggestedTripID = tripStats.max { lhs, rhs in
            if lhs.value.count != rhs.value.count { return lhs.value.count < rhs.value.count }
            switch (lhs.value.latest, rhs.value.latest) {
            case let (l?, r?) where l != r: return l < r
            case (nil, _?): return true
            case (_?, nil): return false
            default: return lhs.key > rhs.key
            }
        }?.key

        return WishlistArrivalMatch(
            wishID: wish.id, displayName: wish.displayName, matchedCityKey: matchedCityKey,
            matchKind: matchKind, photoIDs: ordered.map(\.photo.id), suggestedTripID: suggestedTripID,
            earliestPhotoDate: earliest, latestPhotoDate: latest
        )
    }

    private static func isHigherPriority(_ lhs: WishlistArrivalMatch, _ rhs: WishlistArrivalMatch) -> Bool {
        switch (validDate(lhs.latestPhotoDate), validDate(rhs.latestPhotoDate)) {
        case let (l?, r?) where l != r: return r < l
        case (_?, nil): return true
        case (nil, _?): return false
        default: break
        }
        if lhs.photoCount != rhs.photoCount { return lhs.photoCount > rhs.photoCount }
        return lhs.wishID < rhs.wishID
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}
