import CoreLocation
import Foundation
import MomentsCore

struct FootprintsGeocodeResult: Codable, Equatable, Hashable, Sendable {
    let countryCode: String?
    let countryName: String?
    /// The big-city level name; nil in entries cached before it existed, which
    /// the resolver looks up again once.
    let cityName: String?

    init(countryCode: String?, countryName: String?, cityName: String? = nil) {
        self.countryCode = countryCode
        self.countryName = countryName
        self.cityName = cityName
    }

    var displayName: String {
        countryName ?? String(localized: "Unknown location")
    }

    var flagEmoji: String {
        guard let countryCode else { return "🌐" }
        return FootprintsCountrySummary.flagEmoji(for: countryCode)
    }
}

/// How the visited lists write the places Apple's lookup could not name:
/// their country and the nearest town the map built into the app knows
/// ("Japan · Near Kyoto"), else by where they are ("Unknown place · 30.12° N,
/// 122.45° E"), never as open sea. The words are the review's (item 14).
enum FootprintsPlaceText {
    /// The language the app shows itself in, for names from the built-in map.
    static var language: String {
        Bundle.main.preferredLocalizations.first ?? "en"
    }

    /// "Japan · Near Kyoto"; a town that is its own country, such as
    /// Singapore, is "Near Singapore".
    static func near(_ town: OfflineTowns.Town, countryCode: String, language: String = FootprintsPlaceText.language) -> String {
        let name: String = town.name(forLanguage: language)
        let country: String = countryName(for: countryCode, language: language)
        guard country != name else { return String(localized: "Near \(name)") }
        return String(localized: "\(country) · Near \(name)")
    }

    /// The country's name as the system writes it, in the app's language.
    static func countryName(for code: String, language: String = FootprintsPlaceText.language) -> String {
        Locale(identifier: language).localizedString(forRegionCode: code) ?? code
    }

    /// "On the way · maybe on a plane (Shanghai → Tokyo)", the ends by
    /// whatever name their places have so far.
    static func onTheWay(from: String?, to: String?) -> String {
        guard let from, let to else { return String(localized: "On the way · maybe on a plane") }
        return String(localized: "On the way · maybe on a plane (\(from) → \(to))")
    }

    /// A place's shortest name for the ends of a journey: its city, else
    /// the built-in map's town, else its country.
    static func shortName(
        ofCluster id: String?,
        geocoding: [String: FootprintsGeocodeResult],
        offline: [String: OfflinePlace],
        language: String = FootprintsPlaceText.language
    ) -> String? {
        guard let id else { return nil }
        if let result = geocoding[id] {
            return result.cityName ?? result.countryName
        }
        guard let place = offline[id] else { return nil }
        return place.town?.name(forLanguage: language) ?? place.countryCode.map { (code: String) in countryName(for: code, language: language) }
    }

    static func unknownPlace(at point: GeoPoint) -> String {
        let latitude: String = abs(point.latitude).formatted(.number.precision(.fractionLength(2)))
        let longitude: String = abs(point.longitude).formatted(.number.precision(.fractionLength(2)))
        switch (point.latitude < 0, point.longitude < 0) {
        case (false, false): return String(localized: "Unknown place · \(latitude)° N, \(longitude)° E")
        case (false, true): return String(localized: "Unknown place · \(latitude)° N, \(longitude)° W")
        case (true, false): return String(localized: "Unknown place · \(latitude)° S, \(longitude)° E")
        case (true, true): return String(localized: "Unknown place · \(latitude)° S, \(longitude)° W")
        }
    }
}

struct FootprintsStatistics: Equatable {
    let countryCount: Int
    let cityCount: Int
    let kilometres: Double

    var formattedKilometres: String {
        kilometres.formatted(.number.precision(.fractionLength(kilometres < 100 ? 1 : 0)))
    }
}

struct FootprintsCameraTarget: Equatable {
    let center: GeoPoint
    let distanceMetres: Double

    static let globeDistanceMetres = 20_000_000.0

    /// MapKit's camera keeps a fixed vertical field of view; a narrow map
    /// therefore sees less of the globe sideways than vertically.
    static let verticalFieldOfViewDegrees = 30.0
    /// Fraction of the shorter visible axis the globe may fill.
    static let globeFillFraction = 0.86
    private static let earthRadiusMetres = 6_371_000.0

    var coordinate: CLLocationCoordinate2D { center.coordinate }

    /// True for the whole-globe overview, which is refitted when the map resizes.
    var isGlobeOverview: Bool { distanceMetres == Self.globeDistanceMetres }

    /// Camera distance at which the whole globe fits inside a map of `size`.
    /// Never closer than `globeDistanceMetres`, so a large window keeps the
    /// usual overview.
    static func globeDistance(fitting size: CGSize) -> Double {
        guard size.width > 0, size.height > 0 else { return globeDistanceMetres }
        let halfVertical = verticalFieldOfViewDegrees / 2 * .pi / 180
        let halfTangent = tan(halfVertical) * min(1, Double(size.width / size.height))
        // The globe's silhouette subtends asin(R / D) from a camera D metres
        // from the Earth's centre; MapKit measures distance from the surface.
        let angularRadius = atan(halfTangent * globeFillFraction)
        let fromCentre = earthRadiusMetres / sin(angularRadius)
        return max(globeDistanceMetres, fromCentre - earthRadiusMetres)
    }
}

struct FootprintsCountrySummary: Identifiable, Equatable {
    let id: String
    let name: String
    let flag: String
    let photoCount: Int
    let clusterIDs: [String]
    let centers: [GeoPoint]

    var firstCenter: GeoPoint? { centers.first }

    /// `offline` names the country of a place Apple's lookup could not
    /// name, from the map built into the app (`FootprintsGeocodeBatch`).
    static func build(
        clusters: [PlaceCluster],
        geocoding: [String: FootprintsGeocodeResult],
        offline: [String: OfflinePlace] = [:]
    ) -> [FootprintsCountrySummary] {
        struct Accumulator {
            var name: String
            var flag: String
            /// The name is the one Apple's lookup gave, not the system's
            /// name for the code; Apple's wins when a country has both.
            var isApples: Bool
            var photoCount = 0
            var clusterIDs: [String] = []
            var centers: [GeoPoint] = []
        }

        var grouped: [String: Accumulator] = [:]
        for cluster in clusters {
            // Not looked up yet, or no country found anywhere: no country to
            // put it under.
            let (id, name, flag, isApples): (String, String, String, Bool)
            if let result = geocoding[cluster.id], let code = result.countryCode {
                let trimmedName = result.countryName?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedName = (trimmedName?.isEmpty == false) ? trimmedName! : FootprintsPlaceText.countryName(for: code)
                (id, name, flag, isApples) = (code.uppercased(), resolvedName, result.flagEmoji, true)
            } else if let code = offline[cluster.id]?.countryCode {
                (id, name, flag, isApples) = (code.uppercased(), FootprintsPlaceText.countryName(for: code), flagEmoji(for: code), false)
            } else {
                (id, name, flag, isApples) = ("unknown", String(localized: "Unknown location"), "🌐", false)
            }
            var accumulator = grouped[id] ?? Accumulator(
                name: name,
                flag: flag,
                isApples: isApples
            )
            if isApples, !accumulator.isApples {
                accumulator.name = name
                accumulator.flag = flag
                accumulator.isApples = true
            }
            accumulator.photoCount += cluster.stopIDs.count
            accumulator.clusterIDs.append(cluster.id)
            if let center = cluster.center {
                accumulator.centers.append(center)
            }
            grouped[id] = accumulator
        }

        return grouped.map { id, accumulator in
            FootprintsCountrySummary(
                id: id,
                name: accumulator.name,
                flag: accumulator.flag,
                photoCount: accumulator.photoCount,
                clusterIDs: accumulator.clusterIDs.sorted(),
                centers: accumulator.centers
            )
        }
        .sorted {
            if $0.id == "unknown" { return false }
            if $1.id == "unknown" { return true }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    static func flagEmoji(for countryCode: String) -> String {
        let scalars = countryCode.uppercased().unicodeScalars
        guard scalars.count == 2,
              scalars.allSatisfy({ $0.value >= 65 && $0.value <= 90 }) else {
            return "🌐"
        }
        return scalars
            .map { String(UnicodeScalar(127397 + $0.value)!) }
            .joined()
    }
}

struct FootprintsCitySummary: Identifiable, Equatable {
    let id: String
    let name: String
    let flag: String
    let photoCount: Int
    let clusterIDs: [String]
    let centers: [GeoPoint]

    var firstCenter: GeoPoint? { centers.first }

    /// One entry per big city: user place renames (`placeOverrides`) take
    /// priority over reverse-geocoded city names, and Chongqing's districts
    /// (万州区, 开州区, …) count as one city, not many. Clusters without a
    /// city name (old cache, a place no lookup named) are left out; the caller
    /// falls back to the cluster count while no cluster has a name at all.
    static func build(
        clusters: [PlaceCluster],
        geocoding: [String: FootprintsGeocodeResult],
        placeOverrides: [String: String] = [:]
    ) -> [FootprintsCitySummary] {
        struct Accumulator {
            var name: String
            var flag: String
            var photoCount = 0
            var clusterIDs: [String] = []
            var centers: [GeoPoint] = []
        }

        var grouped: [String: Accumulator] = [:]
        for cluster in clusters {
            let result = geocoding[cluster.id]
            let overrideName = placeOverrides[cluster.id]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedOverride = overrideName?.isEmpty == false ? overrideName : nil
            guard let cityName = resolvedOverride ?? result?.cityName else {
                continue
            }
            let countryCode: String = result?.countryCode?.uppercased() ?? "unknown"
            let normalizedCity: String = SearchFolding.fold(cityName)
            let id: String = "\(countryCode)|\(normalizedCity.isEmpty ? cityName : normalizedCity)"
            var accumulator: Accumulator = grouped[id] ?? Accumulator(
                name: cityName,
                flag: result?.flagEmoji ?? "🌐"
            )
            accumulator.photoCount += cluster.stopIDs.count
            accumulator.clusterIDs.append(cluster.id)
            if let center = cluster.center {
                accumulator.centers.append(center)
            }
            grouped[id] = accumulator
        }

        return grouped.map { id, accumulator in
            FootprintsCitySummary(
                id: id,
                name: accumulator.name,
                flag: accumulator.flag,
                photoCount: accumulator.photoCount,
                clusterIDs: accumulator.clusterIDs.sorted(),
                centers: accumulator.centers
            )
        }
        .sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// Resolves user-renamed place names (`MediaItem.placeOverrideName` and
    /// `Place.correctedName`) for city-level clusters using the full city
    /// cluster radius (`25 km`, not `1.5 km`), so renaming a place updates
    /// Footprints city summaries immediately.
    static func userOverrides(
        for clusters: [PlaceCluster],
        items: [MediaItem],
        places: [Place],
        radiusMeters: Double = 25_000
    ) -> [String: String] {
        var itemsByID: [String: MediaItem] = [:]
        itemsByID.reserveCapacity(items.count)
        for item in items { itemsByID[item.id] = item }

        let correctedPlaces: [(point: GeoPoint, name: String)] = places.compactMap { place in
            guard let name = place.correctedName,
                  let lat = place.latitude,
                  let lon = place.longitude else { return nil }
            return (GeoPoint(latitude: lat, longitude: lon), name)
        }

        var result: [String: String] = [:]
        for cluster in clusters {
            var overrideCounts: [String: (display: String, count: Int)] = [:]
            for stopID in cluster.stopIDs {
                guard let item = itemsByID[stopID] else { continue }
                let trimmedOverride = item.placeOverrideName?.trimmingCharacters(in: .whitespacesAndNewlines)
                let candidate: String?
                if let trimmedOverride, !trimmedOverride.isEmpty {
                    candidate = trimmedOverride
                } else {
                    candidate = Self.correctedAncestorName(of: item.place)
                }
                if let candidate {
                    let key = SearchFolding.fold(candidate)
                    let existing = overrideCounts[key]
                    overrideCounts[key] = (existing?.display ?? candidate, (existing?.count ?? 0) + 1)
                }
            }
            if let winner = overrideCounts.values.max(by: { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count < rhs.count }
                return lhs.display > rhs.display
            }) {
                result[cluster.id] = winner.display
                continue
            }
            // Fall back to nearest user-corrected Place within city cluster radius.
            if let center = cluster.center, !correctedPlaces.isEmpty {
                var bestName: String?
                var bestDistance = radiusMeters
                for entry in correctedPlaces {
                    let distance = center.distance(to: entry.point)
                    if distance <= bestDistance {
                        bestDistance = distance
                        bestName = entry.name
                    }
                }
                if let bestName {
                    result[cluster.id] = bestName
                }
            }
        }
        return result
    }

    private static func correctedAncestorName(of place: Place?) -> String? {
        var current = place
        var depth = 0
        while let candidate = current, depth < 4 {
            if let corrected = candidate.correctedName {
                return corrected
            }
            current = candidate.parent
            depth += 1
        }
        return nil
    }

    /// The places Apple's lookup could not name (nothing found at any of
    /// their photos, or not asked while offline), after the cities and not
    /// counted among them: one row per town the map built into the app
    /// finds nearby ("Japan · Near Kyoto"), then one row per remaining place,
    /// written by where it is. A place named in the meantime is left out.
    /// The row id of the places near one town: two towns of one name in
    /// one country stay two rows.
    static func nearTownID(code: String, town: OfflineTowns.Town) -> String {
        "near-\(code)|\(town.englishName)|\(town.point.latitude),\(town.point.longitude)"
    }

    static func unnamedPlaces(
        clusters: [PlaceCluster],
        nothingFound: Set<String>,
        offline: [String: OfflinePlace],
        geocoding: [String: FootprintsGeocodeResult]
    ) -> [FootprintsCitySummary] {
        var nearTowns: [String: FootprintsCitySummary] = [:]
        var unknown: [FootprintsCitySummary] = []
        for cluster in clusters {
            guard geocoding[cluster.id] == nil,
                  nothingFound.contains(cluster.id) || offline[cluster.id] != nil,
                  let center = cluster.center else { continue }
            let place: OfflinePlace? = offline[cluster.id]
            if let town = place?.town {
                let code: String = place?.countryCode ?? town.countryCode
                let id: String = nearTownID(code: code, town: town)
                let earlier: FootprintsCitySummary? = nearTowns[id]
                nearTowns[id] = FootprintsCitySummary(
                    id: id,
                    name: earlier?.name ?? FootprintsPlaceText.near(town, countryCode: code),
                    flag: FootprintsCountrySummary.flagEmoji(for: code),
                    photoCount: (earlier?.photoCount ?? 0) + cluster.stopIDs.count,
                    clusterIDs: ((earlier?.clusterIDs ?? []) + [cluster.id]).sorted(),
                    centers: (earlier?.centers ?? []) + [center]
                )
            } else {
                unknown.append(FootprintsCitySummary(
                    id: "unknown-\(cluster.id)",
                    name: FootprintsPlaceText.unknownPlace(at: center),
                    flag: place?.countryCode.map(FootprintsCountrySummary.flagEmoji(for:)) ?? "🌐",
                    photoCount: cluster.stopIDs.count,
                    clusterIDs: [cluster.id],
                    centers: [center]
                ))
            }
        }
        let towns: [FootprintsCitySummary] = nearTowns.values.sorted { (lhs: FootprintsCitySummary, rhs: FootprintsCitySummary) in
            lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return towns + unknown.sorted { (lhs: FootprintsCitySummary, rhs: FootprintsCitySummary) in lhs.id < rhs.id }
    }

    /// The photos taken on the way (`FootprintsJourney`), one row per
    /// journey in the order they happened, last in the list and not
    /// counted: "On the way · maybe on a plane (Shanghai → Tokyo)".
    static func journeys(
        _ journeys: [FootprintsJourney],
        geocoding: [String: FootprintsGeocodeResult],
        offline: [String: OfflinePlace]
    ) -> [FootprintsCitySummary] {
        journeys.map { (journey: FootprintsJourney) in
            FootprintsCitySummary(
                id: journey.cluster.id,
                name: FootprintsPlaceText.onTheWay(
                    from: FootprintsPlaceText.shortName(ofCluster: journey.fromClusterID, geocoding: geocoding, offline: offline),
                    to: FootprintsPlaceText.shortName(ofCluster: journey.toClusterID, geocoding: geocoding, offline: offline)
                ),
                flag: "✈️",
                photoCount: journey.cluster.stopIDs.count,
                clusterIDs: [journey.cluster.id],
                centers: journey.cluster.center.map { (center: GeoPoint) in [center] } ?? []
            )
        }
    }
}

/// Photos taken on the way between two far-apart places, most likely out of
/// a plane window (`InTransitPhotos`): left out of the visited countries
/// and cities, listed after them.
struct FootprintsJourney: Equatable {
    /// The photos, as one cluster "transit-<first photo>" centred on the
    /// first of them.
    let cluster: PlaceCluster
    /// The city clusters of the last photo before and the first after.
    let fromClusterID: String?
    let toClusterID: String?
}

struct FootprintsInput: Equatable, Sendable {
    let stops: [PhotoStop]

    var signature: String {
        stops.map { stop in
            let coordinate = stop.coordinate.map { "\($0.latitude),\($0.longitude)" } ?? "-"
            return "\(stop.id)|\(stop.date.timeIntervalSince1970)|\(coordinate)"
        }.joined(separator: ";")
    }
}

struct FootprintsSnapshot: Equatable {
    let cityClusters: [PlaceCluster]
    let overviewSegments: [RouteSegment]
    let cameraTarget: FootprintsCameraTarget
    /// Where to ask the geocoder about each city cluster: at its photos, the
    /// one nearest the centre first (`PlaceProbes`).
    var probes: [String: [GeoPoint]] = [:]
    /// The photos taken on the way, which no city cluster holds.
    var journeys: [FootprintsJourney] = []

    static let empty = FootprintsSnapshot(
        cityClusters: [],
        overviewSegments: [],
        cameraTarget: FootprintsCameraTarget(
            center: GeoPoint(latitude: 20, longitude: 0),
            distanceMetres: FootprintsCameraTarget.globeDistanceMetres
        )
    )

    var photoCount: Int {
        cityClusters.reduce(0) { $0 + $1.stopIDs.count }
    }
}

enum FootprintsCalculator {
    /// `manualCoordinates` are the hand-set locations, which win over the
    /// camera's, so a photo placed by hand counts toward its country and city.
    static func input(from items: [MediaItem], visibleItemIDs: Set<String>?, manualCoordinates: [String: GeoPoint] = [:]) -> FootprintsInput {
        let ordered: [MapPhotoFacts] = MapPhotoStops.ordered(items.map(MapPhotoFacts.init(item:)), visibleIDs: visibleItemIDs)
        return FootprintsInput(stops: MapPhotoStops.footprintStops(ordered, manualCoordinates: manualCoordinates))
    }

    static func snapshot(for input: FootprintsInput) -> FootprintsSnapshot {
        let clusterer = PlaceClusterer()
        // Photos on the way (out of a plane window) are no visit: the cities
        // are clustered from the rest.
        let onTheWay: [InTransitPhotos.Journey] = InTransitPhotos().journeys(in: input.stops)
        let travelling: Set<String> = Set(onTheWay.flatMap(\.stopIDs))
        let visits: [PhotoStop] = travelling.isEmpty ? input.stops : input.stops.filter { (stop: PhotoStop) in !travelling.contains(stop.id) }
        let clusters = clusterer.clusters(for: visits, level: .city)
        // Undated photos still count as visited cities but have no place in
        // the route order. The route keeps the photos on the way.
        let routes = RouteBuilder(stops: input.stops.filter { $0.date != .distantPast }, clusterer: clusterer)
            .overview(level: .city)
        return FootprintsSnapshot(
            cityClusters: clusters,
            overviewSegments: routes,
            cameraTarget: cameraTarget(for: clusters),
            probes: probes(for: clusters, stops: visits),
            journeys: journeys(onTheWay, stops: input.stops, clusters: clusters)
        )
    }

    static func journeys(_ onTheWay: [InTransitPhotos.Journey], stops: [PhotoStop], clusters: [PlaceCluster]) -> [FootprintsJourney] {
        guard !onTheWay.isEmpty else { return [] }
        var clusterOfStop: [String: String] = [:]
        for cluster in clusters {
            for stopID in cluster.stopIDs { clusterOfStop[stopID] = cluster.id }
        }
        var stopsByID: [String: PhotoStop] = [:]
        for stop in stops { stopsByID[stop.id] = stop }
        return onTheWay.compactMap { (journey: InTransitPhotos.Journey) -> FootprintsJourney? in
            guard let first = journey.stopIDs.first.flatMap({ (id: String) in stopsByID[id] }) else { return nil }
            return FootprintsJourney(
                cluster: PlaceCluster(id: "transit-\(first.id)", level: .city, stopIDs: journey.stopIDs, center: first.coordinate, firstDate: first.date),
                fromClusterID: clusterOfStop[journey.fromStopID],
                toClusterID: clusterOfStop[journey.toStopID]
            )
        }
    }

    /// The photos to ask the geocoder at, for each cluster.
    static func probes(for clusters: [PlaceCluster], stops: [PhotoStop]) -> [String: [GeoPoint]] {
        var coordinates: [String: GeoPoint] = [:]
        coordinates.reserveCapacity(stops.count)
        for stop in stops {
            if let coordinate = stop.coordinate { coordinates[stop.id] = coordinate }
        }
        var probes: [String: [GeoPoint]] = [:]
        for cluster in clusters {
            let photos: [GeoPoint] = cluster.stopIDs.compactMap { (id: String) in coordinates[id] }
            probes[cluster.id] = PlaceProbes.points(center: cluster.center, photos: photos)
        }
        return probes
    }

    static func cameraTarget(for clusters: [PlaceCluster]) -> FootprintsCameraTarget {
        let points = clusters.compactMap(\.center)
        let centre = GeoPoint.centre(of: points) ?? GeoPoint(latitude: 20, longitude: 0)
        // A very high latitude makes a globe camera look at the pole. Keep the
        // useful regional centre while ensuring the initial view is mid-latitude.
        let boundedLatitude = min(65, max(-65, centre.latitude))
        return FootprintsCameraTarget(
            center: GeoPoint(latitude: boundedLatitude, longitude: centre.longitude),
            distanceMetres: FootprintsCameraTarget.globeDistanceMetres
        )
    }

    /// Countries count the built-in map's answers (`offline`) too; cities
    /// only the names Apple's lookup gave.
    static func statistics(
        for snapshot: FootprintsSnapshot,
        geocoding: [String: FootprintsGeocodeResult],
        offline: [String: OfflinePlace] = [:],
        nothingFound: Set<String> = [],
        placeOverrides: [String: String] = [:]
    ) -> FootprintsStatistics {
        let countryCodes = Set(
            snapshot.cityClusters.compactMap { (cluster: PlaceCluster) in
                (geocoding[cluster.id]?.countryCode ?? offline[cluster.id]?.countryCode)?.uppercased()
            }
        )
        let cities = FootprintsCitySummary.build(
            clusters: snapshot.cityClusters,
            geocoding: geocoding,
            placeOverrides: placeOverrides
        )
        // Before any city name is known (empty cache, first lookup still
        // running, old cache entries with a country only) the places that
        // may still get one are the closest true answer. A place named only
        // by the built-in map, or by nothing, is no city.
        let waiting: Int = snapshot.cityClusters.filter { (cluster: PlaceCluster) in
            offline[cluster.id] == nil && !nothingFound.contains(cluster.id)
        }.count
        return FootprintsStatistics(
            countryCount: countryCodes.count,
            cityCount: cities.isEmpty ? waiting : cities.count,
            kilometres: snapshot.overviewSegments.reduce(0) { $0 + $1.distanceKilometers }
        )
    }
}

/// Picking the city group a zoom should frame, independent of MapKit.
enum FootprintsFocus {
    /// The cluster whose centre is the shortest great-circle distance from
    /// `point`. Clusters without a centre are skipped; a tie goes to the
    /// cluster with more photo stops.
    static func nearestCluster(to point: GeoPoint, in clusters: [PlaceCluster]) -> PlaceCluster? {
        var nearest: PlaceCluster?
        var nearestDistance = Double.infinity
        for cluster in clusters {
            guard let center = cluster.center else { continue }
            let distance = point.distance(to: center)
            guard distance.isFinite else { continue }
            if distance < nearestDistance {
                nearest = cluster
                nearestDistance = distance
                continue
            }
            guard distance == nearestDistance,
                  let current = nearest,
                  cluster.stopIDs.count > current.stopIDs.count else { continue }
            nearest = cluster
        }
        return nearest
    }
}

/// Year-scrubber filtering for the Map and Footprints summaries (`A-09`).
/// Shown when geotagged photos span at least two distinct calendar years.
enum FootprintsYearFilter {
    /// Minimum distinct years required before the map year scrubber appears.
    static let minimumYears = 2

    /// Distinct capture years present in `facts`, sorted ascending.
    /// Undated photos (`.distantPast` / `nil`) are ignored.
    static func years(in facts: [MapPhotoFacts], calendar: Calendar = .current) -> [Int] {
        var found = Set<Int>()
        for fact in facts {
            guard let date = fact.date, date != .distantPast else { continue }
            let year = calendar.component(.year, from: date)
            if year >= 1900 && year <= 2100 {
                found.insert(year)
            }
        }
        return found.sorted()
    }

    /// Filters `facts` to those captured in `year`, or returns all when `year` is `nil`.
    static func filtering(
        _ facts: [MapPhotoFacts],
        year: Int?,
        calendar: Calendar = .current
    ) -> [MapPhotoFacts] {
        guard let year else { return facts }
        return facts.filter { fact in
            guard let date = fact.date, date != .distantPast else { return false }
            return calendar.component(.year, from: date) == year
        }
    }
}
