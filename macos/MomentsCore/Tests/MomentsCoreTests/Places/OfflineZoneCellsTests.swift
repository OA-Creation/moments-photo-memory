import Foundation
import XCTest
@testable import MomentsCore

/// Review item 15: the built-in map's zones for an offline import, one read
/// per cell of about 11 metres. Synthetic points and a fake map, plus the
/// shipped map at public landmarks.
final class OfflineZoneCellsTests: XCTestCase {
    func testPhotosInOneCellReadTheMapOnce() {
        var asked: [GeoPoint] = []
        var cells = OfflineZoneCells { (point: GeoPoint) -> String? in
            asked.append(point)
            return "Asia/Tokyo"
        }
        // A burst a few metres apart, then a photo two hundred metres on.
        let first: String? = cells.zone(at: GeoPoint(latitude: 35.68121, longitude: 139.76712))
        let second: String? = cells.zone(at: GeoPoint(latitude: 35.68124, longitude: 139.76709))
        let third: String? = cells.zone(at: GeoPoint(latitude: 35.68118, longitude: 139.76714))
        let further: String? = cells.zone(at: GeoPoint(latitude: 35.68300, longitude: 139.76900))
        XCTAssertEqual([first, second, third, further], ["Asia/Tokyo", "Asia/Tokyo", "Asia/Tokyo", "Asia/Tokyo"])
        XCTAssertEqual(asked.count, 2)
        XCTAssertEqual(cells.readCount, 2)
        // Each cell is read at its centre, so the answer does not depend on
        // which photo came first.
        XCTAssertEqual(asked.first, GeoPoint(latitude: 35.6812, longitude: 139.7671))
        XCTAssertEqual(asked.last, GeoPoint(latitude: 35.683, longitude: 139.769))
    }

    func testACellWithoutAZoneIsNotReadAgain() {
        var reads: Int = 0
        var cells = OfflineZoneCells { (_: GeoPoint) -> String? in
            reads += 1
            return nil
        }
        // Open sea, far from any coast.
        XCTAssertNil(cells.zone(at: GeoPoint(latitude: -30.00001, longitude: -140.00002)))
        XCTAssertNil(cells.zone(at: GeoPoint(latitude: -30.00002, longitude: -140.00001)))
        XCTAssertEqual(reads, 1)
    }

    /// North and south, east and west of the same numbers are four cells.
    func testCellsAcrossTheEquatorAndTheMeridianStayApart() {
        var asked: [GeoPoint] = []
        var cells = OfflineZoneCells { (point: GeoPoint) -> String? in
            asked.append(point)
            return "\(point.latitude),\(point.longitude)"
        }
        let points: [GeoPoint] = [
            GeoPoint(latitude: 0.5, longitude: 120.0),
            GeoPoint(latitude: -0.5, longitude: 120.0),
            GeoPoint(latitude: 0.5, longitude: -120.0),
            GeoPoint(latitude: -0.5, longitude: -120.0)
        ]
        let zones: [String?] = points.map { (point: GeoPoint) -> String? in cells.zone(at: point) }
        XCTAssertEqual(asked, points)
        XCTAssertEqual(Set(zones.compactMap { $0 }).count, 4)
    }

    /// Whatever the reader says is kept per cell, "open sea" included.
    func testACellKeepsWhatTheReaderSays() {
        enum Answer: Equatable {
            case zone(String)
            case sea
        }
        var reads: Int = 0
        var cells = OfflineZoneCells { (point: GeoPoint) -> Answer? in
            reads += 1
            return point.longitude < 0 ? .sea : .zone("Asia/Tokyo")
        }
        XCTAssertEqual(cells.zone(at: GeoPoint(latitude: 0.0, longitude: -150.0)), .sea)
        XCTAssertEqual(cells.zone(at: GeoPoint(latitude: 0.00001, longitude: -150.00001)), .sea)
        XCTAssertEqual(cells.zone(at: GeoPoint(latitude: 35.0, longitude: 139.0)), .zone("Asia/Tokyo"))
        XCTAssertEqual(reads, 2)
    }

    /// With the shipped map, a cell gives the zone of the place itself at
    /// public landmarks, a few hundred metres from a cell's centre.
    func testTheShippedMapGivesEachLandmarkItsOwnZone() throws {
        let places: OfflinePlaces = try XCTUnwrap(OfflinePlaces(folder: Self.folder), "The offline data did not load")
        var cells = OfflineZoneCells { (point: GeoPoint) -> String? in places.timeZoneIdentifier(at: point) }
        let landmarks: [(point: GeoPoint, zone: String)] = [
            (GeoPoint(latitude: 35.6586, longitude: 139.7454), "Asia/Tokyo"), // Tokyo Tower
            (GeoPoint(latitude: 31.2397, longitude: 121.4998), "Asia/Shanghai"), // the Bund
            (GeoPoint(latitude: 52.5163, longitude: 13.3777), "Europe/Berlin"), // Brandenburg Gate
            (GeoPoint(latitude: 40.6892, longitude: -74.0445), "America/New_York"), // Statue of Liberty
            (GeoPoint(latitude: -33.8568, longitude: 151.2153), "Australia/Sydney") // Sydney Opera House
        ]
        for landmark in landmarks {
            XCTAssertEqual(cells.zone(at: landmark.point), landmark.zone, "\(landmark.point)")
            XCTAssertEqual(places.timeZoneIdentifier(at: landmark.point), landmark.zone, "\(landmark.point)")
        }
    }

    /// The shipped map reaches over territorial waters: two kilometres off a
    /// public beach in Barcelona is still Spain's zone, so a photo from a
    /// beach or a harbour never counts as open sea; the middle of the Pacific
    /// has no zone.
    func testTheShippedMapReachesOverTheCoastButNotOpenSea() throws {
        let places: OfflinePlaces = try XCTUnwrap(OfflinePlaces(folder: Self.folder), "The offline data did not load")
        XCTAssertEqual(places.timeZoneIdentifier(at: GeoPoint(latitude: 41.3672, longitude: 2.2092)), "Europe/Madrid")
        XCTAssertNil(places.timeZoneIdentifier(at: GeoPoint(latitude: 0.0, longitude: -150.0)))
    }

    /// macos/Sources/Moments/Resources/OfflinePlaces, from this file in
    /// macos/MomentsCore/Tests/MomentsCoreTests/Places.
    private static let folder: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appending(path: "Sources/Moments/Resources/OfflinePlaces")
}
