import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Verifies V2-A4/V2-A5/V2-A6 place hierarchy & Footprints map consistency:
/// - Non-inverted province/city hierarchy in `CoreLocationImportGeocoder.makeResult`
/// - `0.02°` border separation in `FootprintsGeocodeCache` + legacy `0.1°` read compatibility
/// - User `Place.correctedName` / `PlaceOverride` priority in `FootprintsCitySummary`
///   within the full 25 km city cluster radius (not 1.5 km).
@MainActor
final class FootprintsAndPlaceHierarchyV2Tests: XCTestCase {
    func testImportGeocoderDoesNotInvertProvinceUnderCity() {
        // US: California must NOT be written into `area` below San Francisco!
        let sf = CoreLocationImportGeocoder.makeResult(
            countryCode: "US",
            country: "United States",
            administrativeArea: "California",
            subAdministrativeArea: "San Francisco County",
            locality: "San Francisco",
            subLocality: "Mission District",
            areasOfInterest: ["Dolores Park"],
            name: "19th St & Dolores St",
            timeZoneIdentifier: "America/Los_Angeles"
        )
        XCTAssertEqual(sf.city, "San Francisco")
        XCTAssertEqual(sf.area, "Mission District")
        XCTAssertEqual(sf.spot, "Dolores Park")
        XCTAssertEqual(sf.country, "United States")

        // Without subLocality, `area` stays nil instead of falling back to state "California".
        let sfNoDistrict = CoreLocationImportGeocoder.makeResult(
            countryCode: "US",
            country: "United States",
            administrativeArea: "California",
            subAdministrativeArea: "San Francisco County",
            locality: "San Francisco",
            subLocality: nil,
            areasOfInterest: nil,
            name: "Ferry Building",
            timeZoneIdentifier: "America/Los_Angeles"
        )
        XCTAssertEqual(sfNoDistrict.city, "San Francisco")
        XCTAssertNil(sfNoDistrict.area, "Province/state must never be placed below city")
        XCTAssertEqual(sfNoDistrict.spot, "Ferry Building")

        // China province-level municipality (Chongqing): city = 重庆市, area = 渝中区
        let chongqing = CoreLocationImportGeocoder.makeResult(
            countryCode: "CN",
            country: "中国",
            administrativeArea: "重庆市",
            subAdministrativeArea: nil,
            locality: "渝中区",
            subLocality: nil,
            areasOfInterest: ["洪崖洞"],
            name: "沧白路",
            timeZoneIdentifier: "Asia/Shanghai"
        )
        XCTAssertEqual(chongqing.city, "重庆市")
        XCTAssertEqual(chongqing.area, "渝中区")
        XCTAssertEqual(chongqing.spot, "洪崖洞")
    }

    func testFootprintsCacheSeparatesBorderCitiesAt002DegreePrecision() {
        // Shenzhen vs Hong Kong Lo Wu (~7 km apart; collided under legacy 0.1°!)
        let shenzhen = GeoPoint(latitude: 22.543, longitude: 114.057)
        let hongKong = GeoPoint(latitude: 22.501, longitude: 114.127)
        XCTAssertNotEqual(FootprintsGeocodeCache.key(for: shenzhen), FootprintsGeocodeCache.key(for: hongKong))

        // Ceuta (Spain) vs Fnideq (Morocco) (~5 km apart)
        let ceuta = GeoPoint(latitude: 35.889, longitude: -5.319)
        let fnideq = GeoPoint(latitude: 35.850, longitude: -5.358)
        XCTAssertNotEqual(FootprintsGeocodeCache.key(for: ceuta), FootprintsGeocodeCache.key(for: fnideq))

        // Gibraltar vs La Línea (Spain) (~3 km apart)
        let gibraltar = GeoPoint(latitude: 36.140, longitude: -5.353)
        let laLinea = GeoPoint(latitude: 36.168, longitude: -5.348)
        XCTAssertNotEqual(FootprintsGeocodeCache.key(for: gibraltar), FootprintsGeocodeCache.key(for: laLinea))

        // Verify distinct entries survive cache round-trip without overwriting each other.
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("footprints-border-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let cache = FootprintsGeocodeCache(fileURL: cacheURL)
        cache.insert(FootprintsGeocodeResult(countryCode: "ES", countryName: "Spain", cityName: "Ceuta"), for: ceuta)
        cache.insert(FootprintsGeocodeResult(countryCode: "MA", countryName: "Morocco", cityName: "Fnideq"), for: fnideq)
        XCTAssertEqual(cache.result(for: ceuta)?.countryCode, "ES")
        XCTAssertEqual(cache.result(for: fnideq)?.countryCode, "MA")
    }

    func testFootprintsCitySummaryHonorsUserPlaceOverridesAndFoldsCityKeys() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let origin = Date(timeIntervalSince1970: 1_750_000_000)

        // Place located 10 km from the cluster centroid (outside old 1.5 km cap, inside 25 km city radius).
        let place = Place(id: "p-city", name: "Old Auto Name", kind: .city, latitude: 33.5731, longitude: -7.5898)
        let override = PlaceOverride(placeID: place.id, nameOverride: "卡萨布兰卡老城", place: place)
        let photoA = MediaItem(id: "a", captureDate: origin, latitude: 33.6630, longitude: -7.5898, place: place)
        let photoB = MediaItem(id: "b", captureDate: origin, latitude: 29.5630, longitude: 106.5516)
        let photoC = MediaItem(id: "c", captureDate: origin, latitude: 29.5800, longitude: 106.5600)
        [place].forEach(context.insert)
        context.insert(override)
        [photoA, photoB, photoC].forEach(context.insert)
        try context.save()

        let casaCluster = PlaceCluster(id: "c-casa", level: .city, stopIDs: ["a"], center: GeoPoint(latitude: 33.6630, longitude: -7.5898), firstDate: origin)
        let cqTradCluster = PlaceCluster(id: "c-cq-1", level: .city, stopIDs: ["b"], center: GeoPoint(latitude: 29.5630, longitude: 106.5516), firstDate: origin)
        let cqSimpCluster = PlaceCluster(id: "c-cq-2", level: .city, stopIDs: ["c"], center: GeoPoint(latitude: 29.5800, longitude: 106.5600), firstDate: origin)

        let geocoding: [String: FootprintsGeocodeResult] = [
            casaCluster.id: FootprintsGeocodeResult(countryCode: "MA", countryName: "Morocco", cityName: "Old Auto Name"),
            cqTradCluster.id: FootprintsGeocodeResult(countryCode: "CN", countryName: "China", cityName: "重慶市"),
            cqSimpCluster.id: FootprintsGeocodeResult(countryCode: "CN", countryName: "China", cityName: "重庆市"),
        ]

        let overrides = FootprintsCitySummary.userOverrides(
            for: [casaCluster, cqTradCluster, cqSimpCluster],
            items: [photoA, photoB, photoC],
            places: [place]
        )
        XCTAssertEqual(overrides[casaCluster.id], "卡萨布兰卡老城")

        let summaries = FootprintsCitySummary.build(
            clusters: [casaCluster, cqTradCluster, cqSimpCluster],
            geocoding: geocoding,
            placeOverrides: overrides
        )
        // Traditional "重慶市" and Simplified "重庆市" fold into ONE city; Casablanca shows user's rename!
        XCTAssertEqual(summaries.count, 2)
        XCTAssertTrue(summaries.contains { $0.name == "卡萨布兰卡老城" && $0.photoCount == 1 })
        XCTAssertTrue(summaries.contains { ($0.name == "重慶市" || $0.name == "重庆市") && $0.photoCount == 2 })
    }
}
