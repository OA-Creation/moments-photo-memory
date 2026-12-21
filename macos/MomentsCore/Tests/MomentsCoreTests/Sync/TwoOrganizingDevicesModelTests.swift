import Foundation
import XCTest
@testable import MomentsCore

// A model of one person's two devices that both organize (iOS plan,
// section 2.1, "the phone works on its own"; follow-up analysis, section
// 3.6). His Mac and his iPhone each import new photos, put them into
// chapters and sync the result through his own zone, using the real sync
// layer (`SyncCoordinator`, `SyncMerger`) over an in-memory zone.
//
// The organizing step is a small stand-in for the app's import
// (`PhotosImporter.save`: new photos join a chapter whose dates are within
// the gap, otherwise they start a suggested chapter whose ID is a hash of
// its photos) and for `TripRegrouping` (only untouched suggestions are
// regrouped or removed). Grouping is by time only, which is enough to show
// how two devices' results meet.
//
// The rules under test:
// 1. Sync first, organize after: a device fetches before it organizes, so
//    new photos join the chapter the other device made, and a photo the
//    zone already holds is never organized a second time.
// 2. Both offline: each photo's chapter is the one written last (the
//    existing per-field merge).
// 3. After a sync, each device tidies its untouched suggestions: their
//    photos are grouped again by the same rule (the "later device carries
//    on" rule extended to photos that arrived together), photos whose
//    chapter is gone are organized again, dates follow the photos, and a
//    suggestion that this device saw lose all its photos is removed. A
//    chapter anyone touched (named, confirmed, edited by hand, or holding
//    a photo placed by hand) is never regrouped or removed by a tidy; its
//    dates only ever widen to cover its photos.
// 4. A person's edit beats the other device's deletion: a chapter a
//    person on this device edited, or placed a photo into, since its last
//    sync comes back when the zone deleted it meanwhile (a zone deletion
//    otherwise beats any edit, so a rename racing a cleanup would be
//    lost). This holds whether the deletion was a tidy or a person, and
//    it reverses the sync layer's "never re-create it"
//    (`saveFailedBecauseRecordIsGone`) for chapters only. Automatic
//    changes (an import widening a chapter) never bring one back.
// 5. Faces: a face record's ID comes from the photo's identity and the
//    face's position, and a scan that finds the same face again lands on
//    the same record.
//
// What the model takes for granted, and the app must make true before
// the iPhone stage (each is a requirement, not today's behaviour):
// - The same photo has the same ID on both devices (plan, stage 0, item
//   0-1), and the import looks photos up by that ID. Today it looks them
//   up by `photosLocalIdentifier`, which differs per device.
// - A device fetches before it organizes; nothing in the app enforces
//   that yet.
// - The tidy writes only what changed. Today's `TripRegrouping` renames
//   (with localized names) and restamps every chapter it keeps, and runs
//   once per rules version; run after every sync as it is, two devices
//   would keep overwriting each other.
// - Both devices group with the same rules version and settings (home,
//   known places); otherwise their regroups disagree. The tidy should
//   wait while the two run different rules versions.
// - A photo placed by hand is marked in synced data, in a field of its
//   own that an automatic move clears and that merges together with the
//   photo's chapter. The model uses the photo's `updatedBy`, which is not
//   that: the app also sets it for location edits, and the merge keeps a
//   losing side's editor (see the gap test at the end). Today the lock
//   (`TripAssignmentLocks`) and the chosen cover stay on the Mac, so the
//   other device would regroup the photo.
// - Face records (rule 5) are modelled as plain values, not through the
//   sync layer: they need a record type of their own, merged as a whole,
//   and duplicates folded by the rule below need deletions that race like
//   chapter deletions do.
// - The chapters a device saw holding photos are saved across launches.
// - Grouping here is by time only; the real segmenter also uses places.
//
// All records are synthetic.

/// One of his devices: one library, one link to his own zone, and the
/// organizing rules above.
final class OrganizingDevice {
    /// Photos within this time of a chapter join it.
    static let gap: TimeInterval = 6 * 3600

    let local: InMemorySyncLocalStore
    let coordinator: SyncCoordinator
    let driver: InMemorySyncDriver
    private let folder: URL
    /// Chapters this device has seen holding photos.
    private(set) var seenWithPhotos = Set<String>()
    /// Records a person edited here that the zone has not confirmed yet.
    private(set) var handEdits = Set<SyncRecordKey>()

    init(server: InMemorySyncServer) throws {
        let folder: URL = SyncFixtures.temporaryFolder()
        let state: SyncStateStore = try SyncStateStore(folder: folder)
        let local = InMemorySyncLocalStore()
        let accounts = SyncAccountMap(currentAccountID: SyncFixtures.ownerAccount, partnerAccountID: nil)
        let coordinator = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, space: .own, local: local)
        self.folder = folder
        self.local = local
        self.coordinator = coordinator
        self.driver = InMemorySyncDriver(coordinator: coordinator, server: server)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: Writing, as the app reports it

    func write(_ record: SyncRecord) {
        local.write(record)
        coordinator.localRecordChanged(record.key)
        seenWithPhotos.formUnion(tripsWithPhotos)
    }

    func remove(_ key: SyncRecordKey) {
        local.remove(key)
        coordinator.localRecordDeleted(key)
    }

    // MARK: Reading

    var trips: [SyncRecord] {
        local.records.values.filter { (record: SyncRecord) -> Bool in record.type == .trip }
    }

    var photos: [SyncRecord] {
        local.records.values.filter { (record: SyncRecord) -> Bool in record.type == .mediaItem }
    }

    func trip(_ id: String) -> SyncRecord? {
        local.record(for: SyncRecordKey(.trip, id))
    }

    func chapter(of photoID: String) -> String? {
        local.record(for: SyncRecordKey(.mediaItem, photoID))?.string("tripID")
    }

    /// Photo ID to chapter ID.
    var placement: [String: String] {
        var result: [String: String] = [:]
        for photo in photos {
            if let tripID = photo.string("tripID") { result[photo.id] = tripID }
        }
        return result
    }

    /// Chapter ID to its photo IDs.
    var chapters: [String: Set<String>] {
        var result: [String: Set<String>] = [:]
        for trip in trips { result[trip.id] = [] }
        for (photoID, tripID) in placement where result[tripID] != nil {
            result[tripID, default: []].insert(photoID)
        }
        return result
    }

    var tripsWithPhotos: Set<String> {
        Set(chapters.filter { (entry: (key: String, value: Set<String>)) -> Bool in !entry.value.isEmpty }.keys)
    }

    var nothingQueued: Bool { coordinator.pending.isEmpty }

    // MARK: Hand edits

    /// A chapter renamed by hand: touched from now on.
    func rename(_ tripID: String, to name: String, at now: Double) {
        guard var trip = trip(tripID) else { return XCTFail("no chapter \(tripID)") }
        trip["overrideName"] = .string(name)
        trip["updatedBy"] = .string(SyncAccountMap.localAlias)
        trip["updatedAt"] = .date(SyncFixtures.at(now))
        handEdits.insert(trip.key)
        write(trip)
    }

    /// A chapter deleted by hand: its photos leave it.
    func deleteByHand(_ tripID: String, at now: Double) {
        for photo in photos where photo.string("tripID") == tripID {
            var out: SyncRecord = photo
            out["tripID"] = nil
            out["updatedBy"] = .string(SyncAccountMap.localAlias)
            out["updatedAt"] = .date(SyncFixtures.at(now))
            handEdits.insert(out.key)
            write(out)
        }
        handEdits.remove(SyncRecordKey(.trip, tripID))
        remove(SyncRecordKey(.trip, tripID))
    }

    /// A photo moved into a chapter by hand (`TripEdits.move`).
    func moveByHand(_ photoID: String, to tripID: String, at now: Double) {
        guard var photo = local.record(for: SyncRecordKey(.mediaItem, photoID)) else { return XCTFail("no photo \(photoID)") }
        photo["tripID"] = .reference(tripID)
        photo["updatedBy"] = .string(SyncAccountMap.localAlias)
        photo["updatedAt"] = .date(SyncFixtures.at(now))
        handEdits.insert(photo.key)
        write(photo)
    }

    /// A chapter made by hand, confirmed.
    func makeChapter(_ tripID: String, name: String, from start: Double, to end: Double, at now: Double) {
        var trip = SyncRecord(type: .trip, id: tripID)
        trip["name"] = .string(name)
        trip["startDate"] = .date(SyncFixtures.at(start))
        trip["endDate"] = .date(SyncFixtures.at(end))
        trip["suggestionStatusRaw"] = .string("confirmed")
        trip["confirmedAt"] = .date(SyncFixtures.at(now))
        trip["updatedBy"] = .string(SyncAccountMap.localAlias)
        trip["updatedAt"] = .date(SyncFixtures.at(now))
        handEdits.insert(trip.key)
        write(trip)
    }

    // MARK: Organizing

    /// Rule 1: new photos from the device's photo library. A photo the
    /// library already holds (the other device imported it and it arrived
    /// with the last fetch) is not organized again.
    func importPhotos(_ taken: [String: Double], at now: Double) {
        let new: [String: Double] = taken.filter { (entry: (key: String, value: Double)) -> Bool in
            local.record(for: SyncRecordKey(.mediaItem, entry.key)) == nil
        }
        organize(new, joiningExisting: true, at: now)
    }

    /// Groups photos by time; each group joins the nearest chapter within
    /// the gap (when `joiningExisting`) or starts a suggestion.
    private func organize(_ taken: [String: Double], joiningExisting: Bool, at now: Double) {
        for group in Self.groups(taken) {
            let times: [Double] = group.map { (id: String) -> Double in taken[id]! }
            let start: Double = times.min()!
            let end: Double = times.max()!
            let target: SyncRecord?
            if joiningExisting {
                target = nearestChapter(start: start, end: end)
            } else {
                target = nil
            }
            let tripID: String = target?.id ?? Self.suggestionID(group)
            for id in group where chapter(of: id) != tripID {
                write(photoRecord(id, taken: taken[id]!, trip: tripID, at: now))
            }
            if let target {
                widen(target, start: start, end: end, at: now)
            } else if trip(tripID) == nil {
                write(Self.suggestion(tripID, start: start, end: end, at: now))
            } else {
                widen(trip(tripID)!, start: start, end: end, at: now)
            }
        }
    }

    private func nearestChapter(start: Double, end: Double) -> SyncRecord? {
        let candidates: [(trip: SyncRecord, distance: Double, start: Double)] = trips.compactMap { (trip: SyncRecord) -> (trip: SyncRecord, distance: Double, start: Double)? in
            guard let span = Self.span(of: trip) else { return nil }
            let distance: Double = max(0, max(start - span.end, span.start - end))
            guard distance <= Self.gap else { return nil }
            return (trip, distance, span.start)
        }
        let best = candidates.min { (lhs: (trip: SyncRecord, distance: Double, start: Double), rhs: (trip: SyncRecord, distance: Double, start: Double)) -> Bool in
            if lhs.distance != rhs.distance { return lhs.distance < rhs.distance }
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            return lhs.trip.id < rhs.trip.id
        }
        return best?.trip
    }

    private func widen(_ trip: SyncRecord, start: Double, end: Double, at now: Double) {
        guard let span = Self.span(of: trip) else { return }
        let newStart: Double = min(span.start, start)
        let newEnd: Double = max(span.end, end)
        guard newStart != span.start || newEnd != span.end else { return }
        var widened: SyncRecord = trip
        widened["startDate"] = .date(SyncFixtures.at(newStart))
        widened["endDate"] = .date(SyncFixtures.at(newEnd))
        widened["updatedAt"] = .date(SyncFixtures.at(now))
        write(widened)
    }

    private func photoRecord(_ id: String, taken: Double, trip tripID: String, at now: Double) -> SyncRecord {
        var photo: SyncRecord = local.record(for: SyncRecordKey(.mediaItem, id)) ?? SyncFixtures.media(id, trip: nil)
        photo["captureDate"] = .date(SyncFixtures.at(taken))
        photo["tripID"] = .reference(tripID)
        // An automatic move clears the hand mark.
        photo["updatedBy"] = nil
        photo["updatedAt"] = .date(SyncFixtures.at(now))
        return photo
    }

    // MARK: Sync and tidy

    /// Rules 1, 3 and 4: fetch, send, tidy what the sync changed, send
    /// again. `sendFirst` sends before fetching, as after a local edit.
    func syncAndTidy(at now: Double, sendFirst: Bool = false) {
        seenWithPhotos.formUnion(tripsWithPhotos)
        let editedTouched: [SyncRecord] = touchedEditsNotInZone
        if sendFirst { driver.send() }
        driver.fetch()
        seenWithPhotos.formUnion(tripsWithPhotos)
        driver.send()
        bringBack(editedTouched)
        seenWithPhotos.formUnion(tripsWithPhotos)
        tidy(at: now)
        driver.send()
        forgetConfirmedHandEdits()
    }

    /// Chapters a person edited here, or placed a photo into here, that
    /// the zone has not confirmed yet.
    private var touchedEditsNotInZone: [SyncRecord] {
        var result: [SyncRecordKey: SyncRecord] = [:]
        for key in handEdits {
            guard let record = local.record(for: key) else { continue }
            if key.type == .trip {
                result[key] = record
            } else if let tripID = record.string("tripID"), let trip = trip(tripID) {
                result[trip.key] = trip
            }
        }
        return Array(result.values)
    }

    private func forgetConfirmedHandEdits() {
        handEdits = handEdits.filter { (key: SyncRecordKey) -> Bool in
            guard let record = local.record(for: key) else { return false }
            guard let base = coordinator.state.base(for: key) else { return true }
            return SyncCoordinator.comparable(base).digest != SyncCoordinator.comparable(record).digest
        }
    }

    /// Rule 4: such a chapter that the zone deleted meanwhile is saved
    /// again as a new record.
    private func bringBack(_ edited: [SyncRecord]) {
        for trip in edited where local.record(for: trip.key) == nil {
            write(trip)
        }
    }

    /// Rule 3. Only with the whole zone here: a chapter whose photos are
    /// still on the way would look empty.
    func tidy(at now: Double) {
        guard coordinator.zoneIsComplete else { return }
        seenWithPhotos.formUnion(tripsWithPhotos)

        // A photo whose chapter is gone is organized again, like a new one.
        let known: Set<String> = Set(trips.map(\.id))
        var lost: [String: Double] = [:]
        for photo in photos {
            guard let tripID = photo.string("tripID"), !known.contains(tripID), let taken = photo.date("captureDate") else { continue }
            lost[photo.id] = taken.timeIntervalSince(SyncFixtures.t0)
        }
        if !lost.isEmpty { organize(lost, joiningExisting: true, at: now) }

        // A chapter holding a photo placed by hand counts as touched.
        var handPlaced = Set<String>()
        for photo in photos where photo.string("updatedBy") != nil {
            if let tripID = photo.string("tripID") { handPlaced.insert(tripID) }
        }
        let untouched: Set<String> = Set(trips.filter { (trip: SyncRecord) -> Bool in
            Self.isUntouched(trip) && !handPlaced.contains(trip.id)
        }.map(\.id))
        let tripIDs: Set<String> = Set(trips.map(\.id))

        // Photos in an untouched suggestion are grouped again by the
        // import's rule.
        var free: [String: Double] = [:]
        var current: [String: String] = [:]
        for photo in photos {
            guard let tripID = photo.string("tripID"), let taken = photo.date("captureDate") else { continue }
            guard untouched.contains(tripID), tripIDs.contains(tripID) else { continue }
            free[photo.id] = taken.timeIntervalSince(SyncFixtures.t0)
            current[photo.id] = tripID
        }
        var kept = Set<String>()
        for group in Self.groups(free) {
            // The untouched suggestion holding most of the group carries
            // on, the same choice on every device.
            var counts: [String: Int] = [:]
            for id in group {
                if let tripID = current[id], untouched.contains(tripID), !kept.contains(tripID) { counts[tripID, default: 0] += 1 }
            }
            let carriedOn: String? = counts.min { (lhs: (key: String, value: Int), rhs: (key: String, value: Int)) -> Bool in
                lhs.value != rhs.value ? lhs.value > rhs.value : lhs.key < rhs.key
            }?.key
            let tripID: String = carriedOn ?? Self.suggestionID(group)
            kept.insert(tripID)
            for id in group where current[id] != tripID {
                write(photoRecord(id, taken: free[id]!, trip: tripID, at: now))
            }
            let times: [Double] = group.map { (id: String) -> Double in free[id]! }
            if let existing = trip(tripID) {
                // Dates follow the photos.
                guard let span = Self.span(of: existing), span.start != times.min()! || span.end != times.max()! else { continue }
                var dated: SyncRecord = existing
                dated["startDate"] = .date(SyncFixtures.at(times.min()!))
                dated["endDate"] = .date(SyncFixtures.at(times.max()!))
                dated["updatedAt"] = .date(SyncFixtures.at(now))
                write(dated)
            } else {
                write(Self.suggestion(tripID, start: times.min()!, end: times.max()!, at: now))
            }
        }

        // A touched chapter only ever widens to cover its photos.
        let members: [String: Set<String>] = chapters
        for trip in trips where !untouched.contains(trip.id) {
            let times: [Double] = (members[trip.id] ?? []).compactMap { (id: String) -> Double? in
                local.record(for: SyncRecordKey(.mediaItem, id))?.date("captureDate")?.timeIntervalSince(SyncFixtures.t0)
            }
            guard let first = times.min(), let last = times.max() else { continue }
            widen(trip, start: first, end: last, at: now)
        }

        // A suggestion this device saw holding photos and now empty goes.
        // One that only ever arrived empty stays: its photos may still be
        // on the way.
        let left: [String: Set<String>] = chapters
        for tripID in untouched where seenWithPhotos.contains(tripID) && (left[tripID]?.isEmpty ?? true) {
            remove(SyncRecordKey(.trip, tripID))
        }
    }

    // MARK: Rules shared with the app

    /// No person touched it (`TripRegrouping.isTouched`).
    static func isUntouched(_ trip: SyncRecord) -> Bool {
        let status: String? = trip.string("suggestionStatusRaw")
        let untouchedStatus: Bool = status == nil || status == "" || status == "suggestion"
        return untouchedStatus
            && trip.string("updatedBy") == nil
            && trip.date("confirmedAt") == nil
            && trip.string("overrideName") == nil
            && trip.string("mergeOverrideID") == nil
            && trip.string("splitOverrideDayKeys") == nil
    }

    static func span(of trip: SyncRecord) -> (start: Double, end: Double)? {
        guard let start = trip.date("startDate"), let end = trip.date("endDate") else { return nil }
        return (start.timeIntervalSince(SyncFixtures.t0), end.timeIntervalSince(SyncFixtures.t0))
    }

    /// Photos sorted by time, split wherever two neighbours are more than
    /// the gap apart.
    static func groups(_ taken: [String: Double]) -> [[String]] {
        let sorted: [(id: String, time: Double)] = taken.map { (entry: (key: String, value: Double)) -> (id: String, time: Double) in (entry.key, entry.value) }
            .sorted { (lhs: (id: String, time: Double), rhs: (id: String, time: Double)) -> Bool in
                lhs.time != rhs.time ? lhs.time < rhs.time : lhs.id < rhs.id
            }
        var result: [[String]] = []
        var last: Double?
        for photo in sorted {
            if let last, photo.time - last <= gap {
                result[result.count - 1].append(photo.id)
            } else {
                result.append([photo.id])
            }
            last = photo.time
        }
        return result
    }

    /// The import's suggestion ID: a hash of its photos, so two devices
    /// that group the same photos make the same chapter.
    static func suggestionID(_ photoIDs: [String]) -> String {
        "trip-" + SyncDigest.hex("trip\u{0}" + photoIDs.sorted().joined(separator: "\u{0}"))
    }

    static func suggestion(_ id: String, start: Double, end: Double, at now: Double) -> SyncRecord {
        var trip = SyncRecord(type: .trip, id: id)
        trip["name"] = .string("Suggested chapter")
        trip["startDate"] = .date(SyncFixtures.at(start))
        trip["endDate"] = .date(SyncFixtures.at(end))
        trip["suggestionStatusRaw"] = .string("suggestion")
        trip["updatedAt"] = .date(SyncFixtures.at(now))
        return trip
    }
}

final class TwoOrganizingDevicesModelTests: XCTestCase {
    private var zone: InMemorySyncServer!
    private var mac: OrganizingDevice!
    private var phone: OrganizingDevice!

    private static let hour: Double = 3600

    override func setUpWithError() throws {
        zone = InMemorySyncServer()
        mac = try OrganizingDevice(server: zone)
        phone = try OrganizingDevice(server: zone)
    }

    override func tearDown() {
        mac = nil
        phone = nil
        zone = nil
    }

    /// The zone's copy of a record, by its Moments ID.
    private func inZone(_ type: SyncRecordType, _ id: String) -> SyncRecord? {
        zone.record(type: type, recordName: SyncRecordName.make(type: type, id: id))
    }

    /// A day of five photos, an hour apart, starting `day` days after t0.
    private static func day(_ day: Int, _ ids: [String]) -> [String: Double] {
        var result: [String: Double] = [:]
        for (index, id) in ids.enumerated() {
            result[id] = Double(day) * 86_400 + Double(index) * hour
        }
        return result
    }

    /// Both devices sync and tidy in turn until nothing is left to send.
    private func settle(from now: Double, file: StaticString = #filePath, line: UInt = #line) {
        var clock: Double = now
        for _ in 0..<6 {
            mac.syncAndTidy(at: clock)
            clock += 1
            phone.syncAndTidy(at: clock)
            clock += 1
        }
        mac.syncAndTidy(at: clock)
        XCTAssertTrue(mac.nothingQueued, "the Mac still has changes to send", file: file, line: line)
        XCTAssertTrue(phone.nothingQueued, "the phone still has changes to send", file: file, line: line)
    }

    private func assertSameLibrary(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(mac.chapters, phone.chapters, "the two devices disagree on the chapters", file: file, line: line)
        XCTAssertEqual(mac.placement, phone.placement, file: file, line: line)
        for trip in mac.trips {
            let other: SyncRecord? = phone.trip(trip.id)
            XCTAssertEqual(OrganizingDevice.span(of: trip)?.start, other.flatMap(OrganizingDevice.span(of:))?.start, file: file, line: line)
            XCTAssertEqual(OrganizingDevice.span(of: trip)?.end, other.flatMap(OrganizingDevice.span(of:))?.end, file: file, line: line)
            XCTAssertEqual(trip.string("overrideName"), other?.string("overrideName"), file: file, line: line)
        }
        // The zone holds the same chapters.
        for trip in mac.trips {
            XCTAssertNotNil(inZone(.trip, trip.id), "chapter \(trip.id) is not in the zone", file: file, line: line)
        }
        // And every photo in the same chapter there.
        for (photoID, tripID) in mac.placement {
            XCTAssertEqual(inZone(.mediaItem, photoID)?.string("tripID"), tripID, "photo \(photoID) differs in the zone", file: file, line: line)
        }
    }

    /// Every chapter's dates cover its photos, no photo points at a chapter
    /// that is gone, and no untouched suggestion is left empty.
    private func assertTidy(_ device: OrganizingDevice, file: StaticString = #filePath, line: UInt = #line) {
        let chapters: [String: Set<String>] = device.chapters
        for (photoID, tripID) in device.placement {
            XCTAssertNotNil(chapters[tripID], "photo \(photoID) points at a chapter that is gone", file: file, line: line)
        }
        for trip in device.trips {
            let members: Set<String> = chapters[trip.id] ?? []
            if OrganizingDevice.isUntouched(trip) {
                XCTAssertFalse(members.isEmpty, "untouched suggestion \(trip.id) is empty", file: file, line: line)
            }
            guard let span = OrganizingDevice.span(of: trip) else { continue }
            for id in members {
                let taken: Double = device.local.record(for: SyncRecordKey(.mediaItem, id))!.date("captureDate")!.timeIntervalSince(SyncFixtures.t0)
                XCTAssertTrue(span.start <= taken && taken <= span.end, "chapter \(trip.id) does not cover photo \(id)", file: file, line: line)
            }
        }
    }

    // MARK: Rule 1: sync first, organize after

    func testTheSecondDeviceCarriesOnTheFirstDevicesChapter() {
        let first: [String: Double] = Self.day(1, ["m1", "m2", "m3"])
        mac.importPhotos(first, at: 10)
        mac.syncAndTidy(at: 11)
        let chapter: String = mac.chapter(of: "m1")!

        // The phone syncs first, then finds the same three photos plus two
        // taken later that day.
        phone.syncAndTidy(at: 20)
        var later: [String: Double] = first
        later["m4"] = 86_400 + 3 * Self.hour
        later["m5"] = 86_400 + 4 * Self.hour
        phone.importPhotos(later, at: 21)
        settle(from: 30)

        XCTAssertEqual(mac.chapters, [chapter: ["m1", "m2", "m3", "m4", "m5"]])
        assertSameLibrary()
        assertTidy(mac)
        assertTidy(phone)
        // The phone only wrote the two new photos and widened the chapter.
        XCTAssertEqual(mac.local.record(for: SyncRecordKey(.mediaItem, "m1"))?.date("updatedAt"), SyncFixtures.at(10))
    }

    func testPhotosAlreadyInTheZoneAreNeverOrganizedTwice() {
        mac.importPhotos(Self.day(1, ["m1", "m2"]), at: 10)
        mac.syncAndTidy(at: 11)
        phone.syncAndTidy(at: 20)
        let before: [String: SyncRecord] = Dictionary(uniqueKeysWithValues: phone.photos.map { (photo: SyncRecord) -> (String, SyncRecord) in (photo.id, photo) })

        phone.importPhotos(Self.day(1, ["m1", "m2"]), at: 21)

        XCTAssertTrue(phone.nothingQueued)
        for photo in phone.photos { XCTAssertEqual(photo, before[photo.id]) }
    }

    func testANewDayOnTheOtherDeviceStartsItsOwnChapter() {
        mac.importPhotos(Self.day(1, ["m1", "m2"]), at: 10)
        mac.syncAndTidy(at: 11)
        phone.syncAndTidy(at: 20)
        phone.importPhotos(Self.day(5, ["m3", "m4"]), at: 21)
        settle(from: 30)

        XCTAssertEqual(mac.chapters.count, 2)
        XCTAssertNotEqual(mac.chapter(of: "m1"), mac.chapter(of: "m3"))
        assertSameLibrary()
        assertTidy(mac)
    }

    func testANewPhotoJoinsAChapterTheOtherDeviceNamed() {
        mac.importPhotos(Self.day(1, ["m1", "m2"]), at: 10)
        let chapter: String = mac.chapter(of: "m1")!
        mac.rename(chapter, to: "Named on the Mac", at: 11)
        mac.syncAndTidy(at: 12)

        phone.syncAndTidy(at: 20)
        phone.importPhotos(["m3": 86_400 + 2 * Self.hour], at: 21)
        settle(from: 30)

        XCTAssertEqual(mac.chapters, [chapter: ["m1", "m2", "m3"]])
        XCTAssertEqual(phone.trip(chapter)?.string("overrideName"), "Named on the Mac")
        assertSameLibrary()
    }

    // MARK: Rule 2 and 3: both offline

    func testBothOfflineWithTheSamePhotosMakeOneChapter() {
        zone.isReachable = false
        let photos: [String: Double] = Self.day(1, ["m1", "m2", "m3", "m4"])
        mac.importPhotos(photos, at: 10)
        phone.importPhotos(photos, at: 20)
        XCTAssertEqual(mac.chapters, phone.chapters, "the same photos make the same suggestion on both")

        zone.isReachable = true
        settle(from: 30)

        XCTAssertEqual(mac.chapters.count, 1)
        assertSameLibrary()
        assertTidy(mac)
        assertTidy(phone)
    }

    /// The phone saw more photos and wrote later: every overlapping photo
    /// takes the phone's chapter, and the Mac's suggestion, now empty, goes.
    func testBothOfflineTheLaterWriteWinsAndTheEmptySuggestionGoes() {
        zone.isReachable = false
        let all: [String: Double] = Self.day(1, ["m1", "m2", "m3", "m4", "m5"])
        let early: [String: Double] = all.filter { (entry: (key: String, value: Double)) -> Bool in ["m1", "m2", "m3"].contains(entry.key) }
        mac.importPhotos(early, at: 10)
        phone.importPhotos(all, at: 20)
        let macChapter: String = mac.chapter(of: "m1")!
        let phoneChapter: String = phone.chapter(of: "m1")!
        XCTAssertNotEqual(macChapter, phoneChapter)

        zone.isReachable = true
        settle(from: 30)

        XCTAssertEqual(mac.chapters, [phoneChapter: ["m1", "m2", "m3", "m4", "m5"]])
        XCTAssertNil(inZone(.trip, macChapter), "the empty suggestion is gone from the zone")
        assertSameLibrary()
        assertTidy(mac)
        assertTidy(phone)
    }

    /// The other order: the device with fewer photos wrote later, so the
    /// per-photo rule alone would leave the day split in two chapters. The
    /// tidy groups the untouched suggestions again and the day is one
    /// chapter, the same one on both devices.
    func testBothOfflineTheEarlierBiggerSetDoesNotLeaveTheDaySplit() {
        zone.isReachable = false
        let all: [String: Double] = Self.day(1, ["m1", "m2", "m3", "m4", "m5"])
        let early: [String: Double] = all.filter { (entry: (key: String, value: Double)) -> Bool in ["m1", "m2", "m3"].contains(entry.key) }
        phone.importPhotos(all, at: 10)
        mac.importPhotos(early, at: 20)

        zone.isReachable = true
        settle(from: 30)

        XCTAssertEqual(mac.chapters.count, 1, "the day is one chapter: \(mac.chapters)")
        XCTAssertEqual(mac.chapters.values.first, ["m1", "m2", "m3", "m4", "m5"])
        assertSameLibrary()
        assertTidy(mac)
        assertTidy(phone)
    }

    /// The per-photo rule alone, without the tidy, does split the day: this
    /// is why rule 3 regroups untouched suggestions instead of only
    /// clearing empty ones.
    func testWithoutTheRegroupTheDayWouldStaySplit() {
        zone.isReachable = false
        let all: [String: Double] = Self.day(1, ["m1", "m2", "m3", "m4", "m5"])
        let early: [String: Double] = all.filter { (entry: (key: String, value: Double)) -> Bool in ["m1", "m2", "m3"].contains(entry.key) }
        phone.importPhotos(all, at: 10)
        mac.importPhotos(early, at: 20)
        zone.isReachable = true
        for _ in 0..<3 {
            mac.driver.sync()
            phone.driver.sync()
        }

        XCTAssertEqual(mac.placement, phone.placement, "the per-photo rule converges")
        XCTAssertEqual(Set(mac.placement.values).count, 2, "but leaves the day in two chapters")
    }

    func testBothOfflineOnDifferentDaysKeepsBothChapters() {
        zone.isReachable = false
        mac.importPhotos(Self.day(1, ["m1", "m2"]), at: 10)
        phone.importPhotos(Self.day(3, ["m3", "m4"]), at: 20)
        zone.isReachable = true
        settle(from: 30)

        XCTAssertEqual(mac.chapters.count, 2)
        XCTAssertEqual(Set(mac.chapters.values), [["m1", "m2"], ["m3", "m4"]])
        assertSameLibrary()
    }

    /// The Mac named its chapter while offline: that chapter is touched and
    /// is never removed or regrouped, even when the phone's later write
    /// takes its photos.
    func testATouchedChapterIsNeverRemoved() {
        zone.isReachable = false
        let all: [String: Double] = Self.day(1, ["m1", "m2", "m3", "m4"])
        let early: [String: Double] = all.filter { (entry: (key: String, value: Double)) -> Bool in ["m1", "m2"].contains(entry.key) }
        mac.importPhotos(early, at: 10)
        let named: String = mac.chapter(of: "m1")!
        mac.rename(named, to: "Named offline", at: 11)
        phone.importPhotos(all, at: 20)
        zone.isReachable = true
        settle(from: 30)

        XCTAssertEqual(mac.trip(named)?.string("overrideName"), "Named offline")
        XCTAssertNotNil(inZone(.trip, named))
        assertSameLibrary()
    }

    func testAChapterMadeByHandStaysWhenItEmpties() {
        mac.makeChapter("trip-hand", name: "Made by hand", from: 86_400, to: 86_400 + Self.hour, at: 5)
        mac.importPhotos(Self.day(1, ["m1", "m2"]), at: 6)
        XCTAssertEqual(mac.chapters, ["trip-hand": ["m1", "m2"]])
        mac.syncAndTidy(at: 7)
        phone.syncAndTidy(at: 8)

        // The phone moves both photos out into another chapter made by
        // hand; both devices saw the first one holding photos.
        phone.makeChapter("trip-other", name: "Other", from: 86_400, to: 86_400 + Self.hour, at: 20)
        phone.moveByHand("m1", to: "trip-other", at: 21)
        phone.moveByHand("m2", to: "trip-other", at: 21)
        settle(from: 30)

        XCTAssertEqual(mac.chapters["trip-hand"], [])
        XCTAssertNotNil(phone.trip("trip-hand"))
        XCTAssertNotNil(inZone(.trip, "trip-hand"))
        assertSameLibrary()
    }

    /// Both devices widened the same chapter while offline: the later write
    /// wins each date field, which can leave a photo outside the dates; the
    /// tidy sets the dates from the photos.
    func testDatesCoverEveryPhotoAfterBothWidenedTheSameChapter() {
        mac.importPhotos(["m1": 86_400 + 2 * Self.hour], at: 10)
        mac.syncAndTidy(at: 11)
        phone.syncAndTidy(at: 12)

        zone.isReachable = false
        phone.importPhotos(["m2": 86_400 + 5 * Self.hour], at: 20)
        mac.importPhotos(["m3": 86_400 + 4 * Self.hour], at: 21)
        zone.isReachable = true
        settle(from: 30)

        XCTAssertEqual(mac.chapters.count, 1)
        assertSameLibrary()
        assertTidy(mac)
        assertTidy(phone)
    }

    // MARK: Rule 3: what the tidy must not do

    /// His Mac sent a new suggestion, but its photos have not reached the
    /// zone yet (the connection dropped between the upload ranks). The
    /// phone sees an empty suggestion it never saw with photos, and leaves
    /// it; when the photos arrive they are in it.
    func testASuggestionWhosePhotosAreStillOnTheWayStays() {
        let chapter: String = OrganizingDevice.suggestionID(["m1", "m2"])
        mac.write(OrganizingDevice.suggestion(chapter, start: 86_400, end: 86_400 + Self.hour, at: 10))
        // The photos are in the Mac's library but not reported yet: only
        // the chapter goes up.
        var photosOnTheWay: [SyncRecord] = []
        for (id, taken) in Self.day(1, ["m1", "m2"]) {
            var photo: SyncRecord = SyncFixtures.media(id, trip: chapter)
            photo["captureDate"] = .date(SyncFixtures.at(taken))
            photo["updatedAt"] = .date(SyncFixtures.at(10))
            mac.local.write(photo)
            photosOnTheWay.append(photo)
        }
        mac.driver.send()
        XCTAssertNotNil(inZone(.trip, chapter))
        XCTAssertNil(inZone(.mediaItem, "m1"))

        phone.syncAndTidy(at: 20)
        XCTAssertNotNil(phone.trip(chapter), "the phone keeps the empty suggestion")
        XCTAssertNotNil(inZone(.trip, chapter))

        for photo in photosOnTheWay { mac.coordinator.localRecordChanged(photo.key) }
        settle(from: 30)
        XCTAssertEqual(phone.chapters, [chapter: ["m1", "m2"]])
        assertSameLibrary()
        assertTidy(phone)
    }

    /// While the zone is still arriving, the tidy does nothing.
    func testNoTidyBeforeTheWholeZoneIsHere() {
        mac.importPhotos(Self.day(1, ["m1"]), at: 10)
        let chapter: String = mac.chapter(of: "m1")!
        mac.coordinator.zoneIsComplete = false
        mac.moveByHand("m1", to: "trip-elsewhere", at: 11)
        mac.tidy(at: 12)
        XCTAssertNotNil(mac.trip(chapter))
        XCTAssertEqual(mac.chapter(of: "m1"), "trip-elsewhere")
    }

    /// A photo arrives pointing at a chapter the other device removed: it
    /// is organized again instead of being left in no chapter.
    func testAPhotoWhoseChapterWasRemovedIsOrganizedAgain() {
        mac.importPhotos(Self.day(1, ["m1", "m2"]), at: 10)
        mac.syncAndTidy(at: 11)
        phone.syncAndTidy(at: 12)
        let chapter: String = mac.chapter(of: "m1")!

        // The phone moves both photos into a chapter made by hand, and the
        // suggestion goes; meanwhile the Mac, offline, adds a photo to it.
        phone.makeChapter("trip-hand", name: "Made by hand", from: 86_400, to: 86_400 + Self.hour, at: 20)
        phone.moveByHand("m1", to: "trip-hand", at: 20)
        phone.moveByHand("m2", to: "trip-hand", at: 20)
        zone.isReachable = false
        mac.importPhotos(["m3": 86_400 + 3 * Self.hour], at: 21)
        XCTAssertEqual(mac.chapter(of: "m3"), chapter)
        zone.isReachable = true
        phone.syncAndTidy(at: 22)
        XCTAssertNil(inZone(.trip, chapter))
        settle(from: 30)

        XCTAssertNotNil(mac.chapter(of: "m3"))
        XCTAssertNotNil(mac.chapters[mac.chapter(of: "m3")!], "m3 is in a chapter that exists")
        XCTAssertEqual(mac.chapter(of: "m1"), "trip-hand")
        assertSameLibrary()
        assertTidy(mac)
        assertTidy(phone)
    }

    /// The phone's tidy removes a suggestion it saw emptied while the Mac,
    /// offline, renames it. The rename brings the chapter back, whether the
    /// Mac fetches the deletion first or its save finds the chapter gone.
    func testARenameRacingTheOtherDevicesCleanupKeepsTheChapter() {
        for sendFirst in [false, true] {
            zone = InMemorySyncServer()
            mac = try! OrganizingDevice(server: zone)
            phone = try! OrganizingDevice(server: zone)
            mac.importPhotos(Self.day(1, ["m1", "m2"]), at: 10)
            let chapter: String = mac.chapter(of: "m1")!
            mac.syncAndTidy(at: 11)
            phone.syncAndTidy(at: 12)

            phone.makeChapter("trip-hand", name: "Made by hand", from: 86_400, to: 86_400 + Self.hour, at: 20)
            phone.moveByHand("m1", to: "trip-hand", at: 20)
            phone.moveByHand("m2", to: "trip-hand", at: 20)
            zone.isReachable = false
            mac.rename(chapter, to: "Named offline", at: 21)
            zone.isReachable = true
            phone.syncAndTidy(at: 22)
            XCTAssertNil(inZone(.trip, chapter), "the phone's tidy removed it")

            mac.syncAndTidy(at: 23, sendFirst: sendFirst)
            settle(from: 30)

            XCTAssertEqual(mac.trip(chapter)?.string("overrideName"), "Named offline", "send first: \(sendFirst)")
            XCTAssertEqual(phone.trip(chapter)?.string("overrideName"), "Named offline", "send first: \(sendFirst)")
            XCTAssertNotNil(inZone(.trip, chapter))
            XCTAssertEqual(mac.chapter(of: "m1"), "trip-hand")
            assertSameLibrary()
        }
    }

    /// A photo placed by hand into a suggestion makes it touched: the
    /// other device's tidy neither moves the photo back nor regroups the
    /// chapter, and the chapter's dates widen to cover it.
    func testAPhotoPlacedByHandIsNotRegroupedByTheOtherDevice() {
        mac.importPhotos(Self.day(1, ["m1", "m2"]), at: 10)
        mac.importPhotos(Self.day(3, ["m3", "m4"]), at: 10)
        let first: String = mac.chapter(of: "m1")!
        let second: String = mac.chapter(of: "m3")!
        XCTAssertNotEqual(first, second)
        mac.syncAndTidy(at: 11)
        phone.syncAndTidy(at: 12)

        mac.moveByHand("m3", to: first, at: 20)
        settle(from: 30)

        XCTAssertEqual(mac.chapter(of: "m3"), first)
        XCTAssertEqual(mac.chapters[first], ["m1", "m2", "m3"])
        XCTAssertEqual(mac.chapters[second], ["m4"])
        assertSameLibrary()
        assertTidy(mac)
        assertTidy(phone)
    }

    /// Both devices widened a named chapter while offline; the later write
    /// wins each date, and the tidy widens it again to cover every photo.
    func testANamedChaptersDatesCoverEveryPhotoAfterBothWidenedIt() {
        mac.importPhotos(["m1": 86_400 + 2 * Self.hour], at: 10)
        let chapter: String = mac.chapter(of: "m1")!
        mac.rename(chapter, to: "Named", at: 11)
        mac.syncAndTidy(at: 12)
        phone.syncAndTidy(at: 13)

        zone.isReachable = false
        phone.importPhotos(["m2": 86_400 + 5 * Self.hour], at: 20)
        mac.importPhotos(["m3": 86_400 + 4 * Self.hour], at: 21)
        zone.isReachable = true
        settle(from: 30)

        XCTAssertEqual(mac.chapters, [chapter: ["m1", "m2", "m3"]])
        XCTAssertEqual(mac.trip(chapter)?.string("overrideName"), "Named")
        assertSameLibrary()
        assertTidy(mac)
        assertTidy(phone)
    }

    /// Once both devices agree, a tidy writes nothing, so syncing never
    /// turns into the two devices answering each other forever.
    func testATidyWithNothingNewWritesNothing() {
        zone.isReachable = false
        let all: [String: Double] = Self.day(1, ["m1", "m2", "m3", "m4", "m5"])
        let early: [String: Double] = all.filter { (entry: (key: String, value: Double)) -> Bool in ["m1", "m2", "m3"].contains(entry.key) }
        phone.importPhotos(all, at: 10)
        mac.importPhotos(early, at: 20)
        mac.importPhotos(Self.day(4, ["m6"]), at: 20)
        zone.isReachable = true
        settle(from: 30)

        let before: [SyncRecordKey: SyncRecord] = mac.local.records
        mac.tidy(at: 1_000)
        phone.tidy(at: 1_001)
        XCTAssertTrue(mac.nothingQueued)
        XCTAssertTrue(phone.nothingQueued)
        XCTAssertEqual(mac.local.records, before)
    }

    /// The Mac, offline, places a photo by hand into a suggestion the
    /// phone's tidy removes meanwhile: the suggestion comes back with the
    /// photo in it.
    func testAPhotoPlacedByHandRacingTheOtherDevicesCleanupKeepsItsChapter() {
        mac.importPhotos(Self.day(1, ["m1", "m2"]), at: 10)
        mac.importPhotos(Self.day(3, ["m3"]), at: 10)
        let second: String = mac.chapter(of: "m3")!
        mac.syncAndTidy(at: 11)
        phone.syncAndTidy(at: 12)

        phone.makeChapter("trip-hand", name: "Made by hand", from: 3 * 86_400, to: 3 * 86_400, at: 20)
        phone.moveByHand("m3", to: "trip-hand", at: 20)
        zone.isReachable = false
        mac.moveByHand("m1", to: second, at: 21)
        zone.isReachable = true
        phone.syncAndTidy(at: 22)
        XCTAssertNil(inZone(.trip, second), "the phone's tidy removed it")

        settle(from: 30)

        XCTAssertEqual(mac.chapter(of: "m1"), second)
        XCTAssertEqual(phone.chapter(of: "m1"), second)
        XCTAssertNotNil(inZone(.trip, second))
        assertSameLibrary()
        assertTidy(mac)
        assertTidy(phone)
    }

    /// The phone deletes a named chapter by hand while the Mac, offline,
    /// imports a photo that joins it. An automatic change never brings a
    /// chapter back: it stays deleted, and the new photo is organized
    /// again.
    func testAnImportNeverBringsBackAChapterDeletedByHand() {
        mac.importPhotos(Self.day(1, ["m1", "m2"]), at: 10)
        let chapter: String = mac.chapter(of: "m1")!
        mac.rename(chapter, to: "Named", at: 11)
        mac.syncAndTidy(at: 12)
        phone.syncAndTidy(at: 13)

        phone.deleteByHand(chapter, at: 20)
        zone.isReachable = false
        mac.importPhotos(["m3": 86_400 + 3 * Self.hour], at: 21)
        XCTAssertEqual(mac.chapter(of: "m3"), chapter)
        zone.isReachable = true
        phone.syncAndTidy(at: 22)
        settle(from: 30)

        XCTAssertNil(mac.trip(chapter))
        XCTAssertNil(phone.trip(chapter))
        XCTAssertNil(inZone(.trip, chapter))
        XCTAssertNil(mac.chapter(of: "m1"), "the deleted chapter's photos left it")
        XCTAssertNotNil(mac.chapter(of: "m3").flatMap { (tripID: String) -> SyncRecord? in mac.trip(tripID) }, "m3 is in a chapter that exists")
        assertSameLibrary()
        assertTidy(mac)
    }

    /// The other side of rule 4: a person's rename beats the other
    /// device's deletion by hand, so the chapter comes back. Recorded so
    /// the plan can decide whether that is what it wants.
    func testARenameBeatsADeletionByHandOnTheOtherDevice() {
        mac.importPhotos(Self.day(1, ["m1", "m2"]), at: 10)
        let chapter: String = mac.chapter(of: "m1")!
        mac.syncAndTidy(at: 11)
        phone.syncAndTidy(at: 12)

        phone.deleteByHand(chapter, at: 20)
        zone.isReachable = false
        mac.rename(chapter, to: "Named offline", at: 21)
        zone.isReachable = true
        phone.syncAndTidy(at: 22)
        settle(from: 30)

        XCTAssertEqual(phone.trip(chapter)?.string("overrideName"), "Named offline")
        XCTAssertNil(mac.chapter(of: "m1"), "the photos stay out, as the deletion left them")
        assertSameLibrary()
    }

    // MARK: Found while modelling

    /// Today's merge decides a photo's chapter by time alone. The Mac
    /// placed a photo by hand while the phone, offline, imported the same
    /// photo later: the automatic placement wins. The plan's rule 2 does not
    /// cover this; the iPhone stage needs a rule that a hand placement
    /// beats an automatic one.
    func testGapToday_aLaterAutomaticPlacementOverridesAnOfflineHandPlacement() {
        zone.isReachable = false
        mac.importPhotos(Self.day(1, ["m1", "m2"]), at: 10)
        mac.makeChapter("trip-hand", name: "Made by hand", from: 86_400, to: 86_400 + Self.hour, at: 11)
        mac.moveByHand("m1", to: "trip-hand", at: 12)
        phone.importPhotos(Self.day(1, ["m1", "m2"]), at: 20)
        zone.isReachable = true
        settle(from: 30)

        XCTAssertNotEqual(mac.chapter(of: "m1"), "trip-hand", "documents the gap: the later automatic write won")
        // And the merge kept the hand mark from the losing side, so the
        // automatic chapter now counts as holding a hand-placed photo.
        XCTAssertNotNil(mac.local.record(for: SyncRecordKey(.mediaItem, "m1"))?.string("updatedBy"), "documents the gap: the mark outlived the placement")
        assertSameLibrary()
    }
}

// MARK: Rule 5: face records

/// A face's box in a photo, in fractions of the image (Vision's space).
struct FaceBox: Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    var area: Double { width * height }

    func intersectionOverUnion(_ other: FaceBox) -> Double {
        let left: Double = max(x, other.x)
        let right: Double = min(x + width, other.x + other.width)
        let bottom: Double = max(y, other.y)
        let top: Double = min(y + height, other.y + other.height)
        guard right > left, top > bottom else { return 0 }
        let overlap: Double = (right - left) * (top - bottom)
        return overlap / (area + other.area - overlap)
    }
}

/// A face record as the plan syncs it through the person's own zone
/// (never the shared zone).
struct FaceRecord: Equatable {
    var id: String
    var photoID: String
    var box: FaceBox
    var personID: String?
    var confirmed: Bool
    var updatedAt: Double
}

/// The face rules the iPhone stage needs.
enum FaceRecordRules {
    /// Two boxes this close are the same face.
    static let sameFace: Double = 0.5

    /// The record ID: the photo's identity and the face's position, so the
    /// same scan on any device gives the same ID. The box is rounded to a
    /// thousandth of the image, below what a person could tell apart.
    static func id(photoID: String, box: FaceBox) -> String {
        let rounded: [Int] = [box.x, box.y, box.width, box.height].map { (value: Double) -> Int in Int((value * 1000).rounded()) }
        return "face-" + SyncDigest.hex(photoID + "\u{0}" + rounded.map(String.init).joined(separator: ","))
    }

    /// A scan of one photo. A detected face that overlaps a face already
    /// recorded for the photo lands on that record (and keeps its person);
    /// a new one gets the ID from its position. Best overlaps match first.
    static func scan(_ photoID: String, found boxes: [FaceBox], existing: [FaceRecord], at now: Double) -> [FaceRecord] {
        var mine: [FaceRecord] = existing.filter { (face: FaceRecord) -> Bool in face.photoID == photoID }
        let others: [FaceRecord] = existing.filter { (face: FaceRecord) -> Bool in face.photoID != photoID }
        var pairs: [(found: Int, record: Int, overlap: Double)] = []
        for (foundIndex, box) in boxes.enumerated() {
            for (recordIndex, face) in mine.enumerated() {
                let overlap: Double = box.intersectionOverUnion(face.box)
                if overlap >= sameFace { pairs.append((foundIndex, recordIndex, overlap)) }
            }
        }
        pairs.sort { (lhs: (found: Int, record: Int, overlap: Double), rhs: (found: Int, record: Int, overlap: Double)) -> Bool in
            lhs.overlap != rhs.overlap ? lhs.overlap > rhs.overlap : (lhs.found, lhs.record) < (rhs.found, rhs.record)
        }
        var usedFound = Set<Int>()
        var usedRecord = Set<Int>()
        for pair in pairs where !usedFound.contains(pair.found) && !usedRecord.contains(pair.record) {
            usedFound.insert(pair.found)
            usedRecord.insert(pair.record)
        }
        for (index, box) in boxes.enumerated() where !usedFound.contains(index) {
            let faceID: String = Self.id(photoID: photoID, box: box)
            guard !mine.contains(where: { (face: FaceRecord) -> Bool in face.id == faceID }) else { continue }
            mine.append(FaceRecord(id: faceID, photoID: photoID, box: box, personID: nil, confirmed: false, updatedAt: now))
        }
        return (others + mine).sorted { (lhs: FaceRecord, rhs: FaceRecord) -> Bool in lhs.id < rhs.id }
    }

    /// Two devices' face records after a sync: records with the same ID are
    /// one (the later change wins), and two records of the same face on the
    /// same photo (scanned on both devices while offline, with slightly
    /// different boxes) become one. The one kept is a confirmed one, else
    /// one with a person, else the smaller ID; it takes the person from the
    /// other if it had none. The result does not depend on the order.
    static func merged(_ first: [FaceRecord], _ second: [FaceRecord]) -> [FaceRecord] {
        var byID: [String: FaceRecord] = [:]
        for face in first + second {
            if let current = byID[face.id] {
                byID[face.id] = later(current, face)
            } else {
                byID[face.id] = face
            }
        }
        let ordered: [FaceRecord] = byID.values.sorted { (lhs: FaceRecord, rhs: FaceRecord) -> Bool in
            if lhs.photoID != rhs.photoID { return lhs.photoID < rhs.photoID }
            if lhs.confirmed != rhs.confirmed { return lhs.confirmed }
            if (lhs.personID != nil) != (rhs.personID != nil) { return lhs.personID != nil }
            return lhs.id < rhs.id
        }
        var kept: [FaceRecord] = []
        for face in ordered {
            if let index = kept.firstIndex(where: { (other: FaceRecord) -> Bool in
                other.photoID == face.photoID && other.box.intersectionOverUnion(face.box) >= sameFace
            }) {
                if kept[index].personID == nil, let person = face.personID {
                    kept[index].personID = person
                    kept[index].confirmed = face.confirmed
                }
            } else {
                kept.append(face)
            }
        }
        return kept.sorted { (lhs: FaceRecord, rhs: FaceRecord) -> Bool in lhs.id < rhs.id }
    }

    private static func later(_ a: FaceRecord, _ b: FaceRecord) -> FaceRecord {
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt ? a : b }
        // Ties fall to the content, the same way whichever comes first.
        let aKey: String = contentKey(a)
        let bKey: String = contentKey(b)
        return aKey >= bKey ? a : b
    }

    private static func contentKey(_ face: FaceRecord) -> String {
        [face.personID ?? "", face.confirmed ? "1" : "0", String(face.box.x), String(face.box.y), String(face.box.width), String(face.box.height)]
            .joined(separator: "\u{0}")
    }
}

final class FaceRecordIdentityModelTests: XCTestCase {
    private let left = FaceBox(x: 0.10, y: 0.40, width: 0.12, height: 0.16)
    private let right = FaceBox(x: 0.60, y: 0.35, width: 0.10, height: 0.14)

    private func jittered(_ box: FaceBox, by amount: Double) -> FaceBox {
        FaceBox(x: box.x + amount, y: box.y - amount, width: box.width + amount, height: box.height)
    }

    func testTheSameScanOnTwoDevicesGivesTheSameRecords() {
        let onMac: [FaceRecord] = FaceRecordRules.scan("photo-1", found: [left, right], existing: [], at: 10)
        let onPhone: [FaceRecord] = FaceRecordRules.scan("photo-1", found: [right, left], existing: [], at: 20)

        XCTAssertEqual(onMac.map(\.id), onPhone.map(\.id))
        XCTAssertEqual(FaceRecordRules.merged(onMac, onPhone).count, 2)
    }

    func testTheIDDependsOnThePhotoAndThePosition() {
        XCTAssertEqual(FaceRecordRules.id(photoID: "photo-1", box: left), FaceRecordRules.id(photoID: "photo-1", box: left))
        XCTAssertNotEqual(FaceRecordRules.id(photoID: "photo-1", box: left), FaceRecordRules.id(photoID: "photo-2", box: left))
        XCTAssertNotEqual(FaceRecordRules.id(photoID: "photo-1", box: left), FaceRecordRules.id(photoID: "photo-1", box: right))
    }

    func testScanningAgainLandsOnTheSameRecordAndKeepsThePerson() {
        var faces: [FaceRecord] = FaceRecordRules.scan("photo-1", found: [left, right], existing: [], at: 10)
        let leftID: String = FaceRecordRules.id(photoID: "photo-1", box: left)
        let index: Int = faces.firstIndex { (face: FaceRecord) -> Bool in face.id == leftID }!
        faces[index].personID = "person-a"
        faces[index].confirmed = true

        // A newer detector finds the faces a little off.
        let again: [FaceRecord] = FaceRecordRules.scan("photo-1", found: [jittered(left, by: 0.004), jittered(right, by: -0.003)], existing: faces, at: 30)

        XCTAssertEqual(again.map(\.id), faces.map(\.id))
        XCTAssertEqual(again.first { (face: FaceRecord) -> Bool in face.id == leftID }?.personID, "person-a")
    }

    func testRepeatedScansNeverAddRecords() {
        var faces: [FaceRecord] = []
        for round in 0..<5 {
            faces = FaceRecordRules.scan("photo-1", found: [left, right], existing: faces, at: Double(round))
        }
        XCTAssertEqual(faces.count, 2)
    }

    func testTwoDevicesScanningOfflineEndWithOneRecordPerFace() {
        // Slightly different boxes give different IDs on the two devices.
        let onMac: [FaceRecord] = FaceRecordRules.scan("photo-1", found: [left, right], existing: [], at: 10)
        let onPhone: [FaceRecord] = FaceRecordRules.scan("photo-1", found: [jittered(left, by: 0.004), jittered(right, by: 0.004)], existing: [], at: 20)
        XCTAssertNotEqual(Set(onMac.map(\.id)), Set(onPhone.map(\.id)))

        let macView: [FaceRecord] = FaceRecordRules.merged(onMac, onPhone)
        let phoneView: [FaceRecord] = FaceRecordRules.merged(onPhone, onMac)

        XCTAssertEqual(macView.count, 2)
        XCTAssertEqual(macView, phoneView, "both devices keep the same records")
    }

    func testTheConfirmedRecordSurvivesWhenTwoDevicesScannedTheSameFace() {
        var onMac: [FaceRecord] = FaceRecordRules.scan("photo-1", found: [left], existing: [], at: 10)
        onMac[0].personID = "person-a"
        onMac[0].confirmed = true
        let onPhone: [FaceRecord] = FaceRecordRules.scan("photo-1", found: [jittered(left, by: 0.004)], existing: [], at: 20)

        let merged: [FaceRecord] = FaceRecordRules.merged(onPhone, onMac)

        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].id, onMac[0].id)
        XCTAssertEqual(merged[0].personID, "person-a")
        XCTAssertTrue(merged[0].confirmed)
    }

    func testAPersonGivenOnEitherDeviceIsKept() {
        let onMac: [FaceRecord] = FaceRecordRules.scan("photo-1", found: [left], existing: [], at: 10)
        var onPhone: [FaceRecord] = FaceRecordRules.scan("photo-1", found: [jittered(left, by: 0.004)], existing: [], at: 20)
        onPhone[0].personID = "person-b"

        let one: [FaceRecord] = FaceRecordRules.merged(onMac, onPhone)
        let other: [FaceRecord] = FaceRecordRules.merged(onPhone, onMac)

        XCTAssertEqual(one, other)
        XCTAssertEqual(one.count, 1)
        XCTAssertEqual(one[0].personID, "person-b")
    }

    func testTwoFacesSideBySideStayTwo() {
        let next: FaceBox = FaceBox(x: left.x + left.width * 0.8, y: left.y, width: left.width, height: left.height)
        XCTAssertLessThan(left.intersectionOverUnion(next), FaceRecordRules.sameFace)

        let faces: [FaceRecord] = FaceRecordRules.scan("photo-1", found: [left, next], existing: [], at: 10)
        XCTAssertEqual(faces.count, 2)
        XCTAssertEqual(FaceRecordRules.merged(faces, faces).count, 2)
    }

    func testTheSameBoxOnAnotherPhotoIsAnotherFace() {
        let first: [FaceRecord] = FaceRecordRules.scan("photo-1", found: [left], existing: [], at: 10)
        let second: [FaceRecord] = FaceRecordRules.scan("photo-2", found: [left], existing: first, at: 10)
        XCTAssertEqual(second.count, 2)
        XCTAssertEqual(FaceRecordRules.merged(first, second).count, 2)
    }
}
