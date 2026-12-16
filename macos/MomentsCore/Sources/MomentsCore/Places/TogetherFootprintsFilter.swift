import Foundation

/// Which footprints the map displays: all geotagged places, or only places
/// both people visited together.
public enum FootprintsScope: String, CaseIterable, Equatable, Hashable, Codable, Sendable {
    case all
    case together
}

/// Which of the two people in the couple a photo signal belongs to.
public enum TogetherParticipant: String, CaseIterable, Equatable, Hashable, Codable, Sendable {
    case me
    case partner

    /// Resolves recognized face person IDs against `"me"` and `"partner"`
    /// relation IDs (`PersonRelations.personID(for:)`).
    public static func faces(
        in personIDs: Set<String>,
        mePersonID: String?,
        partnerPersonID: String?
    ) -> Set<TogetherParticipant> {
        var matched: Set<TogetherParticipant> = []
        if let mePersonID, !mePersonID.isEmpty, personIDs.contains(mePersonID) {
            matched.insert(.me)
        }
        if let partnerPersonID,
           !partnerPersonID.isEmpty,
           partnerPersonID != mePersonID,
           personIDs.contains(partnerPersonID) {
            matched.insert(.partner)
        }
        return matched
    }
}

/// Why a photo qualified for the "Been there together" footprints scope.
public struct TogetherMatchReasons: OptionSet, Equatable, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Belongs to a shared chapter ("结伴的篇章").
    public static let sharedChapter = TogetherMatchReasons(rawValue: 1 << 0)
    /// Both people appeared in faces in the same city on the same local day
    /// (or together in the same photo frame).
    public static let sameCitySameDayFaces = TogetherMatchReasons(rawValue: 1 << 1)
    /// Both people contributed/owned photos in the same city on the same local day.
    public static let sameCitySameDayOwners = TogetherMatchReasons(rawValue: 1 << 2)
    /// Cross-channel owner + face presence (only when `allowCrossChannelPresence` is enabled).
    public static let sameCitySameDayCrossChannel = TogetherMatchReasons(rawValue: 1 << 3)
}

/// Centralized rules and display conditions for "Been there together" footprints
/// and the compact 42 pt footprints bar (Batch 5 P-Map / Section 5 #4).
/// Keeping all toggles and thresholds here lets a small PR flip any choice in one place.
public struct TogetherFootprintsPolicy: Equatable, Hashable, Sendable {
    public static let `default` = TogetherFootprintsPolicy()

    // Matching rules (P-Map Q2 recommended Option A: shared chapters ∪ same-city same-day).
    public var includeSharedChapters: Bool
    public var includeSameCitySameDay: Bool
    public var matchBothFacesInSameCityDay: Bool
    public var matchBothOwnersInSameCityDay: Bool
    /// Off by default so saving a partner's solo selfie locally does not mark that city as together.
    public var allowCrossChannelPresence: Bool
    /// Strict fallback (P-Map Q2 Option B): face matching requires both faces in the same photo.
    public var requireSamePhotoCoAppearance: Bool

    // Compact 42 pt bar & scope toggle visibility (Section 5 item 4).
    public var showsTogetherCountInCompactBar: Bool
    public var minimumTogetherCountriesForCompactBar: Int
    /// Section 5 #4 recommended: omit wishlist count from the narrow 375 pt compact bar;
    /// wishlist stays inside the full-screen map.
    public var showsWishlistCountInCompactBar: Bool
    public var showsTogetherToggleWithoutPartner: Bool

    public init(
        includeSharedChapters: Bool = true,
        includeSameCitySameDay: Bool = true,
        matchBothFacesInSameCityDay: Bool = true,
        matchBothOwnersInSameCityDay: Bool = true,
        allowCrossChannelPresence: Bool = false,
        requireSamePhotoCoAppearance: Bool = false,
        showsTogetherCountInCompactBar: Bool = true,
        minimumTogetherCountriesForCompactBar: Int = 1,
        showsWishlistCountInCompactBar: Bool = false,
        showsTogetherToggleWithoutPartner: Bool = false
    ) {
        self.includeSharedChapters = includeSharedChapters
        self.includeSameCitySameDay = includeSameCitySameDay
        self.matchBothFacesInSameCityDay = matchBothFacesInSameCityDay
        self.matchBothOwnersInSameCityDay = matchBothOwnersInSameCityDay
        self.allowCrossChannelPresence = allowCrossChannelPresence
        self.requireSamePhotoCoAppearance = requireSamePhotoCoAppearance
        self.showsTogetherCountInCompactBar = showsTogetherCountInCompactBar
        self.minimumTogetherCountriesForCompactBar = max(1, minimumTogetherCountriesForCompactBar)
        self.showsWishlistCountInCompactBar = showsWishlistCountInCompactBar
        self.showsTogetherToggleWithoutPartner = showsTogetherToggleWithoutPartner
    }
}

/// Plain-value input describing one photo for "Been there together" evaluation.
public struct TogetherFootprintsPhoto: Equatable, Hashable, Sendable {
    public let id: String
    public let tripID: String?
    public let isInSharedChapter: Bool
    public let countryCode: String?
    public let cityName: String?
    /// City-level `PlaceCluster.id` fallback when `cityName` is not yet geocoded.
    public let cityClusterID: String?
    /// Local calendar day ordinal (`PhotoStop.dayOrdinal(from:)`), nil when undated.
    public let dayOrdinal: Int?
    public let owner: TogetherParticipant?
    public let faces: Set<TogetherParticipant>
    /// Excluded from visited country/city counts and same-city same-day matching.
    public let isInTransit: Bool
    /// Geocoding confirmed no city name (offline-only / nothing found): counts country, not city.
    public let isUnnamedPlace: Bool

    public init(
        id: String, tripID: String? = nil, isInSharedChapter: Bool = false,
        countryCode: String? = nil, cityName: String? = nil, cityClusterID: String? = nil,
        dayOrdinal: Int? = nil, owner: TogetherParticipant? = nil,
        faces: Set<TogetherParticipant> = [], isInTransit: Bool = false,
        isUnnamedPlace: Bool = false
    ) {
        self.id = id; self.tripID = tripID; self.isInSharedChapter = isInSharedChapter
        self.countryCode = countryCode; self.cityName = cityName; self.cityClusterID = cityClusterID
        self.dayOrdinal = dayOrdinal; self.owner = owner; self.faces = faces
        self.isInTransit = isInTransit; self.isUnnamedPlace = isUnnamedPlace
    }

    /// Accepts a `yyyy-MM-dd` local day key or capture `Date` + time zone offset (matching `PhotoStop`).
    public init(
        id: String, tripID: String? = nil, isInSharedChapter: Bool = false,
        countryCode: String? = nil, cityName: String? = nil, cityClusterID: String? = nil,
        dayKey: String?, date: Date? = nil, timeZoneOffsetMinutes: Int? = nil,
        owner: TogetherParticipant? = nil, faces: Set<TogetherParticipant> = [],
        isInTransit: Bool = false, isUnnamedPlace: Bool = false
    ) {
        let resolvedDay: Int?
        if let parsed = PhotoStop.dayOrdinal(from: dayKey) {
            resolvedDay = parsed
        } else if let date, date != .distantPast {
            let shifted = date.timeIntervalSince1970 + Double((timeZoneOffsetMinutes ?? 0) * 60)
            resolvedDay = Int((shifted / 86_400).rounded(.down))
        } else {
            resolvedDay = nil
        }
        self.init(
            id: id, tripID: tripID, isInSharedChapter: isInSharedChapter,
            countryCode: countryCode, cityName: cityName, cityClusterID: cityClusterID,
            dayOrdinal: resolvedDay, owner: owner, faces: faces,
            isInTransit: isInTransit, isUnnamedPlace: isUnnamedPlace
        )
    }
}

/// Country and city count summary for one footprints scope (`all` or `together`).
public struct FootprintsCountSummary: Equatable, Hashable, Sendable {
    public let countryCount: Int
    public let cityCount: Int
    public let photoCount: Int
    public let countryCodes: Set<String>
    public let cityKeys: Set<String>

    public static let empty = FootprintsCountSummary(
        countryCount: 0, cityCount: 0, photoCount: 0, countryCodes: [], cityKeys: []
    )
    public var isEmpty: Bool { photoCount == 0 && countryCount == 0 && cityCount == 0 }
    public var hasAnyPlace: Bool { countryCount > 0 || cityCount > 0 }

    public init(
        countryCount: Int, cityCount: Int, photoCount: Int,
        countryCodes: Set<String>, cityKeys: Set<String>
    ) {
        self.countryCount = max(0, countryCount)
        self.cityCount = max(0, cityCount)
        self.photoCount = max(0, photoCount)
        self.countryCodes = countryCodes
        self.cityKeys = cityKeys
    }
}

/// Display decisions for the compact iPhone 42 pt footprints bar.
public struct FootprintsCompactBarState: Equatable, Hashable, Sendable {
    public let isVisible: Bool
    public let allCountries: Int
    public let allCities: Int
    public let togetherCountries: Int?
    public let wishlistCount: Int?

    public init(
        isVisible: Bool, allCountries: Int, allCities: Int,
        togetherCountries: Int?, wishlistCount: Int?
    ) {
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
        let shownWishlist: Int? = (policy.showsWishlistCountInCompactBar && clampedWishlist > 0) ? clampedWishlist : nil
        let shownTogether: Int? = (policy.showsTogetherCountInCompactBar
            && together.countryCount >= policy.minimumTogetherCountriesForCompactBar) ? together.countryCount : nil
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
    private struct CityDayKey: Hashable {
        let cityBucket: String
        let dayOrdinal: Int
    }

    private struct CityDayPresence {
        var faces: Set<TogetherParticipant> = []
        var owners: Set<TogetherParticipant> = []
    }

    private struct PlaceAccumulator {
        var photoCount = 0
        var countryCodes: Set<String> = []
        var namedCityKeys: Set<String> = []
        var pendingClusterKeys: Set<String> = []

        mutating func add(countryCode: String?, namedCityKey: String?, pendingClusterKey: String?) {
            photoCount += 1
            if let countryCode { countryCodes.insert(countryCode) }
            if let namedCityKey { namedCityKeys.insert(namedCityKey) }
            else if let pendingClusterKey { pendingClusterKeys.insert(pendingClusterKey) }
        }

        func finish(useNamedCities: Bool) -> FootprintsCountSummary {
            let cities = useNamedCities ? namedCityKeys : pendingClusterKeys
            return FootprintsCountSummary(
                countryCount: countryCodes.count,
                cityCount: cities.count,
                photoCount: photoCount,
                countryCodes: countryCodes,
                cityKeys: cities
            )
        }
    }

    /// Normalizes an ISO country code to trimmed uppercase; ignores blank or `"unknown"`.
    public static func normalizedCountryCode(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let upper = trimmed.uppercased()
        return upper == "UNKNOWN" ? nil : upper
    }

    /// Canonical city key matching `FootprintsCitySummary` (`"<COUNTRY>|<foldedCity>"`,
    /// with lowercase `"unknown"` when `countryCode` is absent).
    public static func canonicalCityKey(countryCode: String?, cityName: String?) -> String? {
        guard let trimmed = cityName?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let folded = SearchFolding.fold(trimmed)
        let country = normalizedCountryCode(countryCode) ?? "unknown"
        return "\(country)|\(folded.isEmpty ? trimmed : folded)"
    }

    public static func evaluate(
        photos: [TogetherFootprintsPhoto],
        sharedTripIDs: Set<String> = [],
        policy: TogetherFootprintsPolicy = .default
    ) -> TogetherFootprintsResult {
        guard !photos.isEmpty else {
            return TogetherFootprintsResult(
                all: .empty, together: .empty,
                togetherPhotoIDs: [], togetherCityClusterIDs: [], matchReasonsByPhotoID: [:]
            )
        }

        // Deduplicate by `photo.id` (first-wins) and ignore in-transit or unlocated photos
        // so counts, `togetherPhotoIDs`, and `InTransitPhotos` classification stay consistent.
        var seenIDs: Set<String> = []
        seenIDs.reserveCapacity(photos.count)
        var cityDayPresence: [CityDayKey: CityDayPresence] = [:]
        var entries: [(
            photo: TogetherFootprintsPhoto,
            country: String?,
            namedCity: String?,
            clusterID: String?,
            cityDay: CityDayKey?
        )] = []
        entries.reserveCapacity(photos.count)

        for photo in photos {
            guard seenIDs.insert(photo.id).inserted else { continue }
            guard !photo.isInTransit else { continue }

            let country = normalizedCountryCode(photo.countryCode)
            let namedCity = photo.isUnnamedPlace ? nil : canonicalCityKey(countryCode: country, cityName: photo.cityName)
            let clusterID = trimmedNonEmpty(photo.cityClusterID)
            guard country != nil || namedCity != nil || clusterID != nil else { continue }

            let cityBucket = namedCity ?? clusterID.map { "cluster:\($0)" }
            let cityDay: CityDayKey? = (cityBucket != nil && photo.dayOrdinal != nil)
                ? CityDayKey(cityBucket: cityBucket!, dayOrdinal: photo.dayOrdinal!)
                : nil
            entries.append((photo, country, namedCity, clusterID, cityDay))

            if policy.includeSameCitySameDay, let cityDay {
                var presence = cityDayPresence[cityDay] ?? CityDayPresence()
                presence.faces.formUnion(photo.faces)
                if let owner = photo.owner { presence.owners.insert(owner) }
                cityDayPresence[cityDay] = presence
            }
        }

        var qualifyingBuckets: [CityDayKey: TogetherMatchReasons] = [:]
        if policy.includeSameCitySameDay {
            for (key, presence) in cityDayPresence {
                var reasons: TogetherMatchReasons = []
                if !policy.requireSamePhotoCoAppearance,
                   policy.matchBothFacesInSameCityDay,
                   presence.faces.contains(.me), presence.faces.contains(.partner) {
                    reasons.insert(.sameCitySameDayFaces)
                }
                if policy.matchBothOwnersInSameCityDay,
                   presence.owners.contains(.me), presence.owners.contains(.partner) {
                    reasons.insert(.sameCitySameDayOwners)
                }
                if policy.allowCrossChannelPresence, reasons.isEmpty {
                    let combined = presence.faces.union(presence.owners)
                    if combined.contains(.me), combined.contains(.partner) {
                        reasons.insert(.sameCitySameDayCrossChannel)
                    }
                }
                if !reasons.isEmpty { qualifyingBuckets[key] = reasons }
            }
        }

        var allAcc = PlaceAccumulator()
        var togetherAcc = PlaceAccumulator()
        var togetherPhotoIDs: Set<String> = []
        var togetherClusterIDs: Set<String> = []
        var reasonsByID: [String: TogetherMatchReasons] = [:]

        for entry in entries {
            let photo = entry.photo
            let pendingClusterKey: String? = (!photo.isUnnamedPlace && entry.clusterID != nil)
                ? "cluster:\(entry.clusterID!)" : nil

            allAcc.add(countryCode: entry.country, namedCityKey: entry.namedCity, pendingClusterKey: pendingClusterKey)

            var reasons: TogetherMatchReasons = []
            if policy.includeSharedChapters {
                let inShared = photo.isInSharedChapter
                    || (trimmedNonEmpty(photo.tripID).map { sharedTripIDs.contains($0) } ?? false)
                if inShared {
                    reasons.insert(.sharedChapter)
                }
            }
            if (policy.requireSamePhotoCoAppearance
                || (policy.includeSameCitySameDay && policy.matchBothFacesInSameCityDay)),
               photo.faces.contains(.me), photo.faces.contains(.partner) {
                reasons.insert(.sameCitySameDayFaces)
            }
            if let cityDay = entry.cityDay, let bucketReasons = qualifyingBuckets[cityDay] {
                reasons.formUnion(bucketReasons)
            }

            if !reasons.isEmpty {
                togetherPhotoIDs.insert(photo.id)
                reasonsByID[photo.id] = reasons
                togetherAcc.add(countryCode: entry.country, namedCityKey: entry.namedCity, pendingClusterKey: pendingClusterKey)
                if let clusterID = entry.clusterID { togetherClusterIDs.insert(clusterID) }
            }
        }

        // Keep city-counting mode aligned across both scopes so `together.cityCount <= all.cityCount`.
        let useNamedCities = !allAcc.namedCityKeys.isEmpty
        return TogetherFootprintsResult(
            all: allAcc.finish(useNamedCities: useNamedCities),
            together: togetherAcc.finish(useNamedCities: useNamedCities),
            togetherPhotoIDs: togetherPhotoIDs,
            togetherCityClusterIDs: togetherClusterIDs,
            matchReasonsByPhotoID: reasonsByID
        )
    }

    private static func trimmedNonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
