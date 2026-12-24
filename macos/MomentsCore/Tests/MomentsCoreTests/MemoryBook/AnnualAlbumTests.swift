import Foundation
import XCTest
@testable import MomentsCore

final class AnnualAlbumTests: XCTestCase {
    func testCaptionUsesCaptureDayAndAvailableChineseName() throws {
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-04-20T18:15:00Z"))
        for (alternative, expected) in [("苏州", "苏州"), ("", "Suzhou"), ("Soochow", "Suzhou")] {
            let place = AnnualAlbum.place(" Suzhou ", alternative: alternative)
            XCTAssertEqual(AnnualAlbum.caption(date: date, timeZone: zone, placeName: place, locale: Locale(identifier: "zh-Hans")),
                           "4 月 21 日 · \(expected)")
        }
        XCTAssertEqual(AnnualAlbum.place("苏州", alternative: "Suzhou"), "苏州")
        XCTAssertEqual(AnnualAlbum.caption(date: date, timeZone: zone, placeName: nil, locale: Locale(identifier: "en_US")), "Apr 21")
    }
}
