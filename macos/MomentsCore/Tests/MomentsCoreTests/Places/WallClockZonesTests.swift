import Foundation
import XCTest
@testable import MomentsCore

/// The zone an import reads a camera's wall-clock time in (`WallClockZones`),
/// with and without review item 15's switch, which lets a photo without a
/// place of its own take the zone of a photo its own position placed.
/// Synthetic photos on 2026-01-15; wall-clock times are written as UTC.
final class WallClockZonesTests: XCTestCase {
    private let fallback = "America/New_York"

    // MARK: - As before the switch

    func testAPhotoBorrowsTheNearestKnownZoneOrFallsBackAsAGuess() {
        let looked: WallClockZones.Photo = Self.camera("a", 13, known: "Asia/Tokyo")
        let beside: WallClockZones.Photo = Self.camera("b", 13.5)
        for lends in [false, true] {
            let choices = WallClockZones.choose([looked, beside], fallback: fallback, lendsPlacedZones: lends)
            XCTAssertEqual(choices["a"], WallClockZones.Choice(identifier: "Asia/Tokyo", isGuess: false))
            XCTAssertEqual(choices["b"], WallClockZones.Choice(identifier: "Asia/Tokyo", isGuess: false), "Lent for certain")
            let alone = WallClockZones.choose([Self.camera("c", 13)], fallback: fallback, lendsPlacedZones: lends)
            XCTAssertEqual(alone["c"], WallClockZones.Choice(identifier: fallback, isGuess: true))
        }
    }

    func testAtSeaTheNauticalZoneComesAfterALentOne() {
        let atSea: WallClockZones.Photo = Self.camera("s", 13, sea: "Etc/GMT-9")
        let alone = WallClockZones.choose([atSea], fallback: fallback, lendsPlacedZones: true)
        XCTAssertEqual(alone["s"], WallClockZones.Choice(identifier: "Etc/GMT-9", isGuess: true))
        let lent = WallClockZones.choose([Self.camera("k", 12, known: "Asia/Tokyo"), atSea], fallback: fallback, lendsPlacedZones: true)
        XCTAssertEqual(lent["s"], WallClockZones.Choice(identifier: "Asia/Tokyo", isGuess: false))
    }

    func testAMapZoneIsAGuessUnlessALentZoneHasTheSameClock() {
        // An iPhone photo with its own offset: 12:00 at +09:00 is 03:00 UTC.
        let phone: WallClockZones.Photo = Self.phone("p", moment: Self.time(3), zone: Self.plusNine)
        let tokyo = WallClockZones.choose([phone, Self.camera("x", 12.2, map: "Asia/Tokyo")], fallback: fallback, lendsPlacedZones: true)
        XCTAssertEqual(tokyo["x"], WallClockZones.Choice(identifier: Self.plusNine, isGuess: false))
        XCTAssertNil(tokyo["p"], "A photo with its own moment is not chosen for")
        let shanghai = WallClockZones.choose([phone, Self.camera("x", 12.2, map: "Asia/Shanghai")], fallback: fallback, lendsPlacedZones: true)
        XCTAssertEqual(shanghai["x"], WallClockZones.Choice(identifier: "Asia/Shanghai", isGuess: true))
        let alone = WallClockZones.choose([Self.camera("x", 12.2, map: "Asia/Shanghai")], fallback: fallback, lendsPlacedZones: true)
        XCTAssertEqual(alone["x"], WallClockZones.Choice(identifier: "Asia/Shanghai", isGuess: true))
    }

    // MARK: - Review item 15: lent by a placed photo

    func testAPhotoWithoutAPlaceTakesTheZoneOfThePlacedPhotoNearestInTime() {
        let photos: [WallClockZones.Photo] = [
            Self.camera("x", 13, map: "Asia/Tokyo"),
            Self.camera("y", 13 + 20.0 / 60),
            Self.camera("z", 20, map: "Asia/Shanghai"),
            Self.camera("w", 19)
        ]
        let on = WallClockZones.choose(photos, fallback: fallback, lendsPlacedZones: true)
        XCTAssertEqual(on["y"], WallClockZones.Choice(identifier: "Asia/Tokyo", isGuess: true))
        XCTAssertEqual(on["w"], WallClockZones.Choice(identifier: "Asia/Shanghai", isGuess: true), "Nearer the later photo")
        let off = WallClockZones.choose(photos, fallback: fallback, lendsPlacedZones: false)
        XCTAssertEqual(off["y"], WallClockZones.Choice(identifier: fallback, isGuess: true), "Without the switch, as before")
        XCTAssertEqual(off["w"], WallClockZones.Choice(identifier: fallback, isGuess: true))
    }

    func testAPhotoAtSeaLendsItsNauticalZone() {
        let photos: [WallClockZones.Photo] = [Self.camera("s", 13, sea: "Etc/GMT-9"), Self.camera("y", 13.5)]
        let on = WallClockZones.choose(photos, fallback: fallback, lendsPlacedZones: true)
        XCTAssertEqual(on["y"], WallClockZones.Choice(identifier: "Etc/GMT-9", isGuess: true))
    }

    /// A placed photo lends the zone it ended up with: a zone lent to it for
    /// certain (the map's has the same clock, or it is out at sea) counts as
    /// certain, five minutes from the photo without a place, and beats the
    /// map's guess at 20:00, which the iPhone photo at 09:00 alone would not.
    func testAPlacedPhotoLendsTheZoneItEndedUpWith() {
        // 09:00 at +09:00 is 00:00 UTC.
        let phone: WallClockZones.Photo = Self.phone("p", moment: Self.time(0), zone: Self.plusNine)
        let unplaced: WallClockZones.Photo = Self.camera("y", 15 + 5.0 / 60)
        let later: WallClockZones.Photo = Self.camera("z", 20, map: "Asia/Shanghai")
        let sameClock = WallClockZones.choose([phone, Self.camera("x", 15, map: "Asia/Tokyo"), unplaced, later], fallback: fallback, lendsPlacedZones: true)
        XCTAssertEqual(sameClock["x"], WallClockZones.Choice(identifier: Self.plusNine, isGuess: false))
        XCTAssertEqual(sameClock["z"], WallClockZones.Choice(identifier: "Asia/Shanghai", isGuess: true))
        XCTAssertEqual(sameClock["y"], WallClockZones.Choice(identifier: Self.plusNine, isGuess: false))
        let atSea = WallClockZones.choose([phone, Self.camera("x", 15, sea: "Etc/GMT-10"), unplaced, later], fallback: fallback, lendsPlacedZones: true)
        XCTAssertEqual(atSea["x"], WallClockZones.Choice(identifier: Self.plusNine, isGuess: false))
        XCTAssertEqual(atSea["y"], WallClockZones.Choice(identifier: Self.plusNine, isGuess: false))
        let withoutX = WallClockZones.choose([phone, unplaced, later], fallback: fallback, lendsPlacedZones: true)
        XCTAssertEqual(withoutX["y"], WallClockZones.Choice(identifier: "Asia/Shanghai", isGuess: true), "The iPhone photo alone is farther than the map's guess")
    }

    func testAKnownZoneAsNearAsAPlacedOneWins() {
        let photos: [WallClockZones.Photo] = [
            Self.camera("k", 12, known: "Asia/Tokyo"),
            Self.camera("y", 13),
            Self.camera("x", 14, map: "Asia/Shanghai")
        ]
        let choices = WallClockZones.choose(photos, fallback: fallback, lendsPlacedZones: true)
        XCTAssertEqual(choices["x"], WallClockZones.Choice(identifier: "Asia/Shanghai", isGuess: true))
        XCTAssertEqual(choices["y"], WallClockZones.Choice(identifier: "Asia/Tokyo", isGuess: false))
    }

    /// 12:05 on the camera, five minutes after an iPhone photo taken at 12:00
    /// in Tokyo (03:00 UTC), and hours before a placed photo at 20:00: the
    /// iPhone's zone is nearer, counted from its wall-clock time.
    func testAKnownZoneFromAPhotosOwnOffsetCountsFromItsWallClockTime() {
        let photos: [WallClockZones.Photo] = [
            Self.phone("p", moment: Self.time(3), zone: Self.plusNine),
            Self.camera("y", 12 + 5.0 / 60),
            Self.camera("x", 20, map: "Asia/Shanghai")
        ]
        let choices = WallClockZones.choose(photos, fallback: fallback, lendsPlacedZones: true)
        XCTAssertEqual(choices["y"], WallClockZones.Choice(identifier: Self.plusNine, isGuess: false))
    }

    func testWithNothingPlacedAPhotoIsChosenAsBefore() {
        let photos: [WallClockZones.Photo] = [
            Self.phone("p", moment: Self.time(3), zone: Self.plusNine),
            Self.camera("k", 20, known: "Asia/Shanghai"),
            Self.camera("y", 12 + 5.0 / 60)
        ]
        let on = WallClockZones.choose(photos, fallback: fallback, lendsPlacedZones: true)
        let off = WallClockZones.choose(photos, fallback: fallback, lendsPlacedZones: false)
        XCTAssertEqual(on, off)
    }

    // MARK: - Helpers of the rules

    func testTheNearestEntryPrefersTheSmallerIdentifierOnATie() {
        let entries: [(date: Date, identifier: String)] = WallClockZones.sorted([
            (date: Self.time(10), identifier: "B"),
            (date: Self.time(10), identifier: "A"),
            (date: Self.time(12), identifier: "C")
        ])
        XCTAssertEqual(WallClockZones.nearestEntry(in: entries, to: Self.time(11))?.identifier, "A")
        XCTAssertEqual(WallClockZones.nearestEntry(in: entries, to: Self.time(11))?.gap, 3_600)
        XCTAssertEqual(WallClockZones.nearestEntry(in: entries, to: Self.time(10))?.identifier, "A")
        XCTAssertEqual(WallClockZones.nearestEntry(in: entries, to: Self.time(11.5))?.identifier, "C")
        XCTAssertNil(WallClockZones.nearestEntry(in: [], to: Self.time(11)))
    }

    func testAWallClockTimeIsReadInTheZone() throws {
        let tokyo: TimeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        XCTAssertEqual(WallClockZones.read(Self.time(12), in: tokyo), Self.time(3))
    }

    func testSameClockReadsHalfHourZonesAndSummerTime() throws {
        let january: Date = Self.time(12)
        let july: Date = january.addingTimeInterval(181 * 86_400)
        let plusOne: String = try XCTUnwrap(TimeZone(secondsFromGMT: 3_600)).identifier
        let plusFiveThirty: String = try XCTUnwrap(TimeZone(secondsFromGMT: 19_800)).identifier
        XCTAssertTrue(WallClockZones.sameClock("Asia/Kolkata", plusFiveThirty, at: july))
        XCTAssertTrue(WallClockZones.sameClock("Europe/Berlin", plusOne, at: january))
        XCTAssertFalse(WallClockZones.sameClock("Europe/Berlin", plusOne, at: july), "Berlin is on summer time in July")
        XCTAssertFalse(WallClockZones.sameClock("Asia/Tokyo", "Not/A_Zone", at: july))
        XCTAssertTrue(WallClockZones.sameClock("Europe/Berlin", plusOne, wallClock: january))
        XCTAssertFalse(WallClockZones.sameClock("Europe/Berlin", plusOne, wallClock: july))
    }

    // MARK: - Photos

    private static let plusNine: String = TimeZone(secondsFromGMT: 9 * 3_600)?.identifier ?? "GMT+0900"

    /// `hours` after 2026-01-15 00:00 UTC.
    private static func time(_ hours: Double) -> Date {
        Date(timeIntervalSince1970: 1_768_435_200 + hours * 3_600)
    }

    /// A camera photo whose wall-clock time reads `hours` after midnight.
    private static func camera(_ id: String, _ hours: Double, known: String? = nil, map: String? = nil, sea: String? = nil) -> WallClockZones.Photo {
        WallClockZones.Photo(id: id, captureDate: time(hours), wallClock: time(hours), knownZone: known, mapZone: map, seaZone: sea)
    }

    /// A photo with its own offset: a moment and a zone.
    private static func phone(_ id: String, moment: Date, zone: String) -> WallClockZones.Photo {
        WallClockZones.Photo(id: id, captureDate: moment, wallClock: nil, knownZone: zone, mapZone: nil, seaZone: nil)
    }
}
