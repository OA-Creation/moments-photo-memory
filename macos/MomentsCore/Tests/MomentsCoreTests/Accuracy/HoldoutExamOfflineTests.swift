import Foundation
import XCTest
@testable import MomentsCore

/// The hold-out exam (E5) offline, for review item 15's switch
/// (`MomentsZoneFromBuiltInMap`): the exam's libraries dated as an offline
/// import of camera photos without an offset dates them.
///
/// Each photo's wall-clock time is its moment read in the zone where it was
/// taken: the built-in map's zone at its point (for a photo that lost its
/// location, the place of its day), or the nautical zone of its longitude at
/// sea. An offline import reads that wall-clock time back with the app's own
/// rules (`WallClockZones`), no lookup answering:
///
/// - before the switch, in this Mac's zone (the first home's) for every photo;
/// - with it, with the built-in map read as the app reads it, once per cell of
///   about 11 m at the cell's centre (`OfflineZoneCells`).
///
/// Online every photo has its own moment, as in `HoldoutExamTests`. It prints
/// the three scoreboards and fails if, for either seed set, any of the three
/// totals is lower with the switch than before it. Reading the map for
/// every photo takes minutes in a debug build, so it runs only with
/// `MOMENTS_E5_OFFLINE=1` (for example
/// `MOMENTS_E5_OFFLINE=1 swift test --package-path macos/MomentsCore --filter HoldoutExamOfflineTests`).
final class HoldoutExamOfflineTests: XCTestCase {
    func testOfflineScoreboard() throws {
        guard ProcessInfo.processInfo.environment["MOMENTS_E5_OFFLINE"] == "1" else {
            throw XCTSkip("Set MOMENTS_E5_OFFLINE=1 to run the offline exam (minutes)")
        }
        let places: OfflinePlaces = try XCTUnwrap(OfflinePlaces(folder: Self.folder), "The offline data did not load")
        let sets: [(label: String, seeds: [UInt64])] = [("exam", HoldoutExam.examSeeds), ("check", HoldoutExam.checkSeeds)]
        for set in sets {
            var online = HoldoutTotals()
            var before = HoldoutTotals()
            var withSwitch = HoldoutTotals()
            var photos: Int = 0
            var movedBefore: Int = 0
            var movedWithSwitch: Int = 0
            for seed in set.seeds {
                for library in HoldoutExam.libraries(seed: seed) {
                    let reading = OfflineReading(library: library, places: places)
                    online.add(Self.score(library, dates: reading.truth))
                    before.add(Self.score(library, dates: reading.beforeSwitch))
                    withSwitch.add(Self.score(library, dates: reading.withSwitch))
                    photos += reading.truth.count
                    movedBefore += reading.moved(reading.beforeSwitch)
                    movedWithSwitch += reading.moved(reading.withSwitch)
                }
            }
            print(online.line(label: set.label + "-online"))
            print(before.line(label: set.label + "-offline-before-switch"))
            print(withSwitch.line(label: set.label + "-offline-with-switch"))
            print("HOLDOUT offline \(set.label) photos=\(photos) moved-before-switch=\(movedBefore) moved-with-switch=\(movedWithSwitch)")
            XCTAssertGreaterThanOrEqual(withSwitch.meanTrips, before.meanTrips, "\(set.label): trips")
            XCTAssertGreaterThanOrEqual(withSwitch.meanAgreement, before.meanAgreement, "\(set.label): agreement")
            XCTAssertGreaterThanOrEqual(withSwitch.meanFrequent, before.meanFrequent, "\(set.label): frequent places")
        }
    }

    /// The exam's three scores for one library, its photos at `dates`.
    private static func score(_ library: HoldoutExamLibrary, dates: [String: Date]) -> (trips: Double, agreement: Double, frequent: Double) {
        let scenario: SyntheticScenario = library.scenario
        let ids: [String] = scenario.photos.map { (photo: SyntheticPhoto) -> String in photo.id }
        let stops: [PhotoStop] = scenario.photos.map { (photo: SyntheticPhoto) -> PhotoStop in
            PhotoStop(id: photo.id, date: dates[photo.id] ?? photo.date, coordinate: photo.coordinate)
        }
        // `frequentPlaces` holds indices into the photos in the segmenter's
        // order: by date, then id.
        let ordered: [PhotoStop] = stops.sorted { (lhs: PhotoStop, rhs: PhotoStop) -> Bool in
            lhs.date == rhs.date ? lhs.id < rhs.id : lhs.date < rhs.date
        }
        let orderedIDs: [String] = ordered.map { (stop: PhotoStop) -> String in stop.id }
        let result: TripSegmenter.Result = TripSegmenter().segment(ordered)
        let trips: Double = AccuracyScoring.pairwise(predicted: result.trips, truth: scenario.truthTrips, universe: ids).f1
        let agreement: Double = AccuracyScoring.membershipAgreement(predicted: result.trips, truth: scenario.truthTrips, universe: ids)
        let predicted: [[String]] = result.frequentPlaces.map { (group: [Int]) -> [String] in
            group.compactMap { (index: Int) -> String? in orderedIDs.indices.contains(index) ? orderedIDs[index] : nil }
        }
        let frequent: Double = AccuracyScoring.pairwise(
            predicted: predicted,
            truth: library.place.truthFrequentPhotoGroups(),
            universe: ids
        ).f1
        return (trips: trips, agreement: agreement, frequent: frequent)
    }

    /// macos/Sources/Moments/Resources/OfflinePlaces, from this file in
    /// macos/MomentsCore/Tests/MomentsCoreTests/Accuracy.
    private static let folder: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appending(path: "Sources/Moments/Resources/OfflinePlaces")
}

/// What the built-in map says at a point, as the app's `BuiltInMapZone`
/// (unreadable there: no answer).
private enum MapAnswer {
    case zone(String)
    case sea
}

/// One library's photos dated three ways: the moment itself, and the
/// moment an offline import reads from the wall-clock time before and with
/// the switch.
private struct OfflineReading {
    let truth: [String: Date]
    let beforeSwitch: [String: Date]
    let withSwitch: [String: Date]

    init(library: HoldoutExamLibrary, places: OfflinePlaces) {
        let photos: [SyntheticPhoto] = library.scenario.photos
        let utc: TimeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let device: TimeZone = library.homes.first.flatMap { (home: GeoPoint) -> TimeZone? in Self.zone(at: home, places: places) } ?? utc

        // Each photo's wall-clock time, in the zone where it was taken. A
        // photo without a location and without a known place (none in the
        // exam today) was taken where the located photo before it was.
        var wallClocks: [String: Date] = [:]
        var lastZone: TimeZone = device
        for photo in photos {
            let place: GeoPoint? = photo.coordinate ?? library.lostLocations[photo.id]
            let zone: TimeZone = place.flatMap { (point: GeoPoint) -> TimeZone? in Self.zone(at: point, places: places) } ?? lastZone
            if photo.coordinate != nil { lastZone = zone }
            wallClocks[photo.id] = photo.date.addingTimeInterval(Double(zone.secondsFromGMT(for: photo.date)))
        }

        // The map as the app reads it: once per cell, at its centre.
        var cells = OfflineZoneCells { (point: GeoPoint) -> MapAnswer? in
            if let zone: TimeZone = places.timeZone(at: point) { return .zone(zone.identifier) }
            return places.timeZoneIdentifier(at: point) == nil ? .sea : nil
        }
        var offline: [WallClockZones.Photo] = []
        var withMap: [WallClockZones.Photo] = []
        for photo in photos {
            let wallClock: Date = wallClocks[photo.id] ?? photo.date
            offline.append(WallClockZones.Photo(id: photo.id, captureDate: wallClock, wallClock: wallClock, knownZone: nil, mapZone: nil, seaZone: nil))
            var mapZone: String?
            var seaZone: String?
            if let point: GeoPoint = photo.coordinate {
                switch cells.zone(at: point) {
                case .zone(let identifier)?: mapZone = identifier
                case .sea?: seaZone = NauticalTimeZone.identifier(longitude: point.longitude)
                case nil: break
                }
            }
            withMap.append(WallClockZones.Photo(id: photo.id, captureDate: wallClock, wallClock: wallClock, knownZone: nil, mapZone: mapZone, seaZone: seaZone))
        }
        let before: [String: WallClockZones.Choice] = WallClockZones.choose(offline, fallback: device.identifier, lendsPlacedZones: false)
        let after: [String: WallClockZones.Choice] = WallClockZones.choose(withMap, fallback: device.identifier, lendsPlacedZones: true)

        var truth: [String: Date] = [:]
        var beforeSwitch: [String: Date] = [:]
        var withSwitch: [String: Date] = [:]
        for photo in photos {
            let wallClock: Date = wallClocks[photo.id] ?? photo.date
            truth[photo.id] = photo.date
            beforeSwitch[photo.id] = Self.read(wallClock, in: before[photo.id], device: device)
            withSwitch[photo.id] = Self.read(wallClock, in: after[photo.id], device: device)
        }
        self.truth = truth
        self.beforeSwitch = beforeSwitch
        self.withSwitch = withSwitch
    }

    /// How many photos `dates` puts at another moment than their own.
    func moved(_ dates: [String: Date]) -> Int {
        truth.filter { (entry: (key: String, value: Date)) -> Bool in dates[entry.key] != entry.value }.count
    }

    /// The built-in map's zone at a point; at sea, the nautical zone of its
    /// longitude.
    static func zone(at point: GeoPoint, places: OfflinePlaces) -> TimeZone? {
        if let zone: TimeZone = places.timeZone(at: point) { return zone }
        guard places.timeZoneIdentifier(at: point) == nil else { return nil }
        return TimeZone(identifier: NauticalTimeZone.identifier(longitude: point.longitude))
    }

    /// A wall-clock time read in the chosen zone, as the app reads it.
    static func read(_ wallClock: Date, in choice: WallClockZones.Choice?, device: TimeZone) -> Date {
        let zone: TimeZone = choice.flatMap { (choice: WallClockZones.Choice) -> TimeZone? in TimeZone(identifier: choice.identifier) } ?? device
        return WallClockZones.read(wallClock, in: zone)
    }
}
