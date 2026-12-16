import Foundation
import XCTest
@testable import MomentsCore

final class WeatherRequestTests: XCTestCase {
    private struct MockDayCandidate: Equatable {
        let label: String
        let date: Date
    }

    private func utcDate(_ iso: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return try XCTUnwrap(formatter.date(from: iso), "Invalid ISO date: \(iso)")
    }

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

    func testRequestCarriesOnlyCoarseCoordinateAndPureUTCMidnightWindowZeroExactGPSOrEXIF() throws {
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

        // Pure UTC midnight 48-hour window [day-1 00:00:00Z, day+1 00:00:00Z).
        XCTAssertEqual(request.endDate.timeIntervalSince(request.startDate), 2 * 86_400, accuracy: 1e-6)
        XCTAssertEqual(Int(request.startDate.timeIntervalSince1970) % 86_400, 0)
        XCTAssertEqual(Int(request.endDate.timeIntervalSince1970) % 86_400, 0)
        XCTAssertEqual(WeatherQueryKey.utcDayKey(for: request.startDate), "2024-06-14")
        XCTAssertEqual(WeatherQueryKey.utcDayKey(for: request.endDate), "2024-06-16")
        XCTAssertNotEqual(request.startDate, captureDate)

        // Encode payload and verify exact allowed JSON schema and zero exact GPS / EXIF leakage.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(request)
        let jsonString = try XCTUnwrap(String(data: data, encoding: .utf8))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(Set(object.keys), ["key", "startDate", "endDate"])
        XCTAssertEqual(object["startDate"] as? String, "2024-06-14T00:00:00Z")
        XCTAssertEqual(object["endDate"] as? String, "2024-06-16T00:00:00Z")
        let keyObject = try XCTUnwrap(object["key"] as? [String: Any])
        XCTAssertEqual(Set(keyObject.keys), ["coordinate", "dayKey"])
        let coordObject = try XCTUnwrap(keyObject["coordinate"] as? [String: Any])
        XCTAssertEqual(Set(coordObject.keys), ["latitudeTenths", "longitudeTenths"])

        // Exact GPS digits, sub-day time, and EXIF/metadata tokens must never appear.
        for forbidden in ["48.858", "2.294", "14:37:42", "exif", "EXIF", "filename", "place", "person", "camera", "model", "image"] {
            XCTAssertFalse(jsonString.contains(forbidden), "Outbound WeatherRequest must not contain \(forbidden)")
        }
    }

    func testDayKeyAcrossTimeZonesDateLineAndDST() throws {
        // 2024-06-15T11:30:00Z:
        // - UTC-12 (Baker Island): 2024-06-14 23:30 -> 2024-06-14
        // - UTC-7  (LA):           2024-06-15 04:30 -> 2024-06-15
        // - UTC+0  (UTC):          2024-06-15 11:30 -> 2024-06-15
        // - UTC+1  (Casablanca):   2024-06-15 12:30 -> 2024-06-15
        // - UTC+2  (Berlin CEST):  2024-06-15 13:30 -> 2024-06-15
        // - UTC+5:45 (Kathmandu):  2024-06-15 17:15 -> 2024-06-15
        // - UTC+8  (Shanghai):     2024-06-15 19:30 -> 2024-06-15
        // - UTC+9  (Tokyo):        2024-06-15 20:30 -> 2024-06-15
        // - UTC+12 (Auckland):     2024-06-15 23:30 -> 2024-06-15
        // - UTC+14 (Kiritimati):   2024-06-16 01:30 -> 2024-06-16
        let instant = try utcDate("2024-06-15T11:30:00Z")
        let cases: [(Int, String)] = [
            (-12 * 3_600, "2024-06-14"),
            (-7 * 3_600, "2024-06-15"),
            (0, "2024-06-15"),
            (1 * 3_600, "2024-06-15"),
            (2 * 3_600, "2024-06-15"),
            (5 * 3_600 + 45 * 60, "2024-06-15"),
            (8 * 3_600, "2024-06-15"),
            (9 * 3_600, "2024-06-15"),
            (12 * 3_600, "2024-06-15"),
            (14 * 3_600, "2024-06-16"),
        ]
        for (offset, expectedDay) in cases {
            let tz = try XCTUnwrap(TimeZone(secondsFromGMT: offset))
            let req = try XCTUnwrap(WeatherRequest.make(latitude: 10.0, longitude: 20.0, captureDate: instant, timeZone: tz))
            XCTAssertEqual(req.key.dayKey, expectedDay, "Wrong dayKey for offset \(offset)s")
        }

        // DST transition in Europe/Berlin: 2024-03-31 00:30 CET (+1) = 2024-03-30T23:30Z -> 2024-03-31.
        let berlin = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        let springForward = try utcDate("2024-03-30T23:30:00Z")
        let springReq = try XCTUnwrap(WeatherRequest.make(latitude: 52.52, longitude: 13.405, captureDate: springForward, timeZone: berlin))
        XCTAssertEqual(springReq.key.dayKey, "2024-03-31")
    }

    func testUTCDayWindowEnclosesLocalMidnightAcrossAllOffsetsAndStaysPureUTCMidnight() throws {
        let coord = try XCTUnwrap(CoarseGeoCoordinate(latitude: 0.0, longitude: 0.0))
        let key = try XCTUnwrap(WeatherQueryKey(coordinate: coord, dayKey: "2024-06-15"))
        let window = try XCTUnwrap(key.utcDayWindow)

        // Endpoints must always be pure UTC midnight.
        XCTAssertEqual(Int(window.start.timeIntervalSince1970) % 86_400, 0)
        XCTAssertEqual(Int(window.end.timeIntervalSince1970) % 86_400, 0)
        XCTAssertEqual(window.end.timeIntervalSince(window.start), 2 * 86_400, accuracy: 1e-6)

        // Every earth timezone offset from UTC-12 to UTC+14 (including fractional offsets).
        let offsetsSeconds = [
            -12 * 3_600,
            -9 * 3_600 - 30 * 60,
            -7 * 3_600,
            0,
            1 * 3_600,
            2 * 3_600,
            5 * 3_600 + 45 * 60,
            8 * 3_600,
            9 * 3_600,
            12 * 3_600 + 45 * 60,
            14 * 3_600,
        ]
        for offset in offsetsSeconds {
            let tz = try XCTUnwrap(TimeZone(secondsFromGMT: offset))
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = tz
            let localMidnight = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 6, day: 15, hour: 0, minute: 0, second: 0)))
            let t = localMidnight.timeIntervalSince1970
            XCTAssertGreaterThanOrEqual(t, window.start.timeIntervalSince1970, "Local midnight before window for offset \(offset)s")
            XCTAssertLessThan(t, window.end.timeIntervalSince1970, "Local midnight at/after window end for offset \(offset)s")
        }
    }

    func testSelectMatchingDayAcrossTimeZonesDateLineDSTAndUnmatched() throws {
        let coord = try XCTUnwrap(CoarseGeoCoordinate(latitude: 35.7, longitude: 139.7))
        let key = try XCTUnwrap(WeatherQueryKey(coordinate: coord, dayKey: "2024-06-15"))

        // Helper verifying exact match when WeatherKit returns [day-1, day, day+1] in local midnights.
        func verifyZone(name: String, tz: TimeZone, prevISO: String, targetISO: String, nextISO: String) throws {
            let candidates = [
                MockDayCandidate(label: "prev", date: try utcDate(prevISO)),
                MockDayCandidate(label: "target", date: try utcDate(targetISO)),
                MockDayCandidate(label: "next", date: try utcDate(nextISO)),
            ]
            let picked = key.selectMatchingDay(from: candidates, date: \.date, in: tz)
            XCTAssertEqual(picked?.label, "target", "Failed to select target day for \(name)")

            // When forecast lacks the target day, must return nil (never fall back to first).
            let withoutTarget = [candidates[0], candidates[2]]
            XCTAssertNil(key.selectMatchingDay(from: withoutTarget, date: \.date, in: tz), "Must not fall back to wrong day for \(name)")
        }

        // UTC-12 (Baker Island)
        try verifyZone(
            name: "UTC-12",
            tz: try XCTUnwrap(TimeZone(secondsFromGMT: -12 * 3_600)),
            prevISO: "2024-06-14T12:00:00Z",
            targetISO: "2024-06-15T12:00:00Z",
            nextISO: "2024-06-16T12:00:00Z"
        )
        // UTC
        try verifyZone(
            name: "UTC",
            tz: try XCTUnwrap(TimeZone(secondsFromGMT: 0)),
            prevISO: "2024-06-14T00:00:00Z",
            targetISO: "2024-06-15T00:00:00Z",
            nextISO: "2024-06-16T00:00:00Z"
        )
        // UTC+1 (Casablanca / London BST)
        try verifyZone(
            name: "UTC+1",
            tz: try XCTUnwrap(TimeZone(secondsFromGMT: 1 * 3_600)),
            prevISO: "2024-06-13T23:00:00Z",
            targetISO: "2024-06-14T23:00:00Z",
            nextISO: "2024-06-15T23:00:00Z"
        )
        // UTC+2 (Berlin summer)
        try verifyZone(
            name: "UTC+2",
            tz: try XCTUnwrap(TimeZone(secondsFromGMT: 2 * 3_600)),
            prevISO: "2024-06-13T22:00:00Z",
            targetISO: "2024-06-14T22:00:00Z",
            nextISO: "2024-06-15T22:00:00Z"
        )
        // UTC+8 (Shanghai / Beijing)
        try verifyZone(
            name: "UTC+8",
            tz: try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3_600)),
            prevISO: "2024-06-13T16:00:00Z",
            targetISO: "2024-06-14T16:00:00Z",
            nextISO: "2024-06-15T16:00:00Z"
        )
        // UTC+9 (Tokyo)
        try verifyZone(
            name: "UTC+9",
            tz: try XCTUnwrap(TimeZone(secondsFromGMT: 9 * 3_600)),
            prevISO: "2024-06-13T15:00:00Z",
            targetISO: "2024-06-14T15:00:00Z",
            nextISO: "2024-06-15T15:00:00Z"
        )
        // UTC+14 (Kiritimati, date-line east)
        try verifyZone(
            name: "UTC+14",
            tz: try XCTUnwrap(TimeZone(secondsFromGMT: 14 * 3_600)),
            prevISO: "2024-06-13T10:00:00Z",
            targetISO: "2024-06-14T10:00:00Z",
            nextISO: "2024-06-15T10:00:00Z"
        )

        // Berlin DST spring-forward (2024-03-31) and fall-back (2024-10-27).
        let berlin = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        let springKey = try XCTUnwrap(WeatherQueryKey(coordinate: coord, dayKey: "2024-03-31"))
        let springCandidates = [
            MockDayCandidate(label: "mar30", date: try utcDate("2024-03-29T23:00:00Z")),
            MockDayCandidate(label: "mar31", date: try utcDate("2024-03-30T23:00:00Z")),
            MockDayCandidate(label: "apr01", date: try utcDate("2024-03-31T22:00:00Z")),
        ]
        XCTAssertEqual(springKey.selectMatchingDay(from: springCandidates, date: \.date, in: berlin)?.label, "mar31")

        let fallKey = try XCTUnwrap(WeatherQueryKey(coordinate: coord, dayKey: "2024-10-27"))
        let fallCandidates = [
            MockDayCandidate(label: "oct26", date: try utcDate("2024-10-25T22:00:00Z")),
            MockDayCandidate(label: "oct27", date: try utcDate("2024-10-26T22:00:00Z")),
            MockDayCandidate(label: "oct28", date: try utcDate("2024-10-27T23:00:00Z")),
        ]
        XCTAssertEqual(fallKey.selectMatchingDay(from: fallCandidates, date: \.date, in: berlin)?.label, "oct27")

        // Empty forecast always returns nil.
        XCTAssertNil(key.selectMatchingDay(from: [MockDayCandidate](), date: \.date, in: berlin))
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
