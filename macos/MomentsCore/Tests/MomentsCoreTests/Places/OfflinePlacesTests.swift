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
        let areas: [UInt8] = Array("MOA1".utf8)
        let towns: [UInt8] = Array("MOT1".utf8)
        let huge: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F]
        XCTAssertNil(OfflineAreaMap(data: Data(areas)))
        XCTAssertNil(OfflineAreaMap(data: Data(areas + [1, 0, 0, 0, 2, 0x4A])))
        XCTAssertNil(OfflineTowns(data: Data(areas + [0, 0, 0, 0])))
        XCTAssertNotNil(OfflineTowns(data: Data(towns + [0, 0, 0, 0])))
        // Counts far beyond the bytes there are.
        XCTAssertNil(OfflineTowns(data: Data(towns + [0xFF, 0xFF, 0xFF, 0xFF])))
        XCTAssertNil(OfflineAreaMap(data: Data(areas + [0xFF, 0xFF, 0xFF, 0xFF])))
        XCTAssertNil(OfflineAreaMap(data: Data(areas + [1, 0, 0, 0, 1, 0x41] + huge)), "Rings")
        XCTAssertNil(OfflineAreaMap(data: Data(areas + [1, 0, 0, 0, 1, 0x41, 1] + huge)), "Points")
        XCTAssertNil(OfflineAreaMap(data: Data(areas + [1, 0, 0, 0] + huge + [0x41])), "A name's length")
        // Steps that would overflow, or leave the globe.
        XCTAssertNil(OfflineAreaMap(data: Data(areas + [1, 0, 0, 0, 1, 0x41, 1, 3] + huge + huge + [0, 0, 0, 0])))
        XCTAssertNil(OfflineAreaMap(data: Data(areas + [1, 0, 0, 0, 1, 0x41, 1, 1, 0x80, 0xA4, 0xE8, 0x03, 0])), "A step of 400 degrees")
        XCTAssertNil(OfflineTowns(data: Data(towns + [1, 0, 0, 0] + huge + [0, 0x41, 0x41, 0, 0, 0])))
    }

    func testSmallCountriesAndTheCodesApplesLookupGives() throws {
        let places: OfflinePlaces = try data()
        let expected: [(String, Double, Double)] = [
            ("VA", 41.9029, 12.4534), // Vatican City, inside Rome
            ("MC", 43.7384, 7.4246),
            ("SM", 43.9424, 12.4578),
            ("LI", 47.1410, 9.5209),
            ("RE", -20.8823, 55.4504), // Réunion, not France
            ("GF", 4.9224, -52.3135),
            ("SO", 9.5600, 44.0650), // Hargeisa
            ("CY", 35.3364, 33.3199), // Kyrenia
            ("XK", 42.6629, 21.1655), // Pristina
            ("MO", 22.1987, 113.5439),
        ]
        for (code, latitude, longitude) in expected {
            XCTAssertEqual(places.place(at: GeoPoint(latitude: latitude, longitude: longitude))?.countryCode, code)
        }
    }

    func testTheDateLineAndThePoles() throws {
        let places: OfflinePlaces = try data()
        XCTAssertEqual(places.place(at: GeoPoint(latitude: -18.1248, longitude: 178.4501))?.countryCode, "FJ", "Suva")
        XCTAssertEqual(places.place(at: GeoPoint(latitude: -16.83, longitude: -179.97))?.countryCode, "FJ", "Fiji east of the date line")
        XCTAssertEqual(places.place(at: GeoPoint(latitude: 66.16, longitude: -169.81))?.countryCode, "RU", "Uelen, Chukotka")
        XCTAssertEqual(places.place(at: GeoPoint(latitude: -90, longitude: 0))?.countryCode, "AQ")
        XCTAssertNil(places.place(at: GeoPoint(latitude: 90, longitude: 0)))
    }

    func testChineseNamesAreInSimplifiedCharacters() throws {
        let places: OfflinePlaces = try data()
        let traditional: Set<Character> = Set("爾魯倫薩灣龍門國東車馬鄉縣廣島蘭維亞爾區")
        for town in places.towns.towns {
            XCTAssertTrue(town.chineseName.allSatisfy { (character: Character) in !traditional.contains(character) }, town.chineseName)
        }
        let burdur: OfflineTowns.Town? = places.towns.towns.first { (town: OfflineTowns.Town) in town.englishName == "Burdur" }
        XCTAssertEqual(burdur?.chineseName, "布尔杜尔")
    }

    func testZonesThatShareAClockSince1970AreRightForAnyPhoto() throws {
        let places: OfflinePlaces = try data()
        let reunion: TimeZone = try XCTUnwrap(places.timeZone(at: GeoPoint(latitude: -20.8823, longitude: 55.4504)))
        let own: TimeZone = try XCTUnwrap(TimeZone(identifier: "Indian/Reunion"))
        for seconds in [946_684_800.0, 1_577_836_800.0, 1_593_561_600.0] {
            let date: Date = Date(timeIntervalSince1970: seconds)
            XCTAssertEqual(reunion.secondsFromGMT(for: date), own.secondsFromGMT(for: date))
        }
    }
}
