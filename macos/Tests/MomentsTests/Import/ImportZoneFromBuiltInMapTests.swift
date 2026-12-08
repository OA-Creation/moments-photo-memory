import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// No lookup answers: the Mac is offline.
private struct OfflineGeocoder: ImportGeocoder {
    func reverseGeocode(coordinate: GeoPoint) async throws -> ImportGeocodeResult {
        throw URLError(.notConnectedToInternet)
    }
}

/// Back online: Apple's lookup names every place "Synthetic City", in one zone.
private struct OnlineGeocoder: ImportGeocoder {
    let zoneIdentifier: String

    func reverseGeocode(coordinate: GeoPoint) async throws -> ImportGeocodeResult {
        ImportGeocodeResult(city: "Synthetic City", area: "Synthetic Area", timeZoneIdentifier: zoneIdentifier)
    }
}

/// Online, but the very first lookup is lost (a dropped connection): in a
/// folder of camera photos that is their time-zone lookup, and their city's
/// lookup, which comes after it, is answered.
private struct FirstLookupLost: ImportGeocoder {
    let zoneIdentifier: String
    let calls = LookupCalls()

    func reverseGeocode(coordinate: GeoPoint) async throws -> ImportGeocodeResult {
        if await calls.next() == 1 { throw URLError(.networkConnectionLost) }
        return ImportGeocodeResult(city: "Synthetic City", area: "Synthetic Area", timeZoneIdentifier: zoneIdentifier)
    }
}

private actor LookupCalls {
    private var count = 0

    func next() -> Int {
        count += 1
        return count
    }
}

/// Counts reads of the built-in map. The map is read through a synchronous
/// closure, so a lock rather than an actor.
private final class MapReads: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func record() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

/// A few synthetic Apple Photos assets; no thumbnails, no albums, no history.
private final class SyntheticAssets: PhotosAssetSource {
    let assets: [PhotosAssetDescriptor]

    init(_ assets: [PhotosAssetDescriptor]) {
        self.assets = assets
    }

    var authorizationStatus: PhotosAuthorizationStatus { .authorized }

    func requestAuthorization() async -> PhotosAuthorizationStatus { .authorized }

    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] {
        switch selection {
        case .identifiers(let ids): return assets.filter { ids.contains($0.localIdentifier) }
        default: return assets
        }
    }

    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        NoObservation()
    }

    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? {
        nil
    }
}

private final class NoObservation: PhotosChangeObservation {
    func invalidate() {}
}

/// This Mac's zone, one ten hours away, and three moments of one day here
/// (06:00, 13:00 and 18:00) that do not all fall on the same day there.
private struct Zones {
    let device: TimeZone
    let far: TimeZone
    let moments: [Date]

    init() throws {
        let device: TimeZone = .autoupdatingCurrent
        var calendar: Calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = device
        var moments: [Date] = []
        for hour in [6, 13, 18] {
            let components = DateComponents(year: 2026, month: 1, day: 15, hour: hour)
            moments.append(try XCTUnwrap(calendar.date(from: components)))
        }
        let offset: Int = device.secondsFromGMT(for: moments[1])
        // Ten hours east while that is still a real offset, otherwise west.
        let farOffset: Int = offset + 36_000 <= 50_400 ? offset + 36_000 : offset - 36_000
        self.device = device
        self.far = try XCTUnwrap(TimeZone(secondsFromGMT: farOffset))
        self.moments = moments
    }

    func dayKey(_ date: Date, in zone: TimeZone) -> String {
        ImportOrganizer.localDayKey(for: date, in: zone)
    }
}

/// What the library holds for one photo, read while its context is alive.
private struct Stored: Equatable {
    let key: String
    let captureDate: Date?
    let dayKey: String?
    let zone: String?
    let confidence: ImportTimeConfidence
    let wallClock: Date?
    let reasons: [String]
    let decision: String?

    var asksAboutItsZone: Bool { reasons.contains(ImportReviewReason.timeZoneUnknown.rawValue) }

    static func all(in container: ModelContainer) throws -> [Stored] {
        let context = ModelContext(container)
        let items: [MediaItem] = try context.fetch(FetchDescriptor<MediaItem>())
        let stored: [Stored] = items.map { (item: MediaItem) -> Stored in
            let raw: String = item.importReviewReasonsRaw ?? ""
            let reasons: [String] = raw.split(separator: ",").map(String.init).sorted()
            return Stored(
                key: item.photosLocalIdentifier ?? item.title,
                captureDate: item.captureDate,
                dayKey: item.localDayKey,
                zone: item.timeZoneIdentifier,
                confidence: item.timeConfidence,
                wallClock: item.captureDateHintUTC,
                reasons: reasons,
                decision: item.reviewDecisionRaw
            )
        }
        return stored.sorted { $0.key < $1.key }
    }
}

/// Review item 15 (`ImportZoneFromBuiltInMap`): a photo with no time zone of
/// its own that no lookup placed in one takes its zone from the map built
/// into the app instead of this Mac's zone. It stays a guess, which the
/// place-name backfill replaces with Apple's zone once the Mac is online
/// again. Synthetic photos and fake lookups only; the built-in map is a
/// closure here, except in the last test, which reads the shipped one.
@MainActor
final class ImportZoneFromBuiltInMapTests: XCTestCase {
    /// The switch is on unless set off: by the user default, or by the launch
    /// argument `-MomentsZoneFromBuiltInMap NO`, which leaves the word "NO".
    func testTheSwitchIsOnUnlessSetOff() throws {
        let suite: String = "ImportZoneFromBuiltInMapTests.\(UUID().uuidString)"
        let defaults: UserDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key: String = ImportZoneFromBuiltInMap.defaultsKey

        XCTAssertTrue(ImportZoneFromBuiltInMap.isOn(in: defaults))
        defaults.set(false, forKey: key)
        XCTAssertFalse(ImportZoneFromBuiltInMap.isOn(in: defaults))
        defaults.set("NO", forKey: key)
        XCTAssertFalse(ImportZoneFromBuiltInMap.isOn(in: defaults))
        defaults.set(true, forKey: key)
        XCTAssertTrue(ImportZoneFromBuiltInMap.isOn(in: defaults))
        // The unit tests the app hosts keep the old paths.
        XCTAssertFalse(ImportZoneFromBuiltInMap.isOn)
    }

    // MARK: Folder photos: an EXIF wall-clock time without an offset

    /// Offline, a camera photo is read in the zone the built-in map gives its
    /// own position, the moment an online import gives it, and stays a guess
    /// for the backfill. With the switch off it is read in this Mac's zone as
    /// before, and nothing reads the built-in map.
    func testOfflineAWallClockPhotoIsReadInTheBuiltInMapsZone() async throws {
        let zones = try Zones()
        let (folder, wallClocks) = try writeCameraFolder()
        defer { SyntheticMediaFixture.removeFolder(folder) }

        let onReads = MapReads()
        let on: [Stored] = try await importFolder(folder, geocoder: OfflineGeocoder(), switchOn: true, map: .zone(zones.far.identifier), reads: onReads)
        let online: [Stored] = try await importFolder(folder, geocoder: OnlineGeocoder(zoneIdentifier: zones.far.identifier), switchOn: true, map: .zone(zones.far.identifier))
        XCTAssertEqual(on.count, wallClocks.count)
        XCTAssertGreaterThan(onReads.value, 0)
        for (index, wallClock) in wallClocks.enumerated() {
            let item: Stored = on[index]
            let expected: Date = ImportOrganizer.resolveWallClockDate(wallClock, in: zones.far)
            XCTAssertEqual(item.zone, zones.far.identifier, item.key)
            XCTAssertEqual(item.captureDate, expected, "\(item.key) is read in the built-in map's zone")
            XCTAssertEqual(item.captureDate, online[index].captureDate, "\(item.key) gets the moment an online import gives it")
            XCTAssertEqual(item.dayKey, online[index].dayKey, item.key)
            XCTAssertEqual(item.confidence, .zoneUnknown, "\(item.key) stays a guess until Apple names its place")
            XCTAssertEqual(item.wallClock, wallClock, "\(item.key) keeps its wall-clock reading for the backfill")
        }
        XCTAssertEqual(online.map(\.confidence), wallClocks.map { (_: Date) -> ImportTimeConfidence in .exact })

        let offReads = MapReads()
        let off: [Stored] = try await importFolder(folder, geocoder: OfflineGeocoder(), switchOn: false, map: .zone(zones.far.identifier), reads: offReads)
        XCTAssertEqual(offReads.value, 0, "With the switch off nothing reads the built-in map")
        for (index, wallClock) in wallClocks.enumerated() {
            let item: Stored = off[index]
            XCTAssertEqual(item.zone, zones.device.identifier, item.key)
            XCTAssertEqual(item.captureDate, ImportOrganizer.resolveWallClockDate(wallClock, in: zones.device), item.key)
            XCTAssertEqual(item.confidence, .zoneUnknown, item.key)
        }
    }

    /// The built-in map can be wrong, close to a border: offline, the photos
    /// are read in its zone; once online, the backfill reads them again in
    /// Apple's zone, together with the place names. Every photo then has the
    /// moment, the day and the certainty an online import gives it, and no
    /// longer asks for its zone to be checked.
    func testTheBackfillReplacesTheBuiltInMapsZoneWithApples() async throws {
        let zones = try Zones()
        let (folder, wallClocks) = try writeCameraFolder()
        defer { SyntheticMediaFixture.removeFolder(folder) }
        let farOffset: Int = zones.far.secondsFromGMT(for: zones.moments[1])
        let oneHourOff: TimeZone = try XCTUnwrap(TimeZone(secondsFromGMT: farOffset - 3_600))

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let offline: [Stored] = try await importFolder(folder, geocoder: OfflineGeocoder(), switchOn: true, map: .zone(oneHourOff.identifier), into: container)
        let online: [Stored] = try await importFolder(folder, geocoder: OnlineGeocoder(zoneIdentifier: zones.far.identifier), switchOn: true, map: .zone(oneHourOff.identifier))
        for (index, wallClock) in wallClocks.enumerated() {
            XCTAssertEqual(offline[index].captureDate, ImportOrganizer.resolveWallClockDate(wallClock, in: oneHourOff))
            XCTAssertNotEqual(offline[index].captureDate, online[index].captureDate, "The built-in map is an hour off here")
            XCTAssertTrue(offline[index].asksAboutItsZone, offline[index].key)
        }

        let named: Int = try await backfill(container, zone: zones.far.identifier)
        XCTAssertEqual(named, 1)
        let repaired: [Stored] = try Stored.all(in: container)
        XCTAssertEqual(repaired.map(\.key), online.map(\.key))
        for (index, item) in repaired.enumerated() {
            XCTAssertEqual(item.zone, zones.far.identifier, item.key)
            XCTAssertEqual(item.captureDate, online[index].captureDate, "\(item.key) is read again in Apple's zone")
            XCTAssertEqual(item.dayKey, online[index].dayKey, "\(item.key) lands on the day an online import puts it on")
            XCTAssertEqual(item.confidence, .exact, item.key)
            XCTAssertFalse(item.asksAboutItsZone, "\(item.key) no longer asks about its zone")
            XCTAssertEqual(item.reasons, online[index].reasons, "\(item.key) is left to review as an online import leaves it")
            XCTAssertEqual(item.decision, online[index].decision, item.key)
        }
    }

    /// An iPhone photo with its offset beside camera photos without one,
    /// offline: where the built-in map gives the camera photos a zone with
    /// the same clock as the iPhone's, they borrow the iPhone's zone for
    /// certain, exactly as with the switch off.
    func testAZoneLentWithTheSameClockStandsAsBefore() async throws {
        let folder = try writeMixedFolder()
        defer { SyntheticMediaFixture.removeFolder(folder) }
        let plusNine: TimeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 9 * 3_600))

        let on: [Stored] = try await importFolder(folder, geocoder: OfflineGeocoder(), switchOn: true, map: .zone("Asia/Tokyo"))
        let off: [Stored] = try await importFolder(folder, geocoder: OfflineGeocoder(), switchOn: false, map: .zone("Asia/Tokyo"))
        XCTAssertEqual(on, off)
        let cameras: [Stored] = on.filter { (item: Stored) -> Bool in item.key.hasPrefix("b-camera") }
        XCTAssertEqual(cameras.count, 2)
        for camera in cameras {
            let wallClock: Date = try XCTUnwrap(camera.captureDate).addingTimeInterval(9 * 3_600)
            XCTAssertEqual(camera.zone, plusNine.identifier, camera.key)
            XCTAssertEqual(camera.confidence, .exact, camera.key)
            XCTAssertFalse(camera.asksAboutItsZone, camera.key)
            XCTAssertEqual(Self.utc.component(.hour, from: wallClock), 12, "\(camera.key) is read at 12:xx in Tokyo")
        }
    }

    /// The same folder where the built-in map gives the camera photos another
    /// clock than the iPhone's: the map's zone stands, as a guess that asks
    /// for review, and the backfill settles it with Apple's zone and takes
    /// the question away.
    func testAMapZoneWithAnotherClockIsAGuessTheBackfillSettles() async throws {
        let folder = try writeMixedFolder()
        defer { SyntheticMediaFixture.removeFolder(folder) }
        let shanghai: TimeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let tokyo: TimeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let offline: [Stored] = try await importFolder(folder, geocoder: OfflineGeocoder(), switchOn: true, map: .zone(shanghai.identifier), into: container)
        let offlineCameras: [Stored] = offline.filter { (item: Stored) -> Bool in item.key.hasPrefix("b-camera") }
        XCTAssertEqual(offlineCameras.count, 2)
        for camera in offlineCameras {
            let wallClock: Date = try XCTUnwrap(camera.wallClock)
            XCTAssertEqual(camera.zone, shanghai.identifier, camera.key)
            XCTAssertEqual(camera.confidence, .zoneUnknown, camera.key)
            XCTAssertEqual(camera.captureDate, ImportOrganizer.resolveWallClockDate(wallClock, in: shanghai), camera.key)
            XCTAssertTrue(camera.asksAboutItsZone, camera.key)
        }

        _ = try await backfill(container, zone: tokyo.identifier)
        let repaired: [Stored] = try Stored.all(in: container)
        let phoneBefore: Stored = try XCTUnwrap(offline.first { (item: Stored) -> Bool in item.key == "a-phone.jpg" })
        let phoneAfter: Stored = try XCTUnwrap(repaired.first { (item: Stored) -> Bool in item.key == "a-phone.jpg" })
        XCTAssertEqual(phoneAfter.captureDate, phoneBefore.captureDate, "The iPhone photo had its own zone all along")
        XCTAssertEqual(phoneAfter.zone, phoneBefore.zone)
        let repairedCameras: [Stored] = repaired.filter { (item: Stored) -> Bool in item.key.hasPrefix("b-camera") }
        XCTAssertEqual(repairedCameras.count, 2)
        for camera in repairedCameras {
            let wallClock: Date = try XCTUnwrap(camera.wallClock)
            XCTAssertEqual(camera.zone, tokyo.identifier, camera.key)
            XCTAssertEqual(camera.confidence, .exact, camera.key)
            XCTAssertEqual(camera.captureDate, ImportOrganizer.resolveWallClockDate(wallClock, in: tokyo), camera.key)
            XCTAssertFalse(camera.asksAboutItsZone, camera.key)
            XCTAssertFalse(camera.reasons.contains(ImportReviewReason.geocodingRetry.rawValue), camera.key)
            // Nothing left to review is accepted; anything else still waits.
            let decision: ImportReviewDecision = camera.reasons.isEmpty ? .accepted : .pending
            XCTAssertEqual(camera.decision, decision.rawValue, "\(camera.key): \(camera.reasons)")
        }
    }

    /// Where the built-in map has nothing (it could not be read), a camera
    /// photo offline is read as before, with the switch on or off.
    func testWithoutAMapZoneAWallClockPhotoIsReadAsBefore() async throws {
        let (folder, _) = try writeCameraFolder()
        defer { SyntheticMediaFixture.removeFolder(folder) }

        let on: [Stored] = try await importFolder(folder, geocoder: OfflineGeocoder(), switchOn: true, map: nil)
        let off: [Stored] = try await importFolder(folder, geocoder: OfflineGeocoder(), switchOn: false, map: nil)
        XCTAssertEqual(on, off)
    }

    /// A photo dated only by its file and one without a location have no
    /// place for the map to read, and no placed photo lends the second a
    /// zone: the switch changes nothing for them.
    func testFileDatedAndUnlocatedPhotosStayAsTheyWere() async throws {
        let zones = try Zones()
        let folder = try SyntheticMediaFixture.makeFolder()
        defer { SyntheticMediaFixture.removeFolder(folder) }
        try SyntheticMediaFixture.writeJPEG(
            at: folder.appendingPathComponent("file-dated.jpg"),
            date: nil,
            latitude: 35.0,
            longitude: 139.0,
            marker: 170
        )
        try SyntheticMediaFixture.writeJPEG(
            at: folder.appendingPathComponent("unlocated.jpg"),
            date: Date(timeIntervalSince1970: 1_768_435_200 + 13 * 3_600),
            offset: nil,
            marker: 171
        )

        let reads = MapReads()
        let on: [Stored] = try await importFolder(folder, geocoder: OfflineGeocoder(), switchOn: true, map: .zone(zones.far.identifier), reads: reads)
        let off: [Stored] = try await importFolder(folder, geocoder: OfflineGeocoder(), switchOn: false, map: .zone(zones.far.identifier))
        XCTAssertEqual(on.map(\.key), ["file-dated.jpg", "unlocated.jpg"])
        XCTAssertEqual(on, off)
        XCTAssertEqual(reads.value, 0, "Neither photo has a place for the map to read")
    }

    /// Online, but the camera photos' own time-zone lookup is lost while
    /// their city's lookup is answered: with the switch on, the city's zone
    /// settles them in the import itself, exactly as an online import has
    /// them, with no question about their zone (the backfill never visits a
    /// named city). With the switch off they keep this Mac's zone as a
    /// guess, as before.
    func testACityNamedInTheImportSettlesAPhotoWhoseZoneLookupFailed() async throws {
        let zones = try Zones()
        let (folder, wallClocks) = try writeCameraFolder()
        defer { SyntheticMediaFixture.removeFolder(folder) }
        let farOffset: Int = zones.far.secondsFromGMT(for: zones.moments[1])
        let oneHourOff: TimeZone = try XCTUnwrap(TimeZone(secondsFromGMT: farOffset - 3_600))
        let map: BuiltInMapZone = .zone(oneHourOff.identifier)

        let onStore = try MomentsPersistence.makeContainer(inMemory: true)
        let onlineStore = try MomentsPersistence.makeContainer(inMemory: true)
        let on: [Stored] = try await importFolder(folder, geocoder: FirstLookupLost(zoneIdentifier: zones.far.identifier), switchOn: true, map: map, into: onStore)
        let online: [Stored] = try await importFolder(folder, geocoder: OnlineGeocoder(zoneIdentifier: zones.far.identifier), switchOn: true, map: map, into: onlineStore)
        XCTAssertEqual(on.count, wallClocks.count)
        XCTAssertEqual(on, online, "The photos end up as an online import has them")
        let chapters: [[Date?]] = try Self.chapterDates(in: onStore)
        XCTAssertEqual(chapters.count, 1)
        XCTAssertEqual(chapters, try Self.chapterDates(in: onlineStore), "and so do the chapter's first and last moment")
        for (index, wallClock) in wallClocks.enumerated() {
            let item: Stored = on[index]
            XCTAssertEqual(item.zone, zones.far.identifier, item.key)
            XCTAssertEqual(item.captureDate, ImportOrganizer.resolveWallClockDate(wallClock, in: zones.far), item.key)
            XCTAssertEqual(item.confidence, .exact, item.key)
            XCTAssertFalse(item.asksAboutItsZone, item.key)
        }

        let off: [Stored] = try await importFolder(folder, geocoder: FirstLookupLost(zoneIdentifier: zones.far.identifier), switchOn: false, map: map)
        for (index, wallClock) in wallClocks.enumerated() {
            let item: Stored = off[index]
            XCTAssertEqual(item.zone, zones.device.identifier, item.key)
            XCTAssertEqual(item.captureDate, ImportOrganizer.resolveWallClockDate(wallClock, in: zones.device), item.key)
            XCTAssertEqual(item.confidence, .zoneUnknown, "\(item.key): with the switch off the guess stays")
            XCTAssertTrue(item.asksAboutItsZone, item.key)
        }
    }

    /// Out at sea, where the built-in map has no zone, an offline camera
    /// photo is out at sea as for a lookup that answers without a zone: the
    /// zone the iPhone photo beside it lends stands, for certain, as with the
    /// switch off; alone, it takes the nautical zone of its longitude as a
    /// guess, never this Mac's zone.
    func testOutAtSeaALentZoneComesBeforeTheNauticalOne() async throws {
        let mixed = try writeMixedFolder()
        defer { SyntheticMediaFixture.removeFolder(mixed) }
        let lent: [Stored] = try await importFolder(mixed, geocoder: OfflineGeocoder(), switchOn: true, map: .sea)
        let lentOff: [Stored] = try await importFolder(mixed, geocoder: OfflineGeocoder(), switchOn: false, map: .sea)
        XCTAssertEqual(lent, lentOff)

        let (folder, wallClocks) = try writeCameraFolder()
        defer { SyntheticMediaFixture.removeFolder(folder) }
        let nautical: String = NauticalTimeZone.identifier(longitude: 139.0)
        let nauticalZone: TimeZone = try XCTUnwrap(TimeZone(identifier: nautical))
        let alone: [Stored] = try await importFolder(folder, geocoder: OfflineGeocoder(), switchOn: true, map: .sea)
        XCTAssertEqual(alone.count, wallClocks.count)
        for (index, wallClock) in wallClocks.enumerated() {
            let item: Stored = alone[index]
            XCTAssertEqual(item.zone, nautical, item.key)
            XCTAssertEqual(item.captureDate, ImportOrganizer.resolveWallClockDate(wallClock, in: nauticalZone), item.key)
            XCTAssertEqual(item.confidence, .zoneUnknown, item.key)
        }
    }

    /// The backfill takes the zone question away only as part of the switch:
    /// without that, it settles the zone and leaves the question, as before.
    func testWithoutClearingTheBackfillLeavesTheZoneQuestion() async throws {
        let zones = try Zones()
        let (folder, wallClocks) = try writeCameraFolder()
        defer { SyntheticMediaFixture.removeFolder(folder) }
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        _ = try await importFolder(folder, geocoder: OfflineGeocoder(), switchOn: true, map: .zone(zones.far.identifier), into: container)

        _ = try await backfill(container, zone: zones.far.identifier, clearsZoneReviews: false)
        let repaired: [Stored] = try Stored.all(in: container)
        XCTAssertEqual(repaired.count, wallClocks.count)
        for item in repaired {
            XCTAssertEqual(item.zone, zones.far.identifier, item.key)
            XCTAssertEqual(item.confidence, .exact, item.key)
            XCTAssertTrue(item.asksAboutItsZone, "\(item.key) still asks, as before the switch")
            XCTAssertEqual(item.decision, ImportReviewDecision.pending.rawValue, item.key)
        }
    }

    /// Offline, camera photos without a location beside a located one take,
    /// as a guess, the zone the built-in map gives the located photo nearest
    /// in time: the moment and the day an online import gives them, where
    /// they borrow its looked-up zone. With the switch off they keep this
    /// Mac's zone, as before.
    func testOfflineAPhotoWithoutALocationTakesTheZoneOfThePlacedPhotoNearestInTime() async throws {
        let zones = try Zones()
        let (folder, wallClocks) = try writeHalfLocatedFolder()
        defer { SyntheticMediaFixture.removeFolder(folder) }
        let map: BuiltInMapZone = .zone(zones.far.identifier)

        let on: [Stored] = try await importFolder(folder, geocoder: OfflineGeocoder(), switchOn: true, map: map)
        let online: [Stored] = try await importFolder(folder, geocoder: OnlineGeocoder(zoneIdentifier: zones.far.identifier), switchOn: true, map: map)
        let off: [Stored] = try await importFolder(folder, geocoder: OfflineGeocoder(), switchOn: false, map: map)
        XCTAssertEqual(on.map(\.key), ["camera-0.jpg", "camera-1.jpg", "camera-2.jpg"])
        XCTAssertEqual(online.map(\.key), on.map(\.key))
        XCTAssertEqual(off.map(\.key), on.map(\.key))
        for (index, wallClock) in wallClocks.enumerated() {
            let item: Stored = on[index]
            XCTAssertEqual(item.zone, zones.far.identifier, item.key)
            XCTAssertEqual(item.captureDate, ImportOrganizer.resolveWallClockDate(wallClock, in: zones.far), item.key)
            XCTAssertEqual(item.captureDate, online[index].captureDate, "\(item.key) gets the moment an online import gives it")
            XCTAssertEqual(item.dayKey, online[index].dayKey, item.key)
            XCTAssertEqual(item.confidence, .zoneUnknown, "\(item.key) stays a guess")
            XCTAssertEqual(online[index].confidence, .exact, online[index].key)

            XCTAssertEqual(off[index].zone, zones.device.identifier, off[index].key)
            XCTAssertEqual(off[index].captureDate, ImportOrganizer.resolveWallClockDate(wallClock, in: zones.device), off[index].key)
            XCTAssertEqual(off[index].confidence, .zoneUnknown, off[index].key)
        }
    }

    /// A camera photo without a location five minutes after an iPhone photo
    /// with its own offset, and hours before a located camera photo the map
    /// places in a zone with another clock: the iPhone's zone, nearer in
    /// time, stands for certain as with the switch off; the map's zone is not
    /// lent. The gaps are measured between wall-clock times, though the
    /// iPhone photo's date is an absolute moment (12:00 in Tokyo is 03:00 UTC).
    func testAZoneKnownNearerInTimeComesBeforeALentMapZone() async throws {
        let folder = try SyntheticMediaFixture.makeFolder()
        defer { SyntheticMediaFixture.removeFolder(folder) }
        // 2026-01-15 00:00 UTC.
        let midnight = Date(timeIntervalSince1970: 1_768_435_200)
        try SyntheticMediaFixture.writeJPEG(
            at: folder.appendingPathComponent("a-phone.jpg"),
            date: midnight.addingTimeInterval(3 * 3_600),
            offset: "+09:00",
            latitude: 35.6586,
            longitude: 139.7454,
            marker: 193
        )
        try SyntheticMediaFixture.writeJPEG(
            at: folder.appendingPathComponent("b-unlocated.jpg"),
            date: midnight.addingTimeInterval(12 * 3_600 + 5 * 60),
            offset: nil,
            marker: 194
        )
        try SyntheticMediaFixture.writeJPEG(
            at: folder.appendingPathComponent("c-camera.jpg"),
            date: midnight.addingTimeInterval(20 * 3_600),
            offset: nil,
            latitude: 35.6587,
            longitude: 139.7455,
            marker: 195
        )
        let plusNine: TimeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 9 * 3_600))

        let on: [Stored] = try await importFolder(folder, geocoder: OfflineGeocoder(), switchOn: true, map: .zone("Asia/Shanghai"))
        let off: [Stored] = try await importFolder(folder, geocoder: OfflineGeocoder(), switchOn: false, map: .zone("Asia/Shanghai"))
        let unlocated: Stored = try XCTUnwrap(on.first { (item: Stored) -> Bool in item.key == "b-unlocated.jpg" })
        let unlocatedOff: Stored = try XCTUnwrap(off.first { (item: Stored) -> Bool in item.key == "b-unlocated.jpg" })
        XCTAssertEqual(unlocated.zone, plusNine.identifier)
        XCTAssertEqual(unlocated.confidence, .exact)
        XCTAssertEqual(unlocated.captureDate, midnight.addingTimeInterval(3 * 3_600 + 5 * 60), "12:05 in Tokyo")
        XCTAssertEqual(unlocated.zone, unlocatedOff.zone)
        XCTAssertEqual(unlocated.captureDate, unlocatedOff.captureDate)
        XCTAssertEqual(unlocated.dayKey, unlocatedOff.dayKey)
        XCTAssertEqual(unlocated.confidence, unlocatedOff.confidence)
        let later: Stored = try XCTUnwrap(on.first { (item: Stored) -> Bool in item.key == "c-camera.jpg" })
        XCTAssertEqual(later.zone, "Asia/Shanghai", "The located photo takes the map's zone, as a guess")
        XCTAssertEqual(later.confidence, .zoneUnknown)
    }

    /// A located camera photo whose map zone has the iPhone photo's clock
    /// takes the iPhone's zone for certain, and lends that, for certain, to a
    /// camera photo without a location taken five minutes later: no new
    /// question about its zone, exactly as with the switch off, though a
    /// later photo that the map places in another zone is nearer than the
    /// iPhone photo itself.
    func testAPlacedPhotoLendsTheZoneItEndedUpWith() async throws {
        let folder = try SyntheticMediaFixture.makeFolder()
        defer { SyntheticMediaFixture.removeFolder(folder) }
        // 2026-01-15 00:00 UTC: 09:00 in Tokyo.
        let midnight = Date(timeIntervalSince1970: 1_768_435_200)
        try SyntheticMediaFixture.writeJPEG(
            at: folder.appendingPathComponent("a-phone.jpg"),
            date: midnight,
            offset: "+09:00",
            latitude: 35.6586,
            longitude: 139.7454,
            marker: 196
        )
        try SyntheticMediaFixture.writeJPEG(
            at: folder.appendingPathComponent("b-camera.jpg"),
            date: midnight.addingTimeInterval(15 * 3_600),
            offset: nil,
            latitude: 35.6587,
            longitude: 139.7455,
            marker: 197
        )
        try SyntheticMediaFixture.writeJPEG(
            at: folder.appendingPathComponent("c-unlocated.jpg"),
            date: midnight.addingTimeInterval(15 * 3_600 + 5 * 60),
            offset: nil,
            marker: 198
        )
        try SyntheticMediaFixture.writeJPEG(
            at: folder.appendingPathComponent("d-camera.jpg"),
            date: midnight.addingTimeInterval(20 * 3_600),
            offset: nil,
            latitude: 36.5,
            longitude: 139.0,
            marker: 201
        )
        let plusNine: TimeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 9 * 3_600))
        // Tokyo where the first photos are; another clock where the last one is.
        let mapAt: @Sendable (GeoPoint) -> BuiltInMapZone? = { (point: GeoPoint) -> BuiltInMapZone? in
            point.latitude < 36 ? .zone("Asia/Tokyo") : .zone("Asia/Shanghai")
        }

        let on: [Stored] = try await importFolder(folder, geocoder: OfflineGeocoder(), switchOn: true, map: nil, mapAt: mapAt)
        let off: [Stored] = try await importFolder(folder, geocoder: OfflineGeocoder(), switchOn: false, map: nil, mapAt: mapAt)
        let later: Stored = try XCTUnwrap(on.first { (item: Stored) -> Bool in item.key == "d-camera.jpg" })
        XCTAssertEqual(later.zone, "Asia/Shanghai", "The later photo is a guess the map placed")
        XCTAssertEqual(later.confidence, .zoneUnknown)
        for key in ["a-phone.jpg", "b-camera.jpg", "c-unlocated.jpg"] {
            let item: Stored = try XCTUnwrap(on.first { (stored: Stored) -> Bool in stored.key == key })
            let itemOff: Stored = try XCTUnwrap(off.first { (stored: Stored) -> Bool in stored.key == key })
            XCTAssertEqual(item.zone, itemOff.zone, key)
            XCTAssertEqual(item.captureDate, itemOff.captureDate, key)
            XCTAssertEqual(item.dayKey, itemOff.dayKey, key)
            XCTAssertEqual(item.confidence, itemOff.confidence, key)
            XCTAssertEqual(item.asksAboutItsZone, itemOff.asksAboutItsZone, key)
        }
        let unlocated: Stored = try XCTUnwrap(on.first { (item: Stored) -> Bool in item.key == "c-unlocated.jpg" })
        XCTAssertEqual(unlocated.zone, plusNine.identifier)
        XCTAssertEqual(unlocated.confidence, .exact)
        XCTAssertFalse(unlocated.asksAboutItsZone)
        XCTAssertEqual(unlocated.captureDate, midnight.addingTimeInterval(6 * 3_600 + 5 * 60), "15:05 in Tokyo")
    }

    /// Where the built-in map cannot be read, a located camera photo has no
    /// place of its own either: it takes, as a guess, the zone the map gives
    /// the located photo nearest in time. With the switch off, this Mac's.
    func testAPhotoWhereTheMapCannotBeReadIsLentAZoneToo() async throws {
        let zones = try Zones()
        let folder = try SyntheticMediaFixture.makeFolder()
        defer { SyntheticMediaFixture.removeFolder(folder) }
        // 2026-01-15 13:00 and 13:20 as wall-clock readings.
        let wallClocks: [Date] = [13 * 60, 13 * 60 + 20].map { (minutes: Int) -> Date in
            Date(timeIntervalSince1970: 1_768_435_200 + Double(minutes) * 60)
        }
        for (index, wallClock) in wallClocks.enumerated() {
            try SyntheticMediaFixture.writeJPEG(
                at: folder.appendingPathComponent("camera-\(index).jpg"),
                date: wallClock,
                offset: nil,
                latitude: 35.0 + Double(index),
                longitude: 139.0,
                marker: 199 + index
            )
        }
        let far: String = zones.far.identifier
        // The map knows the first photo's point, not the second's.
        let mapAt: @Sendable (GeoPoint) -> BuiltInMapZone? = { (point: GeoPoint) -> BuiltInMapZone? in
            point.latitude < 35.5 ? .zone(far) : nil
        }

        let on: [Stored] = try await importFolder(folder, geocoder: OfflineGeocoder(), switchOn: true, map: nil, mapAt: mapAt)
        let off: [Stored] = try await importFolder(folder, geocoder: OfflineGeocoder(), switchOn: false, map: nil, mapAt: mapAt)
        XCTAssertEqual(on.map(\.key), ["camera-0.jpg", "camera-1.jpg"])
        for (index, wallClock) in wallClocks.enumerated() {
            XCTAssertEqual(on[index].zone, far, on[index].key)
            XCTAssertEqual(on[index].captureDate, ImportOrganizer.resolveWallClockDate(wallClock, in: zones.far), on[index].key)
            XCTAssertEqual(on[index].confidence, .zoneUnknown, on[index].key)
            XCTAssertEqual(off[index].zone, zones.device.identifier, off[index].key)
        }
    }

    /// Out at sea a located camera photo takes the nautical zone of its
    /// longitude, as a guess, and lends it to a camera photo without a
    /// location taken just after it.
    func testAPhotoWithoutALocationBesideOneAtSeaTakesItsNauticalZone() async throws {
        let (folder, wallClocks) = try writeHalfLocatedFolder()
        defer { SyntheticMediaFixture.removeFolder(folder) }
        let nautical: String = NauticalTimeZone.identifier(longitude: 139.0)
        let nauticalZone: TimeZone = try XCTUnwrap(TimeZone(identifier: nautical))

        let atSea: [Stored] = try await importFolder(folder, geocoder: OfflineGeocoder(), switchOn: true, map: .sea)
        XCTAssertEqual(atSea.count, wallClocks.count)
        for (index, wallClock) in wallClocks.enumerated() {
            let item: Stored = atSea[index]
            XCTAssertEqual(item.zone, nautical, item.key)
            XCTAssertEqual(item.captureDate, ImportOrganizer.resolveWallClockDate(wallClock, in: nauticalZone), item.key)
            XCTAssertEqual(item.confidence, .zoneUnknown, item.key)
        }
    }

    // MARK: Photos photos: an absolute moment and no zone

    /// A photo from Apple Photos carries an absolute moment and no zone.
    /// Offline, with the switch on, it takes the built-in map's zone and so
    /// lands on the day it was taken there, as a guess. With the switch off a
    /// failed lookup leaves this Mac's zone, stored as certain: the backfill
    /// only repairs guesses, so it would stay on this Mac's day for good.
    func testOfflineAPhotoWithoutAZoneTakesTheBuiltInMapsZoneAsAGuess() async throws {
        let zones = try Zones()
        let metadata: [ImportedMediaMetadata] = zones.moments.indices.map { (index: Int) -> ImportedMediaMetadata in
            Self.asset(index, at: zones.moments[index])
        }

        let offReads = MapReads()
        let on: [OrganizedMedia] = try await organize(metadata, switchOn: true, map: .zone(zones.far.identifier))
        let off: [OrganizedMedia] = try await organize(metadata, switchOn: false, map: .zone(zones.far.identifier), reads: offReads)
        XCTAssertEqual(offReads.value, 0, "With the switch off nothing reads the built-in map")
        XCTAssertEqual(on.map(\.metadata.id), metadata.map(\.id))
        XCTAssertEqual(off.map(\.metadata.id), metadata.map(\.id))
        for (index, moment) in zones.moments.enumerated() {
            XCTAssertEqual(on[index].timeZoneIdentifier, zones.far.identifier)
            XCTAssertEqual(on[index].timeConfidence, .zoneUnknown, "A zone from the built-in map is a guess")
            XCTAssertEqual(on[index].localDayKey, zones.dayKey(moment, in: zones.far))
            XCTAssertEqual(on[index].metadata.captureDate, moment, "An absolute moment never moves")

            XCTAssertEqual(off[index].timeZoneIdentifier, zones.device.identifier)
            XCTAssertEqual(off[index].timeConfidence, .exact)
            XCTAssertEqual(off[index].localDayKey, zones.dayKey(moment, in: zones.device))
        }
        let movedDays: Int = zip(on, off).filter { (pair: (OrganizedMedia, OrganizedMedia)) -> Bool in
            pair.0.localDayKey != pair.1.localDayKey
        }.count
        XCTAssertGreaterThan(movedDays, 0, "Some photo must fall on another day there than here")
        XCTAssertLessThan(movedDays, zones.moments.count, "and some on the same day")
    }

    /// Where the built-in map has nothing, a failed lookup still leaves the
    /// zone as a guess with the switch on (this Mac's zone, for the backfill
    /// to repair), instead of certain as with the switch off.
    func testWithoutAMapZoneAFailedLookupStillLeavesAGuess() async throws {
        let zones = try Zones()
        let metadata: [ImportedMediaMetadata] = [Self.asset(0, at: zones.moments[2])]

        let on: [OrganizedMedia] = try await organize(metadata, switchOn: true, map: nil)
        let off: [OrganizedMedia] = try await organize(metadata, switchOn: false, map: nil)
        XCTAssertEqual(on.map(\.timeZoneIdentifier), [zones.device.identifier])
        XCTAssertEqual(on.map(\.timeConfidence), [ImportTimeConfidence.zoneUnknown])
        XCTAssertEqual(off.map(\.timeZoneIdentifier), [zones.device.identifier])
        XCTAssertEqual(off.map(\.timeConfidence), [ImportTimeConfidence.exact])
    }

    /// Online, a city the rate limit left to the backfill has no zone yet
    /// either: with the switch on its photos take the built-in map's zone,
    /// as a guess, instead of this Mac's.
    func testACityTheRateLimitLeftForLaterUsesTheMapToo() async throws {
        let zones = try Zones()
        let moment: Date = zones.moments[2]
        let metadata: [ImportedMediaMetadata] = [Self.asset(0, at: moment)]

        let on: [OrganizedMedia] = try await organize(metadata, switchOn: true, map: .zone(zones.far.identifier), lookUpNow: false)
        let off: [OrganizedMedia] = try await organize(metadata, switchOn: false, map: .zone(zones.far.identifier), lookUpNow: false)
        XCTAssertEqual(on.map(\.timeZoneIdentifier), [zones.far.identifier])
        XCTAssertEqual(on.map(\.timeConfidence), [ImportTimeConfidence.zoneUnknown])
        XCTAssertEqual(on.map(\.localDayKey), [zones.dayKey(moment, in: zones.far)])
        XCTAssertEqual(off.map(\.timeZoneIdentifier), [zones.device.identifier])
        XCTAssertEqual(off.map(\.timeConfidence), [ImportTimeConfidence.zoneUnknown], "A deferred city was a guess before too")
    }

    /// A Photos photo (no zone of its own) beside one with its own zone, in
    /// a city the lookup could not name: where the built-in map's zone has
    /// the same clock, the lent zone stands for certain, as with the switch
    /// off; where it has another clock, the map's zone stands, as a guess;
    /// where the map has open sea, the lent zone stands.
    func testAPhotoBesideAZonedOneKeepsTheLentZoneWhenTheClocksAgree() async throws {
        let plusNine: TimeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 9 * 3_600))
        // 2026-01-15 12:00 at +09:00.
        let noon = Date(timeIntervalSince1970: 1_768_435_200 + 3 * 3_600)
        let zoned: ImportedMediaMetadata = Self.zonedPhoto(at: noon, zone: plusNine.identifier)
        let lonely: ImportedMediaMetadata = Self.asset(1, at: noon.addingTimeInterval(10 * 60))
        let metadata: [ImportedMediaMetadata] = [zoned, lonely]

        let agreeing: [OrganizedMedia] = try await organize(metadata, switchOn: true, map: .zone("Asia/Tokyo"))
        let off: [OrganizedMedia] = try await organize(metadata, switchOn: false, map: .zone("Asia/Tokyo"))
        let differing: [OrganizedMedia] = try await organize(metadata, switchOn: true, map: .zone("Asia/Shanghai"))
        let atSea: [OrganizedMedia] = try await organize(metadata, switchOn: true, map: .sea)
        for result in [agreeing, off, differing, atSea] {
            let kept: OrganizedMedia = try XCTUnwrap(result.first { (media: OrganizedMedia) -> Bool in media.metadata.id == zoned.id })
            XCTAssertEqual(kept.timeZoneIdentifier, plusNine.identifier, "The photo with its own zone keeps it")
            XCTAssertEqual(kept.timeConfidence, .exact)
        }
        let lent: OrganizedMedia = try XCTUnwrap(agreeing.first { (media: OrganizedMedia) -> Bool in media.metadata.id == lonely.id })
        let lentOff: OrganizedMedia = try XCTUnwrap(off.first { (media: OrganizedMedia) -> Bool in media.metadata.id == lonely.id })
        XCTAssertEqual(lent.timeZoneIdentifier, plusNine.identifier)
        XCTAssertEqual(lent.timeConfidence, .exact)
        XCTAssertEqual(lent.localDayKey, lentOff.localDayKey)
        XCTAssertEqual(lentOff.timeZoneIdentifier, plusNine.identifier)
        XCTAssertEqual(lentOff.timeConfidence, .exact)
        let guessed: OrganizedMedia = try XCTUnwrap(differing.first { (media: OrganizedMedia) -> Bool in media.metadata.id == lonely.id })
        XCTAssertEqual(guessed.timeZoneIdentifier, "Asia/Shanghai")
        XCTAssertEqual(guessed.timeConfidence, .zoneUnknown)
        // Out at sea the lent zone comes before the nautical one.
        let lentAtSea: OrganizedMedia = try XCTUnwrap(atSea.first { (media: OrganizedMedia) -> Bool in media.metadata.id == lonely.id })
        XCTAssertEqual(lentAtSea.timeZoneIdentifier, plusNine.identifier)
        XCTAssertEqual(lentAtSea.timeConfidence, .exact)
    }

    /// A Photos photo out at sea with nothing nearby to lend a zone: the
    /// nautical zone of its longitude, as a guess, not this Mac's zone.
    func testOutAtSeaAPhotoWithoutAZoneTakesTheNauticalOne() async throws {
        let zones = try Zones()
        let metadata: [ImportedMediaMetadata] = [Self.asset(0, at: zones.moments[1])]
        let organized: [OrganizedMedia] = try await organize(metadata, switchOn: true, map: .sea)
        XCTAssertEqual(organized.map(\.timeZoneIdentifier), [NauticalTimeZone.identifier(longitude: 139.0)])
        XCTAssertEqual(organized.map(\.timeConfidence), [ImportTimeConfidence.zoneUnknown])
    }

    /// End to end from Apple Photos: an offline import with the switch on,
    /// then the backfill once online. Before the backfill every photo is
    /// already on the day it was taken where it was taken, as a guess; after
    /// it, on the same day for certain; the moments themselves never move.
    func testOfflinePhotosImportThenBackfillPutsEveryPhotoOnItsOwnDay() async throws {
        let zones = try Zones()
        let assets: [PhotosAssetDescriptor] = zones.moments.indices.map { (index: Int) -> PhotosAssetDescriptor in
            PhotosAssetDescriptor(
                localIdentifier: "builtin-zone-photo-\(index)",
                creationDate: zones.moments[index],
                location: GeoPoint(latitude: 35.0 + Double(index) * 0.002, longitude: 139.0),
                mediaType: .image,
                pixelWidth: 40 + index,
                pixelHeight: 30
            )
        }
        let importer = PhotosImporter(
            source: SyntheticAssets(assets),
            configuration: configuration(switchOn: true, map: .zone(zones.far.identifier), reads: MapReads()),
            geocoder: OfflineGeocoder(),
            geocodeCache: ImportGeocodeCache()
        )
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        _ = try await importer.importPhotos(selection: .all, container: container)

        let farDays: [String?] = zones.moments.map { (moment: Date) -> String? in zones.dayKey(moment, in: zones.far) }
        let farZones: [String?] = zones.moments.map { (_: Date) -> String? in zones.far.identifier }
        let moments: [Date?] = zones.moments.map { (moment: Date) -> Date? in moment }
        let offline: [Stored] = try Stored.all(in: container)
        XCTAssertEqual(offline.map(\.key), assets.map(\.localIdentifier))
        XCTAssertEqual(offline.map(\.dayKey), farDays, "Offline, each photo is already on its own day")
        XCTAssertEqual(offline.map(\.zone), farZones)
        XCTAssertEqual(offline.map(\.confidence), assets.map { (_: PhotosAssetDescriptor) -> ImportTimeConfidence in .zoneUnknown })
        XCTAssertEqual(offline.map(\.captureDate), moments)

        let named: Int = try await backfill(container, zone: zones.far.identifier)
        XCTAssertEqual(named, 1)
        let repaired: [Stored] = try Stored.all(in: container)
        XCTAssertEqual(repaired.map(\.dayKey), farDays, "After the backfill, the same days")
        XCTAssertEqual(repaired.map(\.zone), farZones)
        XCTAssertEqual(repaired.map(\.confidence), assets.map { (_: PhotosAssetDescriptor) -> ImportTimeConfidence in .exact }, "now for certain")
        XCTAssertEqual(repaired.map(\.captureDate), moments, "The moments never move")
    }

    /// From Apple Photos, a photo taken just after midnight where the
    /// built-in map is an hour off: offline it lands on the day before, as a
    /// guess; the backfill puts it on its own day, for certain. The moment
    /// itself never moves.
    func testThePhotosBackfillMovesAPhotoToItsOwnDay() async throws {
        let zones = try Zones()
        var farCalendar = Calendar(identifier: .gregorian)
        farCalendar.timeZone = zones.far
        let moment: Date = try XCTUnwrap(farCalendar.date(from: DateComponents(year: 2026, month: 1, day: 15, hour: 0, minute: 30)))
        let oneHourBehind: TimeZone = try XCTUnwrap(TimeZone(secondsFromGMT: zones.far.secondsFromGMT(for: moment) - 3_600))
        let dayBefore: String = zones.dayKey(moment, in: oneHourBehind)
        let ownDay: String = zones.dayKey(moment, in: zones.far)
        XCTAssertNotEqual(dayBefore, ownDay, "An hour off crosses midnight here")
        let asset = PhotosAssetDescriptor(
            localIdentifier: "builtin-zone-after-midnight",
            creationDate: moment,
            location: GeoPoint(latitude: 35.0, longitude: 139.0),
            mediaType: .image,
            pixelWidth: 40,
            pixelHeight: 30
        )
        let importer = PhotosImporter(
            source: SyntheticAssets([asset]),
            configuration: configuration(switchOn: true, map: .zone(oneHourBehind.identifier), reads: MapReads()),
            geocoder: OfflineGeocoder(),
            geocodeCache: ImportGeocodeCache()
        )
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        _ = try await importer.importPhotos(selection: .all, container: container)

        let offline: [Stored] = try Stored.all(in: container)
        let offlineDays: [String?] = offline.map(\.dayKey)
        XCTAssertEqual(offlineDays, [dayBefore])
        XCTAssertEqual(offline.map(\.confidence), [ImportTimeConfidence.zoneUnknown])

        _ = try await backfill(container, zone: zones.far.identifier)
        let repaired: [Stored] = try Stored.all(in: container)
        let repairedDays: [String?] = repaired.map(\.dayKey)
        let repairedZones: [String?] = repaired.map(\.zone)
        let repairedMoments: [Date?] = repaired.map(\.captureDate)
        XCTAssertEqual(repairedDays, [ownDay], "The backfill puts it on its own day")
        XCTAssertEqual(repairedZones, [zones.far.identifier])
        XCTAssertEqual(repaired.map(\.confidence), [ImportTimeConfidence.exact])
        XCTAssertEqual(repairedMoments, [moment], "The moment never moves")
    }

    // MARK: Clocks

    /// Two zones agree when they put the same clock on that moment: a
    /// half-hour zone, and summer time on one side only, in both
    /// hemispheres; a zone this system does not know agrees with nothing.
    func testSameClockReadsHalfHourZonesAndSummerTime() throws {
        let january: Date = try XCTUnwrap(Self.utc.date(from: DateComponents(year: 2026, month: 1, day: 15, hour: 12)))
        let july: Date = try XCTUnwrap(Self.utc.date(from: DateComponents(year: 2026, month: 7, day: 15, hour: 12)))
        let plusOne: String = try XCTUnwrap(TimeZone(secondsFromGMT: 3_600)).identifier
        let plusFiveThirty: String = try XCTUnwrap(TimeZone(secondsFromGMT: 19_800)).identifier
        let plusNineThirty: String = try XCTUnwrap(TimeZone(secondsFromGMT: 34_200)).identifier
        let plusTenThirty: String = try XCTUnwrap(TimeZone(secondsFromGMT: 37_800)).identifier

        XCTAssertTrue(ImportOrganizer.sameClock("Asia/Kolkata", plusFiveThirty, at: july))
        XCTAssertTrue(ImportOrganizer.sameClock("Europe/Berlin", plusOne, at: january))
        XCTAssertFalse(ImportOrganizer.sameClock("Europe/Berlin", plusOne, at: july), "Berlin is on summer time in July")
        XCTAssertTrue(ImportOrganizer.sameClock("Australia/Adelaide", plusTenThirty, at: january), "Adelaide's summer")
        XCTAssertTrue(ImportOrganizer.sameClock("Australia/Adelaide", plusNineThirty, at: july), "Adelaide's winter")
        XCTAssertFalse(ImportOrganizer.sameClock("Australia/Adelaide", plusNineThirty, at: january))
        XCTAssertFalse(ImportOrganizer.sameClock("Asia/Tokyo", "Not/A_Zone", at: july), "An unknown zone agrees with nothing")
        // The wall-clock form agrees on the same cases.
        XCTAssertTrue(ImportOrganizer.sameClock("Asia/Kolkata", plusFiveThirty, wallClock: july))
        XCTAssertFalse(ImportOrganizer.sameClock("Europe/Berlin", plusOne, wallClock: july))
    }

    // MARK: The shipped map

    /// The app's own map, as the switch reads it by default: Tokyo Tower is
    /// in Tokyo's zone, and so is the water two kilometres off a public beach
    /// in Barcelona (the map reaches over territorial waters); the middle of
    /// the Pacific is open sea.
    func testTheShippedMapGivesLandAndCoastItsZoneAndOpenSeaNone() {
        let tower = GeoPoint(latitude: 35.6586, longitude: 139.7454)
        let offTheBeach = GeoPoint(latitude: 41.3672, longitude: 2.2092)
        let sea = GeoPoint(latitude: 0.0, longitude: -150.0)
        XCTAssertEqual(ImportZoneFromBuiltInMap.zone(at: tower), .zone("Asia/Tokyo"))
        XCTAssertEqual(ImportZoneFromBuiltInMap.zone(at: offTheBeach), .zone("Europe/Madrid"))
        XCTAssertEqual(ImportZoneFromBuiltInMap.zone(at: sea), .sea)
    }

    // MARK: Helpers

    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return calendar
    }()

    /// Three camera photos of one day a few hundred metres apart, with a
    /// wall-clock time (06:00, 13:00, 18:00) and no offset.
    private func writeCameraFolder() throws -> (URL, [Date]) {
        let folder = try SyntheticMediaFixture.makeFolder()
        // 2026-01-15 00:00 as a wall-clock reading.
        let midnight = Date(timeIntervalSince1970: 1_768_435_200)
        var wallClocks: [Date] = []
        for (index, hour) in [6, 13, 18].enumerated() {
            let wallClock: Date = midnight.addingTimeInterval(Double(hour) * 3_600)
            try SyntheticMediaFixture.writeJPEG(
                at: folder.appendingPathComponent("camera-\(index).jpg"),
                date: wallClock,
                offset: nil,
                latitude: 35.0 + Double(index) * 0.002,
                longitude: 139.0,
                marker: 150 + index
            )
            wallClocks.append(wallClock)
        }
        return (folder, wallClocks)
    }

    /// Three camera photos with a wall-clock time and no offset: a located
    /// one at 13:00, then two without a location at 13:20 and 18:00.
    private func writeHalfLocatedFolder() throws -> (URL, [Date]) {
        let folder = try SyntheticMediaFixture.makeFolder()
        // 2026-01-15 00:00 as a wall-clock reading.
        let midnight = Date(timeIntervalSince1970: 1_768_435_200)
        var wallClocks: [Date] = []
        for (index, minutes) in [13 * 60, 13 * 60 + 20, 18 * 60].enumerated() {
            let wallClock: Date = midnight.addingTimeInterval(Double(minutes) * 60)
            let url: URL = folder.appendingPathComponent("camera-\(index).jpg")
            if index == 0 {
                try SyntheticMediaFixture.writeJPEG(at: url, date: wallClock, offset: nil, latitude: 35.0, longitude: 139.0, marker: 190)
            } else {
                try SyntheticMediaFixture.writeJPEG(at: url, date: wallClock, offset: nil, marker: 190 + index)
            }
            wallClocks.append(wallClock)
        }
        return (folder, wallClocks)
    }

    /// An iPhone photo with its offset (12:00 at +09:00) and two camera photos
    /// without one, at 12:10 and 12:20 on the camera's clock, all at one spot
    /// in Tokyo.
    private func writeMixedFolder() throws -> URL {
        let folder = try SyntheticMediaFixture.makeFolder()
        // 2026-01-15 00:00 UTC.
        let midnight = Date(timeIntervalSince1970: 1_768_435_200)
        try SyntheticMediaFixture.writeJPEG(
            at: folder.appendingPathComponent("a-phone.jpg"),
            date: midnight.addingTimeInterval(3 * 3_600),
            offset: "+09:00",
            latitude: 35.6586,
            longitude: 139.7454,
            marker: 160
        )
        for (index, minutes) in [10, 20].enumerated() {
            try SyntheticMediaFixture.writeJPEG(
                at: folder.appendingPathComponent("b-camera-\(index).jpg"),
                date: midnight.addingTimeInterval(12 * 3_600 + Double(minutes) * 60),
                offset: nil,
                latitude: 35.6587 + Double(index) * 0.0003,
                longitude: 139.7455,
                marker: 161 + index
            )
        }
        return folder
    }

    /// The switch, and a built-in map that says `map` everywhere (or what
    /// `mapAt` says at each point). No usual places, whatever other tests
    /// left in the library's choices, so the photos always make a chapter.
    private func configuration(
        switchOn: Bool,
        map: BuiltInMapZone?,
        reads: MapReads,
        mapAt: (@Sendable (GeoPoint) -> BuiltInMapZone?)? = nil
    ) -> ImportConfiguration {
        var result = ImportConfiguration(
            zoneFromBuiltInMap: switchOn,
            builtInTimeZone: { (point: GeoPoint) -> BuiltInMapZone? in
                reads.record()
                if let mapAt { return mapAt(point) }
                return map
            }
        )
        result.knownPlaces = KnownPlaceBook()
        return result
    }

    private func importFolder(
        _ folder: URL,
        geocoder: any ImportGeocoder,
        switchOn: Bool,
        map: BuiltInMapZone?,
        reads: MapReads = MapReads(),
        into existing: ModelContainer? = nil,
        mapAt: (@Sendable (GeoPoint) -> BuiltInMapZone?)? = nil
    ) async throws -> [Stored] {
        let importer = FolderImporter(
            configuration: configuration(switchOn: switchOn, map: map, reads: reads, mapAt: mapAt),
            geocoder: geocoder,
            geocodeCache: ImportGeocodeCache(),
            geocodeDelay: { true },
            timeZoneDelay: {}
        )
        let container: ModelContainer = try existing ?? MomentsPersistence.makeContainer(inMemory: true)
        _ = try await importer.importFolder(folder, container: container)
        return try Stored.all(in: container)
    }

    /// `lookUpNow: false` is a full rate window: every city is left to the backfill.
    private func organize(
        _ metadata: [ImportedMediaMetadata],
        switchOn: Bool,
        map: BuiltInMapZone?,
        reads: MapReads = MapReads(),
        lookUpNow: Bool = true
    ) async throws -> [OrganizedMedia] {
        let organizer = ImportOrganizer(
            configuration: configuration(switchOn: switchOn, map: map, reads: reads),
            geocoder: OfflineGeocoder(),
            geocodeCache: ImportGeocodeCache(),
            geocodeDelay: { lookUpNow },
            timeZoneDelay: {}
        )
        return try await organizer.organize(metadata).media
    }

    /// Online again: Apple's lookup answers in `zone`, and a zone it settles
    /// also settles the review question about it (the switch's part) unless
    /// `clearsZoneReviews` is false.
    private func backfill(_ container: ModelContainer, zone: String, clearsZoneReviews: Bool = true) async throws -> Int {
        try await PlaceNameBackfill(
            geocoder: OnlineGeocoder(zoneIdentifier: zone),
            geocodeCache: ImportGeocodeCache(),
            pace: {},
            clearsZoneReviews: clearsZoneReviews
        ).run(container: container)
    }

    /// Each chapter's first and last moment as stored, in order.
    private static func chapterDates(in container: ModelContainer) throws -> [[Date?]] {
        let context = ModelContext(container)
        let trips: [Trip] = try context.fetch(FetchDescriptor<Trip>())
        let dates: [[Date?]] = trips.map { (trip: Trip) -> [Date?] in [trip.startDate, trip.endDate] }
        return dates.sorted { (lhs: [Date?], rhs: [Date?]) -> Bool in
            (lhs[0] ?? .distantPast) < (rhs[0] ?? .distantPast)
        }
    }

    /// A photo with its own zone, as a camera that writes its offset gives
    /// it: an absolute moment and a zone, at the assets' first spot.
    private static func zonedPhoto(at moment: Date, zone: String) -> ImportedMediaMetadata {
        ImportedMediaMetadata(
            id: "builtin-zone-zoned",
            bookmarkData: Data(),
            fileName: "builtin-zone-zoned.jpg",
            contentHash: "builtin-zone-zoned",
            captureDate: moment,
            captureDateSource: .exif,
            timeZoneOffsetMinutes: (TimeZone(identifier: zone)?.secondsFromGMT(for: moment) ?? 0) / 60,
            latitude: 35.0,
            longitude: 139.0,
            width: 48,
            height: 36,
            kind: .image,
            duration: nil,
            exactCaptureDate: moment,
            timeConfidence: .exact,
            timeZoneIdentifier: zone
        )
    }

    /// An Apple Photos asset as the importer reads it: an absolute moment,
    /// a position, no zone.
    private static func asset(_ index: Int, at moment: Date) -> ImportedMediaMetadata {
        ImportedMediaMetadata(
            id: "builtin-zone-asset-\(index)",
            bookmarkData: Data(),
            fileName: "builtin-zone-asset-\(index).heic",
            contentHash: "builtin-zone-asset-\(index)",
            captureDate: moment,
            captureDateSource: .asset,
            timeZoneOffsetMinutes: nil,
            latitude: 35.0 + Double(index) * 0.002,
            longitude: 139.0,
            width: 40 + index,
            height: 30,
            kind: .image,
            duration: nil
        )
    }
}
