import Foundation

/// Map surfaces that can display an active wishlist count.
/// iPhone's 42 pt compact footprints bar visibility (`showsWishlistCountInCompactBar`)
/// is owned by `TogetherFootprintsPolicy` and intentionally excluded here.
public enum WishlistCountSurface: Hashable, Sendable {
    case macStatsBar, fullScreenMap
}

/// Centralized, immutable display and matching rules for "Places to Visit" (Batch 5 P-Couple-B).
public struct WishlistDisplayPolicy: Hashable, Sendable {
    public static let `default` = WishlistDisplayPolicy()

    public let showsDashedPinsByDefault: Bool
    public let showsCountInMacStatsBar: Bool
    public let showsCountInFullScreenMap: Bool
    public let isAutoMatchingEnabled: Bool
    public let promptsBeforeArchiving: Bool
    public let minimumMatchingPhotos: Int
    public let requiresPhotoOnOrAfterWishCreation: Bool
    public let coordinateFallbackRadiusMeters: Double
    /// P-Couple-B Q3: optional season tag / reference photo (`false` under Option A's 3-field limit).
    public let allowsSeasonTag: Bool
    public let allowsReferencePhoto: Bool

    public init(
        showsDashedPinsByDefault: Bool = true, showsCountInMacStatsBar: Bool = true,
        showsCountInFullScreenMap: Bool = true, isAutoMatchingEnabled: Bool = true,
        promptsBeforeArchiving: Bool = true, minimumMatchingPhotos: Int = 1,
        requiresPhotoOnOrAfterWishCreation: Bool = true, coordinateFallbackRadiusMeters: Double = 25_000,
        allowsSeasonTag: Bool = false, allowsReferencePhoto: Bool = false
    ) {
        self.showsDashedPinsByDefault = showsDashedPinsByDefault
        self.showsCountInMacStatsBar = showsCountInMacStatsBar
        self.showsCountInFullScreenMap = showsCountInFullScreenMap
        self.isAutoMatchingEnabled = isAutoMatchingEnabled
        self.promptsBeforeArchiving = promptsBeforeArchiving
        self.minimumMatchingPhotos = max(1, minimumMatchingPhotos)
        self.requiresPhotoOnOrAfterWishCreation = requiresPhotoOnOrAfterWishCreation
        self.coordinateFallbackRadiusMeters = coordinateFallbackRadiusMeters.isFinite
            ? max(0, coordinateFallbackRadiusMeters) : 0
        self.allowsSeasonTag = allowsSeasonTag
        self.allowsReferencePhoto = allowsReferencePhoto
    }
}

/// Plain-value representation of one wished place ("想去的地方").
public struct WishlistEntry: Hashable, Identifiable, Sendable {
    public let id: String
    public let displayName: String
    public let countryCode: String?
    public let cityName: String?
    public let coordinate: GeoPoint?
    public let createdAt: Date?
    public let visitedAt: Date?
    public var isVisited: Bool { visitedAt != nil }

    public init(
        id: String, displayName: String, countryCode: String? = nil, cityName: String? = nil,
        coordinate: GeoPoint? = nil, createdAt: Date? = nil, visitedAt: Date? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.countryCode = countryCode
        self.cityName = cityName
        self.coordinate = coordinate
        self.createdAt = createdAt
        self.visitedAt = visitedAt
    }
}

/// Plain-value input describing one photo candidate for wishlist matching.
public struct WishlistPhotoEvidence: Hashable, Identifiable, Sendable {
    public let id: String
    public let capturedAt: Date?
    public let countryCode: String?
    public let cityName: String?
    public let coordinate: GeoPoint?
    public let tripID: String?
    public let isInTransit: Bool

    public init(
        id: String, capturedAt: Date? = nil, countryCode: String? = nil, cityName: String? = nil,
        coordinate: GeoPoint? = nil, tripID: String? = nil, isInTransit: Bool = false
    ) {
        self.id = id
        self.capturedAt = capturedAt
        self.countryCode = countryCode
        self.cityName = cityName
        self.coordinate = coordinate
        self.tripID = tripID
        self.isInTransit = isInTransit
    }
}

public enum WishlistMatchKind: String, Hashable, Codable, Sendable { case cityKey, coordinateProximity }
public enum WishlistArrivalAction: String, Hashable, Sendable { case promptUser, autoArchiveQuietly }

/// One wished city matched by qualifying photos.
public struct WishlistArrivalMatch: Hashable, Sendable {
    public let wishID: String
    public let displayName: String
    public let matchedCityKey: String?
    public let matchedCountrylessCityKey: String?
    public let matchKind: WishlistMatchKind
    public let photoIDs: [String]
    public let suggestedTripID: String?
    public let earliestPhotoDate: Date?
    public let latestPhotoDate: Date?
    public var photoCount: Int { photoIDs.count }

    public init(
        wishID: String, displayName: String, matchedCityKey: String?,
        matchedCountrylessCityKey: String? = nil, matchKind: WishlistMatchKind,
        photoIDs: [String], suggestedTripID: String?, earliestPhotoDate: Date?, latestPhotoDate: Date?
    ) {
        self.wishID = wishID
        self.displayName = displayName
        self.matchedCityKey = matchedCityKey
        self.matchedCountrylessCityKey = matchedCountrylessCityKey
        self.matchKind = matchKind
        self.photoIDs = photoIDs
        self.suggestedTripID = suggestedTripID
        self.earliestPhotoDate = earliestPhotoDate
        self.latestPhotoDate = latestPhotoDate
    }
}

/// Recorded ignore/dismiss decision for one wish ("Keep for now" / "先留着").
public struct WishlistDismissalRecord: Codable, Hashable, Sendable {
    public let wishID: String
    public let dismissedCityKey: String?
    public let dismissedCountrylessCityKey: String?
    public let dismissedAt: Date

    public init(
        wishID: String, dismissedCityKey: String? = nil,
        dismissedCountrylessCityKey: String? = nil, dismissedAt: Date
    ) {
        self.wishID = wishID
        self.dismissedCityKey = dismissedCityKey
        self.dismissedCountrylessCityKey = dismissedCountrylessCityKey
        self.dismissedAt = dismissedAt
    }
}

/// Persistent ignore/dismiss state for wishlist arrival prompts (stored in `LocalDecision` JSON).
public struct WishlistDismissalState: Codable, Equatable, Sendable {
    public static let decisionKey = "moments.wishlist.dismissedArrivals"
    public static let empty = WishlistDismissalState()

    public private(set) var recordsByWishID: [String: WishlistDismissalRecord]
    public var isEmpty: Bool { recordsByWishID.isEmpty }
    public var dismissedWishIDs: Set<String> { Set(recordsByWishID.keys) }

    public init(recordsByWishID: [String: WishlistDismissalRecord] = [:]) {
        self.recordsByWishID = recordsByWishID
    }

    public func contains(wishID: String) -> Bool { recordsByWishID[wishID] != nil }

    /// True when `wishID` was dismissed for the same place. Editing between pin-only (`nil`) and
    /// a named city or changing cities invalidates dismissal; country enrichment preserves it.
    public func isDismissed(
        wishID: String, currentCityKey: String?, currentCountrylessCityKey: String? = nil
    ) -> Bool {
        guard let record = recordsByWishID[wishID] else { return false }
        let dismissedKey = trimmedNonEmpty(record.dismissedCityKey)
        let dismissedCountryless = trimmedNonEmpty(record.dismissedCountrylessCityKey)
        let currentKey = trimmedNonEmpty(currentCityKey)
        let currentCountryless = trimmedNonEmpty(currentCountrylessCityKey)
        guard let dismissedKey, let currentKey else { return dismissedKey == nil && currentKey == nil }
        if dismissedKey == currentKey { return true }
        if let currentCountryless, dismissedKey == currentCountryless { return true }
        if let dismissedCountryless, dismissedCountryless == currentKey { return true }
        return false
    }

    public mutating func dismiss(
        wishID: String, cityKey: String? = nil, countrylessCityKey: String? = nil, at date: Date
    ) {
        recordsByWishID[wishID] = WishlistDismissalRecord(
            wishID: wishID,
            dismissedCityKey: trimmedNonEmpty(cityKey),
            dismissedCountrylessCityKey: trimmedNonEmpty(countrylessCityKey),
            dismissedAt: date
        )
    }

    public mutating func dismiss(_ match: WishlistArrivalMatch, at date: Date) {
        dismiss(
            wishID: match.wishID, cityKey: match.matchedCityKey,
            countrylessCityKey: match.matchedCountrylessCityKey, at: date
        )
    }

    public mutating func clear(wishID: String) { recordsByWishID.removeValue(forKey: wishID) }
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

    public let pendingPrompts: [WishlistArrivalMatch]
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
        for match: WishlistArrivalMatch, policy: WishlistDisplayPolicy = .default
    ) -> WishlistArrivalAction? {
        guard policy.isAutoMatchingEnabled, pendingPrompts.contains(match) else { return nil }
        return policy.promptsBeforeArchiving ? .promptUser : .autoArchiveQuietly
    }
}

/// Pure logic for matching incoming photos against wished cities, managing ignore/dismiss state,
/// and applying centralized wishlist map display rules.
public enum WishlistMatcher {
    public typealias CityKeyResolver = (_ countryCode: String?, _ cityName: String?) -> String?
    public typealias CountryCodeResolver = (_ countryCode: String?) -> String?

    /// Matches unvisited wishes against qualifying photos. Defaults to
    /// `TogetherFootprintsFilter.canonicalCityKey` and `normalizedCountryCode` while staying injectable;
    /// a resolver must always answer the same for the same place.
    public static func evaluate(
        wishes: [WishlistEntry],
        photos: [WishlistPhotoEvidence],
        dismissalState: WishlistDismissalState = .empty,
        policy: WishlistDisplayPolicy = .default,
        cityKey: CityKeyResolver = TogetherFootprintsFilter.canonicalCityKey,
        countryCode: CountryCodeResolver = TogetherFootprintsFilter.normalizedCountryCode
    ) -> WishlistMatchResult {
        guard policy.isAutoMatchingEnabled, !wishes.isEmpty, !photos.isEmpty else { return .empty }
        let minimumPhotos = max(1, policy.minimumMatchingPhotos)
        let fallbackRadius = policy.coordinateFallbackRadiusMeters.isFinite
            ? max(0, policy.coordinateFallbackRadiusMeters) : 0

        var seenPhotoInput: Set<String> = []
        var byExactKey: [String: [IndexedPhoto]] = [:]
        var byCountrylessKey: [String: [IndexedPhoto]] = [:]
        var withCoordinates: [IndexedPhoto] = []
        var keysByPlace: [RawPlace: PlaceKeys] = [:]
        for photo in photos where !photo.isInTransit && seenPhotoInput.insert(photo.id).inserted {
            let place = RawPlace(countryCode: photo.countryCode, cityName: photo.cityName)
            let keys: PlaceKeys
            if let known = keysByPlace[place] {
                keys = known
            } else {
                let country = trimmedNonEmpty(countryCode(photo.countryCode))
                keys = PlaceKeys(
                    exact: trimmedNonEmpty(cityKey(country, photo.cityName)),
                    countryless: trimmedNonEmpty(cityKey(nil, photo.cityName)),
                    countryCode: country
                )
                keysByPlace[place] = keys
            }
            let item = IndexedPhoto(
                photo: photo, exactKey: keys.exact, countrylessKey: keys.countryless, countryCode: keys.countryCode
            )
            if let exact = item.exactKey { byExactKey[exact, default: []].append(item) }
            if let countryless = item.countrylessKey { byCountrylessKey[countryless, default: []].append(item) }
            if photo.coordinate != nil { withCoordinates.append(item) }
        }

        var seenWishIDs: Set<String> = []
        var pending: [WishlistArrivalMatch] = []
        var dismissed: [WishlistArrivalMatch] = []

        for wish in wishes {
            guard seenWishIDs.insert(wish.id).inserted, !wish.isVisited else { continue }
            let wishCountry = trimmedNonEmpty(countryCode(wish.countryCode))
            let wishExactKey = trimmedNonEmpty(cityKey(wishCountry, wish.cityName))
            let wishCountrylessKey = trimmedNonEmpty(cityKey(nil, wish.cityName))

            let cityCandidates: [IndexedPhoto]
            if wishCountry != nil {
                let exact = wishExactKey.flatMap { byExactKey[$0] } ?? []
                let countryless = wishCountrylessKey.flatMap { byCountrylessKey[$0]?.filter { $0.countryCode == nil } } ?? []
                cityCandidates = exact + countryless
            } else {
                let countryless = wishCountrylessKey.flatMap { byCountrylessKey[$0] } ?? []
                let extra = (wishExactKey != nil && wishExactKey != wishCountrylessKey) ? (byExactKey[wishExactKey!] ?? []) : []
                cityCandidates = countryless + extra
            }

            var matched: [IndexedPhoto] = []
            var seenPhotoIDs: Set<String> = []
            for candidate in cityCandidates where isDateEligible(candidate.photo, for: wish, policy: policy) {
                if seenPhotoIDs.insert(candidate.photo.id).inserted { matched.append(candidate) }
            }
            let hasCityKeyMatch = !matched.isEmpty

            if fallbackRadius > 0, let wishPoint = wish.coordinate {
                for candidate in withCoordinates {
                    guard !seenPhotoIDs.contains(candidate.photo.id),
                          isDateEligible(candidate.photo, for: wish, policy: policy),
                          let photoPoint = candidate.photo.coordinate,
                          wishExactKey == nil || candidate.exactKey == nil else { continue }
                    if let wishCountry, let photoCountry = candidate.countryCode, wishCountry != photoCountry { continue }
                    if wishPoint.distance(to: photoPoint) <= fallbackRadius {
                        seenPhotoIDs.insert(candidate.photo.id)
                        matched.append(candidate)
                    }
                }
            }

            guard matched.count >= minimumPhotos else { continue }
            let arrival = buildMatch(
                for: wish, matchedCityKey: wishExactKey, matchedCountrylessCityKey: wishCountrylessKey,
                matchKind: hasCityKeyMatch ? .cityKey : .coordinateProximity, photos: matched
            )
            if dismissalState.isDismissed(
                wishID: wish.id, currentCityKey: wishExactKey, currentCountrylessCityKey: wishCountrylessKey
            ) {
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

    public static func visibleMapPins(
        from wishes: [WishlistEntry], userShowsPins: Bool? = nil, policy: WishlistDisplayPolicy = .default
    ) -> [WishlistEntry] {
        guard userShowsPins ?? policy.showsDashedPinsByDefault else { return [] }
        return wishes.filter { !$0.isVisited && $0.coordinate != nil }
    }

    public static func visibleCount(
        from wishes: [WishlistEntry], for surface: WishlistCountSurface, policy: WishlistDisplayPolicy = .default
    ) -> Int? {
        let isShown = surface == .macStatsBar ? policy.showsCountInMacStatsBar : policy.showsCountInFullScreenMap
        guard isShown else { return nil }
        let count = wishes.lazy.filter { !$0.isVisited }.count
        return count > 0 ? count : nil
    }

    /// A photo's place as it came in. All photos of one city share it, so the
    /// resolvers are asked once per place, not once per photo.
    private struct RawPlace: Hashable {
        let countryCode: String?
        let cityName: String?
    }

    private struct PlaceKeys {
        let exact: String?
        let countryless: String?
        let countryCode: String?
    }

    private struct IndexedPhoto {
        let photo: WishlistPhotoEvidence
        let exactKey: String?
        let countrylessKey: String?
        let countryCode: String?
    }

    private static func validDate(_ date: Date?) -> Date? {
        guard let date, date != .distantPast, date != .distantFuture,
              date.timeIntervalSinceReferenceDate.isFinite else { return nil }
        return date
    }

    private static func isDateEligible(
        _ photo: WishlistPhotoEvidence, for wish: WishlistEntry, policy: WishlistDisplayPolicy
    ) -> Bool {
        guard policy.requiresPhotoOnOrAfterWishCreation, let createdAt = validDate(wish.createdAt) else { return true }
        guard let capturedAt = validDate(photo.capturedAt) else { return false }
        return !(capturedAt < createdAt)
    }

    private static func isEarlier(_ lhs: Date?, _ rhs: Date?) -> Bool? {
        switch (lhs, rhs) {
        case let (l?, r?) where l != r: return l < r
        case (nil, _?): return true
        case (_?, nil): return false
        default: return nil
        }
    }

    private static func buildMatch(
        for wish: WishlistEntry, matchedCityKey: String?, matchedCountrylessCityKey: String?,
        matchKind: WishlistMatchKind, photos: [IndexedPhoto]
    ) -> WishlistArrivalMatch {
        let ordered = photos.sorted { lhs, rhs in
            isEarlier(validDate(lhs.photo.capturedAt), validDate(rhs.photo.capturedAt)) ?? (lhs.photo.id < rhs.photo.id)
        }
        let validDates = ordered.compactMap { validDate($0.photo.capturedAt) }
        var tripStats: [String: (count: Int, latest: Date?)] = [:]
        for entry in ordered {
            guard let tripID = trimmedNonEmpty(entry.photo.tripID) else { continue }
            var stat = tripStats[tripID] ?? (0, nil)
            stat.count += 1
            if let date = validDate(entry.photo.capturedAt), stat.latest.map({ $0 < date }) ?? true {
                stat.latest = date
            }
            tripStats[tripID] = stat
        }
        let suggestedTripID = tripStats.max { lhs, rhs in
            if lhs.value.count != rhs.value.count { return lhs.value.count < rhs.value.count }
            return isEarlier(lhs.value.latest, rhs.value.latest) ?? (lhs.key > rhs.key)
        }?.key

        return WishlistArrivalMatch(
            wishID: wish.id, displayName: wish.displayName, matchedCityKey: matchedCityKey,
            matchedCountrylessCityKey: matchedCountrylessCityKey, matchKind: matchKind,
            photoIDs: ordered.map(\.photo.id), suggestedTripID: suggestedTripID,
            earliestPhotoDate: validDates.first, latestPhotoDate: validDates.last
        )
    }

    private static func isHigherPriority(_ lhs: WishlistArrivalMatch, _ rhs: WishlistArrivalMatch) -> Bool {
        if let earlier = isEarlier(validDate(lhs.latestPhotoDate), validDate(rhs.latestPhotoDate)) { return !earlier }
        if lhs.photoCount != rhs.photoCount { return lhs.photoCount > rhs.photoCount }
        return lhs.wishID < rhs.wishID
    }
}

private func trimmedNonEmpty(_ value: String?) -> String? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
    return trimmed
}
