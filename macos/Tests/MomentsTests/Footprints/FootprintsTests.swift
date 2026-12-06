import Foundation
import MomentsCore
import XCTest
@testable import Moments

@MainActor
final class FootprintsTests: XCTestCase {
    private let origin = Date(timeIntervalSince1970: 1_700_000_000)

    func testGlobeDistanceMovesBackForNarrowMaps() {
        let square = FootprintsCameraTarget.globeDistance(fitting: CGSize(width: 600, height: 600))
        let narrow = FootprintsCameraTarget.globeDistance(fitting: CGSize(width: 300, height: 600))
        let wide = FootprintsCameraTarget.globeDistance(fitting: CGSize(width: 1_200, height: 600))
        XCTAssertGreaterThan(narrow, square, "A narrow map needs the camera further back to fit the globe sideways")
        XCTAssertEqual(wide, square, accuracy: 1, "Width beyond the height does not change the fit")
        XCTAssertGreaterThanOrEqual(square, FootprintsCameraTarget.globeDistanceMetres)
        XCTAssertEqual(FootprintsCameraTarget.globeDistance(fitting: .zero), FootprintsCameraTarget.globeDistanceMetres)
    }

    func testStatisticsCountCountriesCitiesAndOverviewKilometres() {
        let paris = cluster(id: "city-paris", stopIDs: ["a", "b"], latitude: 48.8566, longitude: 2.3522)
        let london = cluster(id: "city-london", stopIDs: ["c"], latitude: 51.5074, longitude: -0.1278)
        let snapshot = FootprintsSnapshot(
            cityClusters: [paris, london],
            overviewSegments: [
                RouteSegment(from: paris, to: london, distanceMeters: 343_000)
            ],
            cameraTarget: FootprintsCalculator.cameraTarget(for: [paris, london])
        )
        let statistics = FootprintsCalculator.statistics(
            for: snapshot,
            geocoding: [
                paris.id: FootprintsGeocodeResult(countryCode: "FR", countryName: "France"),
                london.id: FootprintsGeocodeResult(countryCode: "GB", countryName: "United Kingdom")
            ]
        )

        XCTAssertEqual(statistics.countryCount, 2)
        XCTAssertEqual(statistics.cityCount, 2)
        XCTAssertEqual(statistics.kilometres, 343, accuracy: 0.001)
    }

    func testCameraUsesVisitedCentreAndAvoidsPole() {
        let clusters = [
            cluster(id: "north", stopIDs: ["north"], latitude: 82, longitude: 10),
            cluster(id: "south", stopIDs: ["south"], latitude: 78, longitude: 20)
        ]

        let target = FootprintsCalculator.cameraTarget(for: clusters)

        XCTAssertEqual(target.center.longitude, 16, accuracy: 0.5)
        XCTAssertEqual(target.center.latitude, 65, accuracy: 0.001)
        XCTAssertEqual(target.distanceMetres, FootprintsCameraTarget.globeDistanceMetres)
    }

    func testGeocodingCacheAvoidsSecondRequest() async {
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("footprints-geocoding-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: cacheURL) }

        let fake = CountingGeocoder(
            result: FootprintsGeocodeResult(countryCode: "MA", countryName: "Morocco", cityName: "Tangier")
        )
        let city = cluster(id: "city", stopIDs: ["photo"], latitude: 35.78, longitude: -5.81)
        let first = resolver(fake, cacheURL: cacheURL)
        _ = await first.resolve(clusters: [city])
        XCTAssertEqual(fake.requestCount, 1)

        let second = resolver(fake, cacheURL: cacheURL)
        let batch = await second.resolve(clusters: [city])
        XCTAssertEqual(fake.requestCount, 1)
        XCTAssertEqual(batch.results[city.id]?.countryCode, "MA")
    }

    func testAPlaceNoLookupNamedIsWrittenByWhereItIsNeverAsOpenSea() {
        let unnamed = cluster(id: "unnamed", stopIDs: ["photo"], latitude: 30.1234, longitude: 122.4512)
        let south = cluster(id: "south", stopIDs: ["a", "b"], latitude: -33.86, longitude: -70.6)
        let paris = cluster(id: "paris", stopIDs: ["c"], latitude: 48.8566, longitude: 2.3522)
        let geocoding: [String: FootprintsGeocodeResult] = [
            paris.id: FootprintsGeocodeResult(countryCode: "FR", countryName: "France", cityName: "Paris")
        ]

        let countries = FootprintsCountrySummary.build(clusters: [unnamed, south, paris], geocoding: geocoding)
        XCTAssertEqual(countries.map(\.name), ["France", "Unknown location"], "No country goes last, under Unknown location")
        XCTAssertEqual(countries.last?.flag, "🌐")
        XCTAssertEqual(countries.last?.photoCount, 3)

        let unknown = FootprintsCitySummary.unknownPlaces(
            clusters: [unnamed, south, paris],
            nothingFound: [unnamed.id, south.id, paris.id],
            geocoding: geocoding
        )
        XCTAssertEqual(unknown.map(\.name), [
            "Unknown place · 33.86° S, 70.60° W",
            "Unknown place · 30.12° N, 122.45° E"
        ], "One row per place, by where it is; Paris has its name and is not one")
        XCTAssertEqual(unknown.first?.clusterIDs, [south.id])
        XCTAssertEqual(unknown.first?.photoCount, 2)
        for name in countries.map(\.name) + unknown.map(\.name) {
            XCTAssertFalse(name.localizedCaseInsensitiveContains("ocean"))
        }

        let snapshot = FootprintsSnapshot(
            cityClusters: [unnamed, south, paris],
            overviewSegments: [],
            cameraTarget: FootprintsCalculator.cameraTarget(for: [unnamed, south, paris])
        )
        let statistics = FootprintsCalculator.statistics(for: snapshot, geocoding: geocoding)
        XCTAssertEqual(statistics.countryCount, 1)
        XCTAssertEqual(statistics.cityCount, 1, "A place no lookup named is not counted as a city")
    }

    func testEachClusterIsAskedAtItsPhotosNearestTheCentreFirst() {
        let stops: [PhotoStop] = [
            PhotoStop(id: "west", date: origin, coordinate: GeoPoint(latitude: 0.30, longitude: 0.10)),
            PhotoStop(id: "east", date: origin.addingTimeInterval(60), coordinate: GeoPoint(latitude: 0.30, longitude: 0.18)),
            PhotoStop(id: "far", date: origin.addingTimeInterval(120), coordinate: GeoPoint(latitude: 5, longitude: 5))
        ]
        let snapshot = FootprintsCalculator.snapshot(for: FootprintsInput(stops: stops))
        let bay = snapshot.cityClusters.first { $0.stopIDs.contains("west") }

        let probes: [GeoPoint] = snapshot.probes[bay?.id ?? ""] ?? []
        XCTAssertEqual(Set(probes), [stops[0].coordinate!, stops[1].coordinate!], "Asked at the two photos, not at their average on the water")
        XCTAssertFalse(probes.contains(bay?.center ?? GeoPoint(latitude: 0, longitude: 0)))
    }

    func testTheOldOpenSeaAnswerIsAskedAgainAtThePhotos() async throws {
        let cacheURL = temporaryCacheURL()
        defer { removeCache(at: cacheURL) }
        let city = cluster(id: "harbour", stopIDs: ["photo"], latitude: 22.30, longitude: 114.17)
        // An earlier version kept "open ocean" for good: no country, no city.
        let old = #"{"22.3,114.2":{}}"#
        try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(old.utf8).write(to: cacheURL)

        let fake = ScriptedGeocoder()
        let shore = GeoPoint(latitude: 22.28, longitude: 114.16)
        fake.answers[shore] = FootprintsGeocodeResult(countryCode: "HK", countryName: "Hong Kong", cityName: "Hong Kong")
        let batch = await resolver(fake, cacheURL: cacheURL).resolve(clusters: [city], probes: [city.id: [GeoPoint(latitude: 22.30, longitude: 114.17), shore]])

        XCTAssertEqual(batch.results[city.id]?.countryCode, "HK", "The water probe knew nothing; the photo on the shore named it")
        XCTAssertEqual(fake.asked.count, 2)
        XCTAssertTrue(batch.nothingFound.isEmpty)
    }

    func testNothingFoundIsRememberedForThirtyDaysThenAskedAgain() async {
        let cacheURL = temporaryCacheURL()
        defer { removeCache(at: cacheURL) }
        let city = cluster(id: "sea", stopIDs: ["photo"], latitude: 0.01, longitude: 0.02)
        let fake = ScriptedGeocoder()
        var today = origin

        let first = await resolver(fake, cacheURL: cacheURL, now: { today }).resolve(clusters: [city])
        XCTAssertEqual(first.nothingFound, [city.id])
        XCTAssertTrue(first.results.isEmpty)
        XCTAssertEqual(fake.asked.count, 1)

        today = origin.addingTimeInterval(29 * 24 * 60 * 60)
        let soon = await resolver(fake, cacheURL: cacheURL, now: { today }).resolve(clusters: [city])
        XCTAssertEqual(soon.nothingFound, [city.id], "Still remembered on a later launch")
        XCTAssertEqual(fake.asked.count, 1, "Not asked again within 30 days")

        today = origin.addingTimeInterval(31 * 24 * 60 * 60)
        fake.answers[city.center!] = FootprintsGeocodeResult(countryCode: "ST", countryName: "São Tomé and Príncipe", cityName: "São Tomé")
        let later = await resolver(fake, cacheURL: cacheURL, now: { today }).resolve(clusters: [city])
        XCTAssertEqual(fake.asked.count, 2, "Asked again after 30 days")
        XCTAssertEqual(later.results[city.id]?.countryCode, "ST")
        XCTAssertTrue(later.nothingFound.isEmpty)
    }

    func testOfflineStopsTheLookupsAndARefusalOnlineWaitsAndGoesOn() async {
        let cacheURL = temporaryCacheURL()
        defer { removeCache(at: cacheURL) }
        let first = cluster(id: "first", stopIDs: ["a"], latitude: 1, longitude: 1)
        let second = cluster(id: "second", stopIDs: ["b"], latitude: 2, longitude: 2)
        let third = cluster(id: "third", stopIDs: ["c"], latitude: 3, longitude: 3)
        var answers: [GeoPoint: FootprintsGeocodeResult] = [:]
        for point in [first, second, third].compactMap(\.center) {
            answers[point] = FootprintsGeocodeResult(countryCode: "XX", countryName: "Somewhere", cityName: "\(point.latitude)")
        }

        let offline = ScriptedGeocoder()
        offline.answers = answers
        offline.failures[second.center!] = 1
        let offlineBatch = await resolver(offline, cacheURL: cacheURL, online: false).resolve(clusters: [first, second, third])
        XCTAssertTrue(offlineBatch.didEncounterError)
        XCTAssertEqual(Set(offlineBatch.results.keys), [first.id])
        XCTAssertEqual(offline.asked.count, 2, "Nothing is asked after the Mac went offline")

        let online = ScriptedGeocoder()
        online.answers = answers
        online.failures[second.center!] = 1
        let onlineBatch = await resolver(online, cacheURL: cacheURL, online: true).resolve(clusters: [second, third])
        XCTAssertFalse(onlineBatch.didEncounterError)
        XCTAssertEqual(Set(onlineBatch.results.keys), [second.id, third.id], "The refusal was waited out and every place was named")
        XCTAssertEqual(online.asked.count, 3)
    }

    private func temporaryCacheURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("footprints-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("footprints-geocoding.json")
    }

    private func removeCache(at url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    private func resolver(
        _ geocoder: any FootprintsGeocoder,
        cacheURL: URL,
        online: Bool = true,
        now: @escaping () -> Date = { Date() }
    ) -> FootprintsGeocodeResolver {
        FootprintsGeocodeResolver(
            geocoder: geocoder,
            cache: FootprintsGeocodeCache(fileURL: cacheURL),
            pace: {},
            isOnline: { online },
            retryDelay: .zero,
            now: now
        )
    }

    // MARK: - FootprintsFocus

    func testNearestClusterPicksTheCityNearThePoint() {
        let paris: PlaceCluster = cluster(id: "city-paris", stopIDs: ["p1", "p2"], latitude: 48.8566, longitude: 2.3522)
        let casablanca: PlaceCluster = cluster(id: "city-casablanca", stopIDs: ["c1", "c2", "c3"], latitude: 33.5731, longitude: -7.5898)
        let doha: PlaceCluster = cluster(id: "city-doha", stopIDs: ["d1"], latitude: 25.2854, longitude: 51.5310)
        let clusters: [PlaceCluster] = [paris, casablanca, doha]
        // Rabat sits about 90 km from Casablanca and thousands from the others.
        let rabat: GeoPoint = GeoPoint(latitude: 34.0209, longitude: -6.8416)

        let nearest: PlaceCluster? = FootprintsFocus.nearestCluster(to: rabat, in: clusters)

        XCTAssertEqual(nearest?.id, "city-casablanca")
    }

    func testNearestClusterSkipsClustersWithoutACentre() {
        let noCentre: PlaceCluster = PlaceCluster(
            id: "city-unknown",
            level: .city,
            stopIDs: ["u1", "u2", "u3", "u4"],
            center: nil,
            firstDate: origin
        )
        let doha: PlaceCluster = cluster(id: "city-doha", stopIDs: ["d1"], latitude: 25.2854, longitude: 51.5310)
        let clusters: [PlaceCluster] = [noCentre, doha]
        let point: GeoPoint = GeoPoint(latitude: 25.0, longitude: 51.0)

        let nearest: PlaceCluster? = FootprintsFocus.nearestCluster(to: point, in: clusters)

        XCTAssertEqual(nearest?.id, "city-doha")
        XCTAssertNil(FootprintsFocus.nearestCluster(to: point, in: [noCentre]))
    }

    func testNearestClusterIsNilWithoutClusters() {
        let point: GeoPoint = GeoPoint(latitude: 48.8566, longitude: 2.3522)
        let clusters: [PlaceCluster] = []

        XCTAssertNil(FootprintsFocus.nearestCluster(to: point, in: clusters))
    }

    func testNearestClusterTieGoesToTheClusterWithMoreStops() {
        let few: PlaceCluster = cluster(id: "city-few", stopIDs: ["a"], latitude: 10, longitude: 10)
        let many: PlaceCluster = cluster(id: "city-many", stopIDs: ["b", "c"], latitude: 10, longitude: 10)
        let point: GeoPoint = GeoPoint(latitude: 10, longitude: 10)

        let nearest: PlaceCluster? = FootprintsFocus.nearestCluster(to: point, in: [few, many])

        XCTAssertEqual(nearest?.id, "city-many")
    }

    func testCityNamePrefersTheBigCityOverItsDistricts() {
        // Chongqing's geocoder answer: the municipality in the administrative
        // area, the district (万州区) in the locality.
        let chongqing: String? = FootprintsCityName.pick(
            countryCode: "CN",
            administrativeArea: "重庆市",
            locality: "万州区",
            subAdministrativeArea: nil
        )
        XCTAssertEqual(chongqing, "重庆市")

        let englishChongqing: String? = FootprintsCityName.pick(
            countryCode: "CN",
            administrativeArea: "Chongqing",
            locality: "Wanzhou",
            subAdministrativeArea: nil
        )
        XCTAssertEqual(englishChongqing, "Chongqing")

        let paris: String? = FootprintsCityName.pick(
            countryCode: "FR",
            administrativeArea: "Île-de-France",
            locality: "Paris",
            subAdministrativeArea: nil
        )
        XCTAssertEqual(paris, "Paris")

        let noLocality: String? = FootprintsCityName.pick(
            countryCode: "FR",
            administrativeArea: "Occitanie",
            locality: nil,
            subAdministrativeArea: "Toulouse"
        )
        XCTAssertEqual(noLocality, "Toulouse")
    }

    func testCitiesMergeChongqingDistrictsIntoOneCity() {
        let wanzhou = cluster(id: "wanzhou", stopIDs: ["a", "b"], latitude: 30.8, longitude: 108.4)
        let kaizhou = cluster(id: "kaizhou", stopIDs: ["c"], latitude: 31.2, longitude: 108.4)
        let shanghai = cluster(id: "shanghai", stopIDs: ["d"], latitude: 31.2, longitude: 121.5)
        let snapshot = FootprintsSnapshot(
            cityClusters: [wanzhou, kaizhou, shanghai],
            overviewSegments: [],
            cameraTarget: FootprintsCalculator.cameraTarget(for: [wanzhou, kaizhou, shanghai])
        )
        let geocoding: [String: FootprintsGeocodeResult] = [
            wanzhou.id: FootprintsGeocodeResult(countryCode: "CN", countryName: "China", cityName: "重庆市"),
            kaizhou.id: FootprintsGeocodeResult(countryCode: "CN", countryName: "China", cityName: "重庆市"),
            shanghai.id: FootprintsGeocodeResult(countryCode: "CN", countryName: "China", cityName: "上海市")
        ]

        let cities: [FootprintsCitySummary] = FootprintsCitySummary.build(
            clusters: snapshot.cityClusters,
            geocoding: geocoding
        )
        let statistics: FootprintsStatistics = FootprintsCalculator.statistics(
            for: snapshot,
            geocoding: geocoding
        )

        XCTAssertEqual(cities.count, 2)
        XCTAssertEqual(statistics.cityCount, 2)
        let chongqing: FootprintsCitySummary? = cities.first { $0.name == "重庆市" }
        XCTAssertEqual(chongqing?.photoCount, 3)
        XCTAssertEqual(chongqing?.clusterIDs, ["kaizhou", "wanzhou"])
        XCTAssertEqual(chongqing?.firstCenter, wanzhou.center)
        XCTAssertEqual(chongqing?.flag, "🇨🇳")
    }

    func testOldCacheJSONWithoutCityNameStillDecodes() throws {
        let json = #"[{"countryCode":"FR","countryName":"France"}]"#
        let decoded = try JSONDecoder().decode([FootprintsGeocodeResult].self, from: Data(json.utf8))
        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded.first?.countryCode, "FR")
        XCTAssertNil(decoded.first?.cityName)
    }

    func testCachedEntryWithoutCityNameIsLookedUpOnceMore() async {
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("footprints-geocoding-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: cacheURL) }

        let city = cluster(id: "city", stopIDs: ["photo"], latitude: 35.78, longitude: -5.81)
        let oldCache = FootprintsGeocodeCache(fileURL: cacheURL)
        oldCache.insert(FootprintsGeocodeResult(countryCode: "MA", countryName: "Morocco"), for: city.center!)
        try? oldCache.save()

        let fake = CountingGeocoder(
            result: FootprintsGeocodeResult(countryCode: "MA", countryName: "Morocco", cityName: "Marrakesh")
        )
        let batch = await resolver(fake, cacheURL: cacheURL).resolve(clusters: [city])
        XCTAssertEqual(fake.requestCount, 1)
        XCTAssertEqual(batch.results[city.id]?.cityName, "Marrakesh")
    }

    private func cluster(id: String, stopIDs: [String], latitude: Double, longitude: Double) -> PlaceCluster {
        PlaceCluster(
            id: id,
            level: .city,
            stopIDs: stopIDs,
            center: GeoPoint(latitude: latitude, longitude: longitude),
            firstDate: origin
        )
    }
}

private final class CountingGeocoder: FootprintsGeocoder {
    private(set) var requestCount = 0
    let result: FootprintsGeocodeResult

    init(result: FootprintsGeocodeResult) {
        self.result = result
    }

    func reverseGeocode(coordinate: GeoPoint) async throws -> FootprintsGeocodeResult? {
        requestCount += 1
        return result
    }
}

/// Answers from a table; a point without an answer is open water. A point
/// with failures left throws that many times first, as a refused request.
private final class ScriptedGeocoder: FootprintsGeocoder {
    private struct Refused: Error {}

    var answers: [GeoPoint: FootprintsGeocodeResult] = [:]
    var failures: [GeoPoint: Int] = [:]
    private(set) var asked: [GeoPoint] = []

    func reverseGeocode(coordinate: GeoPoint) async throws -> FootprintsGeocodeResult? {
        asked.append(coordinate)
        if let left = failures[coordinate], left > 0 {
            failures[coordinate] = left - 1
            throw Refused()
        }
        return answers[coordinate]
    }
}
