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
        XCTAssertEqual(countries.map(\.id), ["FR", "unknown"])
        XCTAssertEqual(countries.map(\.clusterIDs), [[paris.id], [south.id, unnamed.id]])
        XCTAssertEqual(countries.last?.flag, "🌐")
        XCTAssertEqual(countries.last?.photoCount, 3)

        let unknown = FootprintsCitySummary.unnamedPlaces(
            clusters: [unnamed, south, paris],
            nothingFound: [unnamed.id, south.id, paris.id],
            offline: [:],
            geocoding: geocoding
        )
        XCTAssertEqual(unknown.map(\.id), ["unknown-south", "unknown-unnamed"])
        XCTAssertEqual(unknown.map(\.clusterIDs), [[south.id], [unnamed.id]], "Paris already has a name")
        XCTAssertEqual(unknown.map(\.photoCount), [2, 1])

        // Keep rounding and the trailing zero independent of the production formatter.
        let decimal = Locale.current.decimalSeparator ?? "."
        let southLatitude = "33\(decimal)86"
        let westLongitude = "70\(decimal)60"
        let northLatitude = "30\(decimal)12"
        let eastLongitude = "122\(decimal)45"

        // A mistranslated hemisphere or label must not change the expectation.
        let country: String
        let places: [String]
        switch Bundle.main.preferredLocalizations.first {
        case "zh-Hans":
            country = "位置未知"
            places = [
                "未知地点 · 南纬 \(southLatitude)°，西经 \(westLongitude)°",
                "未知地点 · 北纬 \(northLatitude)°，东经 \(eastLongitude)°"
            ]
        case "de":
            country = "Unbekannter Ort"
            places = [
                "Unbekannter Ort · \(southLatitude)° S, \(westLongitude)° W",
                "Unbekannter Ort · \(northLatitude)° N, \(eastLongitude)° O"
            ]
        default:
            country = "Unknown location"
            places = [
                "Unknown place · \(southLatitude)° S, \(westLongitude)° W",
                "Unknown place · \(northLatitude)° N, \(eastLongitude)° E"
            ]
        }
        XCTAssertEqual(countries.map(\.name), ["France", country])
        XCTAssertEqual(unknown.map(\.name), places)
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

    func testTheBuiltInMapIsInTheApp() throws {
        let places: OfflinePlaces = try XCTUnwrap(OfflinePlaces.shipped, "The three files are in the app's resources")
        XCTAssertEqual(places.place(at: GeoPoint(latitude: 35.0116, longitude: 135.7681))?.town?.englishName, "Kyoto")
        XCTAssertEqual(places.timeZone(at: GeoPoint(latitude: 31.2304, longitude: 121.4737))?.identifier, "Asia/Shanghai")
        let credits: URL = try XCTUnwrap(Bundle.main.url(forResource: "OfflinePlaces-LICENSE", withExtension: "txt"), "The sources are credited in the app")
        let text: String = try String(contentsOf: credits, encoding: .utf8)
        XCTAssertTrue(text.contains("Natural Earth") && text.contains("Open Database License"))
    }

    func testAPlaceAppleCannotNameIsNamedFromTheBuiltInMap() async throws {
        let cacheURL = temporaryCacheURL()
        defer { removeCache(at: cacheURL) }
        let places: OfflinePlaces = try XCTUnwrap(OfflinePlaces.shipped)
        // A ferry photo in Victoria Harbour: Apple's lookup knows nothing on
        // the water; the built-in map knows the town and its country.
        let harbour = cluster(id: "harbour", stopIDs: ["a", "b"], latitude: 22.2900, longitude: 114.1700)
        let paris = cluster(id: "paris", stopIDs: ["c"], latitude: 48.8566, longitude: 2.3522)
        let fake = ScriptedGeocoder()
        fake.answers[paris.center!] = FootprintsGeocodeResult(countryCode: "FR", countryName: "France", cityName: "Paris")

        let batch = await resolver(fake, cacheURL: cacheURL, offlinePlaces: { places }).resolve(clusters: [harbour, paris])
        XCTAssertEqual(batch.nothingFound, [harbour.id])
        XCTAssertEqual(batch.offline[harbour.id]?.countryCode, "HK")
        XCTAssertEqual(batch.offline[harbour.id]?.town?.englishName, "Hong Kong")
        XCTAssertNil(batch.offline[paris.id], "Only what Apple could not name")

        let clusters: [PlaceCluster] = [harbour, paris]
        let countries = FootprintsCountrySummary.build(clusters: clusters, geocoding: batch.results, offline: batch.offline)
        XCTAssertEqual(Set(countries.map(\.id)), ["HK", "FR"], "No Unknown location: the harbour is in Hong Kong")
        let hongKong = try XCTUnwrap(countries.first { $0.id == "HK" })
        XCTAssertEqual(hongKong.name, FootprintsPlaceText.countryName(for: "HK"), "The system's own name for the country")
        XCTAssertEqual(hongKong.flag, "🇭🇰")

        let cities = FootprintsCitySummary.build(clusters: clusters, geocoding: batch.results)
        let unnamed = FootprintsCitySummary.unnamedPlaces(clusters: clusters, nothingFound: batch.nothingFound, offline: batch.offline, geocoding: batch.results)
        XCTAssertEqual(cities.map(\.name), ["Paris"])
        let town: OfflineTowns.Town = try XCTUnwrap(batch.offline[harbour.id]?.town)
        XCTAssertEqual(town.englishName, "Hong Kong")
        XCTAssertEqual(unnamed.map(\.id), [FootprintsCitySummary.nearTownID(code: "HK", town: town)])
        XCTAssertEqual(unnamed.first?.name, FootprintsPlaceText.near(town, countryCode: "HK"))
        let townName: String = town.name(forLanguage: FootprintsPlaceText.language)
        let row: String = try XCTUnwrap(unnamed.first?.name)
        XCTAssertTrue(row.contains(townName), row)
        // macOS calls the region by the town's own name ("Hong Kong"), so
        // the row says it once, as for Singapore; the country-first rule is
        // `testANearbyTownRowSaysTheCountryFirst`.
        XCTAssertFalse(row.hasPrefix("\(townName) · "), "Hong Kong said twice: \(row)")
        XCTAssertEqual(unnamed.first?.flag, "🇭🇰")
        XCTAssertEqual(unnamed.first?.photoCount, 2)

        let snapshot = FootprintsSnapshot(cityClusters: clusters, overviewSegments: [], cameraTarget: FootprintsCalculator.cameraTarget(for: clusters))
        let statistics = FootprintsCalculator.statistics(for: snapshot, geocoding: batch.results, offline: batch.offline)
        XCTAssertEqual(statistics.countryCount, 2, "Hong Kong counts as a country")
        XCTAssertEqual(statistics.cityCount, 1, "Near Hong Kong is not counted as a city")
    }

    func testOfflineEveryPlaceNotAskedIsNamedFromTheBuiltInMap() async throws {
        let cacheURL = temporaryCacheURL()
        defer { removeCache(at: cacheURL) }
        let places: OfflinePlaces = try XCTUnwrap(OfflinePlaces.shipped)
        let kyoto = cluster(id: "kyoto", stopIDs: ["a"], latitude: 35.0116, longitude: 135.7681)
        let munich = cluster(id: "munich", stopIDs: ["b"], latitude: 48.1374, longitude: 11.5755)
        let otherKyoto = cluster(id: "kyoto-2", stopIDs: ["c", "d"], latitude: 35.0300, longitude: 135.7300)
        let atlantic = cluster(id: "atlantic", stopIDs: ["e"], latitude: 0, longitude: -30)
        let fake = ScriptedGeocoder()
        fake.failures[kyoto.center!] = 1

        let clusters: [PlaceCluster] = [kyoto, munich, otherKyoto, atlantic]
        let batch = await resolver(fake, cacheURL: cacheURL, online: false, offlinePlaces: { places }).resolve(clusters: clusters)
        XCTAssertTrue(batch.didEncounterError)
        XCTAssertEqual(fake.asked.count, 1, "Nothing more is asked once the Mac is offline")
        XCTAssertTrue(batch.nothingFound.isEmpty, "Not asked is not nothing found: asked again next time")
        XCTAssertEqual(batch.offline[kyoto.id]?.town?.englishName, "Kyoto")
        XCTAssertEqual(batch.offline[munich.id]?.countryCode, "DE")
        XCTAssertEqual(batch.offline[atlantic.id], OfflinePlace(countryCode: nil, town: nil), "The built-in map knows nothing out at sea either")

        let unnamed = FootprintsCitySummary.unnamedPlaces(clusters: clusters, nothingFound: batch.nothingFound, offline: batch.offline, geocoding: batch.results)
        XCTAssertEqual(unnamed.count, 3, "Both Kyoto places on one row, Munich, then the sea by where it is")
        XCTAssertEqual(unnamed.first { $0.id.hasPrefix("near-JP|Kyoto|") }?.photoCount, 3)
        XCTAssertEqual(unnamed.last?.id, "unknown-atlantic")
        XCTAssertEqual(unnamed.last?.name, FootprintsPlaceText.unknownPlace(at: atlantic.center!))
        XCTAssertEqual(unnamed.last?.flag, "🌐")

        let snapshot = FootprintsSnapshot(cityClusters: clusters, overviewSegments: [], cameraTarget: FootprintsCalculator.cameraTarget(for: clusters))
        XCTAssertEqual(FootprintsCalculator.statistics(for: snapshot, geocoding: batch.results, offline: batch.offline).countryCount, 2)

        // Back online, Apple's names replace the built-in map's, and are kept.
        let online = ScriptedGeocoder()
        online.answers[kyoto.center!] = FootprintsGeocodeResult(countryCode: "JP", countryName: "Japan", cityName: "Kyoto")
        let later = await resolver(online, cacheURL: cacheURL, offlinePlaces: { places }).resolve(clusters: [kyoto])
        XCTAssertEqual(later.results[kyoto.id]?.cityName, "Kyoto")
        XCTAssertNil(later.offline[kyoto.id])
    }

    func testWhenTheLookupKeepsFailingTheRestIsNamedFromTheBuiltInMap() async throws {
        let cacheURL = temporaryCacheURL()
        defer { removeCache(at: cacheURL) }
        let places: OfflinePlaces = try XCTUnwrap(OfflinePlaces.shipped)
        let paris = cluster(id: "paris", stopIDs: ["a"], latitude: 48.8566, longitude: 2.3522)
        let kyoto = cluster(id: "kyoto", stopIDs: ["b"], latitude: 35.0116, longitude: 135.7681)
        let munich = cluster(id: "munich", stopIDs: ["c"], latitude: 48.1374, longitude: 11.5755)
        let down = ScriptedGeocoder()
        down.answers[paris.center!] = FootprintsGeocodeResult(countryCode: "FR", countryName: "France", cityName: "Paris")
        down.failures[kyoto.center!] = 100

        // Online, five refusals in a row: the lookup is down, not pacing.
        let batch = await resolver(down, cacheURL: cacheURL, offlinePlaces: { places }).resolve(clusters: [paris, kyoto, munich])
        XCTAssertEqual(down.asked.count, 6, "Paris once, Kyoto five times, Munich never")
        XCTAssertFalse(batch.didEncounterError, "The Mac is online: no offline note")
        XCTAssertEqual(batch.results[paris.id]?.cityName, "Paris")
        XCTAssertEqual(batch.offline[kyoto.id]?.town?.englishName, "Kyoto")
        XCTAssertEqual(batch.offline[munich.id]?.countryCode, "DE")
        XCTAssertTrue(batch.nothingFound.isEmpty, "Not answered is not nothing found")

        // Next time both are asked again.
        let back = ScriptedGeocoder()
        back.answers[kyoto.center!] = FootprintsGeocodeResult(countryCode: "JP", countryName: "Japan", cityName: "Kyoto")
        let later = await resolver(back, cacheURL: cacheURL, offlinePlaces: { places }).resolve(clusters: [paris, kyoto, munich])
        XCTAssertEqual(Set(back.asked), [kyoto.center!, munich.center!])
        XCTAssertEqual(later.results[kyoto.id]?.cityName, "Kyoto")
    }

    func testCitiesCountOnlyPlacesStillWaitingForAName() {
        let near = cluster(id: "near", stopIDs: ["a"], latitude: 35.0116, longitude: 135.7681)
        let sea = cluster(id: "sea", stopIDs: ["b"], latitude: 0, longitude: -30)
        let waiting = cluster(id: "waiting", stopIDs: ["c"], latitude: 48.1374, longitude: 11.5755)
        let clusters: [PlaceCluster] = [near, sea, waiting]
        let snapshot = FootprintsSnapshot(cityClusters: clusters, overviewSegments: [], cameraTarget: FootprintsCalculator.cameraTarget(for: clusters))
        let offline: [String: OfflinePlace] = [near.id: OfflinePlace(countryCode: "JP", town: nil)]

        let running = FootprintsCalculator.statistics(for: snapshot, geocoding: [:], offline: offline, nothingFound: [sea.id])
        XCTAssertEqual(running.cityCount, 1, "Only the place still waiting may turn out a city")
        let done = FootprintsCalculator.statistics(for: snapshot, geocoding: [:], offline: offline, nothingFound: [sea.id, waiting.id])
        XCTAssertEqual(done.cityCount, 0, "Near a town or by where it is: no city")
    }

    func testACountryKeepsApplesNameWhenTheBuiltInMapAlsoNamedIt() {
        let harbour = cluster(id: "harbour", stopIDs: ["a"], latitude: 22.2900, longitude: 114.1700)
        let central = cluster(id: "central", stopIDs: ["b"], latitude: 22.2800, longitude: 114.1600)
        let apple = FootprintsGeocodeResult(countryCode: "HK", countryName: "Hong Kong", cityName: "Hong Kong")
        let countries = FootprintsCountrySummary.build(
            clusters: [harbour, central],
            geocoding: [central.id: apple],
            offline: [harbour.id: OfflinePlace(countryCode: "HK", town: nil)]
        )
        XCTAssertEqual(countries.map(\.id), ["HK"])
        XCTAssertEqual(countries.first?.name, apple.displayName, "Apple's name, though the built-in map's place came first")
        XCTAssertEqual(countries.first?.photoCount, 2)
    }

    func testTwoTownsOfOneNameInOneCountryAreTwoRows() throws {
        let places: OfflinePlaces = try XCTUnwrap(OfflinePlaces.shipped)
        let california = cluster(id: "california", stopIDs: ["a"], latitude: 34.16, longitude: -118.139)
        let texas = cluster(id: "texas", stopIDs: ["b"], latitude: 29.661, longitude: -95.148)
        var offline: [String: OfflinePlace] = [:]
        for place in [california, texas] {
            offline[place.id] = try XCTUnwrap(places.place(atAny: [try XCTUnwrap(place.center)]))
        }
        XCTAssertEqual(offline[california.id]?.town?.englishName, "Pasadena")
        XCTAssertEqual(offline[texas.id]?.town?.englishName, "Pasadena")
        let unnamed = FootprintsCitySummary.unnamedPlaces(clusters: [california, texas], nothingFound: [california.id, texas.id], offline: offline, geocoding: [:])
        XCTAssertEqual(unnamed.count, 2, "Pasadena in California and Pasadena in Texas")
    }

    /// The row says the country, then the town, as the review's
    /// recommendation writes it ("Japan · Near Kyoto"); a town that is its
    /// own country says its name once.
    func testANearbyTownRowSaysTheCountryFirst() throws {
        let places: OfflinePlaces = try XCTUnwrap(OfflinePlaces.shipped)
        let kyoto: OfflineTowns.Town = try XCTUnwrap(places.place(at: GeoPoint(latitude: 35.0116, longitude: 135.7681))?.town)
        let row: String = FootprintsPlaceText.near(kyoto, countryCode: "JP", language: "en")
        XCTAssertTrue(row.hasPrefix("Japan · "), row)
        XCTAssertTrue(row.contains("Kyoto"), row)
        let singapore: OfflineTowns.Town = try XCTUnwrap(places.place(at: GeoPoint(latitude: 1.2903, longitude: 103.8519))?.town)
        let once: String = FootprintsPlaceText.near(singapore, countryCode: "SG", language: "en")
        XCTAssertEqual(once.components(separatedBy: "Singapore").count, 2, "Singapore once: \(once)")
    }

    func testAPlaceInACountryFarFromAnyTownIsWrittenByWhereItIsUnderItsFlag() {
        // The middle of Lake Baikal: in Russia, no town within 50 km.
        let lake = cluster(id: "lake", stopIDs: ["a"], latitude: 53.5, longitude: 108.0)
        let place: OfflinePlace = OfflinePlace(countryCode: "RU", town: nil)
        let unnamed = FootprintsCitySummary.unnamedPlaces(clusters: [lake], nothingFound: [lake.id], offline: [lake.id: place], geocoding: [:])
        XCTAssertEqual(unnamed.map(\.name), [FootprintsPlaceText.unknownPlace(at: lake.center!)])
        XCTAssertEqual(unnamed.first?.flag, "🇷🇺")
        let countries = FootprintsCountrySummary.build(clusters: [lake], geocoding: [:], offline: [lake.id: place])
        XCTAssertEqual(countries.map(\.id), ["RU"])
    }

    func testPhotosOnTheWayAreNoVisitAndAreListedLast() throws {
        let hour: TimeInterval = 3_600
        let stops: [PhotoStop] = [
            PhotoStop(id: "home", date: origin, coordinate: GeoPoint(latitude: 31.2304, longitude: 121.4737)),
            PhotoStop(id: "pudong", date: origin.addingTimeInterval(2 * hour), coordinate: GeoPoint(latitude: 31.1443, longitude: 121.8083)),
            PhotoStop(id: "window", date: origin.addingTimeInterval(4 * hour), coordinate: GeoPoint(latitude: 32.20, longitude: 125.50)),
            PhotoStop(id: "narita", date: origin.addingTimeInterval(7.5 * hour), coordinate: GeoPoint(latitude: 35.7720, longitude: 140.3929)),
            PhotoStop(id: "hotel", date: origin.addingTimeInterval(9.5 * hour), coordinate: GeoPoint(latitude: 35.6812, longitude: 139.7671)),
        ]
        let snapshot = FootprintsCalculator.snapshot(for: FootprintsInput(stops: stops))
        let visited: [String] = snapshot.cityClusters.flatMap(\.stopIDs)
        XCTAssertEqual(Set(visited), ["home", "pudong", "narita", "hotel"], "The photo out of the window is no visit")
        XCTAssertEqual(snapshot.journeys.count, 1)
        let journey: FootprintsJourney = try XCTUnwrap(snapshot.journeys.first)
        XCTAssertEqual(journey.cluster.id, "transit-window")
        XCTAssertEqual(journey.cluster.stopIDs, ["window"])
        XCTAssertNil(snapshot.probes[journey.cluster.id], "Never looked up")
        let from: String = try XCTUnwrap(journey.fromClusterID)
        let to: String = try XCTUnwrap(journey.toClusterID)
        XCTAssertTrue(snapshot.cityClusters.first { $0.id == from }?.stopIDs.contains("pudong") == true)
        XCTAssertTrue(snapshot.cityClusters.first { $0.id == to }?.stopIDs.contains("narita") == true)

        var geocoding: [String: FootprintsGeocodeResult] = [:]
        for cluster in snapshot.cityClusters {
            let inChina: Bool = cluster.stopIDs.contains("home") || cluster.stopIDs.contains("pudong")
            geocoding[cluster.id] = inChina
                ? FootprintsGeocodeResult(countryCode: "CN", countryName: "China", cityName: "Shanghai")
                : FootprintsGeocodeResult(countryCode: "JP", countryName: "Japan", cityName: "Tokyo")
        }
        let rows = FootprintsCitySummary.journeys(snapshot.journeys, geocoding: geocoding, offline: [:])
        XCTAssertEqual(rows.map(\.name), [FootprintsPlaceText.onTheWay(from: "Shanghai", to: "Tokyo")])
        XCTAssertTrue(rows.first?.name.contains("Shanghai") == true)
        XCTAssertTrue(rows.first?.name.contains("Tokyo") == true)
        XCTAssertEqual(rows.first?.flag, "✈️")
        XCTAssertEqual(rows.first?.photoCount, 1)
        XCTAssertEqual(rows.first?.clusterIDs, ["transit-window"])
        XCTAssertEqual(rows.first?.firstCenter, stops[2].coordinate)

        let statistics = FootprintsCalculator.statistics(for: snapshot, geocoding: geocoding)
        XCTAssertEqual(statistics.countryCount, 2)
        XCTAssertEqual(statistics.cityCount, 2, "Shanghai and Tokyo; nothing under the flight path")
        let countries = FootprintsCountrySummary.build(clusters: snapshot.cityClusters, geocoding: geocoding)
        XCTAssertEqual(countries.reduce(0) { $0 + $1.photoCount }, 4)

        let unnamedEnds = FootprintsCitySummary.journeys(snapshot.journeys, geocoding: [:], offline: [:])
        XCTAssertEqual(unnamedEnds.map(\.name), [FootprintsPlaceText.onTheWay(from: nil, to: nil)], "Before the ends have names")
    }

    private func temporaryCacheURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("footprints-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("footprints-geocoding.json")
    }

    private func removeCache(at url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    /// Without the built-in map unless a test passes it.
    private func resolver(
        _ geocoder: any FootprintsGeocoder,
        cacheURL: URL,
        online: Bool = true,
        offlinePlaces: @escaping () -> OfflinePlaces? = { nil },
        now: @escaping () -> Date = { Date() }
    ) -> FootprintsGeocodeResolver {
        FootprintsGeocodeResolver(
            geocoder: geocoder,
            cache: FootprintsGeocodeCache(fileURL: cacheURL),
            pace: {},
            isOnline: { online },
            offlinePlaces: offlinePlaces,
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
