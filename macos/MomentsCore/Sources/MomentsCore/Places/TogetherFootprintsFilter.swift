import Foundation

/// Which footprints the map displays: all geotagged places, or only places visited together.
public enum FootprintsScope: String, CaseIterable, Hashable, Codable, Sendable {
    case all, together
}

/// Which of the two people in the couple a photo signal belongs to.
public enum TogetherParticipant: String, CaseIterable, Hashable, Codable, Sendable {
    case me, partner

    /// Resolves recognized face person IDs against `"me"` and `"partner"` relation IDs.
    public static func faces(
        in personIDs: Set<String>,
        mePersonID: String?,
        partnerPersonID: String?
    ) -> Set<TogetherParticipant> {
        var matched: Set<TogetherParticipant> = []
        if let me = mePersonID?.trimmedNonEmpty, personIDs.contains(me) { matched.insert(.me) }
        if let partner = partnerPersonID?.trimmedNonEmpty, partner != mePersonID?.trimmedNonEmpty,
           personIDs.contains(partner) {
            matched.insert(.partner)
        }
        return matched
    }
}

/// How recognized faces contribute to "Been there together" matching:
/// `.disabled`, `.samePhotoOnly` (P-Map Q2 Option B), or `.sameCitySameDay` (Option A).
public enum TogetherFaceMatchMode: String, CaseIterable, Hashable, Codable, Sendable {
    case disabled, samePhotoOnly, sameCitySameDay
}

/// Why a photo qualified for the "Been there together" footprints scope.
public struct TogetherMatchReasons: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let sharedChapter = TogetherMatchReasons(rawValue: 1 << 0)
    public static let sameCitySameDayFaces = TogetherMatchReasons(rawValue: 1 << 1)
    public static let sameCitySameDayOwners = TogetherMatchReasons(rawValue: 1 << 2)
    public static let sameCitySameDayCrossChannel = TogetherMatchReasons(rawValue: 1 << 3)
}

/// Centralized, immutable rules and display conditions for "Been there together"
/// footprints and the compact 42 pt footprints bar (Batch 5 P-Map / Section 5 #4).
public struct TogetherFootprintsPolicy: Hashable, Sendable {
    /// P-Map Q2 Option A + Section 5 #4 recommended defaults.
    public static let `default` = TogetherFootprintsPolicy()

    /// P-Map Q2 Option B preset: only photos containing both people's faces in one frame.
    public static let strictSamePhotoOnly = TogetherFootprintsPolicy(
        includeSharedChapters: false,
        faceMatchMode: .samePhotoOnly,
        matchBothOwnersInSameCityDay: false,
        allowCrossChannelSameCityDay: false
    )

    public let includeSharedChapters: Bool
    public let faceMatchMode: TogetherFaceMatchMode
    public let matchBothOwnersInSameCityDay: Bool
    /// Off by default so saving a partner's solo selfie locally does not mark that city as together.
    public let allowCrossChannelSameCityDay: Bool
    public let showsTogetherCountInCompactBar: Bool
    public let minimumTogetherCountriesForCompactBar: Int
    /// Section 5 #4 recommended: omit wishlist count from the narrow 375 pt compact bar.
    public let showsWishlistCountInCompactBar: Bool
    public let showsTogetherToggleWithoutPartner: Bool

    public init(
        includeSharedChapters: Bool = true,
        faceMatchMode: TogetherFaceMatchMode = .sameCitySameDay,
        matchBothOwnersInSameCityDay: Bool = true,
        allowCrossChannelSameCityDay: Bool = false,
        showsTogetherCountInCompactBar: Bool = true,
        minimumTogetherCountriesForCompactBar: Int = 1,
        showsWishlistCountInCompactBar: Bool = false,
        showsTogetherToggleWithoutPartner: Bool = false
    ) {
        self.includeSharedChapters = includeSharedChapters
        self.faceMatchMode = faceMatchMode
        self.matchBothOwnersInSameCityDay = matchBothOwnersInSameCityDay
        self.allowCrossChannelSameCityDay = allowCrossChannelSameCityDay
        self.showsTogetherCountInCompactBar = showsTogetherCountInCompactBar
        self.minimumTogetherCountriesForCompactBar = max(1, minimumTogetherCountriesForCompactBar)
        self.showsWishlistCountInCompactBar = showsWishlistCountInCompactBar
        self.showsTogetherToggleWithoutPartner = showsTogetherToggleWithoutPartner
    }

    var needsCityDayBuckets: Bool {
        faceMatchMode == .sameCitySameDay || matchBothOwnersInSameCityDay || allowCrossChannelSameCityDay
    }
}

/// Plain-value input describing one photo for "Been there together" evaluation.
public struct TogetherFootprintsPhoto: Hashable, Sendable {
    public let id: String
    public let tripID: String?
    public let isInSharedChapter: Bool
    public let countryCode: String?
    public let cityName: String?
    public let cityClusterID: String?
    public let dayOrdinal: Int?
    public let owner: TogetherParticipant?
    public let faces: Set<TogetherParticipant>
    public let isInTransit: Bool
    public let isUnnamedPlace: Bool

    public init(
        id: String,
        tripID: String? = nil,
        isInSharedChapter: Bool = false,
        countryCode: String? = nil,
        cityName: String? = nil,
        cityClusterID: String? = nil,
        dayOrdinal: Int? = nil,
        owner: TogetherParticipant? = nil,
        faces: Set<TogetherParticipant> = [],
        isInTransit: Bool = false,
        isUnnamedPlace: Bool = false
    ) {
        self.id = id
        self.tripID = tripID
        self.isInSharedChapter = isInSharedChapter
        self.countryCode = countryCode
        self.cityName = cityName
        self.cityClusterID = cityClusterID
        self.dayOrdinal = dayOrdinal
        self.owner = owner
        self.faces = faces
        self.isInTransit = isInTransit
        self.isUnnamedPlace = isUnnamedPlace
    }

    /// Resolves a local calendar day ordinal (days since 1970-01-01) from a
    /// `yyyy-MM-dd` day key, else from `date` using `timeZoneOffsetMinutes`,
    /// `timeZoneIdentifier` (DST-aware), or UTC.
    public static func resolveDayOrdinal(
        dayKey: String? = nil,
        date: Date? = nil,
        timeZoneOffsetMinutes: Int? = nil,
        timeZoneIdentifier: String? = nil
    ) -> Int? {
        if let trimmed = dayKey?.trimmedNonEmpty, let parsed = PhotoStop.dayOrdinal(from: trimmed) {
            return parsed
        }
        guard let date, date != .distantPast, date != .distantFuture else { return nil }
        let offsetSeconds: Double
        if let timeZoneOffsetMinutes {
            offsetSeconds = Double(timeZoneOffsetMinutes) * 60
        } else if let tzID = timeZoneIdentifier?.trimmedNonEmpty, let tz = TimeZone(identifier: tzID) {
            offsetSeconds = Double(tz.secondsFromGMT(for: date))
        } else {
            offsetSeconds = 0
        }
        let shifted = date.timeIntervalSince1970 + offsetSeconds
        let days = (shifted / 86_400).rounded(.down)
        guard shifted.isFinite, days.isFinite, days >= Double(Int.min), days < Double(Int.max) else {
            return nil
        }
        return Int(days)
    }
}

/// Country and city count summary for one footprints scope (`all` or `together`).
public struct FootprintsCountSummary: Hashable, Sendable {
    public let photoCount: Int
    public let countryCodes: Set<String>
    public let cityKeys: Set<String>

    public static let empty = FootprintsCountSummary(photoCount: 0, countryCodes: [], cityKeys: [])

    public var countryCount: Int { countryCodes.count }
    public var cityCount: Int { cityKeys.count }
    public var isEmpty: Bool { photoCount == 0 && countryCodes.isEmpty && cityKeys.isEmpty }
    public var hasAnyPlace: Bool { !countryCodes.isEmpty || !cityKeys.isEmpty }

    public init(photoCount: Int, countryCodes: Set<String>, cityKeys: Set<String>) {
        self.photoCount = max(0, photoCount)
        self.countryCodes = countryCodes
        self.cityKeys = cityKeys
    }
}

/// Display decisions for the compact iPhone 42 pt footprints bar.
public struct FootprintsCompactBarState: Hashable, Sendable {
    public let isVisible: Bool
    public let allCountries: Int
    public let allCities: Int
    public let togetherCountries: Int?
    public let wishlistCount: Int?

    public init(isVisible: Bool, allCountries: Int, allCities: Int, togetherCountries: Int?, wishlistCount: Int?) {
        self.isVisible = isVisible
        self.allCountries = max(0, allCountries)
        self.allCities = max(0, allCities)
        self.togetherCountries = togetherCountries
        self.wishlistCount = wishlistCount
    }
}

/// Result of evaluating the "Been there together" rule over a set of photos.
public struct TogetherFootprintsResult: Equatable, Sendable {
    public let all: FootprintsCountSummary
    public let together: FootprintsCountSummary
    public let togetherPhotoIDs: Set<String>
    public let togetherCityClusterIDs: Set<String>
    public let matchReasonsByPhotoID: [String: TogetherMatchReasons]

    public func summary(for scope: FootprintsScope) -> FootprintsCountSummary {
        scope == .all ? all : together
    }

    public func filterPhotoIDs(_ photoIDs: [String], scope: FootprintsScope) -> [String] {
        scope == .all ? photoIDs : photoIDs.filter { togetherPhotoIDs.contains($0) }
    }

    public func compactBarState(
        wishlistCount: Int = 0,
        policy: TogetherFootprintsPolicy = .default
    ) -> FootprintsCompactBarState {
        let clampedWishlist = max(0, wishlistCount)
        let minCountries = max(1, policy.minimumTogetherCountriesForCompactBar)
        let shownWishlist = (policy.showsWishlistCountInCompactBar && clampedWishlist > 0) ? clampedWishlist : nil
        let shownTogether = (policy.showsTogetherCountInCompactBar && together.countryCount >= minCountries)
            ? together.countryCount : nil
        return FootprintsCompactBarState(
            isVisible: all.hasAnyPlace || shownWishlist != nil,
            allCountries: all.countryCount,
            allCities: all.cityCount,
            togetherCountries: shownTogether,
            wishlistCount: shownWishlist
        )
    }

    public func shouldShowTogetherToggle(
        hasPartnerOrSharing: Bool,
        policy: TogetherFootprintsPolicy = .default
    ) -> Bool {
        policy.showsTogetherToggleWithoutPartner || hasPartnerOrSharing || together.hasAnyPlace
    }
}

/// Evaluates the "Been there together" rule (`shared chapters` ∪ `same-city same-day for both people`)
/// and computes country/city count summaries for both `all` and `together` scopes.
public enum TogetherFootprintsFilter {
    public typealias CityKeyResolver = (_ countryCode: String?, _ cityName: String?) -> String?

    /// A photo's place as it came in. All photos of one place share it, so its
    /// keys are worked out once per place, not once per photo.
    private struct RawPlace: Hashable {
        let countryCode: String?
        let cityName: String?
        let cityClusterID: String?
        let isUnnamedPlace: Bool
    }

    private struct PlaceKeys {
        let country: String?
        let namedCity: String?
        let clusterID: String?
        let pendingClusterKey: String?
        /// Number of the city (or unnamed cluster) for same-day matching; nil without one.
        let cityBucket: Int?
        var hasAnyKey: Bool { country != nil || namedCity != nil || clusterID != nil }
    }

    private struct PlaceTable {
        private(set) var keys: [PlaceKeys] = []
        private var indexByPlace: [RawPlace: Int] = [:]
        private var bucketNumbers: [String: Int] = [:]
        /// Photos come place by place, so the last one usually answers.
        private var last: (place: RawPlace, index: Int)?

        mutating func index(of place: RawPlace, cityKey: CityKeyResolver) -> Int {
            if let last, last.place == place { return last.index }
            let index = indexByPlace[place] ?? add(place, cityKey: cityKey)
            last = (place, index)
            return index
        }

        private mutating func add(_ place: RawPlace, cityKey: CityKeyResolver) -> Int {
            let country = normalizedCountryCode(place.countryCode)
            let namedCity = place.isUnnamedPlace ? nil : cityKey(country, place.cityName)
            let clusterID = place.cityClusterID?.trimmedNonEmpty
            let clusterKey: String? = clusterID.map { "cluster:\($0)" }
            var bucket: Int?
            if let name = namedCity ?? clusterKey {
                bucket = bucketNumbers[name] ?? bucketNumbers.count
                bucketNumbers[name] = bucket
            }
            keys.append(PlaceKeys(
                country: country, namedCity: namedCity, clusterID: clusterID,
                pendingClusterKey: place.isUnnamedPlace ? nil : clusterKey, cityBucket: bucket
            ))
            indexByPlace[place] = keys.count - 1
            return keys.count - 1
        }
    }

    private struct CityDayKey: Hashable {
        let cityBucket: Int
        let dayOrdinal: Int
    }

    private struct Entry {
        let photo: TogetherFootprintsPhoto
        let placeIndex: Int
        let cityDay: CityDayKey?
    }

    private struct PlaceAccumulator {
        var photoCount = 0
        var placeIndices: Set<Int> = []

        func finish(_ places: [PlaceKeys], useNamedCities: Bool) -> FootprintsCountSummary {
            let counted = placeIndices.map { places[$0] }
            return FootprintsCountSummary(
                photoCount: photoCount,
                countryCodes: Set(counted.compactMap(\.country)),
                cityKeys: Set(counted.compactMap { useNamedCities ? $0.namedCity : ($0.namedCity == nil ? $0.pendingClusterKey : nil) })
            )
        }
    }

    /// Normalizes an ISO country code to trimmed uppercase, ignoring blank or `"unknown"`.
    public static func normalizedCountryCode(_ raw: String?) -> String? {
        guard let upper = raw?.trimmedNonEmpty?.uppercased(), upper != "UNKNOWN" else { return nil }
        return upper
    }

    /// Canonical city key matching `FootprintsCitySummary` (`"<COUNTRY>|<foldedCity>"`,
    /// with lowercase `"unknown"` when `countryCode` is absent).
    public static func canonicalCityKey(countryCode: String?, cityName: String?) -> String? {
        guard let trimmed = cityName?.trimmedNonEmpty else { return nil }
        let folded = SearchFolding.fold(trimmed)
        let country = normalizedCountryCode(countryCode) ?? "unknown"
        return "\(country)|\(folded.isEmpty ? trimmed : folded)"
    }

    /// `cityKey` is asked once per place, so it must always answer the same for the same place.
    public static func evaluate(
        photos: [TogetherFootprintsPhoto],
        sharedTripIDs: Set<String> = [],
        policy: TogetherFootprintsPolicy = .default,
        cityKey: CityKeyResolver = canonicalCityKey
    ) -> TogetherFootprintsResult {
        var seenIDs: Set<String> = []
        seenIDs.reserveCapacity(photos.count)
        var cityDayPresence: [CityDayKey: (faces: Set<TogetherParticipant>, owners: Set<TogetherParticipant>)] = [:]
        var entries: [Entry] = []
        entries.reserveCapacity(photos.count)
        var places = PlaceTable()

        for photo in photos {
            guard seenIDs.insert(photo.id).inserted, !photo.isInTransit else { continue }
            let placeIndex = places.index(of: RawPlace(
                countryCode: photo.countryCode, cityName: photo.cityName,
                cityClusterID: photo.cityClusterID, isUnnamedPlace: photo.isUnnamedPlace
            ), cityKey: cityKey)
            let keys = places.keys[placeIndex]
            guard keys.hasAnyKey else { continue }

            let cityDay = keys.cityBucket.flatMap { bucket in
                photo.dayOrdinal.map { CityDayKey(cityBucket: bucket, dayOrdinal: $0) }
            }
            entries.append(Entry(photo: photo, placeIndex: placeIndex, cityDay: cityDay))

            if policy.needsCityDayBuckets, let cityDay {
                var presence = cityDayPresence[cityDay] ?? ([], [])
                presence.faces.formUnion(photo.faces)
                if let owner = photo.owner { presence.owners.insert(owner) }
                cityDayPresence[cityDay] = presence
            }
        }

        let qualifyingBuckets: [CityDayKey: TogetherMatchReasons] = policy.needsCityDayBuckets
            ? cityDayPresence.compactMapValues { presence in
                var reasons: TogetherMatchReasons = []
                if policy.faceMatchMode == .sameCitySameDay, hasBoth(presence.faces) {
                    reasons.insert(.sameCitySameDayFaces)
                }
                if policy.matchBothOwnersInSameCityDay, hasBoth(presence.owners) {
                    reasons.insert(.sameCitySameDayOwners)
                }
                if policy.allowCrossChannelSameCityDay, reasons.isEmpty,
                   hasBoth(presence.faces.union(presence.owners)) {
                    reasons.insert(.sameCitySameDayCrossChannel)
                }
                return reasons.isEmpty ? nil : reasons
            }
            : [:]

        var allAcc = PlaceAccumulator()
        var togetherAcc = PlaceAccumulator()
        var togetherPhotoIDs: Set<String> = []
        var reasonsByID: [String: TogetherMatchReasons] = [:]

        for entry in entries {
            let photo = entry.photo
            allAcc.photoCount += 1
            allAcc.placeIndices.insert(entry.placeIndex)

            var reasons: TogetherMatchReasons = []
            if policy.includeSharedChapters,
               photo.isInSharedChapter || (!sharedTripIDs.isEmpty && (photo.tripID?.trimmedNonEmpty.map { sharedTripIDs.contains($0) } ?? false)) {
                reasons.insert(.sharedChapter)
            }
            if policy.faceMatchMode != .disabled, hasBoth(photo.faces) {
                reasons.insert(.sameCitySameDayFaces)
            }
            if let cityDay = entry.cityDay, let bucketReasons = qualifyingBuckets[cityDay] {
                reasons.formUnion(bucketReasons)
            }

            if !reasons.isEmpty {
                togetherPhotoIDs.insert(photo.id)
                reasonsByID[photo.id] = reasons
                togetherAcc.photoCount += 1
                togetherAcc.placeIndices.insert(entry.placeIndex)
            }
        }

        let useNamedCities = allAcc.placeIndices.contains { places.keys[$0].namedCity != nil }
        return TogetherFootprintsResult(
            all: allAcc.finish(places.keys, useNamedCities: useNamedCities),
            together: togetherAcc.finish(places.keys, useNamedCities: useNamedCities),
            togetherPhotoIDs: togetherPhotoIDs,
            togetherCityClusterIDs: Set(togetherAcc.placeIndices.compactMap { places.keys[$0].clusterID }),
            matchReasonsByPhotoID: reasonsByID
        )
    }

    private static func hasBoth(_ participants: Set<TogetherParticipant>) -> Bool {
        participants.contains(.me) && participants.contains(.partner)
    }
}

private extension String {
    var trimmedNonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
