import CloudKit
import Foundation
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

@MainActor
final class FilmRaceTests: XCTestCase {
    private func temporaryRoot() throws -> URL {
        let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let root = temp.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard root.resolvingSymlinksInPath().deletingLastPathComponent().path == temp.path,
              temp.path != "/" else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    func testFailedCompensationSurvivesStoreRestart() async throws {
        try await restartAfterRevocation(lostReply: false)
    }

    func testLostSaveReplySurvivesStoreRestart() async throws {
        try await restartAfterRevocation(lostReply: true)
    }

    func testRevokedWriteCannotDeleteANewerCopy() async throws {
        try await restartAfterRevocation(lostReply: false, newerCopy: true)
    }

    func testReauthorizationRepairsReplacementLostAfterMetadataRead() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(temporaryDefaults(suite))
        let staleSuite = UUID().uuidString
        let staleDefaults = try XCTUnwrap(temporaryDefaults(staleSuite))
        let first = FilmFolder(root: root.appendingPathComponent("first"))
        let second = FilmFolder(root: root.appendingPathComponent("second"))
        for folder in [first, second] {
            _ = try folder.addVersion(.init(id: "render", style: "ink", madeAt: .now),
                                      files: ["film.mp4": Data([1])],
                                      to: FilmChapterRecord(chapterID: "a", title: "A", style: "ink"))
        }
        let revoked = OSAllocatedUnfairLock(initialState: false)
        let shared = RecordingZone { revoked.withLock { $0 = true } }
        let zone = CKRecordZone.ID(zoneName: "shared", ownerName: CKCurrentUserDefaultName)
        await shared.seedTrips(["a"], zone: zone)
        let stale = OnDemandCloudMediaStore(cacheFolder: first.root, thumbnailCacheFolder: nil,
                                           defaults: staleDefaults, sharedBackend: shared, sharedZoneID: zone,
                                           now: { Date(timeIntervalSince1970: 1) })
        let writer = OnDemandCloudMediaStore(cacheFolder: second.root, thumbnailCacheFolder: nil,
                                            defaults: defaults, sharedBackend: shared, sharedZoneID: zone)
        // After the first device checks the timestamp, simulate an external
        // removal and an authorized repair before its stale ID-only delete.
        await shared.beforeDelete { id in
            await shared.removeExternally(id)
            _ = await writer.uploadUnsyncedFilms(in: second) { _ in .shared }
        }
        _ = await stale.uploadUnsyncedFilms(in: first) { _ in revoked.withLock { $0 } ? .own : .shared }
        let saves = await shared.saved
        let deletes = await shared.deleted
        let id = try XCTUnwrap(saves.first)
        XCTAssertEqual(saves, [id, id])
        XCTAssertEqual(deletes, [id])
        let privateOnly = await writer.uploadUnsyncedFilms(in: second) { _ in .own }
        XCTAssertEqual(privateOnly, 0)
        let missing = await shared.fetchRecord(with: id)
        XCTAssertNil(missing)

        let authorized = OSAllocatedUnfairLock(initialState: true)
        await shared.onNextMetadataRead { authorized.withLock { $0 = false } }
        let revokedDuringLookup = await writer.uploadUnsyncedFilms(in: second) { _ in
            authorized.withLock { $0 } ? .shared : .own
        }
        XCTAssertFalse(authorized.withLock { $0 }, "A marked upload still needs a metadata check")
        XCTAssertEqual(revokedDuringLookup, 0)
        let repair = await writer.uploadUnsyncedFilms(in: second) { _ in .shared }
        let repeated = await writer.uploadUnsyncedFilms(in: second) { _ in .shared }
        XCTAssertEqual(repair, 1)
        XCTAssertEqual(repeated, 0)
        let repaired = await shared.fetchRecord(with: id)
        let allSaves = await shared.saved
        XCTAssertNotNil(repaired)
        XCTAssertEqual(allSaves, [id, id, id])
    }

    func testColdOwnerRepairWaitsForRemoteChapterDespiteCachedScope() async throws {
        try await coldOwnerRepair(stillShared: false)
    }

    func testColdOwnerRepairsOnceWhenRemoteChapterConfirmsUnchangedScope() async throws {
        try await coldOwnerRepair(stillShared: true)
    }

    private func coldOwnerRepair(stillShared: Bool) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(temporaryDefaults(suite))
        let folder = FilmFolder(root: root)
        _ = try folder.addVersion(.init(id: "render", style: "ink", madeAt: .now),
                                  files: ["film.mp4": Data([1])],
                                  to: FilmChapterRecord(chapterID: "a", title: "A", style: "ink"))
        let zone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let backend = RecordingZone()
        await backend.seedTrips(["a"], zone: zone)
        func makeStore() -> OnDemandCloudMediaStore {
            OnDemandCloudMediaStore(cacheFolder: root, thumbnailCacheFolder: nil, defaults: defaults,
                                    sharedBackend: backend, sharedZoneID: zone)
        }
        _ = await makeStore().uploadUnsyncedFilms(in: folder) { _ in .shared }
        let original = await backend.saved
        let id = try XCTUnwrap(original.first)
        try await backend.deleteRecord(with: id)
        if !stillShared {
            await backend.removeExternally(.init(recordName: SyncRecordName.make(type: .trip, id: "a"), zoneID: zone))
        }
        await backend.seedTrips(["b"], zone: zone)

        let controller = SharingController()
        let previous = SharingController.current
        SharingController.current = controller
        defer { SharingController.current = previous }
        controller.testConfigureAccountSwitchState(
            container: try MomentsPersistence.makeContainer(inMemory: true), accountID: "owner",
            settingsStore: try SyncStateStore(folder: root.appendingPathComponent("sync")),
            settings: .init(scope: .selectedTrips(["a", "b"]), partnerAccountID: "partner",
                            role: .owner, zoneOwnerName: "owner", sharingSince: Date(timeIntervalSince1970: 1))
        )
        let director = FilmDirector(studio: FilmStudio(store: FilmStandInStore(relay: FilmRelayStandIn())),
                                    folder: folder, cloudMediaStore: makeStore())
        // Backend readiness precedes the delayed owner scope update.
        await director.scheduleUnsyncedFilmUploads()
        if !stillShared { controller.setTrip("a", shared: false) }
        await director.scheduleUnsyncedFilmUploads()
        let saved = await backend.saved
        XCTAssertEqual(saved, stillShared ? [id, id] : [id])
    }

    func testFilmRepairRequiresExplicitUnknownItemAndAnIntactZone() throws {
        let id = CKRecord.ID(recordName: "film")
        for code in [CKError.Code.zoneNotFound, .userDeletedZone, .networkFailure, .requestRateLimited] {
            XCTAssertThrowsError(try CloudKitOnDemandMediaBackend.repairRecords([id], results: [id: .failure(CKError(code))]))
        }
        XCTAssertThrowsError(try CloudKitOnDemandMediaBackend.repairRecords([id], results: [:]))
        let missing = try CloudKitOnDemandMediaBackend.repairRecords([id], results: [id: .failure(CKError(.unknownItem))])
        XCTAssertTrue(missing.isEmpty)
    }

    func testFilmRepairStopsWhenTripLookupFailsOrChangesZone() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(temporaryDefaults(suite))
        let folder = FilmFolder(root: root)
        _ = try folder.addVersion(.init(id: "render", style: "ink", madeAt: .now),
                                  files: ["film.mp4": Data([1])],
                                  to: FilmChapterRecord(chapterID: "a", title: "A", style: "ink"))
        let zone = CKRecordZone.ID(zoneName: "shared", ownerName: "owner")
        let backend = RecordingZone()
        await backend.seedTrips(["a"], zone: zone)
        let store = OnDemandCloudMediaStore(cacheFolder: root, thumbnailCacheFolder: nil, defaults: defaults,
                                            sharedBackend: backend, sharedZoneID: zone)
        _ = await store.uploadUnsyncedFilms(in: folder) { _ in .shared }
        let original = await backend.saved
        try await backend.deleteRecord(with: XCTUnwrap(original.first))
        await backend.onTripLookup { throw CKError(.networkFailure) }
        _ = await store.uploadUnsyncedFilms(in: folder) { _ in .shared }
        let replacement = RecordingZone()
        await backend.onTripLookup {
            await store.configure(sharedBackend: replacement, sharedZoneID: .init(zoneName: "shared", ownerName: "other"))
        }
        _ = await store.uploadUnsyncedFilms(in: folder) { _ in .shared }
        let reads = await backend.batchSizes
        let oldWrites = await backend.saved
        let newWrites = await replacement.saved
        XCTAssertEqual(reads, [2, 2, 2, 2])
        XCTAssertEqual(oldWrites, original)
        XCTAssertTrue(newWrites.isEmpty)
    }

    func testFirstSharedUploadWaitsForTripInCurrentZone() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(temporaryDefaults(suite))
        let folder = FilmFolder(root: root)
        _ = try folder.addVersion(.init(id: "render", style: "ink", madeAt: .now),
                                  files: ["film.mp4": Data([1])],
                                  to: FilmChapterRecord(chapterID: "a", title: "A", style: "ink"))
        let zone = CKRecordZone.ID(zoneName: "shared", ownerName: "owner")
        let backend = RecordingZone()
        await backend.seedTrips(["a"], zone: .init(zoneName: "shared", ownerName: "other"))
        let store = OnDemandCloudMediaStore(cacheFolder: root, thumbnailCacheFolder: nil, defaults: defaults,
                                            sharedBackend: backend, sharedZoneID: zone)
        let stale = await store.uploadUnsyncedFilms(in: folder) { _ in .shared }
        let writes = await backend.saved
        XCTAssertEqual(stale, 0)
        XCTAssertTrue(writes.isEmpty)
        await backend.seedTrips(["a"], zone: zone)
        let authorized = await store.uploadUnsyncedFilms(in: folder) { _ in .shared }
        XCTAssertEqual(authorized, 1)
    }

    func testEvictedSharedMarkersDoNotAllowDuplicateOrRevokedUploads() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(temporaryDefaults(suite))
        let folder = FilmFolder(root: root)
        let zone = CKRecordZone.ID(zoneName: "shared", ownerName: "owner")
        let backend = RecordingZone()
        let chapters = (0..<502).map { "a\($0)" }
        for chapter in chapters {
            _ = try folder.addVersion(.init(id: "render", style: "ink", madeAt: .now),
                                      files: ["film.mp4": Data([1])],
                                      to: FilmChapterRecord(chapterID: chapter, title: "A", style: "ink"))
        }
        await backend.seedTrips(chapters, zone: zone)
        let store = OnDemandCloudMediaStore(cacheFolder: root, thumbnailCacheFolder: nil, defaults: defaults,
                                            sharedBackend: backend, sharedZoneID: zone)
        let initial = await store.uploadUnsyncedFilms(in: folder) { _ in .shared }
        XCTAssertEqual(initial, 502)
        // The first two saves lost their markers. Revoke one remotely, leaving the other intact.
        let original = await backend.saved
        let first = try XCTUnwrap(original.first)
        let revoked = try XCTUnwrap(chapters.first {
            let key = OnDemandCloudMediaKey.filmKey(chapterID: $0, version: "render")
            return OnDemandCloudMediaKey.sharedRecordName(logicalKey: key) == first.recordName
        })
        await backend.removeExternally(first)
        await backend.removeExternally(.init(recordName: SyncRecordName.make(type: .trip, id: revoked), zoneID: zone))
        let repeated = await store.uploadUnsyncedFilms(in: folder) { _ in .shared }
        let writes = await backend.saved
        XCTAssertEqual(repeated, 0)
        XCTAssertEqual(writes.filter { $0 == first }.count, 1)
        XCTAssertEqual(writes.count, 502)
    }

    func testIntactFilmsWithEvictedMarkersUseFiveBatches() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(temporaryDefaults(suite))
        let folder = FilmFolder(root: root)
        for n in 0..<1_000 {
            _ = try folder.addVersion(.init(id: "r\(n)", style: "ink", madeAt: .now),
                                      files: ["film.mp4": Data([1])],
                                      to: FilmChapterRecord(chapterID: "a\(n)", title: "A", style: "ink"))
        }
        let backend = RecordingZone()
        let zone = CKRecordZone.ID(zoneName: "shared", ownerName: "owner")
        await backend.seedTrips((0..<1_000).map { "a\($0)" }, zone: zone)
        let store = OnDemandCloudMediaStore(cacheFolder: root, thumbnailCacheFolder: nil, defaults: defaults,
                                            sharedBackend: backend, sharedZoneID: zone)
        let initial = await store.uploadUnsyncedFilms(in: folder) { _ in .shared }
        let before = await backend.batchSizes.count
        let repeated = await store.uploadUnsyncedFilms(in: folder) { _ in .shared }
        let reads = await backend.batchSizes
        XCTAssertEqual(initial, 1_000)
        XCTAssertEqual(repeated, 0)
        let writes = await backend.saved
        XCTAssertEqual(writes.count, 1_000)
        XCTAssertEqual(reads.count - before, 5)
        XCTAssertTrue(reads.dropFirst(before).allSatisfy { $0 == 400 })

        await backend.onTripLookup { throw CKError(.requestRateLimited) }
        let throttled = await store.uploadUnsyncedFilms(in: folder) { _ in .shared }
        let afterThrottle = await backend.batchSizes.count
        XCTAssertEqual(throttled, 0)
        XCTAssertEqual(afterThrottle - reads.count, 1)
    }

    func testThrottledConfirmationStopsSharedWritesWithoutBlockingOwnCopies() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(temporaryDefaults(suite))
        let folder = FilmFolder(root: root)
        var chapter = FilmChapterRecord(chapterID: "a", title: "A", style: "ink")
        for version in ["first", "second"] {
            chapter = try folder.addVersion(.init(id: version, style: "ink", madeAt: .now),
                                            files: ["film.mp4": Data([1])], to: chapter)
        }
        let own = RecordingZone()
        let shared = RecordingZone()
        let zone = CKRecordZone.ID(zoneName: "shared", ownerName: "owner")
        await shared.seedTrips(["a"], zone: zone)
        let store = OnDemandCloudMediaStore(
            cacheFolder: root, thumbnailCacheFolder: nil, defaults: defaults,
            ownBackend: own, ownZoneID: .init(zoneName: "own", ownerName: CKCurrentUserDefaultName),
            ownNameKey: Data(repeating: 1, count: 32), sharedBackend: shared, sharedZoneID: zone
        )
        await shared.onTripLookup {
            await shared.onTripLookup { throw CKError(.requestRateLimited) }
        }
        let uploaded = await store.uploadUnsyncedFilms(in: folder) { _ in .shared }
        let reads = await shared.batchSizes
        let privateWrites = await own.saved
        let sharedWrites = await shared.saved
        XCTAssertEqual(uploaded, 2)
        XCTAssertEqual(privateWrites.count, 2)
        XCTAssertTrue(sharedWrites.isEmpty)
        XCTAssertEqual(reads, [3, 2], "Two versions share one Trip, then the first confirmation is throttled")
        let retried = await store.uploadUnsyncedFilms(in: folder) { _ in .shared }
        XCTAssertEqual(retried, 2)
    }

    func testMarkedFilmChecksBatchLargeLibrary() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(temporaryDefaults(suite))
        let folder = FilmFolder(root: root)
        for n in 0..<201 {
            _ = try folder.addVersion(.init(id: "r\(n)", style: "ink", madeAt: .now),
                                      files: ["film.mp4": Data([1])],
                                      to: FilmChapterRecord(chapterID: "a\(n)", title: "A", style: "ink"))
        }
        let backend = RecordingZone()
        let zone = CKRecordZone.ID(zoneName: "shared", ownerName: "owner")
        await backend.seedTrips((0..<201).map { "a\($0)" }, zone: zone)
        let store = OnDemandCloudMediaStore(cacheFolder: root, thumbnailCacheFolder: nil, defaults: defaults,
                                            sharedBackend: backend, sharedZoneID: zone)
        let initial = await store.uploadUnsyncedFilms(in: folder) { _ in .shared }
        let repeated = await store.uploadUnsyncedFilms(in: folder) { _ in .shared }
        let reads = await backend.batchSizes
        XCTAssertEqual(initial, 201)
        XCTAssertEqual(repeated, 0)
        XCTAssertEqual(reads, [400] + Array(repeating: 2, count: 202) + [400, 2])
    }

    func testFailedDeleteRetriesWhileAppStaysOpen() async throws {
        try await restartAfterRevocation(lostReply: false, stayOpen: true)
    }

    private func restartAfterRevocation(lostReply: Bool, newerCopy: Bool = false, stayOpen: Bool = false) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(temporaryDefaults(suite))
        let folder = FilmFolder(root: root)
        _ = try folder.addVersion(.init(id: "render", style: "ink", madeAt: .now),
                                  files: ["film.mp4": Data([1])],
                                  to: FilmChapterRecord(chapterID: "a", title: "A", style: "ink"))
        let membership = OSAllocatedUnfairLock(initialState: Set(["a", "b"]))
        let own = RecordingZone()
        let shared = RecordingZone {
            membership.withLock { _ = $0.remove("a") }
        }
        await shared.seedTrips(["a"], zone: .init(zoneName: "shared", ownerName: CKCurrentUserDefaultName))
        let retried = XCTestExpectation(description: "failed deletion retried")
        await shared.failNextDelete(lostReply: lostReply, onDelete: { retried.fulfill() })
        func makeStore() -> OnDemandCloudMediaStore {
            OnDemandCloudMediaStore(
                cacheFolder: root, thumbnailCacheFolder: nil, defaults: defaults,
                ownBackend: own, ownZoneID: .init(zoneName: "own", ownerName: CKCurrentUserDefaultName),
                ownNameKey: Data(repeating: 1, count: 32), sharedBackend: shared,
                sharedZoneID: .init(zoneName: "shared", ownerName: CKCurrentUserDefaultName),
                initialFilmRetry: stayOpen ? .milliseconds(40) : .seconds(15)
            )
        }
        let authorize: OnDemandCloudMediaStore.FilmAuthorization = { chapter in
            membership.withLock { $0.contains(chapter) } ? .shared : .own
        }
        var original: OnDemandCloudMediaStore? = makeStore()
        _ = await original?.uploadUnsyncedFilms(in: folder, authorization: authorize)
        let saved = await shared.saved
        XCTAssertEqual(saved.count, 1)
        // Cleanup must run without a local movie or a missing private marker.
        folder.removeChapter("a")
        if stayOpen {
            await fulfillment(of: [retried], timeout: 5)
            let deleted = await shared.deleted
            XCTAssertEqual(deleted, saved)
            withExtendedLifetime(original) {}
            return
        }
        original = nil
        let other = makeStore()
        await other.configure(sharedBackend: shared,
                              sharedZoneID: .init(zoneName: "shared", ownerName: CKCurrentUserDefaultName),
                              filmScope: .init(id: "another-relationship"))
        _ = await other.uploadUnsyncedFilms(in: folder, authorization: authorize)
        let wrongScope = await shared.deleted
        XCTAssertTrue(wrongScope.isEmpty)
        if newerCopy { await shared.replaceWithNewerCopy() }
        _ = await makeStore().uploadUnsyncedFilms(in: folder, authorization: authorize)
        _ = await makeStore().uploadUnsyncedFilms(in: folder, authorization: authorize)
        let deleted = await shared.deleted
        XCTAssertEqual(deleted, newerCopy ? [] : saved)
    }

    func testLateMembershipFillsOnlyMissingDestination() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(temporaryDefaults(suite))
        let folder = FilmFolder(root: root)
        _ = try folder.addVersion(.init(id: "render", style: "ink", madeAt: .now),
                                  files: ["film.mp4": Data([1])],
                                  to: FilmChapterRecord(chapterID: "a", title: "A", style: "ink"))
        let member = OSAllocatedUnfairLock(initialState: false)
        let own = RecordingZone { member.withLock { $0 = true } }
        let shared = RecordingZone()
        await shared.seedTrips(["a"], zone: .init(zoneName: "shared", ownerName: CKCurrentUserDefaultName))
        let store = OnDemandCloudMediaStore(
            cacheFolder: root, thumbnailCacheFolder: nil, defaults: defaults,
            ownBackend: own, ownZoneID: .init(zoneName: "own", ownerName: CKCurrentUserDefaultName),
            ownNameKey: Data(repeating: 1, count: 32), sharedBackend: shared,
            sharedZoneID: .init(zoneName: "shared", ownerName: CKCurrentUserDefaultName)
        )
        let authorize: OnDemandCloudMediaStore.FilmAuthorization = { _ in member.withLock { $0 } ? .shared : .own }
        _ = await store.uploadUnsyncedFilms(in: folder, authorization: authorize)
        let sharedAfterGrant = await shared.saved
        XCTAssertEqual(sharedAfterGrant.count, 1)
        _ = await store.uploadUnsyncedFilms(in: folder, authorization: authorize)
        let privateIDs = await own.saved
        XCTAssertEqual(privateIDs.count, 1)
    }

    func testParticipantMembershipAfterLaunchAndPrivateKeyAfterSharedBackend() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(temporaryDefaults(suite))
        let folder = FilmFolder(root: root)
        _ = try folder.addVersion(.init(id: "render", style: "ink", madeAt: .now),
                                  files: ["film.mp4": Data([1])],
                                  to: FilmChapterRecord(chapterID: "a", title: "A", style: "ink"))
        let controller = SharingController()
        let previous = SharingController.current
        SharingController.current = controller
        defer { SharingController.current = previous }
        controller.testConfigureAccountSwitchState(
            container: try MomentsPersistence.makeContainer(inMemory: true), accountID: "participant",
            settingsStore: try SyncStateStore(folder: root.appendingPathComponent("sync")),
            settings: .init(partnerAccountID: "owner", role: .participant, zoneOwnerName: "owner")
        )
        let written = expectation(description: "late membership wakes the film sweep")
        let shared = RecordingZone { written.fulfill() }
        let sharedID = CKRecordZone.ID(zoneName: "shared", ownerName: "owner")
        await shared.seedTrips(["a"], zone: sharedID)
        let store = OnDemandCloudMediaStore(cacheFolder: root, thumbnailCacheFolder: nil, defaults: defaults,
                                            sharedBackend: shared, sharedZoneID: sharedID)
        let director = FilmDirector(studio: FilmStudio(store: FilmStandInStore(relay: FilmRelayStandIn())),
                                    folder: folder, cloudMediaStore: store)
        await director.scheduleUnsyncedFilmUploads()
        let before = await shared.saved
        XCTAssertTrue(before.isEmpty)
        controller.testSetSyncedSharedTripIDs(["a"])
        await fulfillment(of: [written], timeout: 5)
        let own = RecordingZone()
        await store.configure(
            ownBackend: own, ownZoneID: .init(zoneName: "own", ownerName: CKCurrentUserDefaultName),
            ownNameKey: Data(repeating: 1, count: 32), sharedBackend: shared, sharedZoneID: sharedID
        )
        await director.scheduleUnsyncedFilmUploads()
        await director.scheduleUnsyncedFilmUploads()
        let ownIDs = await own.saved
        let sharedIDs = await shared.saved
        XCTAssertEqual(ownIDs.count, 1)
        XCTAssertEqual(sharedIDs.count, 1)
    }

    func testRepeatedListsKeepCurrentPartnerDownload() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = FilmFolder(root: root)
        let relay = FilmRelayStandIn()
        relay.outputs = [.draw: ["film.mp4": Data([2])]]
        let gate = ResponseGate(component: "film.mp4")
        let studio = FilmStudio(store: DelayedStore(base: FilmStandInStore(relay: relay), gate: gate))
        try await studio.join(relay.invite(owner: false))
        let owner = FilmStudio(store: FilmStandInStore(relay: relay))
        try await owner.join(relay.invite(owner: true))
        let client = try XCTUnwrap(owner.client())
        func render() async throws -> String {
            let job = try await client.createJob(.init(kind: .draw, chapter: "a", share: true))
            _ = try await client.uploadPackage(job: job.id, package: Data([1]))
            for _ in 0..<6 { _ = try await client.job(job.id) }
            return job.id
        }
        let older = try await render()
        let newest = try await render()
        var active = FilmChapterRecord(chapterID: "a", title: "A", style: "ink", jobID: newest, jobKind: .draw)
        active.byPartner = true
        try folder.save(active)
        let director = FilmDirector(studio: studio, folder: folder, pollInterval: .seconds(60))
        defer { director.handleDisconnect() }
        let download = Task { await director.check() }
        await fulfillment(of: [gate.entered], timeout: 5)
        await director.lookForPartnersFilms()
        await director.lookForPartnersFilms()
        await director.check()
        await gate.release.signal()
        await download.value
        XCTAssertEqual(gate.requests.withLock { $0 }, 1)
        XCTAssertEqual(director.records["a"]?.versions.map(\.id), [newest])
        XCTAssertEqual(director.revision, 1)
        await director.lookForPartnersFilms()
        await director.check()
        XCTAssertEqual(director.records["a"]?.versions.map(\.id), [newest, older])
        XCTAssertEqual(folder.record("a")?.shownVersion?.id, newest)
    }

    func testUnsharingDuringPrivateUploadPreventsSharedWrite() async throws {
        try await revokeDuringUpload(sharedSave: false)
    }

    func testRevocationDuringSharedSaveRemovesAcceptedWrite() async throws {
        try await revokeDuringUpload(sharedSave: true)
    }

    private func revokeDuringUpload(sharedSave: Bool) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = FilmFolder(root: root)
        _ = try folder.addVersion(.init(id: "render", style: "ink", madeAt: .now),
                                  files: ["film.mp4": Data([1])],
                                  to: FilmChapterRecord(chapterID: "a", title: "A", style: "ink"))
        let membership = OSAllocatedUnfairLock(initialState: Set(["a", "b"]))
        let revoke: @Sendable () -> Void = { membership.withLock { _ = $0.remove("a") } }
        let own = RecordingZone { if !sharedSave { revoke() } }
        let shared = RecordingZone { if sharedSave { revoke() } }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(temporaryDefaults(suite))
        let cloud = OnDemandCloudMediaStore(
            cacheFolder: root, thumbnailCacheFolder: nil, defaults: defaults,
            ownBackend: own, ownZoneID: .init(zoneName: "own", ownerName: CKCurrentUserDefaultName), ownNameKey: Data(repeating: 1, count: 32),
            sharedBackend: shared, sharedZoneID: .init(zoneName: "shared", ownerName: CKCurrentUserDefaultName)
        )
        let director = FilmDirector(studio: FilmStudio(store: FilmStandInStore(relay: FilmRelayStandIn())),
                                    folder: folder, cloudMediaStore: cloud)
        await shared.seedTrips(["a"], zone: .init(zoneName: "shared", ownerName: CKCurrentUserDefaultName))
        let count = await director.syncUnsyncedFilmsToCloud { chapter in membership.withLock { $0.contains(chapter) } }
        XCTAssertEqual(count, 1)
        let ownIDs = await own.saved
        let sharedIDs = await shared.saved
        XCTAssertEqual(ownIDs.count, 1)
        let deleted = await shared.deleted
        XCTAssertEqual(sharedIDs.count, sharedSave ? 1 : 0)
        XCTAssertEqual(deleted, sharedIDs)
        if sharedSave {
            let retried = await director.syncUnsyncedFilmsToCloud { _ in true }
            XCTAssertEqual(retried, 1, "The removed write must not have an uploaded marker")
        }
    }

    func testPrivateSaveCannotContinueIntoReplacementBackend() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("film.mp4")
        try Data([1]).write(to: file)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(temporaryDefaults(suite))
        let old = RecordingZone()
        let new = RecordingZone()
        let sharedID = CKRecordZone.ID(zoneName: "shared", ownerName: CKCurrentUserDefaultName)
        let cloud = OnDemandCloudMediaStore(cacheFolder: root, thumbnailCacheFolder: nil, defaults: defaults)
        let own = RecordingZone {
            await cloud.configure(sharedBackend: new, sharedZoneID: sharedID)
        }
        await cloud.configure(
            ownBackend: own, ownZoneID: .init(zoneName: "own", ownerName: CKCurrentUserDefaultName),
            ownNameKey: Data(repeating: 1, count: 32), sharedBackend: old, sharedZoneID: sharedID
        )
        do {
            try await cloud.uploadChapterFilm(destination: .own, chapterID: "a", version: "render", filmURL: file, filmRoot: root) { _ in .shared }
            XCTFail("Reconfiguration should cancel the old upload")
        } catch is CancellationError {}
        let oldWrites = await old.saved
        let newWrites = await new.saved
        XCTAssertTrue(oldWrites.isEmpty)
        XCTAssertTrue(newWrites.isEmpty)
    }

    func testAuthorizationCannotFollowANewAccountOrShare() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let store = try SyncStateStore(folder: root)
        let previous = SharingController.current
        let controller = SharingController()
        SharingController.current = controller
        defer { SharingController.current = previous }
        func configure(_ account: String, _ epoch: TimeInterval) {
            controller.testConfigureAccountSwitchState(
                container: container, accountID: account, settingsStore: store,
                settings: .init(scope: .selectedTrips(["a"]), partnerAccountID: "partner", role: .owner,
                                sharingSince: Date(timeIntervalSince1970: epoch))
            )
        }
        configure("owner", 10)
        let authorize = try XCTUnwrap(SharingController.filmAuthorization())
        let allowed = await authorize("a")
        XCTAssertEqual(allowed, .shared)
        // One more person is in the chapter: its film may show their photos.
        var ledger = GuestLedger()
        ledger.scope.record(tripID: "a", shared: true, at: Date(timeIntervalSince1970: 11))
        ledger.scope.record(tripID: "a", shared: false, at: Date(timeIntervalSince1970: 12))
        try CrossDeviceSyncKeys.saveGuestLedger(ledger, id: "0f8fad5b-d9cb-469f-a165-70867728950e", in: container.mainContext)
        try container.mainContext.save()
        let withGuest = await authorize("a")
        XCTAssertEqual(withGuest, .own, "Also after they were taken out")
        configure("owner", 20)
        let newShare = await authorize("a")
        XCTAssertEqual(newShare, .own)
        configure("other", 10)
        let newAccount = await authorize("a")
        XCTAssertEqual(newAccount, .unavailable)
    }

    /// The invited person may share a chapter with one more person too.
    func testTheInvitedPersonsFilmStaysOutOnceAGuestWasInTheChapter() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let previous = SharingController.current
        let controller = SharingController()
        SharingController.current = controller
        defer { SharingController.current = previous }
        controller.testConfigureAccountSwitchState(
            container: container, accountID: "participant", settingsStore: try SyncStateStore(folder: root),
            settings: .init(partnerAccountID: "owner", role: .participant, zoneOwnerName: "owner"))
        controller.testSetSyncedSharedTripIDs(["a", "b"])
        let authorize = try XCTUnwrap(SharingController.filmAuthorization())
        let before = await authorize("a")
        XCTAssertEqual(before, .shared)
        var ledger = GuestLedger()
        ledger.scope.record(tripID: "a", shared: true, at: Date(timeIntervalSince1970: 11))
        try CrossDeviceSyncKeys.saveGuestLedger(ledger, id: "0f8fad5b-d9cb-469f-a165-70867728950e", in: container.mainContext)
        try container.mainContext.save()
        let withGuest = await authorize("a"), other = await authorize("b")
        XCTAssertEqual(withGuest, .own)
        XCTAssertEqual(other, .shared)
    }

    func testUnsharedBeforeRenderReturnsKeepsOnlyPrivateCopy() async throws {
        try await changeScopeWhileRendering(shareOnReturn: false)
    }

    func testSharingBeforePrivateRenderReturnsUploadsBothCopies() async throws {
        try await changeScopeWhileRendering(shareOnReturn: true)
    }

    private func changeScopeWhileRendering(shareOnReturn: Bool) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let settings = try SyncStateStore(folder: root.appendingPathComponent("sync"))
        let previous = SharingController.current
        let controller = SharingController()
        SharingController.current = controller
        defer { SharingController.current = previous }
        func select(_ ids: Set<String>) {
            controller.testConfigureAccountSwitchState(
                container: container, accountID: "owner", settingsStore: settings,
                settings: .init(scope: .selectedTrips(ids), partnerAccountID: "partner", role: .owner)
            )
        }
        select(shareOnReturn ? ["b"] : ["a", "b"])
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(temporaryDefaults(suite))
        let saved = expectation(description: "private copy saved")
        let shared = RecordingZone()
        let cloud = OnDemandCloudMediaStore(
            cacheFolder: root, thumbnailCacheFolder: nil, defaults: defaults,
            ownBackend: RecordingZone { saved.fulfill() },
            ownZoneID: .init(zoneName: "own", ownerName: CKCurrentUserDefaultName),
            ownNameKey: Data(repeating: 1, count: 32),
            sharedBackend: shared,
            sharedZoneID: .init(zoneName: "shared", ownerName: CKCurrentUserDefaultName)
        )
        let folder = FilmFolder(root: root)
        await shared.seedTrips(["a"], zone: .init(zoneName: "shared", ownerName: CKCurrentUserDefaultName))
        let relay = FilmRelayStandIn()
        relay.outputs = [.draw: ["film.mp4": Data([1])]]
        let gate = ResponseGate(component: "film.mp4")
        let studio = FilmStudio(store: DelayedStore(base: FilmStandInStore(relay: relay), gate: gate))
        try await studio.join(relay.invite(owner: true))
        let client = try XCTUnwrap(studio.client())
        let job = try await client.createJob(.init(kind: .draw, chapter: "a", share: !shareOnReturn))
        _ = try await client.uploadPackage(job: job.id, package: Data([1]))
        for _ in 0..<6 { _ = try await client.job(job.id) }
        try folder.save(FilmChapterRecord(chapterID: "a", title: "A", style: "ink", jobID: job.id, jobKind: .draw))
        let director = FilmDirector(studio: studio, folder: folder, cloudMediaStore: cloud)
        let check = Task { await director.check() }
        await fulfillment(of: [gate.entered], timeout: 5)
        select(shareOnReturn ? ["a", "b"] : ["b"])
        await gate.release.signal()
        await check.value
        await fulfillment(of: [saved], timeout: 5)
        await director.scheduleUnsyncedFilmUploads()
        let sharedIDs = await shared.saved
        XCTAssertEqual(sharedIDs.count, shareOnReturn ? 1 : 0)
    }

    func testLate404DoesNotRetireReplacement() async throws {
        try await replaceWhileChecking(delaying: "obsolete")
    }

    func testLateScriptDoesNotOverwriteReplacementFiles() async throws {
        try await replaceWhileChecking(delaying: "script.json")
    }

    private func replaceWhileChecking(delaying component: String) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = FilmFolder(root: root)
        let relay = FilmRelayStandIn()
        relay.outputs = [.script: ["script.json": Data(FilmStandInSamples.script.utf8)]]
        let gate = ResponseGate(component: component)
        let studio = FilmStudio(store: DelayedStore(base: FilmStandInStore(relay: relay), gate: gate))
        try await studio.join(relay.invite(owner: false))
        let owner = FilmStudio(store: FilmStandInStore(relay: relay))
        try await owner.join(relay.invite(owner: true))
        let client = try XCTUnwrap(owner.client())
        let next = try await client.createJob(.init(kind: .draw, title: "A", chapter: "a", share: true))
        _ = try await client.uploadPackage(job: next.id, package: Data([1]))
        var original = "obsolete"
        if component == "script.json" {
            let local = try XCTUnwrap(studio.client())
            relay.ownerConfirm = false
            original = try await local.createJob(.init(kind: .script, chapter: "a")).id
            _ = try await local.uploadPackage(job: original, package: Data([1]))
            for _ in 0..<3 { _ = try await local.job(original) }
        }
        try folder.save(FilmChapterRecord(chapterID: "a", title: "A", style: "ink", jobID: original, jobKind: .script))
        let director = FilmDirector(studio: studio, folder: folder, pollInterval: .seconds(60))
        defer { director.handleDisconnect() }
        let old = Task { await director.check() }
        await fulfillment(of: [gate.entered], timeout: 5)
        await director.check()
        XCTAssertEqual(gate.requests.withLock { $0 }, 1, "Manual and automatic checks must share a single request")
        await director.stopWaiting(for: "a")
        await director.lookForPartnersFilms()
        XCTAssertEqual(director.records["a"]?.jobID, next.id)
        let replacement = Data("replacement".utf8)
        try replacement.write(to: folder.scriptURL("a"))
        await gate.release.signal()
        await old.value
        XCTAssertEqual(director.records["a"]?.jobID, next.id)
        XCTAssertEqual(folder.record("a")?.jobID, next.id)
        XCTAssertNil(director.records["a"]?.failed)
        XCTAssertEqual(try Data(contentsOf: folder.scriptURL("a")), replacement)
        XCTAssertEqual(director.revision, 0)
    }
}

private actor RecordingZone: OnDemandCloudMediaBackend {
    private(set) var saved: [CKRecord.ID] = []
    private(set) var deleted: [CKRecord.ID] = []
    private var records: [CKRecord.ID: CKRecord] = [:]
    private var failDelete = false
    private var loseReply = false
    func seedTrips(_ chapters: [String], zone: CKRecordZone.ID) {
        for chapter in chapters {
            let id = CKRecord.ID(recordName: SyncRecordName.make(type: .trip, id: chapter), zoneID: zone)
            let trip = CKRecord(recordType: SyncRecordType.trip.rawValue, recordID: id)
            trip[SyncSchema.idField] = chapter as NSString
            records[id] = trip
        }
    }
    func replaceWithNewerCopy() {
        for record in records.values { record["updatedAt"] = Date.distantFuture as NSDate }
    }
    private var onDelete: (@Sendable () -> Void)?
    func failNextDelete(lostReply: Bool, onDelete: @escaping @Sendable () -> Void) {
        self.onDelete = onDelete
        failDelete = true
        loseReply = lostReply
    }
    private(set) var batchSizes: [Int] = []
    private var tripLookup: (@Sendable () async throws -> Void)?
    func onTripLookup(_ action: @escaping @Sendable () async throws -> Void) { tripLookup = action }
    func repairMetadata(for ids: [CKRecord.ID]) async throws -> [CKRecord.ID: CKRecord] {
        batchSizes.append(ids.count)
        if ids.contains(where: { records[$0]?.recordType == SyncRecordType.trip.rawValue }) {
            let action = tripLookup
            tripLookup = nil
            try await action?()
        }
        var result: [CKRecord.ID: CKRecord] = [:]
        for id in ids { result[id] = try await filmMetadata(with: id) }
        return result
    }
    private var metadataRead: (@Sendable () -> Void)?
    func onNextMetadataRead(_ action: @escaping @Sendable () -> Void) { metadataRead = action }
    func filmMetadata(with id: CKRecord.ID) async throws -> CKRecord? {
        metadataRead?()
        metadataRead = nil
        return records[id]
    }
    func removeExternally(_ id: CKRecord.ID) { records[id] = nil }
    private var pauseDelete: (@Sendable (CKRecord.ID) async -> Void)?
    func beforeDelete(_ action: @escaping @Sendable (CKRecord.ID) async -> Void) { pauseDelete = action }
    func deleteRecord(with id: CKRecord.ID) async throws {
        let action = pauseDelete
        pauseDelete = nil
        await action?(id)
        if failDelete {
            failDelete = false
            throw URLError(.notConnectedToInternet)
        }
        records[id] = nil
        deleted.append(id)
        onDelete?()
    }
    let onSave: @Sendable () async -> Void
    init(onSave: @escaping @Sendable () async -> Void = {}) { self.onSave = onSave }
    func ensureZone(_ zoneID: CKRecordZone.ID) {}
    func saveRecord(_ record: CKRecord) async throws {
        records[record.recordID] = record
        saved.append(record.recordID)
        await onSave()
        if loseReply { throw URLError(.networkConnectionLost) }
    }
    func fetchRecord(with id: CKRecord.ID) -> CKRecord? { records[id] }
}

private actor Signal {
    private var signalled = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        if !signalled { await withCheckedContinuation { continuation = $0 } }
    }
    func signal() {
        signalled = true
        continuation?.resume()
        continuation = nil
    }
}

private struct ResponseGate: Sendable {
    let component: String
    let requests = OSAllocatedUnfairLock(initialState: 0)
    let entered = XCTestExpectation(description: "relay response held")
    let release = Signal()
}

private struct DelayedStore: FilmLinkStore {
    let base: FilmStandInStore
    let gate: ResponseGate
    var deviceName: String { base.deviceName }
    var transport: FilmRelayClient.Transport {
        { request in
            let response = try await base.transport(request)
            if request.httpMethod == "GET", request.url?.lastPathComponent == gate.component {
                let first = gate.requests.withLock { count in
                    count += 1
                    return count == 1
                }
                if first {
                    gate.entered.fulfill()
                    await gate.release.wait()
                }
            }
            return response
        }
    }
    func loadLink() -> FilmStudio.Link? { base.loadLink() }
    func saveLink(_ link: FilmStudio.Link) { base.saveLink(link) }
    func removeLink() { base.removeLink() }
    func loadSelectedModel() -> String? { base.loadSelectedModel() }
    func saveSelectedModel(_ id: String?) { base.saveSelectedModel(id) }
    func privateKey() -> Data? { base.privateKey() }
    func setPrivateKey(_ key: Data?) -> Bool { base.setPrivateKey(key) }
}

extension FilmRaceTests {
    func testAcceptingSameInvitationDoesNotStrandRevokedFilm() async throws {
        try await invitationTransition(restart: true)
    }

    func testAcceptingInvitationKeepsLiveAuthorizationAndAllowsNewFilm() async throws {
        try await invitationTransition(restart: false)
    }

    func testAcceptedCleanupCannotFollowAReplacementPartnerAfterAnotherFailure() async throws {
        try await invitationTransition(restart: true, replacePartner: true)
    }

    private func invitationTransition(restart: Bool, replacePartner: Bool = false) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = FilmFolder(root: root)
        _ = try folder.addVersion(.init(id: "render", style: "ink", madeAt: .now),
                                  files: ["film.mp4": Data([1])],
                                  to: FilmChapterRecord(chapterID: "a", title: "A", style: "ink"))
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let settings = try SyncStateStore(folder: root.appendingPathComponent("sync"))
        let controller = SharingController()
        let previous = SharingController.current
        SharingController.current = controller
        defer { SharingController.current = previous }
        let shareDate = Date(timeIntervalSince1970: 100)
        func apply(partner: String?, ids: Set<String>) {
            let state = SyncStateStore.Settings(scope: .selectedTrips(ids), partnerAccountID: partner,
                                                role: .owner, zoneOwnerName: "owner", sharingSince: shareDate)
            controller.testConfigureAccountSwitchState(container: container, accountID: "owner", settingsStore: settings, settings: state)
            if partner == nil {
                controller.testConfigureLifecycleState(container: container, settingsStore: settings, settings: state, phase: .invited)
            }
        }
        apply(partner: nil, ids: ["a", "b"])
        let zone = CKRecordZone.ID(zoneName: "moments-shared", ownerName: CKCurrentUserDefaultName)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(temporaryDefaults(suite))
        let shared = RecordingZone {
            await MainActor.run { controller.setTrip("a", shared: false) }
        }
        await shared.seedTrips(["a", "b"], zone: zone)
        await shared.failNextDelete(lostReply: false, onDelete: {})
        let first = OnDemandCloudMediaStore(cacheFolder: root, thumbnailCacheFolder: nil, defaults: defaults)
        func configure(_ store: OnDemandCloudMediaStore) async {
            let scope = controller.testFilmScope
            await store.configure(sharedBackend: shared, sharedZoneID: zone, filmScope: scope,
                                  filmScopeIsCurrent: { @MainActor in controller.testFilmScope == scope })
        }
        await configure(first)
        let invited = try XCTUnwrap(SharingController.filmAuthorization())
        _ = await first.uploadUnsyncedFilms(in: folder, authorization: invited)
        let saved = await shared.saved
        XCTAssertEqual(saved.count, 1)
        let before = await shared.deleted
        XCTAssertTrue(before.isEmpty)
        folder.removeChapter("a")
        apply(partner: "partner", ids: ["b"])
        let accepted = try XCTUnwrap(SharingController.filmAuthorization())
        let access = await invited("b")
        XCTAssertEqual(access, .shared)
        let next = restart ? OnDemandCloudMediaStore(cacheFolder: root, thumbnailCacheFolder: nil, defaults: defaults) : first
        await configure(next)
        if replacePartner { await shared.failNextDelete(lostReply: false, onDelete: {}) }
        _ = await next.uploadUnsyncedFilms(in: folder, authorization: restart ? accepted : invited)
        if replacePartner {
            apply(partner: "replacement", ids: ["b"])
            let replacement = OnDemandCloudMediaStore(cacheFolder: root, thumbnailCacheFolder: nil, defaults: defaults)
            await configure(replacement)
            _ = await replacement.uploadUnsyncedFilms(in: folder, authorization: try XCTUnwrap(SharingController.filmAuthorization()))
            let wrongDeletes = await shared.deleted
            XCTAssertTrue(wrongDeletes.isEmpty)
            let oldAccess = await accepted("b")
            let originalAccess = await invited("b")
            XCTAssertEqual(oldAccess, .own)
            XCTAssertEqual(originalAccess, .own)
            apply(partner: "partner", ids: ["b"])
            await configure(next)
            _ = await next.uploadUnsyncedFilms(in: folder, authorization: accepted)
        }
        let after = await shared.deleted
        XCTAssertEqual(after, saved, "Same owner, zone and server creation date. Only the invited partner became known.")
        _ = try folder.addVersion(.init(id: "new", style: "ink", madeAt: .now),
                                  files: ["film.mp4": Data([2])],
                                  to: FilmChapterRecord(chapterID: "b", title: "B", style: "ink"))
        _ = await next.uploadUnsyncedFilms(in: folder, authorization: accepted)
        let writes = await shared.saved
        XCTAssertEqual(writes.count, 2)
        XCTAssertNotEqual(writes.first, writes.last)
    }

    func testInvitationRequiresTheSameConfirmedOwnerZoneAndCreationTime() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let store = try SyncStateStore(folder: root)
        let controller = SharingController()
        let previous = SharingController.current
        SharingController.current = controller
        defer { SharingController.current = previous }
        func scope(_ partner: String?, owner: String = "owner", zone: String = SyncStateStore.defaultZoneName,
                   epoch: TimeInterval? = 100) -> OnDemandCloudMediaStore.FilmScope {
            controller.testConfigureAccountSwitchState(
                container: container, accountID: owner, settingsStore: store,
                settings: .init(scope: .selectedTrips(["a"]), partnerAccountID: partner, zoneName: zone, role: .owner,
                                zoneOwnerName: owner, sharingSince: epoch.map(Date.init(timeIntervalSince1970:)))
            )
            return controller.testFilmScope
        }
        let invitation = scope(nil)
        let accepted = scope("partner")
        XCTAssertTrue(accepted.includes(invitation.id))
        XCTAssertFalse(invitation.includes(accepted.id))
        XCTAssertFalse(scope("partner", owner: "other").includes(invitation.id))
        XCTAssertFalse(scope("partner", zone: "other").includes(invitation.id))
        XCTAssertFalse(scope("partner", epoch: 101).includes(invitation.id))
        let unknown = scope(nil, epoch: nil)
        XCTAssertFalse(scope("partner", epoch: nil).includes(unknown.id))
    }
}
