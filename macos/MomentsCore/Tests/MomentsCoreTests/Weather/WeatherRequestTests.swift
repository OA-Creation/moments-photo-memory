import Foundation
import XCTest
@testable import MomentsCore

final class WeatherRequestTests: XCTestCase {
    func testCoordinateTruncatesToTenKilometerGrid() throws {
        // Two distinct exact coordinates inside the same 0.1-degree (~11 km) cell.
        let a = try XCTUnwrap(CoarseGeoCoordinate(latitude: 35.6762193, longitude: 139.6503421))
        let b = try XCTUnwrap(CoarseGeoCoordinate(latitude: 35.7219844, longitude: 139.7441009))
        let c = try XCTUnwrap(CoarseGeoCoordinate(latitude: 35.8123456, longitude: 139.7441009))

        XCTAssertEqual(a, b)
        XCTAssertEqual(a.latitudeTenths, 357)
        XCTAssertEqual(a.longitudeTenths, 1397)
        XCTAssertEqual(a.latitude, 35.7, accuracy: 1e-9)
        XCTAssertEqual(a.longitude, 139.7, accuracy: 1e-9)
        XCTAssertEqual(a.gridKey, "35.7_139.7")

        // Rounding error never exceeds 0.05 degrees (~5.5 km).
        XCTAssertLessThanOrEqual(abs(a.latitude - 35.6762193), 0.05 + 1e-9)
        XCTAssertLessThanOrEqual(abs(a.longitude - 139.6503421), 0.05 + 1e-9)

        // Crossing into the next 0.1-degree cell yields a different grid key.
        XCTAssertNotEqual(a, c)
        XCTAssertEqual(c.gridKey, "35.8_139.7")
    }

    func testCoordinateBoundaryAndInvalidInputs() throws {
        XCTAssertNil(CoarseGeoCoordinate(latitude: .nan, longitude: 0))
        XCTAssertNil(CoarseGeoCoordinate(latitude: 0, longitude: .infinity))
        XCTAssertNil(CoarseGeoCoordinate(latitude: -90.001, longitude: 0))
        XCTAssertNil(CoarseGeoCoordinate(latitude: 90.001, longitude: 0))
        XCTAssertNil(CoarseGeoCoordinate(latitude: 0, longitude: -180.001))
        XCTAssertNil(CoarseGeoCoordinate(latitude: 0, longitude: 180.001))

        // Negative zero normalizes to 0.0.
        let nearZero = try XCTUnwrap(CoarseGeoCoordinate(latitude: -0.01, longitude: -0.04))
        XCTAssertEqual(nearZero.gridKey, "0.0_0.0")

        // Antimeridian (-180.0 and +180.0) normalize to the same cell.
        let west = try XCTUnwrap(CoarseGeoCoordinate(latitude: 12.34, longitude: -179.98))
        let east = try XCTUnwrap(CoarseGeoCoordinate(latitude: 12.31, longitude: 179.97))
        XCTAssertEqual(west, east)
        XCTAssertEqual(west.gridKey, "12.3_180.0")
    }

    func testRequestCarriesOnlyCoarseCoordinateAndDayWindowZeroExactGPSOrEXIF() throws {
        let exactLatitude = 48.8583701
        let exactLongitude = 2.2944813
        let captureDate = Date(timeIntervalSince1970: 1_718_462_262) // 2024-06-15T14:37:42Z
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))

        let request = try XCTUnwrap(
            WeatherRequest.make(
                latitude: exactLatitude,
                longitude: exactLongitude,
                captureDate: captureDate,
                timeZone: utc
            )
        )

        XCTAssertEqual(request.key.coordinate.latitude, 48.9, accuracy: 1e-9)
        XCTAssertEqual(request.key.coordinate.longitude, 2.3, accuracy: 1e-9)
        XCTAssertEqual(request.key.dayKey, "2024-06-15")
        XCTAssertEqual(request.key.storageKey, "2024-06-15_48.9_2.3")
        XCTAssertEqual(request.endDate.timeIntervalSince(request.startDate), 86_400, accuracy: 1e-6)

        // Sub-day timestamp (14:37:42) is stripped to UTC midnight bounds.
        XCTAssertNotEqual(request.startDate, captureDate)
        XCTAssertEqual(WeatherQueryKey.utcDayKey(for: request.startDate), "2024-06-15")
        XCTAssertEqual(WeatherQueryKey.utcDayKey(for: request.endDate), "2024-06-16")

        // Encode payload and verify exact allowed JSON schema and zero exact GPS / EXIF leakage.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(request)
        let jsonString = try XCTUnwrap(String(data: data, encoding: .utf8))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(Set(object.keys), ["key", "startDate", "endDate"])
        let keyObject = try XCTUnwrap(object["key"] as? [String: Any])
        XCTAssertEqual(Set(keyObject.keys), ["coordinate", "dayKey"])
        let coordObject = try XCTUnwrap(keyObject["coordinate"] as? [String: Any])
        XCTAssertEqual(Set(coordObject.keys), ["latitudeTenths", "longitudeTenths"])

        // Exact GPS digits, sub-day time, and EXIF/metadata tokens must never appear.
        for forbidden in ["48.858", "2.294", "14:37:42", "exif", "EXIF", "filename", "place", "person", "camera", "model", "image"] {
            XCTAssertFalse(jsonString.contains(forbidden), "Outbound WeatherRequest must not contain \(forbidden)")
        }
    }

    func testDayKeyRespectsCaptureTimeZone() throws {
        // 2024-06-15T20:00:00Z is June 16 in Tokyo (UTC+9) and June 15 in Los Angeles (UTC-7).
        let instant = Date(timeIntervalSince1970: 1_718_481_600)
        let tokyo = try XCTUnwrap(TimeZone(secondsFromGMT: 9 * 3_600))
        let la = try XCTUnwrap(TimeZone(secondsFromGMT: -7 * 3_600))

        let tokyoReq = try XCTUnwrap(WeatherRequest.make(latitude: 35.68, longitude: 139.76, captureDate: instant, timeZone: tokyo))
        let laReq = try XCTUnwrap(WeatherRequest.make(latitude: 34.05, longitude: -118.24, captureDate: instant, timeZone: la))

        XCTAssertEqual(tokyoReq.key.dayKey, "2024-06-16")
        XCTAssertEqual(laReq.key.dayKey, "2024-06-15")
    }

    func testWeatherQueryKeyRejectsMalformedDayKeys() throws {
        let coord = try XCTUnwrap(CoarseGeoCoordinate(latitude: 0.0, longitude: 0.0))
        XCTAssertNil(WeatherQueryKey(coordinate: coord, dayKey: "2024-02-30"))
        XCTAssertNil(WeatherQueryKey(coordinate: coord, dayKey: "2024/06/15"))
        XCTAssertNil(WeatherQueryKey(coordinate: coord, dayKey: "not-a-date"))
        XCTAssertNotNil(WeatherQueryKey(coordinate: coord, dayKey: "2024-02-29"))
    }

    func testConditionKindMapsAllAppleWeatherConditions() {
        let expected: [(String, WeatherConditionKind)] = [
            ("clear", .clear),
            ("mostlyClear", .mostlyClear),
            ("partlyCloudy", .partlyCloudy),
            ("cloudy", .cloudy),
            ("mostlyCloudy", .cloudy),
            ("foggy", .foggy),
            ("haze", .hazy),
            ("smoky", .hazy),
            ("blowingDust", .hazy),
            ("breezy", .windy),
            ("windy", .windy),
            ("drizzle", .lightRain),
            ("sunShowers", .lightRain),
            ("rain", .rain),
            ("heavyRain", .heavyRain),
            ("freezingDrizzle", .freezingRain),
            ("freezingRain", .freezingRain),
            ("isolatedThunderstorms", .thunderstorms),
            ("scatteredThunderstorms", .thunderstorms),
            ("thunderstorms", .thunderstorms),
            ("strongStorms", .thunderstorms),
            ("tropicalStorm", .thunderstorms),
            ("hurricane", .thunderstorms),
            ("flurries", .lightSnow),
            ("sunFlurries", .lightSnow),
            ("snow", .snow),
            ("blowingSnow", .snow),
            ("heavySnow", .heavySnow),
            ("blizzard", .heavySnow),
            ("sleet", .sleet),
            ("wintryMix", .sleet),
            ("hail", .hail),
            ("hot", .hot),
            ("frigid", .frigid),
        ]
        for (raw, kind) in expected {
            XCTAssertEqual(WeatherConditionKind(appleConditionRawValue: raw), kind, "Unexpected mapping for \(raw)")
        }
        for kind in WeatherConditionKind.allCases {
            XCTAssertFalse(kind.defaultSymbolName.isEmpty)
        }
    }

    func testDayWeatherSnapshotRepresentativeCelsiusAndFallbackSymbol() throws {
        let coord = try XCTUnwrap(CoarseGeoCoordinate(latitude: 35.7, longitude: 139.7))
        let key = try XCTUnwrap(WeatherQueryKey(coordinate: coord, dayKey: "2024-06-15"))
        let snapshot = DayWeatherSnapshot(
            key: key,
            conditionKind: .lightRain,
            symbolName: "   ",
            highCelsius: 19.0,
            lowCelsius: 13.0
        )
        XCTAssertEqual(snapshot.representativeCelsius, 16)
        XCTAssertEqual(snapshot.symbolName, "cloud.drizzle")
    }
}
