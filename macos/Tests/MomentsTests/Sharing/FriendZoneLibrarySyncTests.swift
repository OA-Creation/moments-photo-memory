import CloudKit
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// The engines that sync the library never fetch a chapter shared with
/// friends, and change nothing when iCloud hands one over unasked.
final class FriendZoneLibrarySyncTests: XCTestCase {
    private typealias Scope = CKSyncEngine.FetchChangesOptions.Scope

    private var folder: URL!
    private var containers: [ModelContainer] = []
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let shared = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private let own = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private let previews = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)
    private let circle = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: "late"), ownerName: CKCurrentUserDefaultName)
    private let friends = CKRecordZone.ID(
        zoneName: "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE", ownerName: CKCurrentUserDefaultName
    )
    private let newerFriends = CKRecordZone.ID(
        zoneName: "moments-friends-v2-01234567-89AB-4CDE-8012-3456789ABCDE", ownerName: "_friend"
    )

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "FriendZoneLibrarySyncTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        containers.removeAll()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    // MARK: What is fetched

    func testSwitchedOffTheFetchIsExactlyTheOneOfToday() async throws {
        let engine = try await makeEngine()
        let excluded: Set<CKRecordZone.ID> = [previews]
        let asked: [Scope] = [.all, .allExcluding([own]), .zoneIDs([shared, previews])]
        for requested in asked {
            let scope = await fetchScope(engine, requested, enabled: false)
            let today = CloudSyncEngine.fetchChangesScope(requested: requested, excludedZoneIDs: excluded)
            for zone in [shared, own, previews, circle, friends, newerFriends] {
                XCTAssertEqual(scope.contains(zone), today.contains(zone), "\(requested) \(zone.zoneName)")
            }
        }
        let byDefault = await engine.libraryFetchScope(.all)
        XCTAssertTrue(byDefault.contains(circle), "The switch is off unless somebody turns it on")
    }

    /// The engine never heard of either friend zone: they were joined on
    /// another device.
    func testSwitchedOnOnlyTheLibrarysOwnZonesAreFetched() async throws {
        let engine = try await makeEngine()
        let everything = await fetchScope(engine, .all, enabled: true)
        XCTAssertEqual(named(everything), [shared, own])

        let withoutOwn = await fetchScope(engine, .allExcluding([own]), enabled: true)
        XCTAssertEqual(named(withoutOwn), [shared])

        let some = await fetchScope(engine, .zoneIDs([own, previews, friends, newerFriends]), enabled: true)
        XCTAssertEqual(named(some), [own])
    }

    func testAnEmptyListNeverBecomesEverything() async throws {
        let engine = try await makeEngine()
        let onlyFriends = await fetchScope(engine, .zoneIDs([friends]), enabled: true)
        XCTAssertEqual(named(onlyFriends), [shared])
        let nothing = await fetchScope(engine, .zoneIDs([]), enabled: true)
        XCTAssertEqual(named(nothing), [shared])
        let noneRegistered = CloudSyncEngine.scope(.all, within: [], primary: shared)
        XCTAssertEqual(named(noneRegistered), [shared])
    }

    func testAZoneRegisteredLateIsInFromTheNextFetch() async throws {
        let engine = try await makeEngine()
        let before = await fetchScope(engine, .all, enabled: true)
        XCTAssertFalse(before.contains(circle))

        let registered = try await engine.registerCircleSlot(
            .init(kind: .circle(id: "late"), zoneID: circle, stateFolder: dir("late"))
        )
        XCTAssertTrue(registered)
        let after = await fetchScope(engine, .all, enabled: true)
        XCTAssertEqual(named(after), [shared, own, circle])
    }

    /// The partner reads the owner's zone from the shared database, where the
    /// zones of friends' chapters are too.
    func testThePartnersZoneIsStillFetchedInTheSharedDatabase() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let theirs = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: "_owner")
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .sharedDatabase,
            zones: [.init(space: .shared, zoneID: theirs, stateFolder: dir("partner"), isPartner: true)],
            accounts: SyncAccountMap(currentAccountID: "_partner", partnerAccountID: "_owner"),
            previews: SharedPreviewFiles(folder: dir("partner-images"))
        )
        let scope = await fetchScope(engine, .all, enabled: true)
        XCTAssertEqual(named(scope), [theirs])
    }

    // MARK: What is applied

    func testAFriendZoneIsNeverRegisteredWhateverItsRole() async throws {
        for zone in [friends, newerFriends] {
            for space in [SyncSpace.shared, .own, .circle] {
                XCTAssertThrowsError(try ZoneSlotKind.resolve(space: space, zoneID: zone)) { error in
                    XCTAssertEqual(error as? CloudSyncEngineError, .friendZoneNotAllowed)
                }
            }
        }
        let engine = try await makeEngine()
        do {
            _ = try await engine.registerCircleSlot(
                .init(kind: .circle(id: "x"), zoneID: friends, stateFolder: dir("friends"))
            )
            XCTFail("expected friendZoneNotAllowed")
        } catch {
            XCTAssertEqual(error as? CloudSyncEngineError, .friendZoneNotAllowed)
        }
        let zones = await engine.registeredZoneIDs
        XCTAssertEqual(zones, [shared, own])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir("friends").path))
    }

    /// Records and deletions of a friend zone carry the very names of the
    /// partner's records: only the zone tells them apart.
    @MainActor
    func testUnaskedFriendRecordsChangeNothingAndPartnerSyncGoesOn() async throws {
        let engine = try await makeEngine()
        let container = try XCTUnwrap(containers.last)
        await engine.testApplyFetched(modifications: [try tripRecord("t-both", name: "Porto", in: shared)])
        XCTAssertEqual(try tripNames(container), ["t-both": "Porto"])
        let key = SyncRecordKey(.trip, "t-both")
        let baseBefore = await engine.testBaseSystemFields(for: key, in: shared)
        let keysBefore = await engine.currentZoneKeys(zoneID: shared)
        let pendingBefore = await engine.testPendingKeys(for: shared)
        XCTAssertNotNil(baseBefore)

        for enabled in [false, true] {
            for zone in [friends, newerFriends] {
                let edited = try tripRecord("t-both", name: "Not ours", in: zone)
                let added = try tripRecord("t-friends", name: "Friends", in: zone)
                await FriendChapterFlag.$testOverride.withValue(enabled) {
                    await engine.testApplyFetched(modifications: [edited, added])
                    await engine.testApplyFetched(
                        modifications: [], deletions: [(id: edited.recordID, type: edited.recordType)]
                    )
                    await engine.testNoteSavedZones([zone])
                    await engine.testNoteDeletedZones([zone])
                }
                XCTAssertEqual(try tripNames(container), ["t-both": "Porto"])
            }
        }
        let baseAfter = await engine.testBaseSystemFields(for: key, in: shared)
        let keysAfter = await engine.currentZoneKeys(zoneID: shared)
        let pendingAfter = await engine.testPendingKeys(for: shared)
        let zones = await engine.registeredZoneIDs
        XCTAssertEqual(baseAfter, baseBefore)
        XCTAssertEqual(keysAfter, keysBefore)
        XCTAssertEqual(pendingAfter.saves, pendingBefore.saves)
        XCTAssertEqual(pendingAfter.deletes, pendingBefore.deletes)
        XCTAssertEqual(zones, [shared, own])

        // One batch with both: the partner's part arrives, the other doesn't.
        let next = try tripRecord("t-next", name: "Lisbon", in: shared)
        let stray = try tripRecord("t-stray", name: "Stray", in: friends)
        await FriendChapterFlag.$testOverride.withValue(true) {
            await engine.testApplyFetched(modifications: [stray, next])
        }
        XCTAssertEqual(try tripNames(container), ["t-both": "Porto", "t-next": "Lisbon"])
    }

    // MARK: Helpers

    private func dir(_ name: String) -> URL {
        folder.appending(path: name, directoryHint: .isDirectory)
    }

    private func makeEngine() async throws -> CloudSyncEngine {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        return try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase,
            zones: [
                .init(kind: .partnerShared, zoneID: shared, stateFolder: dir("shared"), isOwner: true),
                .init(kind: .own, zoneID: own, stateFolder: dir("own"), recordNameKey: Data(repeating: 0x4A, count: 32))
            ],
            excludedZoneIDs: [previews],
            accounts: SyncAccountMap(currentAccountID: "_owner", partnerAccountID: "_partner"),
            previews: SharedPreviewFiles(folder: dir("images")),
            dailyCirclesEnabled: { true }
        )
    }

    private func fetchScope(_ engine: CloudSyncEngine, _ requested: Scope, enabled: Bool) async -> Scope {
        await FriendChapterFlag.$testOverride.withValue(enabled) {
            await engine.libraryFetchScope(requested)
        }
    }

    /// The zones a scope names one by one; nil for "all" of any kind.
    private func named(_ scope: Scope) -> Set<CKRecordZone.ID>? {
        guard case .zoneIDs(let ids) = scope else { return nil }
        return Set(ids)
    }

    @MainActor
    private func tripNames(_ container: ModelContainer) throws -> [String: String] {
        let trips = try ModelContext(container).fetch(FetchDescriptor<Trip>())
        return Dictionary(uniqueKeysWithValues: trips.map { ($0.id, $0.name) })
    }

    private func tripRecord(_ id: String, name: String, in zone: CKRecordZone.ID) throws -> CKRecord {
        try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: SyncRecord(type: .trip, id: id, fields: [
                "name": .string(name), "updatedAt": .date(t0), "updatedBy": .string("_partner"),
                SyncSchema.idField: .string(id), SyncSchema.formatField: .int(1)
            ]),
            space: .shared, recordName: SyncRecordName.make(type: .trip, id: id),
            zoneID: zone, systemFields: nil, assetFile: { _ in nil }
        ))
    }
}
