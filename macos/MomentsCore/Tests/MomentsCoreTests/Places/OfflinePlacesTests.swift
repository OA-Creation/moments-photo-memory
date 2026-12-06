import Foundation
import XCTest
@testable import MomentsCore

/// The data the app ships, read from the repository, looked up at public
/// landmarks (never anyone's photos).
final class OfflinePlacesTests: XCTestCase {
    /// macos/Sources/Moments/Resources/OfflinePlaces, from this file in
    /// macos/MomentsCore/Tests/MomentsCoreTests/Places.
    private static let folder: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appending(path: "Sources/Moments/Resources/OfflinePlaces")

    private static let places: OfflinePlaces? = OfflinePlaces(folder: folder)

    private func data() throws -> OfflinePlaces {
        try XCTUnwrap(Self.places, "The offline data did not load from \(Self.folder.path)")
    }

    func testTheShippedFilesLoad() throws {
        let places: OfflinePlaces = try data()
        XCTAssertGreaterThan(places.countries.names.count, 200)
        XCTAssertGreaterThan(places.towns.towns.count, 7_000)
        XCTAssertGreaterThan(places.timeZones.names.count, 250)
        XCTAssertTrue(places.countries.names.contains("JP"))
        XCTAssertTrue(places.timeZones.names.contains("Asia/Shanghai"))
    }

    func testAPlaceOnLandHasItsCountryAndNearbyTown() throws {
        let places: OfflinePlaces = try data()
        // Kyoto, near the Imperial Palace.
        let kyoto: OfflinePlace? = places.place(at: GeoPoint(latitude: 35.0254, longitude: 135.7621))
        XCTAssertEqual(kyoto?.countryCode, "JP")
        XCTAssertEqual(kyoto?.town?.englishName, "Kyoto")
        XCTAssertEqual(kyoto?.town?.name(forLanguage: "zh-Hans"), "京都")
        XCTAssertEqual(kyoto?.town?.name(forLanguage: "de"), "Kyōto")
        XCTAssertEqual(kyoto?.town?.name(forLanguage: "fr"), "Kyoto")

        // Munich, the Marienplatz.
        let munich: OfflinePlace? = places.place(at: GeoPoint(latitude: 48.1374, longitude: 11.5755))
        XCTAssertEqual(munich?.countryCode, "DE")
        XCTAssertEqual(munich?.town?.name(forLanguage: "de"), "München")
        XCTAssertEqual(munich?.town?.name(forLanguage: "zh-Hans"), "慕尼黑")
    }

    /// The bays where the average of a city's photos lands: the water has a
    /// country and a town nearby, though no country outline covers it.
    func testWaterOffACityIsNearThatCity() throws {
        let places: OfflinePlaces = try data()
        // Victoria Harbour, between Hong Kong Island and Kowloon.
        let harbour: OfflinePlace? = places.place(at: GeoPoint(latitude: 22.2930, longitude: 114.1694))
        XCTAssertEqual(harbour?.countryCode, "HK")
        XCTAssertEqual(harbour?.town?.name(forLanguage: "zh-Hans"), "香港")
        // Jiaozhou Bay, off Qingdao.
        let bay: OfflinePlace? = places.place(at: GeoPoint(latitude: 36.1500, longitude: 120.2500))
        XCTAssertEqual(bay?.countryCode, "CN")
        XCTAssertEqual(bay?.town?.name(forLanguage: "zh-Hans"), "青岛")
        // San Francisco Bay, by Treasure Island.
        let sanFrancisco: OfflinePlace? = places.place(at: GeoPoint(latitude: 37.8180, longitude: -122.3600))
        XCTAssertEqual(sanFrancisco?.countryCode, "US")
        XCTAssertEqual(sanFrancisco?.town?.countryCode, "US")
    }

    func testAnEnclaveIsItsOwnCountry() throws {
        let places: OfflinePlaces = try data()
        // Maseru, Lesotho, inside South Africa.
        XCTAssertEqual(places.countries.area(at: GeoPoint(latitude: -29.3151, longitude: 27.4869)), "LS")
        // Bloemfontein, South Africa.
        XCTAssertEqual(places.countries.area(at: GeoPoint(latitude: -29.0852, longitude: 26.1596)), "ZA")
    }

    func testOfSeveralPointsTheFirstNearATownWins() throws {
        let places: OfflinePlaces = try data()
        let atlantic: GeoPoint = GeoPoint(latitude: 0, longitude: -30)
        // The middle of Lake Baikal: in Russia, but no town within 50 km.
        let baikal: GeoPoint = GeoPoint(latitude: 53.5, longitude: 108.0)
        let kyoto: GeoPoint = GeoPoint(latitude: 35.0116, longitude: 135.7681)
        XCTAssertEqual(places.place(atAny: [atlantic, baikal, kyoto])?.town?.englishName, "Kyoto")
        XCTAssertNil(places.place(at: baikal)?.town)
        XCTAssertEqual(places.place(atAny: [atlantic, baikal])?.countryCode, "RU")
        XCTAssertNil(places.place(atAny: [atlantic]))
        XCTAssertNil(places.place(atAny: []))
    }

    func testOpenSeaHasNoPlace() throws {
        let places: OfflinePlaces = try data()
        XCTAssertNil(places.place(at: GeoPoint(latitude: 0, longitude: -30)), "The middle of the Atlantic")
        XCTAssertNil(places.place(at: GeoPoint(latitude: 0.01, longitude: 0.02)), "Where the synthetic demo photos are")
        XCTAssertNil(places.timeZoneIdentifier(at: GeoPoint(latitude: 0, longitude: -30)))
    }

    func testTimeZonesAtCities() throws {
        let places: OfflinePlaces = try data()
        XCTAssertEqual(places.timeZoneIdentifier(at: GeoPoint(latitude: 31.2304, longitude: 121.4737)), "Asia/Shanghai")
        XCTAssertEqual(places.timeZoneIdentifier(at: GeoPoint(latitude: 35.6812, longitude: 139.7671)), "Asia/Tokyo")
        XCTAssertEqual(places.timeZoneIdentifier(at: GeoPoint(latitude: 52.5163, longitude: 13.3777)), "Europe/Berlin")
        XCTAssertEqual(places.timeZoneIdentifier(at: GeoPoint(latitude: 40.7484, longitude: -73.9857)), "America/New_York")
        XCTAssertEqual(places.timeZoneIdentifier(at: GeoPoint(latitude: 39.7684, longitude: -86.1581)), "America/Indiana/Indianapolis")
        XCTAssertEqual(places.timeZoneIdentifier(at: GeoPoint(latitude: 47.3769, longitude: 8.5417)), "Europe/Zurich")
        XCTAssertEqual(places.timeZone(at: GeoPoint(latitude: 31.2304, longitude: 121.4737))?.identifier, "Asia/Shanghai")
        // Every zone is one this system knows, or the zone it was split from.
        for name in places.timeZones.names {
            XCTAssertNotNil(OfflinePlaces.knownTimeZone(named: name), name)
        }
        // Coyhaique, Chile: its own zone since 2025.
        let coyhaique: GeoPoint = GeoPoint(latitude: -45.5712, longitude: -72.0685)
        XCTAssertEqual(places.timeZoneIdentifier(at: coyhaique), "America/Coyhaique")
        XCTAssertNotNil(places.timeZone(at: coyhaique))
    }

    func testEveryCountryCodeIsTwoLetters() throws {
        let places: OfflinePlaces = try data()
        for code in places.countries.names + places.towns.towns.map(\.countryCode) {
            XCTAssertEqual(code.count, 2, code)
            XCTAssertTrue(code.allSatisfy { (character: Character) in character.isUppercase && character.isASCII }, code)
        }
    }

    func testDamagedDataIsRefused() {
        XCTAssertNil(OfflineAreaMap(data: Data("MOA1".utf8)))
        XCTAssertNil(OfflineAreaMap(data: Data([0x4D, 0x4F, 0x41, 0x31, 1, 0, 0, 0, 2, 0x4A])))
        XCTAssertNil(OfflineTowns(data: Data("MOA1\u{0}\u{0}\u{0}\u{0}".utf8)))
        XCTAssertNotNil(OfflineTowns(data: Data("MOT1\u{0}\u{0}\u{0}\u{0}".utf8)))
    }
}
