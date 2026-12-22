import Foundation
import XCTest
@testable import MomentsCore

/// What the zone first tells the phone about a photo or its words can be
/// older than what the phone has. A later edit on the phone stays, and a
/// photo that is private on the phone does not move back into the share with
/// private words on it. All records are synthetic.
final class PhoneOlderZoneCopyTests: XCTestCase {
    private typealias F = SyncFixtures
    private let photoKey = SyncRecordKey(.mediaItem, "photo")

    private struct Pair {
        let zone = InMemorySyncServer(), ownZone = InMemorySyncServer()
        let mac: ModelDevice, phone: ModelDevice

        init(photoIn trip: String) throws {
            mac = try ModelDevice(kind: .mac, isOwner: true, sharedZone: zone, ownZone: ownZone,
                                  records: [F.trip("open"), F.trip("secret"), F.media("photo", trip: trip)])
            phone = try ModelDevice(kind: .phone, isOwner: true, sharedZone: zone, ownZone: ownZone)
            // As the app wires its zones.
            let own = phone.own.coordinator, shared = phone.shared.coordinator
            shared.otherZonesHold = { [unowned own] in own.isInZone($0) }
            own.otherZonesHold = { [unowned shared] in shared.isInZone($0) }
            mac.sharedTrips = ["open"]
        }

        func settle() {
            for _ in 0..<4 { mac.macSync(); phone.phoneSync(); phone.phoneCatchUp(); phone.phoneSync() }
        }

        func move(to trip: String, at seconds: Double) {
            var photo = mac.local.record(for: SyncRecordKey(.mediaItem, "photo"))!
            photo["tripID"] = .reference(trip)
            photo["updatedAt"] = .date(F.at(seconds))
            mac.macEdit(photo)
        }

        /// Another device of this person's, which has not heard of the move.
        func changeDayInTheSharedZone(at seconds: Double) throws {
            let changes = try XCTUnwrap(zone.changes(since: 0)).changes
            for case let .saved(row, name, tag) in changes where row.type == .mediaItem {
                var copy = row
                copy["localDayKey"] = .string("2024-01-02")
                copy["updatedAt"] = .date(F.at(seconds))
                _ = zone.save(copy, recordName: name, systemFields: tag)
                return
            }
            XCTFail("The shared zone has no photo")
        }

        var phoneTrip: String? { phone.local.record(for: SyncRecordKey(.mediaItem, "photo"))?.string("tripID") }
    }

    func testALaterEditSurvivesTheZonesFirstOlderCopy() throws {
        for startShared in [false, true] {
            let pair = try Pair(photoIn: startShared ? "open" : "secret")
            pair.settle()
            if startShared {
                pair.move(to: "secret", at: 100)
                pair.mac.syncOwnZone()
                pair.phone.phoneSync()
            }
            pair.phone.phoneWrite(F.memory("w", media: "photo", text: "first", at: 110))
            pair.phone.phoneSync()
            pair.phone.phoneCatchUp()
            pair.mac.macSync()
            // Offline edit on the phone, while the Mac shares the photo.
            pair.phone.phoneWrite(F.memory("w", media: "photo", text: "second", at: 200))
            pair.move(to: "open", at: 210)
            pair.settle()
            XCTAssertEqual(pair.phoneTrip, "open", "started shared: \(startShared)")
            XCTAssertEqual(pair.phone.text(of: "w"), "second", "started shared: \(startShared)")
            XCTAssertEqual(pair.mac.text(of: "w"), "second", "started shared: \(startShared)")
            XCTAssertEqual(pair.zone.records(of: .memory).compactMap { $0.string("text") }, ["second"])
        }
    }

    /// The photo was in the share for a moment while the phone was offline,
    /// and the shared zone still has it, changed later by a third device.
    /// The own zone comes first or second.
    func testAPhotoMadePrivateDoesNotMoveBackWithTheZonesFirstCopy() throws {
        for ownFirst in [true, false] {
            let pair = try Pair(photoIn: ownFirst ? "secret" : "open")
            if ownFirst {
                pair.settle()
                pair.move(to: "open", at: 90)
            }
            pair.mac.syncSharedZone()
            pair.move(to: "secret", at: 100)
            pair.mac.syncOwnZone()
            try pair.changeDayInTheSharedZone(at: 150)
            XCTAssertFalse(pair.phone.shared.coordinator.isInZone(photoKey))
            for _ in 0..<2 {
                pair.phone.phoneSync()
                pair.phone.phoneCatchUp()
                XCTAssertEqual(pair.phoneTrip, "secret", "own zone first: \(ownFirst)")
            }

            // Shared again by hand: the phone follows its own zone.
            pair.move(to: "open", at: 300)
            pair.settle()
            XCTAssertEqual(pair.phoneTrip, "open", "own zone first: \(ownFirst)")
        }
    }

    /// A chapter just unshared on the phone can still be in the zone. The
    /// catch-up that follows each fetch leaves the photo where it is too.
    func testAPhotoInAChapterThatIsNotSharedStaysThere() throws {
        for (place, unshared, expected) in [("leaving", true, "leaving"), ("leaving", false, "open"), ("secret", false, "secret")] {
            let zone = InMemorySyncServer(), folder = F.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let trips = [F.trip("open"), F.trip("leaving")]
            let phone = try SimulatedDevice(account: F.ownerAccount, partner: F.partnerAccount, server: zone, database: .privateDatabase,
                                            records: trips + [F.trip("secret"), F.media("photo", trip: place)], stateFolder: folder)
            var shared: Set<String> = ["open", "leaving"]
            let writer = PhoneSyncWriter(coordinator: phone.coordinator, zone: .shared,
                                         libraryWritePolicy: .stage3(isOwner: { true }, ownerSharedTripIDs: { shared }))
            phone.coordinator.otherZonesHold = { _ in true }
            for trip in trips {
                phone.coordinator.state.setBase(trip, recordName: SyncRecordName.make(type: .trip, id: trip.id), systemFields: nil)
            }
            if unshared {
                shared = ["open"]
                writer.unshareTrips(["leaving"], remainingSharedTripIDs: shared)
            }
            var copy = F.media("photo", trip: "open")
            copy["updatedAt"] = .date(F.at(100))
            _ = phone.coordinator.fetched(copy, recordName: SyncRecordName.make(type: .mediaItem, id: "photo"), systemFields: nil)
            XCTAssertEqual(phone.local.record(for: photoKey)?.string("tripID"), expected)
            writer.catchUp(localRecords: Array(phone.local.records.values))
            XCTAssertEqual(phone.local.record(for: photoKey)?.string("tripID"), expected, "after the catch-up")
        }
    }
}
