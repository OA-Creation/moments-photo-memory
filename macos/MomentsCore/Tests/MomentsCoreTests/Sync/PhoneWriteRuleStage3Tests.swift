import Foundation
import XCTest
@testable import MomentsCore

/// Stage-3 ``PhoneWriteRule`` and ``PhoneSyncWriter`` tests (PS-1):
/// parent-before-child ordering, private `.own` library writes without leaking
/// to `.shared`/`.circle`, same-pass queued shared parents, local-delete and
/// soft-delete (`deletedAt`) blocks, explicit owner `shareTrips`/`unshareTrips`
/// with restart-persistent `authorizedZoneRemovals`, partner role restrictions,
/// and 29-type `.circle` / `.shared` privacy exhaustiveness. All synthetic data.
final class PhoneWriteRuleStage3Tests: XCTestCase {
    private let ownerAccounts = SyncAccountMap(
        currentAccountID: SyncFixtures.ownerAccount,
        partnerAccountID: SyncFixtures.partnerAccount
    )
    private let partnerAccounts = SyncAccountMap(
        currentAccountID: SyncFixtures.partnerAccount,
        partnerAccountID: SyncFixtures.ownerAccount
    )
    private var tempFolders: [URL] = []

    override func tearDown() {
        for folder in tempFolders { try? FileManager.default.removeItem(at: folder) }
        tempFolders.removeAll()
    }

    private func makeFolder() -> URL {
        let folder = SyncFixtures.temporaryFolder()
        tempFolders.append(folder)
        return folder
    }

    private func preview(_ mediaID: String, byteCount: Int = 2048) -> SyncRecord {
        SyncRecord(type: .previewAsset, id: mediaID, fields: [
            "mediaID": .reference(mediaID),
            "preview": .asset(SyncAssetRef(sha256: "synthetic-sha-\(mediaID)", byteCount: byteCount, pixelWidth: 800, pixelHeight: 600)),
            "updatedAt": .date(SyncFixtures.t0)
        ])
    }

    private func voiceMemory(_ id: String, media: String, author: String = SyncAccountMap.localAlias) -> SyncRecord {
        SyncRecord(type: .voiceMemory, id: id, fields: [
            "mediaID": .reference(media),
            "authorAccountID": .string(author),
            "audio": .asset(SyncAssetRef(sha256: "voice-sha-\(id)", byteCount: 1024, pixelWidth: 0, pixelHeight: 0)),
            "durationSeconds": .double(3.5),
            "createdAt": .date(SyncFixtures.t0),
            "updatedAt": .date(SyncFixtures.t0)
        ])
    }

    private func dailyMoment(_ id: String, author: String = SyncAccountMap.localAlias) -> SyncRecord {
        SyncRecord(type: .dailyMoment, id: id, fields: [
            "authorAccountID": .string(author),
            "caption": .string("synthetic daily"),
            "createdAt": .date(SyncFixtures.t0),
            "updatedAt": .date(SyncFixtures.t0)
        ])
    }

    // MARK: 1. wordsFirst ordering

    func testWordsFirstOrdersParentsBeforeChildrenAcrossAllTypes() {
        let shuffled: [SyncRecordKey] = [
            SyncRecordKey(.memoryRevision, "rev1"),
            SyncRecordKey(.comment, "c1"),
            SyncRecordKey(.placeNote, "pl1"),
            SyncRecordKey(.memory, "mem1"),
            SyncRecordKey(.previewAsset, "m1"),
            SyncRecordKey(.voiceMemory, "vm1"),
            SyncRecordKey(.mediaItem, "m1"),
            SyncRecordKey(.trip, "t1"),
            SyncRecordKey(.place, "p1")
        ]
        let ordered = shuffled.sorted(by: PhoneWriteRule.wordsFirst)
        func index(_ type: SyncRecordType) -> Int { ordered.firstIndex { $0.type == type }! }

        XCTAssertLessThan(index(.place), index(.trip))
        XCTAssertLessThan(index(.trip), index(.mediaItem))
        XCTAssertLessThan(index(.mediaItem), index(.previewAsset))
        XCTAssertLessThan(index(.mediaItem), index(.memory))
        XCTAssertLessThan(index(.mediaItem), index(.voiceMemory))
        XCTAssertLessThan(index(.memory), index(.comment))
        XCTAssertLessThan(index(.placeNote), index(.memoryRevision))
        XCTAssertLessThan(index(.comment), index(.memoryRevision))
    }

    // MARK: 2. Private trip & photo -> .own only, never .shared or .circle

    func testOwnerPhoneCreatesPrivateTripAndMediaGoesToOwnOnlyNeverShared() throws {
        let ownState = try SyncStateStore(folder: makeFolder())
        let sharedState = try SyncStateStore(folder: makeFolder())
        let circleState = try SyncStateStore(folder: makeFolder())
        let local = InMemorySyncLocalStore()

        let ownCoord = SyncCoordinator(accounts: ownerAccounts, state: ownState, database: .privateDatabase, space: .own, local: local)
        let sharedCoord = SyncCoordinator(accounts: ownerAccounts, state: sharedState, database: .privateDatabase, space: .shared, local: local)
        let circleCoord = SyncCoordinator(accounts: ownerAccounts, state: circleState, database: .privateDatabase, space: .circle, local: local)

        let ownScope = OwnZoneScope(accounts: ownerAccounts, othersTrips: [])
        let ownWriter = PhoneSyncWriter(
            coordinator: ownCoord,
            zone: .own(belongs: { ownScope.verdict(for: $0, lookup: local.record(for:)) == .belongs }),
            libraryWritePolicy: .stage3(isOwner: true)
        )
        let sharedWriter = PhoneSyncWriter(
            coordinator: sharedCoord,
            zone: .shared,
            libraryWritePolicy: .stage3(isOwner: true, ownerSharedTripIDs: [])
        )
        let circleWriter = PhoneSyncWriter(
            coordinator: circleCoord,
            zone: .circle(id: "c1", belongs: { _ in true }),
            libraryWritePolicy: .stage3(isOwner: true)
        )

        let placeParent = SyncFixtures.place("p-city", name: "Synthetic City")
        let placeSpot = SyncFixtures.place("p-spot", name: "Synthetic Spot", parent: "p-city")
        let trip = SyncFixtures.trip("t-private", name: "Private Trip")
        let media = SyncFixtures.media("m-private", trip: "t-private", place: "p-spot", day: "2026-05-01")
        let override = PhoneRuleFixtures.placeName(media: "m-private", place: "p-spot")
        let mem = SyncFixtures.memory("mem-private", media: "m-private", text: "private note")
        let standalonePlace = SyncFixtures.place("p-unused", name: "Unused Place")

        let all = [placeParent, placeSpot, trip, media, override, mem, standalonePlace]
        for rec in all { local.write(rec) }
        let keys = Set(all.map(\.key))

        ownWriter.saved(keys, deleted: [])
        sharedWriter.saved(keys, deleted: [])
        circleWriter.saved(keys, deleted: [])

        let ownQueued = Set(ownCoord.pending.keys(for: .save))
        XCTAssertEqual(ownQueued, [placeParent.key, placeSpot.key, trip.key, media.key, override.key, mem.key])
        XCTAssertFalse(ownQueued.contains(standalonePlace.key), "standalone Place edits stay forbidden in .own")
        XCTAssertTrue(sharedCoord.pending.isEmpty, "private trip/media must never leak into .shared")
        XCTAssertTrue(circleCoord.pending.isEmpty, "library records must never leak into .circle")

        // Verify outgoingBatch keeps all 6 records intact (including referenced Places).
        let out = ownCoord.outgoingBatch()
        XCTAssertEqual(out.count, 6)
    }

    // MARK: 3. Adding photo + preview + memory + voice + day/place notes to shared trip in one pass

    func testOwnerPhoneAddsPhotoToSharedTripGoesToBothOwnAndSharedWithQueuedParent() throws {
        let sharedServer = InMemorySyncServer()
        let ownerShared = try SyncStateStore(folder: makeFolder())
        let ownerOwn = try SyncStateStore(folder: makeFolder())
        let local = InMemorySyncLocalStore([SyncFixtures.trip("t1", name: "Shared Trip")])

        let sharedCoord = SyncCoordinator(accounts: ownerAccounts, state: ownerShared, database: .privateDatabase, space: .shared, local: local)
        let ownCoord = SyncCoordinator(accounts: ownerAccounts, state: ownerOwn, database: .privateDatabase, space: .own, local: local)
        let sharedDriver = InMemorySyncDriver(coordinator: sharedCoord, server: sharedServer)

        // Seed t1 into shared zone first.
        var sharedTripIDs: Set<String> = ["t1"]
        let sharedWriter = PhoneSyncWriter(
            coordinator: sharedCoord,
            zone: .shared,
            voiceMemoriesEnabled: true,
            libraryWritePolicy: .stage3(isOwner: { true }, ownerSharedTripIDs: { sharedTripIDs })
        )
        let ownScope = OwnZoneScope(accounts: ownerAccounts, othersTrips: [], voiceMemoriesEnabled: true)
        let ownWriter = PhoneSyncWriter(
            coordinator: ownCoord,
            zone: .own(belongs: { ownScope.verdict(for: $0, lookup: local.record(for:)) == .belongs }),
            voiceMemoriesEnabled: true,
            libraryWritePolicy: .stage3(isOwner: true)
        )
        sharedWriter.shareTrips(["t1"], localRecords: Array(local.records.values))
        sharedDriver.send()
        XCTAssertTrue(sharedCoord.isInZone(SyncRecordKey(.trip, "t1")))

        // Now add new own photo + place + preview + memory + comment + voice + dayNote + placeNote in ONE pass.
        let place = SyncFixtures.place("p1", name: "Harbor Point")
        let media = SyncFixtures.media("m-new", trip: "t1", place: "p1", day: "2026-06-12")
        let prev = preview("m-new")
        let emptyPrev = preview("m-new-empty", byteCount: 0)
        let mem = SyncFixtures.memory("mem-new", media: "m-new", text: "on queued photo")
        let comment = SyncFixtures.comment("c-new", memory: "mem-new", text: "reply")
        let voice = voiceMemory("vm-new", media: "m-new")
        let dayNote = PhoneRuleFixtures.dayNote("dn-new", day: "2026-06-12")
        let placeNote = PhoneRuleFixtures.placeNote("pn-new", placeKey: "harbor point")

        let written = [place, media, prev, emptyPrev, mem, comment, voice, dayNote, placeNote]
        for rec in written { local.write(rec) }
        let keys = Set(written.map(\.key))

        sharedWriter.saved(keys, deleted: [])
        ownWriter.saved(keys, deleted: [])

        let sharedQueued = Set(sharedCoord.pending.keys(for: .save))
        XCTAssertEqual(sharedQueued, [place.key, media.key, prev.key, mem.key, comment.key, voice.key, dayNote.key, placeNote.key])
        XCTAssertFalse(sharedQueued.contains(emptyPrev.key), "empty PreviewAsset must be rejected")

        let ownQueued = Set(ownCoord.pending.keys(for: .save))
        XCTAssertTrue(ownQueued.isSuperset(of: [place.key, media.key, mem.key, comment.key, voice.key]))
        XCTAssertFalse(ownQueued.contains(prev.key), "PreviewAsset never enters .own")

        // outgoingBatch passes re-validation for every record including queued parents.
        let batch = sharedCoord.outgoingBatch()
        XCTAssertEqual(batch.count, 8)
        sharedTripIDs.insert("t1")
    }

    // MARK: 4. Local deletes & soft deletes (deletedAt) never leave phone

    func testPhoneLocalDeleteOfTripOrMediaNeverLeavesDeviceInOwnOrShared() throws {
        let server = InMemorySyncServer()
        let sharedState = try SyncStateStore(folder: makeFolder())
        let ownState = try SyncStateStore(folder: makeFolder())
        let trip = SyncFixtures.trip("t1")
        let media = SyncFixtures.media("m1", trip: "t1")
        let prev = preview("m1")
        let mem = SyncFixtures.memory("mem1", media: "m1", text: "mine")
        let local = InMemorySyncLocalStore([trip, media, prev, mem])

        let sharedCoord = SyncCoordinator(accounts: ownerAccounts, state: sharedState, database: .privateDatabase, space: .shared, local: local)
        let ownCoord = SyncCoordinator(accounts: ownerAccounts, state: ownState, database: .privateDatabase, space: .own, local: local)
        let sharedDriver = InMemorySyncDriver(coordinator: sharedCoord, server: server)

        let sharedWriter = PhoneSyncWriter(
            coordinator: sharedCoord,
            zone: .shared,
            libraryWritePolicy: .stage3(isOwner: true, ownerSharedTripIDs: ["t1"])
        )
        let ownWriter = PhoneSyncWriter(
            coordinator: ownCoord,
            zone: .own(belongs: { _ in true }),
            libraryWritePolicy: .stage3(isOwner: true)
        )

        // Push initial records into both zones so state.base holds them.
        sharedWriter.shareTrips(["t1"], localRecords: Array(local.records.values))
        sharedDriver.send()
        XCTAssertTrue(sharedCoord.isInZone(media.key))
        XCTAssertTrue(sharedCoord.isInZone(trip.key))

        ownWriter.saved([trip.key, media.key, mem.key], deleted: [])
        let ownServer = InMemorySyncServer()
        InMemorySyncDriver(coordinator: ownCoord, server: ownServer).send()
        XCTAssertTrue(ownCoord.isInZone(media.key))
        XCTAssertTrue(ownCoord.isInZone(trip.key))

        // 1) Local cascade delete of trip/media/preview/memory -> 0 deletes in BOTH .shared and .own!
        let cascade: Set<SyncRecordKey> = [trip.key, media.key, prev.key, mem.key]
        XCTAssertEqual(sharedWriter.rule.deletionsToSend(cascade, in: sharedCoord), [])
        XCTAssertEqual(ownWriter.rule.deletionsToSend(cascade, in: ownCoord), [])
        sharedWriter.saved([], deleted: cascade)
        ownWriter.saved([], deleted: cascade)
        XCTAssertTrue(sharedCoord.pending.isEmpty)
        XCTAssertTrue(ownCoord.pending.isEmpty)

        // 2) Direct coordinator.localRecordDeleted on Trip/MediaItem is ALSO blocked by pushOnlyDelete!
        sharedCoord.localRecordDeleted(trip.key)
        sharedCoord.localRecordDeleted(media.key)
        ownCoord.localRecordDeleted(trip.key)
        ownCoord.localRecordDeleted(media.key)
        XCTAssertTrue(sharedCoord.pending.isEmpty, "pushOnlyDelete must block direct localRecordDeleted on Trip/MediaItem")
        XCTAssertTrue(ownCoord.pending.isEmpty)

        // 3) Soft-delete (deletedAt != nil) on MediaItem is blocked by maySend in BOTH .shared and .own!
        var softDeleted = media
        softDeleted["deletedAt"] = .date(SyncFixtures.at(50))
        XCTAssertFalse(sharedWriter.rule.maySend(softDeleted, in: sharedCoord))
        XCTAssertFalse(ownWriter.rule.maySend(softDeleted, in: ownCoord))

        // 4) reconcile & updateSharedKeys remain strictly no-op in isPhoneMode!
        sharedCoord.updateSharedKeys([])
        sharedCoord.reconcile(localRecords: [])
        ownCoord.updateSharedKeys([])
        ownCoord.reconcile(localRecords: [])
        XCTAssertTrue(sharedCoord.pending.isEmpty)
        XCTAssertTrue(ownCoord.pending.isEmpty)
    }

    // MARK: 5. Explicit shareTrips & unshareTrips (zone-only, shared refs, partner photo, restart persistence)

    func testOwnerExplicitShareTripPushesFullSubgraphAndUnshareRemovesZoneOnlyKeepingSharedReferences() throws {
        let server = InMemorySyncServer()
        let stateFolder = makeFolder()
        let state = try SyncStateStore(folder: stateFolder)

        let pShared = SyncFixtures.place("p-shared", name: "Shared Park")
        let pOnly1 = SyncFixtures.place("p-only1", name: "T1 Only Spot")
        let partnerPlace = SyncFixtures.place("p-partner", name: "Partner Spot")
        let mPartnerPlace = SyncFixtures.media("m-partner-place", trip: "t1", place: partnerPlace.id)
        let tagShared = SyncFixtures.tag("tag-shared", name: "Travel")
        let tagOnly1 = SyncFixtures.tag("tag-only1", name: "Solo1")
        let groupShared = SyncFixtures.group("g-shared", name: "Best")
        let t1 = SyncFixtures.trip("t1", name: "Trip One")
        let t2 = SyncFixtures.trip("t2", name: "Trip Two")
        let m1 = SyncFixtures.media("m1", trip: "t1", place: "p-only1", day: "2026-01-01")
        let m1SharedPlace = SyncFixtures.media("m1s", trip: "t1", place: "p-shared", day: "2026-01-02")
        let m2 = SyncFixtures.media("m2", trip: "t2", place: "p-shared", day: "2026-02-01")
        let prev1 = preview("m1")
        let prev2 = preview("m2")
        let mt1Shared = SyncFixtures.mediaTag(media: "m1", tag: "tag-shared")
        let mt1Only = SyncFixtures.mediaTag(media: "m1", tag: "tag-only1")
        let mt2Shared = SyncFixtures.mediaTag(media: "m2", tag: "tag-shared")
        let gi1 = SyncFixtures.groupItem(group: "g-shared", media: "m1")
        let gi2 = SyncFixtures.groupItem(group: "g-shared", media: "m2")
        let ownMem1 = SyncFixtures.memory("mem1", media: "m1", text: "his words on t1")
        let partnerMem1 = SyncFixtures.memory("her-mem1", media: "m1", text: "her words on t1", author: SyncFixtures.partnerAccount)
        var partnerPhoto1 = SyncFixtures.media("her-m1", trip: "t1", place: partnerPlace.id, day: "2026-01-03")
        partnerPhoto1["ownerAccountID"] = .string(SyncFixtures.partnerAccount)
        let partnerPrev1 = preview("her-m1")
        let coupleDaily = dailyMoment("daily-1")
        let milestone = SyncRecord(type: .milestoneDate, id: "ms-1", fields: ["title": .string("Anniversary"), "updatedAt": .date(SyncFixtures.t0)])

        let local = InMemorySyncLocalStore([
            pShared, pOnly1, partnerPlace, mPartnerPlace, tagShared, tagOnly1, groupShared, t1, t2,
            m1, m1SharedPlace, m2, prev1, prev2, mt1Shared, mt1Only, mt2Shared, gi1, gi2, ownMem1, coupleDaily, milestone
        ])
        var sharedTrips: Set<String> = ["t1", "t2"]
        let coord = SyncCoordinator(accounts: ownerAccounts, state: state, database: .privateDatabase, space: .shared, local: local)
        let writer = PhoneSyncWriter(
            coordinator: coord,
            zone: .shared,
            sharedDailyBelongs: { $0.id == "daily-1" },
            coupleRitualsEnabled: true,
            libraryWritePolicy: .stage3(isOwner: { true }, ownerSharedTripIDs: { sharedTrips })
        )
        let driver = InMemorySyncDriver(coordinator: coord, server: server)

        // Share t1 and t2 explicitly, plus couple daily & milestone.
        let queued = writer.shareTrips(["t1", "t2"], localRecords: Array(local.records.values))
        XCTAssertTrue(queued.contains(t1.key))
        XCTAssertTrue(queued.contains(m1.key))
        XCTAssertTrue(queued.contains(prev1.key))
        XCTAssertTrue(queued.contains(tagOnly1.key))
        XCTAssertTrue(queued.contains(mt1Only.key))
        XCTAssertTrue(queued.contains(ownMem1.key))
        XCTAssertFalse(queued.contains(milestone.key), "shareTrips stays scoped to trip subgraph")
        writer.saved([coupleDaily.key, milestone.key], deleted: [])
        driver.send()

        // Partner adds a photo, preview, and memory on t1 via server.
        let partnerState = try SyncStateStore(folder: makeFolder())
        let partnerLocal = InMemorySyncLocalStore()
        let partnerCoord = SyncCoordinator(accounts: partnerAccounts, state: partnerState, database: .sharedDatabase, space: .shared, local: partnerLocal)
        let partnerDriver = InMemorySyncDriver(coordinator: partnerCoord, server: server)
        partnerDriver.fetch()
        var herPhotoLocal = partnerPhoto1
        herPhotoLocal["ownerAccountID"] = .string(SyncAccountMap.localAlias)
        var herMemLocal = partnerMem1
        herMemLocal["authorAccountID"] = .string(SyncAccountMap.localAlias)
        partnerLocal.write(herPhotoLocal)
        partnerLocal.write(partnerPrev1)
        partnerLocal.write(herMemLocal)
        let partnerWriter = PhoneSyncWriter(coordinator: partnerCoord, zone: .shared, libraryWritePolicy: .stage3(isOwner: false))
        partnerWriter.saved([herPhotoLocal.key, partnerPrev1.key, herMemLocal.key], deleted: [])
        partnerDriver.send()
        driver.fetch()
        XCTAssertTrue(coord.isInZone(partnerPhoto1.key))
        XCTAssertTrue(coord.isInZone(partnerMem1.key))

        // Owner unshares t1 ONLY (t2 remains shared), flushes, and restarts BEFORE sending deletes!
        sharedTrips = ["t2"]
        let dropped = writer.unshareTrips(["t1"], remainingSharedTripIDs: ["t2"], sharedDailyMomentIDs: ["daily-1"])
        XCTAssertTrue(dropped.contains(t1.key))
        XCTAssertTrue(dropped.contains(m1.key))
        XCTAssertTrue(dropped.contains(prev1.key))
        XCTAssertTrue(dropped.contains(pOnly1.key))
        XCTAssertFalse(dropped.contains(partnerPlace.key))
        XCTAssertTrue(dropped.contains(tagOnly1.key))
        XCTAssertTrue(dropped.contains(mt1Only.key))
        XCTAssertTrue(dropped.contains(ownMem1.key))

        // Shared references, partner items, daily posts, and standalone couple rituals MUST stay!
        XCTAssertFalse(dropped.contains(t2.key))
        XCTAssertFalse(dropped.contains(m2.key))
        XCTAssertFalse(dropped.contains(pShared.key), "Place shared with t2 must stay")
        XCTAssertFalse(dropped.contains(tagShared.key), "Tag shared with t2 must stay")
        XCTAssertFalse(dropped.contains(groupShared.key), "UserGroup shared with t2 must stay")
        XCTAssertFalse(dropped.contains(partnerPhoto1.key), "partner photo must not be deleted by owner")
        XCTAssertFalse(dropped.contains(partnerPrev1.key), "partner preview must not be deleted by owner")
        XCTAssertFalse(dropped.contains(partnerMem1.key), "partner memory must not be deleted by owner")
        XCTAssertFalse(dropped.contains(coupleDaily.key), "couple daily moment must stay")
        XCTAssertFalse(dropped.contains(milestone.key), "standalone milestone must stay")

        // Local store is 100% untouched (zero local deletions!).
        XCTAssertNotNil(local.record(for: t1.key))
        XCTAssertNotNil(local.record(for: m1.key))
        XCTAssertNotNil(local.record(for: ownMem1.key))

        // Flush and simulate app restart: authorizedZoneRemovals must survive and drain cleanly.
        try coord.flush(force: true)
        let restartedState = try SyncStateStore(folder: stateFolder)
        let restartedCoord = SyncCoordinator(accounts: ownerAccounts, state: restartedState, database: .privateDatabase, space: .shared, local: local)
        _ = PhoneSyncWriter(
            coordinator: restartedCoord,
            zone: .shared,
            coupleRitualsEnabled: true,
            libraryWritePolicy: .stage3(isOwner: true, ownerSharedTripIDs: ["t2"])
        )
        XCTAssertEqual(restartedCoord.authorizedZoneRemovals, dropped)

        let restartedDriver = InMemorySyncDriver(coordinator: restartedCoord, server: server)
        restartedDriver.send()
        XCTAssertTrue(restartedCoord.pending.isEmpty)
        XCTAssertTrue(restartedCoord.authorizedZoneRemovals.isEmpty, "authorizedZoneRemovals clears after server ack")
        XCTAssertFalse(restartedCoord.isInZone(t1.key))
        XCTAssertFalse(restartedCoord.isInZone(m1.key))
        XCTAssertTrue(restartedCoord.isInZone(t2.key))
        XCTAssertTrue(restartedCoord.isInZone(pShared.key))
        XCTAssertTrue(restartedCoord.isInZone(tagShared.key))
        XCTAssertTrue(restartedCoord.isInZone(partnerPhoto1.key))
        XCTAssertTrue(restartedCoord.isInZone(partnerPlace.key))
        XCTAssertTrue(restartedCoord.isInZone(coupleDaily.key))
        XCTAssertTrue(restartedCoord.isInZone(milestone.key))
    }

    // MARK: 6. Partner cannot share, unshare, rename shared trip (Q3 A), or edit owner's photo

    func testParticipantPhoneCannotShareUnshareOrEditPartnerPhoto() throws {
        let server = InMemorySyncServer()
        let ownerLocal = InMemorySyncLocalStore([
            SyncFixtures.trip("t1", name: "Owner Trip"),
            SyncFixtures.media("m-owner", trip: "t1")
        ])
        let ownerCoord = SyncCoordinator(accounts: ownerAccounts, state: try SyncStateStore(folder: makeFolder()), database: .privateDatabase, space: .shared, local: ownerLocal)
        let ownerWriter = PhoneSyncWriter(coordinator: ownerCoord, zone: .shared, libraryWritePolicy: .stage3(isOwner: true, ownerSharedTripIDs: ["t1"]))
        ownerWriter.shareTrips(["t1"], localRecords: Array(ownerLocal.records.values))
        InMemorySyncDriver(coordinator: ownerCoord, server: server).send()

        let partnerLocal = InMemorySyncLocalStore()
        let partnerCoord = SyncCoordinator(accounts: partnerAccounts, state: try SyncStateStore(folder: makeFolder()), database: .sharedDatabase, space: .shared, local: partnerLocal)
        let partnerDriver = InMemorySyncDriver(coordinator: partnerCoord, server: server)
        partnerDriver.fetch()
        let partnerWriter = PhoneSyncWriter(
            coordinator: partnerCoord,
            zone: .shared,
            libraryWritePolicy: .stage3(isOwner: false, ownerSharedTripIDs: ["t1", "t-partner"])
        )

        // Fail-closed: ownerSharedTripIDs returns empty when !isOwner.
        XCTAssertTrue(partnerWriter.rule.libraryWritePolicy.ownerSharedTripIDs.isEmpty)

        // Partner cannot call shareTrips or unshareTrips.
        let partnerTrip = SyncFixtures.trip("t-partner", name: "Partner Trip")
        partnerLocal.write(partnerTrip)
        XCTAssertTrue(partnerWriter.shareTrips(["t-partner"], localRecords: Array(partnerLocal.records.values)).isEmpty)
        XCTAssertTrue(partnerWriter.unshareTrips(["t1"], remainingSharedTripIDs: []).isEmpty)
        XCTAssertTrue(partnerCoord.removeFromSharedZoneOnly([SyncRecordKey(.trip, "t1")]).isEmpty)

        // Partner cannot rename existing shared trip (Q3 A), cannot create new trip in .shared, cannot edit owner photo.
        var renamed = SyncFixtures.trip("t1", name: "Hijacked")
        renamed["updatedAt"] = .date(SyncFixtures.at(20))
        var tamperedPhoto = partnerLocal.record(for: SyncRecordKey(.mediaItem, "m-owner"))!
        tamperedPhoto["localDayKey"] = .string("1999-01-01")
        partnerLocal.write(renamed)
        partnerLocal.write(tamperedPhoto)
        partnerWriter.saved([partnerTrip.key, renamed.key, tamperedPhoto.key], deleted: [])
        XCTAssertTrue(partnerCoord.pending.isEmpty)

        // Partner CAN add her OWN photo + preview + memory into the existing shared trip t1 (Q3 A).
        let herOwnPhoto = SyncFixtures.media("m-hers", trip: "t1", day: "2026-07-01")
        let herPreview = preview("m-hers")
        let herMem = SyncFixtures.memory("mem-hers", media: "m-hers", text: "added by partner")
        partnerLocal.write(herOwnPhoto)
        partnerLocal.write(herPreview)
        partnerLocal.write(herMem)
        partnerWriter.saved([herOwnPhoto.key, herPreview.key, herMem.key], deleted: [])
        XCTAssertEqual(Set(partnerCoord.pending.keys(for: .save)), [herOwnPhoto.key, herPreview.key, herMem.key])
    }

    // MARK: 7. Exhaustive 29-type .circle sealing & .shared privacy redlines

    func testCircleZoneRemains100PercentSealedAndPrivateTypesNeverEnterSharedAcrossAllRecordTypes() {
        let circleRule = PhoneWriteRule(
            accounts: ownerAccounts,
            zone: .circle(id: "c1", belongs: { _ in true }),
            coupleRitualsEnabled: true,
            voiceMemoriesEnabled: true,
            libraryWritePolicy: .stage3(isOwner: true, ownerSharedTripIDs: ["t1"])
        )
        let sharedRule = PhoneWriteRule(
            accounts: ownerAccounts,
            zone: .shared,
            sharedDailyBelongs: { _ in true },
            coupleRitualsEnabled: true,
            voiceMemoriesEnabled: true,
            libraryWritePolicy: .stage3(isOwner: true, ownerSharedTripIDs: ["t1"])
        )
        let zone = FakeZoneCopy([
            SyncFixtures.trip("t1"),
            SyncFixtures.media("m1", trip: "t1"),
            SyncFixtures.memory("mem1", media: "m1", text: "hi"),
            dailyMoment("dm1")
        ])

        let allowedCircleTypes: Set<SyncRecordType> = [.circleMeta, .dailyMoment, .dailyReply, .dailyReaction]
        let ownOnlyPrivateTypes: Set<SyncRecordType> = [.person, .peopleGroup, .knownPlaceBook, .faceObservation]

        XCTAssertEqual(SyncRecordType.allCases.count, 29)
        for type in SyncRecordType.allCases {
            let record = syntheticRecord(of: type)
            let circleAllowed = circleRule.maySend(record, in: zone)
            XCTAssertEqual(
                circleAllowed,
                allowedCircleTypes.contains(type),
                ".circle must allow only daily types; mismatch on \(type.rawValue)"
            )
            if ownOnlyPrivateTypes.contains(type) || type == .circleMeta {
                XCTAssertFalse(sharedRule.maySend(record, in: zone), "\(type.rawValue) must never enter .shared")
            }
        }
    }

    // MARK: 8. Legal vs illegal queued MediaItem parents, offline unshare/reshare, and Stage-3 catchUp

    func testQueuedSharedParentRejectsIllegalOrPartnerMediaAndAcceptsLegalOwnMedia() throws {
        let local = InMemorySyncLocalStore()
        let coord = SyncCoordinator(accounts: ownerAccounts, state: try SyncStateStore(folder: makeFolder()), database: .privateDatabase, space: .shared, local: local)
        let writer = PhoneSyncWriter(
            coordinator: coord,
            zone: .shared,
            libraryWritePolicy: .stage3(isOwner: true, ownerSharedTripIDs: ["t-shared"])
        )
        let sharedTrip = SyncFixtures.trip("t-shared")
        let legalOwnMedia = SyncFixtures.media("m-legal", trip: "t-shared")
        let privateMedia = SyncFixtures.media("m-private", trip: "t-private")
        var partnerMedia = SyncFixtures.media("m-partner", trip: "t-shared")
        partnerMedia["ownerAccountID"] = .string(SyncFixtures.partnerAccount)
        var deletedMedia = SyncFixtures.media("m-deleted", trip: "t-shared")
        deletedMedia["deletedAt"] = .date(SyncFixtures.at(10))

        for r in [sharedTrip, legalOwnMedia, privateMedia, partnerMedia, deletedMedia] { local.write(r) }
        writer.saved([sharedTrip.key, legalOwnMedia.key, privateMedia.key, partnerMedia.key, deletedMedia.key], deleted: [])

        // Legal own queued photo lets a memory rest on it; partner / private / soft-deleted never do.
        XCTAssertTrue(writer.rule.maySend(SyncFixtures.memory("mem-ok", media: "m-legal", text: "ok"), in: coord))
        XCTAssertFalse(writer.rule.maySend(SyncFixtures.memory("mem-priv", media: "m-private", text: "no"), in: coord))
        XCTAssertFalse(writer.rule.maySend(SyncFixtures.memory("mem-part", media: "m-partner", text: "no"), in: coord))
        XCTAssertFalse(writer.rule.maySend(SyncFixtures.memory("mem-del", media: "m-deleted", text: "no"), in: coord))
    }

    private func reviewFolder() -> URL {
        let folder = makeFolder()
        precondition(folder.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL)
        return folder
    }

    private func removalWriter(_ folder: URL, local: InMemorySyncLocalStore, ids: @escaping () -> Set<String>) throws -> PhoneSyncWriter {
        let coord = SyncCoordinator(accounts: ownerAccounts, state: try SyncStateStore(folder: folder),
                                    database: .privateDatabase, space: .shared, local: local)
        let writer = PhoneSyncWriter(coordinator: coord, zone: .shared,
            libraryWritePolicy: .stage3(isOwner: { true }, ownerSharedTripIDs: { Set(["A", "B"]).subtracting(ids()) }))
        writer.ownerRemovalScope = { .init(ids: ids()) }
        return writer
    }

    private var removalRecords: [SyncRecord] {
        [SyncFixtures.trip("A"), SyncFixtures.trip("B"), SyncFixtures.place("p", name: "Synthetic"),
         SyncFixtures.media("m", trip: "A", place: "p")]
    }

    func testCleanupIntentSurvivesEchoBeforeAcknowledgementAndRestart() throws {
        for restart in [false, true] {
            let root = reviewFolder()
            let server = InMemorySyncServer()
            let local = InMemorySyncLocalStore(removalRecords)
            var ids = Set<String>()
            var owner = try removalWriter(root, local: local) { ids }
            var coord = owner.coordinator
            owner.shareTrips(["A", "B"], localRecords: removalRecords)
            let driver = InMemorySyncDriver(coordinator: coord, server: server)
            driver.send()
            try coord.flush(force: true)
            var edit = SyncFixtures.place("p", name: "Edited")
            edit["updatedAt"] = .date(SyncFixtures.at(20))
            local.write(edit)
            owner.saved([edit.key, SyncRecordKey(.mediaItem, "m")], deleted: [])
            guard case let .save(row, name, fields, change)? = coord.outgoingBatch(limit: 1).first else { return XCTFail() }
            ids = ["A"]
            try coord.flush()
            XCTAssertTrue(coord.authorizedZoneRemovals.contains(edit.key), "authorization before echo")
            guard case let .saved(saved, newFields)? = server.save(row, recordName: name, systemFields: fields) else { return XCTFail() }
            coord.fetched(saved, recordName: name, systemFields: newFields)
            XCTAssertTrue(coord.authorizedZoneRemovals.contains(edit.key), "fetch must preserve cleanup intent")
            if restart {
                try coord.flush(force: true)
                owner = try removalWriter(root, local: local) { ids }
                coord = owner.coordinator
            }
            if !restart { coord.didSave(change, serverRecord: saved, recordName: name, systemFields: newFields) }
            let activeDriver = InMemorySyncDriver(coordinator: coord, server: server)
            activeDriver.fetch()
            owner.refreshRemovals()
            try coord.flush(force: true)
            activeDriver.send()
            XCTAssertTrue(server.records(of: .place).isEmpty, "restart=\(restart)")
        }
    }

    func testCleanupIntentSurvivesAcceptedFirstUploadAndRedispatchedRetry() throws {
        for deliverConflict in [false, true] {
            let root = reviewFolder()
            let server = InMemorySyncServer()
            let local = InMemorySyncLocalStore(removalRecords)
            var ids = Set<String>()
            let owner = try removalWriter(root, local: local) { ids }
            let coord = owner.coordinator
            owner.shareTrips(["B"], localRecords: removalRecords)
            InMemorySyncDriver(coordinator: coord, server: server).send()
            owner.shareTrips(["A"], localRecords: removalRecords)
            let p = SyncRecordKey(.place, "p")
            guard case let .save(first, firstName, firstFields, _)? = coord.outgoingBatch(limit: 1).first else { return XCTFail() }
            var edited = SyncFixtures.place("p", name: "Retry")
            edited["updatedAt"] = .date(SyncFixtures.at(30))
            local.write(edited)
            owner.saved([p], deleted: [])
            guard case let .save(retry, retryName, retryFields, retryChange)? = coord.outgoingBatch(limit: 1).first else { return XCTFail() }
            guard case .saved? = server.save(first, recordName: firstName, systemFields: firstFields) else { return XCTFail() }
            ids = ["A"]
            try coord.flush()
            if deliverConflict {
                guard case let .conflict(actual, actualFields)? = server.save(retry, recordName: retryName, systemFields: retryFields) else { return XCTFail() }
                _ = coord.saveConflicted(retryChange, serverRecord: actual, recordName: retryName, systemFields: actualFields)
            }
            driverCleanupFetch(coord: coord, server: server, local: local, owner: owner, root: root, ids: ids)
            XCTAssertTrue(server.records(of: .place).isEmpty, "conflict=\(deliverConflict)")
        }
    }

    func testPartnerPlaceCollisionCannotBecomeFirstUploadCleanupAuthority() throws {
        for order in ["conflict", "fetch-before-unshare", "fetch-while-selected"] {
            let root = reviewFolder()
            let server = InMemorySyncServer()
            let local = InMemorySyncLocalStore(removalRecords)
            var ids = Set<String>()
            let owner = try removalWriter(root, local: local) { ids }
            let coord = owner.coordinator
            owner.shareTrips(["B"], localRecords: removalRecords)
            let ownerDriver = InMemorySyncDriver(coordinator: coord, server: server)
            ownerDriver.send()
            try coord.flush(force: true)
            let firstToken = server.latestToken
            owner.shareTrips(["A"], localRecords: removalRecords)
            guard case let .save(first, firstName, firstFields, firstChange)? = coord.outgoingBatch(limit: 1).first else { return XCTFail() }
            XCTAssertEqual(firstChange.key, SyncRecordKey(.place, "p"))

            let partnerLocal = InMemorySyncLocalStore()
            let partnerCoord = SyncCoordinator(accounts: partnerAccounts, state: try SyncStateStore(folder: reviewFolder()),
                                               database: .sharedDatabase, space: .shared, local: partnerLocal)
            let partnerWriter = PhoneSyncWriter(coordinator: partnerCoord, zone: .shared,
                                                libraryWritePolicy: .stage3(isOwner: false, ownerSharedTripIDs: []))
            let partnerDriver = InMemorySyncDriver(coordinator: partnerCoord, server: server)
            partnerDriver.fetch()
            var partnerPlace = SyncFixtures.place("p", name: "Partner")
            partnerPlace["updatedAt"] = .date(SyncFixtures.at(50))
            let partnerPhoto = SyncFixtures.media("partner-photo", trip: "B", place: "p")
            partnerLocal.write(partnerPlace)
            partnerLocal.write(partnerPhoto)
            partnerWriter.saved([partnerPlace.key, partnerPhoto.key], deleted: [])
            guard case let .save(remote, remoteName, remoteFields, remoteChange)? = partnerCoord.outgoingBatch(limit: 1).first else { return XCTFail() }
            XCTAssertEqual(remote.key, partnerPlace.key)
            guard case let .saved(remoteSaved, remoteSystem)? = server.save(remote, recordName: remoteName, systemFields: remoteFields) else { return XCTFail() }
            partnerCoord.didSave(remoteChange, serverRecord: remoteSaved, recordName: remoteName, systemFields: remoteSystem)

            if order == "conflict" {
                ids = ["A"]
                guard case let .conflict(actual, actualFields)? = server.save(first, recordName: firstName, systemFields: firstFields) else { return XCTFail() }
                _ = coord.saveConflicted(firstChange, serverRecord: actual, recordName: firstName, systemFields: actualFields)
                try coord.flush(force: true)
            } else {
                if order == "fetch-before-unshare" { ids = ["A"] }
                let ownerFetch = InMemorySyncDriver(coordinator: coord, server: server, token: firstToken)
                ownerFetch.fetch()
                try coord.flush(force: true)
                ids = ["A"]
                try coord.flush(force: true)
            }
            let ownerSend = InMemorySyncDriver(coordinator: coord, server: server)
            ownerSend.send()
            XCTAssertEqual(server.records(of: .place).count, 1, order)
            XCTAssertEqual(server.records(of: .place).first?.string("name"), "Partner", order)
            partnerDriver.send()
            XCTAssertEqual(server.records(of: .mediaItem).first(where: { $0.id == "partner-photo" })?.string("placeID"), "p", order)
            XCTAssertEqual(server.records(of: .place).count, 1, order)
        }
    }

    func testLateConflictWithNewerQueueCannotRebrandPartnerVersion() throws {
      for scenario in ["refused-replay", "in-flight-retry", "restart-before-retry"] {
        let root = reviewFolder()
        let server = InMemorySyncServer()
        let local = InMemorySyncLocalStore(removalRecords)
        var ids = Set<String>()
        var owner = try removalWriter(root, local: local) { ids }
        var coord = owner.coordinator
        owner.shareTrips(["B"], localRecords: removalRecords)
        let ownerDriver = InMemorySyncDriver(coordinator: coord, server: server)
        ownerDriver.send()
        try coord.flush(force: true)

        owner.shareTrips(["A"], localRecords: removalRecords)
        guard case let .save(first, firstName, firstFields, firstChange)? = coord.outgoingBatch(limit: 1).first else { return XCTFail() }
        XCTAssertEqual(firstChange.key, SyncRecordKey(.place, "p"))

        let partnerLocal = InMemorySyncLocalStore()
        let partnerCoord = SyncCoordinator(accounts: partnerAccounts, state: try SyncStateStore(folder: reviewFolder()),
                                           database: .sharedDatabase, space: .shared, local: partnerLocal)
        let partnerWriter = PhoneSyncWriter(coordinator: partnerCoord, zone: .shared,
                                            libraryWritePolicy: .stage3(isOwner: false, ownerSharedTripIDs: []))
        let partnerDriver = InMemorySyncDriver(coordinator: partnerCoord, server: server)
        partnerDriver.fetch()
        var partnerPlace = SyncFixtures.place("p", name: "Partner")
        partnerPlace["updatedAt"] = .date(SyncFixtures.at(50))
        let partnerPhoto = SyncFixtures.media("partner-photo", trip: "B", place: "p")
        partnerLocal.write(partnerPlace)
        partnerLocal.write(partnerPhoto)
        partnerWriter.saved([partnerPlace.key, partnerPhoto.key], deleted: [])
        guard case let .save(remote, remoteName, remoteFields, remoteChange)? = partnerCoord.outgoingBatch(limit: 1).first else { return XCTFail() }
        guard case let .saved(remoteSaved, remoteSystem)? = server.save(remote, recordName: remoteName, systemFields: remoteFields) else { return XCTFail() }
        partnerCoord.didSave(remoteChange, serverRecord: remoteSaved, recordName: remoteName, systemFields: remoteSystem)

        var newerOwnerEdit = SyncFixtures.place("p", name: "Owner changed")
        newerOwnerEdit["updatedAt"] = .date(SyncFixtures.at(30))
        local.write(newerOwnerEdit)
        owner.saved([newerOwnerEdit.key, SyncRecordKey(.mediaItem, "m")], deleted: [])
        try coord.flush(force: true)
        guard case let .conflict(actual, actualFields)? = server.save(first, recordName: firstName, systemFields: firstFields) else { return XCTFail() }
        _ = coord.saveConflicted(firstChange, serverRecord: actual, recordName: firstName, systemFields: actualFields)
        XCTAssertEqual(local.record(for: partnerPlace.key)?.string("name"), "Partner")

        if scenario == "restart-before-retry" {
            try coord.flush(force: true)
            owner = try removalWriter(root, local: local) { ids }
            coord = owner.coordinator
        }
        guard case let .save(retry, _, _, retryChange)? = coord.outgoingBatch(limit: 1).first else { return XCTFail() }
        XCTAssertEqual(SyncCoordinator.comparableDigest(SyncSchema.sanitized(retry)),
                       SyncCoordinator.comparableDigest(SyncSchema.sanitized(partnerPlace)))
        if scenario != "in-flight-retry" { coord.sendRefused(retryChange) }
        try coord.flush(force: true)

        owner = try removalWriter(root, local: local) { ids }
        coord = owner.coordinator
        let fromStart = InMemorySyncDriver(coordinator: coord, server: server)
        fromStart.fetch()
        XCTAssertEqual(coord.state.base(for: partnerPlace.key)?.string("name"), "Partner")
        ids = ["A"]
        try coord.flush(force: true)
        InMemorySyncDriver(coordinator: coord, server: server).send()
        partnerDriver.send()
        XCTAssertEqual(server.records(of: .place).first?.string("name"), "Partner")
        XCTAssertEqual(server.records(of: .mediaItem).first(where: { $0.id == partnerPhoto.id })?.string("placeID"), "p")
      }
    }

    private func driverCleanupFetch(coord: SyncCoordinator, server: InMemorySyncServer, local: InMemorySyncLocalStore,
                                    owner: PhoneSyncWriter, root: URL, ids: Set<String>) {
        let driver = InMemorySyncDriver(coordinator: coord, server: server)
        driver.fetch()
        owner.catchUp(localRecords: Array(local.records.values))
        try? coord.flush(force: true)
        driver.send()
        _ = root
        _ = ids
    }

    func testPartnerDuplicateProtectsPreviewAndPlaceAcrossFetchOrdersAndRestart() throws {
        for order in ["parent", "child", "restart"] {
            let root = reviewFolder()
            let server = InMemorySyncServer()
            let local = InMemorySyncLocalStore(removalRecords)
            var ids = Set<String>()
            var owner = try removalWriter(root, local: local) { ids }
            owner.shareTrips(["A", "B"], localRecords: removalRecords)
            let initial = InMemorySyncDriver(coordinator: owner.coordinator, server: server)
            initial.send()
            ids = ["A"]
            try owner.coordinator.flush()
            initial.send()
            try owner.coordinator.flush(force: true)
            XCTAssertTrue(owner.coordinator.removalLinks.byTrip.isEmpty)
            let token = server.latestToken

            let other = InMemorySyncLocalStore()
            let partner = SyncCoordinator(accounts: partnerAccounts, state: try SyncStateStore(folder: reviewFolder()),
                                          database: .sharedDatabase, space: .shared, local: other)
            let writer = PhoneSyncWriter(coordinator: partner, zone: .shared,
                                         libraryWritePolicy: .stage3(isOwner: false, ownerSharedTripIDs: []))
            let remote = InMemorySyncDriver(coordinator: partner, server: server)
            remote.fetch()
            var asset = preview("m")
            asset.id = "preview:m"
            let rows = [SyncFixtures.place("p", name: "Partner"), SyncFixtures.media("m", trip: "B", place: "p"),
                        asset, SyncFixtures.memory("theirs", media: "m", text: "Partner")]
            for row in rows { other.write(row) }
            writer.saved(Set(rows.map(\.key)), deleted: [])
            remote.send()
            XCTAssertEqual(server.recordCount, 5)
            let changes = try XCTUnwrap(server.changes(since: token)).changes
            owner.coordinator.zoneIsComplete = false
            let parents = changes.filter {
                if case let .saved(row, _, _) = $0 { return row.type == .mediaItem }
                return false
            }
            XCTAssertEqual(parents.count, 1)
            let children = changes.filter { !parents.contains($0) }
            let delivery = order == "child" ? children + parents : parents + children
            for case let .saved(record, name, fields) in delivery {
                owner.coordinator.fetched(record, recordName: name, systemFields: fields)
                if order == "restart", record.type == .mediaItem {
                    try owner.coordinator.flush(force: true)
                    owner = try removalWriter(root, local: local) { ids }
                    owner.coordinator.zoneIsComplete = false
                    owner.refreshRemovals()
                }
            }
            owner.coordinator.zoneIsComplete = true
            owner.catchUp(localRecords: local.records.values.filter { $0.type != .previewAsset })
            try owner.coordinator.flush()
            XCTAssertTrue(owner.coordinator.authorizedZoneRemovals.isEmpty, order)
            InMemorySyncDriver(coordinator: owner.coordinator, server: server).send()
            XCTAssertEqual(server.records(of: .previewAsset).map(\.id), [asset.id], order)
            XCTAssertEqual(server.records(of: .memory).map(\.id), ["theirs"])
            XCTAssertEqual(server.records(of: .place).map(\.id), ["p"])
            XCTAssertEqual(local.record(for: rows[1].key)?.string("tripID"), "A")
            XCTAssertNil(owner.coordinator.state.base(for: rows[1].key))
        }
    }

    private func dependencyRecords(trip: String, photo: String, name: String) -> [SyncRecord] {
        [SyncFixtures.trip(trip), SyncFixtures.media(photo, trip: trip, place: "p"),
         SyncFixtures.place("p", name: name), SyncFixtures.tag("t", name: name), SyncFixtures.group("g", name: name),
         SyncFixtures.mediaTag(media: photo, tag: "t"), SyncFixtures.groupItem(group: "g", media: photo)]
    }

    func testRestoredDependenciesRequireDispatchAndMatchingVersion() throws {
        let types: Set<SyncRecordType> = [.place, .tag, .userGroup]
        for scenario in ["unsent", "legacy", "different", "same", "complete"] {
            let dispatched = scenario != "unsent" && scenario != "legacy"
            let server = InMemorySyncServer()
            let root = reviewFolder()
            let records = dependencyRecords(trip: "A", photo: "m", name: "Original")
            let local = InMemorySyncLocalStore(records + [SyncFixtures.trip("B")])
            var ids = Set<String>()
            var uploads = [SyncOutgoing]()
            do {
                let owner = try removalWriter(root, local: local) { ids }
                owner.shareTrips(["B"], localRecords: Array(local.records.values))
                InMemorySyncDriver(coordinator: owner.coordinator, server: server).send()
                owner.shareTrips(["A"], localRecords: records)
                try owner.coordinator.flush(force: true)
                uploads = owner.coordinator.outgoingBatch(markInFlight: dispatched).filter { types.contains($0.change.key.type) }
                XCTAssertEqual(uploads.count, 3)
                if scenario == "legacy" {
                    // Earlier versions linked even unsent saves without a version.
                    try owner.coordinator.state.savePhoneRemovalLinks(.init(
                        epoch: 0, byTrip: ["A": Set(uploads.map { $0.change.key })]))
                }
                ids = ["A"]
            }
            let owner = try removalWriter(root, local: local) { ids }
            let coord = owner.coordinator
            coord.zoneIsComplete = false
            owner.refreshRemovals()
            let driver = InMemorySyncDriver(coordinator: coord, server: server)
            driver.fetch()
            try coord.flush(force: true)
            XCTAssertTrue(coord.authorizedZoneRemovals.isEmpty)
            if !dispatched { XCTAssertTrue(coord.removalLinks.byTrip.isEmpty, scenario) }
            let other = InMemorySyncLocalStore()
            let second = try removalWriter(reviewFolder(), local: other) { [] }
            let remote = InMemorySyncDriver(coordinator: second.coordinator, server: server)
            remote.fetch()
            let rows = dependencyRecords(trip: "B", photo: "other", name: scenario == "complete" ? "Original" : "New")
            for var row in rows where row.type != .trip {
                if scenario != "complete" { row["updatedAt"] = .date(SyncFixtures.at(20)) }
                other.write(row)
            }
            second.shareTrips(["B"], localRecords: Array(other.records.values))
            if scenario == "complete" {
                remote.send()
            } else {
                let batch = scenario == "same" ? uploads : second.coordinator.outgoingBatch()
                for case let .save(row, name, _, change) in batch where types.contains(row.type) {
                    guard case let .saved(saved, fields)? = server.save(row, recordName: name, systemFields: nil) else { return XCTFail() }
                    if scenario != "same" {
                        second.coordinator.didSave(change, serverRecord: saved, recordName: name, systemFields: fields)
                    }
                }
            }
            for type in types { XCTAssertEqual(server.records(of: type).count, 1, scenario) }
            driver.fetch()
            try coord.flush()
            XCTAssertEqual(coord.authorizedZoneRemovals, scenario == "same" ? Set(uploads.map { $0.change.key }) : [], scenario)
            driver.send()
            if scenario != "same" { remote.send() }
            driver.fetch()
            try coord.flush()
            driver.send()
            for type in types { XCTAssertEqual(server.records(of: type).count, scenario == "same" ? 0 : 1, scenario) }
            if scenario != "same" { XCTAssertEqual(server.records(of: .mediaItem).first?.string("placeID"), "p") }
        }
    }

    func testNewDependencyVersionsAfterAuthorizationStayInZone() throws {
        let records = dependencyRecords(trip: "A", photo: "m", name: "Original")
        let server = InMemorySyncServer()
        let local = InMemorySyncLocalStore(records + [SyncFixtures.trip("B")])
        var ids = Set<String>()
        let owner = try removalWriter(reviewFolder(), local: local) { ids }
        let coord = owner.coordinator
        owner.shareTrips(["A", "B"], localRecords: Array(local.records.values))
        InMemorySyncDriver(coordinator: coord, server: server).send()
        try coord.flush(force: true)
        ids = ["A"]
        try coord.flush()
        let driver = InMemorySyncDriver(coordinator: coord, server: server, token: server.latestToken)
        let types: Set<SyncRecordType> = [.place, .tag, .userGroup]
        for type in types {
            var row = try XCTUnwrap(server.records(of: type).first)
            let entry = try XCTUnwrap(coord.state.baseEntry(for: row.key))
            XCTAssertTrue(coord.authorizedZoneRemovals.contains(row.key))
            row["updatedAt"] = .date(SyncFixtures.at(30))
            guard case .saved? = server.save(row, recordName: entry.recordName, systemFields: entry.systemFields) else { return XCTFail() }
        }
        driver.fetch()
        try coord.flush()
        driver.send()
        for type in types { XCTAssertEqual(server.records(of: type).count, 1) }
    }

    func testFailedDispatchWriteKeepsBatchQueuedAndOutOfFlight() throws {
        let owner = try removalWriter(reviewFolder(), local: InMemorySyncLocalStore(removalRecords)) { [] }
        let coord = owner.coordinator
        owner.shareTrips(["A", "B"], localRecords: removalRecords)
        try coord.flush(force: true)
        coord.state.beforeWriteFile = { url in
            if url.lastPathComponent == "phone-removal-evidence.json" { throw CocoaError(.fileWriteOutOfSpace) }
        }
        XCTAssertTrue(coord.outgoingBatch().isEmpty)
        XCTAssertTrue(coord.inFlightSaveRecords.isEmpty)
        XCTAssertEqual(coord.pending.count, 4)
        XCTAssertNotNil(coord.sendBlockedByDisk)
        coord.state.beforeWriteFile = nil
        XCTAssertEqual(coord.outgoingBatch().count, 4)
        XCTAssertNil(coord.sendBlockedByDisk)
    }

    func testUnresolvedPlaceDoesNotRebuildForUnrelatedPhotos() throws {
        let root = reviewFolder()
        let local = InMemorySyncLocalStore(removalRecords)
        var ids = Set<String>()
        do {
            let writer = try removalWriter(root, local: local) { ids }
            writer.shareTrips(["A", "B"], localRecords: removalRecords)
            try writer.coordinator.flush(force: true)
            XCTAssertEqual(writer.coordinator.outgoingBatch(limit: 1).first?.change.key.type, .place)
            ids = ["A"]
        }
        let owner = try removalWriter(root, local: local) { ids }
        let coord = owner.coordinator
        try coord.flush()
        XCTAssertTrue(coord.removalLinks.byTrip["A"]?.contains(SyncRecordKey(.place, "p")) == true)
        let before = owner.removalGraphBuilds
        for index in 0..<5 {
            let row = SyncFixtures.media("other-\(index)", trip: "B")
            coord.fetched(ownerAccounts.toWire(row), recordName: row.id, systemFields: nil)
            try coord.flush()
        }
        XCTAssertEqual(owner.removalGraphBuilds, before)
    }

    func testRemoteMoveAfterAuthorizationKeepsPhotoAndPlace() throws {
        let server = InMemorySyncServer()
        let local = InMemorySyncLocalStore(removalRecords)
        var ids = Set<String>()
        let writer = try removalWriter(reviewFolder(), local: local) { ids }
        let coord = writer.coordinator
        writer.shareTrips(["A", "B"], localRecords: removalRecords)
        InMemorySyncDriver(coordinator: coord, server: server).send()
        ids = ["A"]
        try coord.flush(force: true)
        let key = SyncRecordKey(.mediaItem, "m")
        XCTAssertTrue(coord.authorizedZoneRemovals.contains(key))
        let driver = InMemorySyncDriver(coordinator: coord, server: server, token: server.latestToken)
        let entry = try XCTUnwrap(coord.state.baseEntry(for: key))
        var moved = try XCTUnwrap(server.records(of: .mediaItem).first)
        moved["tripID"] = .reference("B")
        moved["updatedAt"] = .date(SyncFixtures.t0.addingTimeInterval(10))
        guard case .saved? = server.save(moved, recordName: entry.recordName, systemFields: entry.systemFields) else { return XCTFail() }
        driver.fetch()
        try coord.flush()
        XCTAssertEqual(coord.authorizedZoneRemovals, [SyncRecordKey(.trip, "A")])
        driver.send()
        XCTAssertEqual(local.record(for: key)?.string("tripID"), "B")
        XCTAssertEqual(server.records(of: .mediaItem).first?.string("tripID"), "B")
        XCTAssertEqual(server.records(of: .place).map(\.id), ["p"])
        XCTAssertEqual(server.records(of: .trip).map(\.id), ["B"])
    }

    func testConvertedMoveSurvivesRestartOnlyAgainstOriginalBase() throws {
        let folder = reviewFolder()
        for changed in [false, true] {
            let root = folder.appendingPathComponent(String(changed))
            let server = InMemorySyncServer()
            var photo = SyncFixtures.media("m", trip: "B", place: "p")
            let records = removalRecords.filter { $0.type != .mediaItem } + [photo]
            let local = InMemorySyncLocalStore(records)
            var ids = Set<String>()
            do {
                let writer = try removalWriter(root, local: local) { ids }
                writer.shareTrips(["A", "B"], localRecords: records)
                InMemorySyncDriver(coordinator: writer.coordinator, server: server).send()
                photo["tripID"] = .reference("A")
                local.write(photo)
                writer.saved([photo.key], deleted: [])
                ids = ["A"]
                try writer.coordinator.flush(force: true)
                XCTAssertTrue(writer.coordinator.authorizedZoneRemovals.contains(photo.key))
            }
            let writer = try removalWriter(root, local: local) { ids }
            let coord = writer.coordinator
            let driver = InMemorySyncDriver(coordinator: coord, server: server, token: server.latestToken)
            if changed {
                let entry = try XCTUnwrap(coord.state.baseEntry(for: photo.key))
                var newer = try XCTUnwrap(server.records(of: .mediaItem).first)
                newer["updatedAt"] = .date(SyncFixtures.t0.addingTimeInterval(10))
                guard case .saved? = server.save(newer, recordName: entry.recordName, systemFields: entry.systemFields) else { return XCTFail() }
            }
            driver.fetch()
            writer.refreshRemovals()
            try coord.flush()
            driver.send()
            XCTAssertEqual(server.records(of: .mediaItem).count, changed ? 1 : 0)
            XCTAssertEqual(server.records(of: .place).count, changed ? 1 : 0)
            XCTAssertEqual(local.record(for: photo.key)?.string("tripID"), "A")
            XCTAssertNil(coord.removalLinks.moveSources)
        }
    }

    func testReshareRevokesRemovalEvenWithMissingLocalPhoto() throws {
        let server = InMemorySyncServer()
        let local = InMemorySyncLocalStore(removalRecords)
        var ids = Set<String>()
        let writer = try removalWriter(reviewFolder(), local: local) { ids }
        let coord = writer.coordinator
        let driver = InMemorySyncDriver(coordinator: coord, server: server)
        writer.shareTrips(["A", "B"], localRecords: removalRecords)
        driver.send()
        ids = ["A"]
        try coord.flush(force: true)
        XCTAssertEqual(coord.authorizedZoneRemovals.count, 3)
        local.applyDeletion(SyncRecordKey(.mediaItem, "m"))
        ids = []
        writer.shareTrips(["A"], localRecords: Array(local.records.values))
        try coord.flush()
        XCTAssertTrue(coord.authorizedZoneRemovals.isEmpty)
        XCTAssertTrue(coord.removalLinks.byTrip.isEmpty)
        driver.send()
        XCTAssertEqual(server.records(of: .mediaItem).map(\.id), ["m"])
        XCTAssertEqual(server.records(of: .place).map(\.id), ["p"])
    }

    private func finishPlaceRemoval(_ folder: URL, local: InMemorySyncLocalStore, server: InMemorySyncServer,
                                    token: Int, keepPlace: Bool = false) throws {
        for readToken in [token, 0] {
            let writer = try removalWriter(folder, local: local) { ["A"] }
            let coord = writer.coordinator
            coord.zoneIsComplete = false
            writer.refreshRemovals()
            let driver = InMemorySyncDriver(coordinator: coord, server: server, token: readToken)
            driver.fetch()
            writer.catchUp(localRecords: Array(local.records.values))
            try coord.flush()
            driver.send()
            try coord.flush(force: true)
            XCTAssertEqual(server.records(of: .trip).map(\.id), ["B"])
            XCTAssertEqual(server.records(of: .place).map(\.id), keepPlace ? ["p"] : [])
            XCTAssertTrue(coord.pending.isEmpty)
            XCTAssertTrue(coord.removalLinks.byTrip.isEmpty)
        }
    }

    func testRequeuedFirstPlaceUploadSurvivesRestart() throws {
        for edited in [false, true] {
            let root = reviewFolder()
            let server = InMemorySyncServer()
            let local = InMemorySyncLocalStore(removalRecords)
            var ids = Set<String>()
            let upload: SyncOutgoing
            do {
                let owner = try removalWriter(root, local: local) { ids }
                let coord = owner.coordinator
                owner.shareTrips(["B"], localRecords: removalRecords)
                InMemorySyncDriver(coordinator: coord, server: server).send()
                owner.shareTrips(["A"], localRecords: removalRecords)
                try coord.flush(force: true)
                upload = try XCTUnwrap(coord.outgoingBatch(limit: 1).first)
                XCTAssertEqual(upload.change.key, SyncRecordKey(.place, "p"))
                if edited { local.write(SyncFixtures.place("p", name: "Edited")) }
                owner.saved([upload.change.key, SyncRecordKey(.mediaItem, "m")], deleted: [])
                XCTAssertNotEqual(coord.pending.pending(upload.change.key)?.sequence, upload.change.sequence)
                try coord.flush(force: true)
                ids = ["A"]
            }
            let owner = try removalWriter(root, local: local) { ids }
            owner.coordinator.zoneIsComplete = false
            owner.refreshRemovals()
            try owner.coordinator.flush(force: true)
            let token = server.latestToken
            guard case let .save(row, name, fields, _) = upload,
                  case .saved? = server.save(row, recordName: name, systemFields: fields) else { return XCTFail() }
            try finishPlaceRemoval(root, local: local, server: server, token: token)
        }
    }

    func testAcknowledgedPlaceEditDuringRemovalUsesNewVersion() throws {
        for retained in [false, true] {
            let root = reviewFolder()
            let server = InMemorySyncServer()
            let local = InMemorySyncLocalStore(removalRecords)
            var ids = Set<String>()
            let owner = try removalWriter(root, local: local) { ids }
            let coord = owner.coordinator
            owner.shareTrips(["A", "B"], localRecords: removalRecords)
            let driver = InMemorySyncDriver(coordinator: coord, server: server)
            driver.send()
            var edit = SyncFixtures.place("p", name: "Edited")
            edit["updatedAt"] = .date(SyncFixtures.at(20))
            local.write(edit)
            owner.saved([edit.key, SyncRecordKey(.mediaItem, "m")], deleted: [])
            guard case let .save(row, name, fields, change)? = coord.outgoingBatch(limit: 1).first else { return XCTFail() }
            XCTAssertEqual(change.key, edit.key)
            XCTAssertNotNil(fields)
            ids = ["A"]
            try coord.flush()
            XCTAssertTrue(coord.authorizedZoneRemovals.contains(edit.key))
            guard case let .saved(saved, newFields)? = server.save(row, recordName: name, systemFields: fields) else { return XCTFail() }
            coord.didSave(change, serverRecord: saved, recordName: name, systemFields: newFields)
            if retained {
                let token = server.latestToken
                let other = SyncFixtures.media("other", trip: "B", place: "p")
                guard case .saved? = server.save(ownerAccounts.toWire(other), recordName: other.id, systemFields: nil) else { return XCTFail() }
                InMemorySyncDriver(coordinator: coord, server: server, token: token).fetch()
            }
            try coord.flush()
            XCTAssertEqual(coord.authorizedZoneRemovals.contains(edit.key), !retained)
            driver.send()
            try coord.flush(force: true)
            try finishPlaceRemoval(root, local: local, server: server, token: server.latestToken, keepPlace: retained)
        }
    }

    func testUpgradeAfterChapterBatchPreservesConfirmedPlaceRemoval() throws {
        for scenario in ["unchanged", "replacement", "retained"] {
            let root = reviewFolder()
            let server = InMemorySyncServer()
            let records = Array(removalRecords.dropLast()) + (0..<299).map { SyncFixtures.media("m-\($0)", trip: "A", place: "p") }
            let local = InMemorySyncLocalStore(records)
            let place = SyncRecordKey(.place, "p")
            var ids = Set<String>()
            do {
                let owner = try removalWriter(root, local: local) { ids }
                let coord = owner.coordinator
                owner.shareTrips(["A", "B"], localRecords: records)
                InMemorySyncDriver(coordinator: coord, server: server).send()
                try coord.flush(force: true)
                try coord.state.savePhoneRemovalEvidence(.init())
                ids = ["A"]
                try coord.flush()
                let batch = coord.outgoingBatch(limit: 300)
                XCTAssertEqual(batch.count, 300)
                for case let .delete(type, name, change) in batch {
                    XCTAssertTrue(server.delete(type, recordName: name))
                    coord.didDelete(change)
                }
                try coord.flush(force: true)
                XCTAssertTrue(server.records(of: .mediaItem).isEmpty)
                XCTAssertEqual(coord.authorizedZoneRemovals, [place])
                XCTAssertEqual(coord.pending.pending(place)?.operation, .delete)
                var links = try XCTUnwrap(coord.state.loadPhoneRemovalLinks())
                XCTAssertEqual(links.byTrip, ["A": [place]])
                // The previous writer persisted the link without a digest.
                links.dependencyVersions = nil
                try coord.state.savePhoneRemovalLinks(links)
            }
            let token = server.latestToken
            if scenario == "replacement" {
                let entry = try XCTUnwrap(SyncStateStore(folder: root).baseEntry(for: place))
                var replacement = try XCTUnwrap(server.records(of: .place).first)
                replacement["updatedAt"] = .date(SyncFixtures.at(30))
                guard case .saved? = server.save(replacement, recordName: entry.recordName, systemFields: entry.systemFields) else { return XCTFail() }
            } else if scenario == "retained" {
                let other = SyncFixtures.media("other", trip: "B", place: "p")
                guard case .saved? = server.save(ownerAccounts.toWire(other), recordName: other.id, systemFields: nil) else { return XCTFail() }
            }
            try finishPlaceRemoval(root, local: local, server: server, token: token, keepPlace: scenario != "unchanged")
        }
    }

    func testTerminationBeforeFirstRemovalRefreshRecoversPlace() throws {
        let folder = reviewFolder()
        for kept in [false, true] {
            let root = folder.appendingPathComponent(String(kept))
            let server = InMemorySyncServer()
            let local = InMemorySyncLocalStore(removalRecords)
            var ids = Set<String>()
            let upload: (SyncRecord, String)
            do {
                let writer = try removalWriter(root, local: local) { ids }
                writer.shareTrips(["A", "B"], localRecords: removalRecords)
                try writer.coordinator.flush(force: true)
                guard case let .save(row, name, _, change)? = writer.coordinator.outgoingBatch(limit: 1).first else { return XCTFail() }
                XCTAssertEqual(change.key, SyncRecordKey(.place, "p"))
                upload = (row, name)
                ids = ["A"]
            }
            let writer = try removalWriter(root, local: local) { ids }
            let coord = writer.coordinator
            coord.zoneIsComplete = false
            writer.refreshRemovals()
            try coord.flush()
            XCTAssertTrue(coord.authorizedZoneRemovals.isEmpty)
            guard case .saved? = server.save(upload.0, recordName: upload.1, systemFields: nil) else { return XCTFail() }
            if kept {
                let other = SyncFixtures.media("retained", trip: "B", place: "p")
                guard case .saved? = server.save(ownerAccounts.toWire(other), recordName: other.id, systemFields: nil) else { return XCTFail() }
            }
            let driver = InMemorySyncDriver(coordinator: coord, server: server)
            driver.fetch()
            writer.catchUp(localRecords: Array(local.records.values))
            try coord.flush()
            XCTAssertEqual(coord.authorizedZoneRemovals, kept ? [] : [SyncRecordKey(.place, "p")])
            driver.send()
            XCTAssertEqual(server.records(of: .place).count, kept ? 1 : 0)
            XCTAssertEqual(server.records(of: .trip).map(\.id), ["B"])
            XCTAssertEqual(local.records.count, kept ? 5 : 4)
        }
    }

    func testLateChildrenAfterRemovalDrainsKeepPartnerWords() throws {
        let server = InMemorySyncServer()
        let local = InMemorySyncLocalStore(removalRecords)
        var ids = Set<String>()
        let writer = try removalWriter(reviewFolder(), local: local) { ids }
        let coord = writer.coordinator
        writer.shareTrips(["A", "B"], localRecords: removalRecords)
        let initial = InMemorySyncDriver(coordinator: coord, server: server)
        initial.send()
        ids = ["A"]
        try coord.flush()
        initial.send()
        try coord.flush()
        XCTAssertTrue(coord.removalLinks.byTrip.isEmpty)
        XCTAssertNotNil(local.record(for: SyncRecordKey(.mediaItem, "m")))
        let driver = InMemorySyncDriver(coordinator: coord, server: server, token: server.latestToken)
        let mine = SyncFixtures.memory("late", media: "m", text: "Mine", author: SyncFixtures.ownerAccount)
        let theirs = SyncFixtures.memory("partner", media: "m", text: "Theirs", author: SyncFixtures.partnerAccount)
        for row in [mine, theirs] {
            guard case .saved? = server.save(row, recordName: row.id, systemFields: nil) else { return XCTFail() }
        }
        driver.fetch()
        writer.catchUp(localRecords: Array(local.records.values))
        try coord.flush()
        XCTAssertEqual(coord.authorizedZoneRemovals, [mine.key])
        driver.send()
        XCTAssertEqual(server.records(of: .memory).map(\.id), [theirs.id])
        XCTAssertNotNil(local.record(for: mine.key))
        try coord.flush()
        XCTAssertTrue(coord.removalLinks.byTrip.isEmpty)

        let next = InMemorySyncDriver(coordinator: coord, server: server, token: server.latestToken)
        let asset = preview("m")
        guard case .saved? = server.save(asset, recordName: asset.id, systemFields: nil) else { return XCTFail() }
        next.fetch()
        writer.catchUp(localRecords: Array(local.records.values))
        try coord.flush()
        XCTAssertEqual(coord.authorizedZoneRemovals, [asset.key])
        next.send()
        XCTAssertTrue(server.records(of: .previewAsset).isEmpty)
        XCTAssertEqual(server.records(of: .memory).map(\.id), [theirs.id])
    }

    func testIncompleteReadHoldsUnsharedEditsButPreservesMoveToKeptTrip() throws {
        let folder = reviewFolder()
        for editFirst in [true, false] {
            let server = InMemorySyncServer()
            var edit = SyncFixtures.media("edit", trip: "A")
            var move = SyncFixtures.media("move", trip: "A")
            let records = [SyncFixtures.trip("A"), SyncFixtures.trip("B"), edit, move]
            let local = InMemorySyncLocalStore(records)
            var ids = Set<String>()
            let writer = try removalWriter(folder.appendingPathComponent(String(editFirst)), local: local) { ids }
            let coord = writer.coordinator
            writer.shareTrips(["A", "B"], localRecords: records)
            InMemorySyncDriver(coordinator: coord, server: server).send()
            try coord.flush(force: true)
            XCTAssertEqual(server.recordCount, 4)

            coord.zoneIsComplete = false
            func deselect() {
                ids = ["A"]
                writer.refreshRemovals(force: false)
            }
            if !editFirst { deselect() }
            edit["width"] = .int(5000)
            edit["updatedAt"] = .date(SyncFixtures.t0.addingTimeInterval(10))
            move["tripID"] = .reference("B")
            let added = SyncFixtures.media("new", trip: "A")
            for row in [edit, move, added] { local.write(row) }
            writer.saved([edit.key, move.key, added.key], deleted: [])
            XCTAssertTrue(coord.isQueuedToSave(edit.key))
            if editFirst { deselect() }
            try coord.flush()
            let moveName = try XCTUnwrap(coord.state.baseRecordName(for: move.key))
            XCTAssertEqual(coord.pendingRecordNames(), [.save(recordName: moveName)])
            XCTAssertEqual(coord.outgoingBatch(markInFlight: false).map(\.change.key), [move.key])
            XCTAssertTrue(coord.isQueuedToSave(edit.key))

            let driver = InMemorySyncDriver(coordinator: coord, server: server, token: server.latestToken)
            driver.send()
            XCTAssertEqual(server.records(of: .mediaItem).count, 2)
            XCTAssertFalse(server.records(of: .mediaItem).contains { $0["width"] == .int(5000) })
            driver.fetch()
            try coord.flush()
            driver.send()
            XCTAssertEqual(server.records(of: .mediaItem).map(\.id), [move.id])
            XCTAssertEqual(server.records(of: .mediaItem).first?.string("tripID"), "B")
            XCTAssertEqual(local.record(for: edit.key)?["width"], .int(5000))
        }
    }

    func testInterruptedRemovalRetainsExclusivePlaceAfterThreeHundredPhotoDeletes() throws {
        let folder = reviewFolder()
        let server = InMemorySyncServer()
        let place = SyncFixtures.place("p", name: "Synthetic")
        let photos = (0..<300).map { SyncFixtures.media("m-\($0)", trip: "A", place: place.id) }
        let records = photos + [place, SyncFixtures.trip("A"), SyncFixtures.trip("B")]
        let local = InMemorySyncLocalStore(records)
        var ids = Set<String>()
        do {
            let writer = try removalWriter(folder, local: local) { ids }
            let coord = writer.coordinator
            writer.shareTrips(["A", "B"], localRecords: records)
            InMemorySyncDriver(coordinator: coord, server: server).send()
            XCTAssertEqual(server.records(of: .mediaItem).count, 300)
            ids = ["A"]
            writer.refreshRemovals()
            let first = coord.outgoingBatch(limit: 300)
            XCTAssertEqual(first.count, 300)
            for case let .delete(type, name, change) in first {
                XCTAssertEqual(type, .mediaItem)
                XCTAssertTrue(server.delete(type, recordName: name))
                coord.didDelete(change)
            }
            try coord.flush(force: true)
        }
        let restarted = try removalWriter(folder, local: local) { ids }
        restarted.refreshRemovals()
        XCTAssertTrue(restarted.coordinator.authorizedZoneRemovals.contains(place.key))
        InMemorySyncDriver(coordinator: restarted.coordinator, server: server).send()
        XCTAssertTrue(server.records(of: .place).isEmpty)
        XCTAssertEqual(server.records(of: .trip).map(\.id), ["B"])
        let coord = restarted.coordinator
        try coord.flush()
        XCTAssertTrue(coord.removalLinks.byTrip.isEmpty)
        let builds = restarted.removalGraphBuilds
        let loads = coord.state.baseShardDiskLoads
        for _ in 0..<10 {
            restarted.refreshRemovals(force: false)
            try coord.flush()
            XCTAssertTrue(coord.outgoingBatch().isEmpty)
        }
        XCTAssertEqual(restarted.removalGraphBuilds, builds)
        XCTAssertEqual(coord.state.baseShardDiskLoads, loads)
    }

    func testLonePlaceAcknowledgementAfterUnshare() throws {
        let folder = reviewFolder()
        let place = SyncFixtures.place("p", name: "Synthetic")
        let records = [place, SyncFixtures.trip("A"), SyncFixtures.media("m", trip: "A", place: place.id)]
        let local = InMemorySyncLocalStore(records)
        var ids = Set<String>()
        let writer = try removalWriter(folder, local: local) { ids }
        writer.shareTrips(["A"], localRecords: records)
        let coord = writer.coordinator
        guard case let .save(record, name, _, change)? = coord.outgoingBatch(limit: 1).first else { return XCTFail() }
        XCTAssertEqual(change.key, place.key)
        ids = ["A"]
        writer.refreshRemovals()
        try coord.flush()
        coord.didSave(change, serverRecord: record, recordName: name, systemFields: nil)
        try coord.flush()
        XCTAssertEqual(coord.authorizedZoneRemovals, [place.key])
    }

    func testRestartWithUnacknowledgedPlaceHonorsNewReferencesAndGeneration() throws {
        let folder = reviewFolder()
        for scenario in ["late", "kept", "newShare"] {
            let root = folder.appendingPathComponent(scenario)
            let place = SyncFixtures.place("p", name: "Synthetic")
            let records = [place, SyncFixtures.trip("A"), SyncFixtures.media("m", trip: "A", place: place.id)]
            let local = InMemorySyncLocalStore(records)
            var ids = Set<String>()
            let writer = try removalWriter(root, local: local) { ids }
            writer.shareTrips(["A"], localRecords: records)
            guard case let .save(record, name, _, _)? = writer.coordinator.outgoingBatch(limit: 1).first else { return XCTFail() }
            ids = ["A"]
            writer.refreshRemovals()
            try writer.coordinator.flush(force: true)
            let next = try removalWriter(root, local: local) { ids }
            next.ownerRemovalScope = { .init(epoch: scenario == "newShare" ? 1 : 0, ids: ids) }
            let coord = next.coordinator
            coord.zoneIsComplete = false
            next.refreshRemovals()
            _ = coord.fetched(record, recordName: name, systemFields: nil)
            if scenario == "kept" {
                let kept = SyncFixtures.media("other", trip: "B", place: place.id)
                coord.state.setBase(kept, recordName: "other", systemFields: nil)
            }
            coord.zoneIsComplete = true
            try coord.flush()
            XCTAssertEqual(coord.authorizedZoneRemovals.contains(place.key), scenario == "late", scenario)
        }
    }

    func testWarmUnchangedZoneRevalidatesMixedReshareBeforeSending() throws {
        let folder = reviewFolder()
        let records = [SyncFixtures.trip("A"), SyncFixtures.trip("B")]
        let local = InMemorySyncLocalStore(records)
        var ids = Set<String>()
        do {
            let writer = try removalWriter(folder, local: local) { ids }
            writer.shareTrips(["A", "B"], localRecords: records)
            InMemorySyncDriver(coordinator: writer.coordinator, server: InMemorySyncServer()).send()
            try writer.coordinator.state.saveEngineState(Data("token".utf8), for: .privateDatabase)
            try writer.coordinator.flush(force: true)
        }
        let writer = try removalWriter(folder, local: local) { ids }
        let coord = writer.coordinator
        XCTAssertNotNil(coord.state.engineState(for: .privateDatabase))
        coord.zoneIsComplete = false
        ids = ["A"]
        writer.refreshRemovals()
        XCTAssertTrue(coord.outgoingBatch().isEmpty)
        coord.zoneIsComplete = true
        try coord.flush()
        XCTAssertEqual(coord.authorizedZoneRemovals, [records[0].key])
        writer.refreshRemovals()
        coord.zoneIsComplete = false
        ids = ["B"]
        writer.refreshRemovals()
        coord.zoneIsComplete = true
        XCTAssertEqual(coord.outgoingBatch().map { $0.change.key }, [records[1].key])
    }

    func testMovesBetweenRemovedAndKeptChaptersIncludePreviewAndPlace() throws {
        let folder = reviewFolder()
        for movingOut in [true, false] {
            for inFlight in [true, false] {
                let root = folder.appendingPathComponent("\(movingOut)-\(inFlight)")
                let place = SyncFixtures.place("p", name: "Synthetic")
                var photo = SyncFixtures.media("m", trip: movingOut ? "A" : "B", place: place.id)
                let asset = preview(photo.id)
                let records = [SyncFixtures.trip("A"), SyncFixtures.trip("B"), photo, asset, place]
                let local = InMemorySyncLocalStore(records)
                var ids = Set<String>()
                let writer = try removalWriter(root, local: local) { ids }
                let coord = writer.coordinator
                writer.shareTrips(["A", "B"], localRecords: records)
                InMemorySyncDriver(coordinator: coord, server: InMemorySyncServer()).send()
                photo["tripID"] = .reference(movingOut ? "B" : "A")
                local.write(photo)
                writer.saved([photo.key], deleted: [])
                XCTAssertTrue(coord.isQueuedToSave(photo.key))
                let uploading = inFlight ? coord.outgoingBatch() : []
                ids = ["A"]
                writer.refreshRemovals()
                for case let .save(record, name, _, change) in uploading {
                    coord.didSave(change, serverRecord: record, recordName: name, systemFields: nil)
                }
                try coord.flush()
                let dependencies: Set = [photo.key, asset.key, place.key]
                if movingOut {
                    XCTAssertTrue(coord.authorizedZoneRemovals.isDisjoint(with: dependencies))
                    if !inFlight { XCTAssertTrue(coord.isQueuedToSave(photo.key)) }
                } else {
                    XCTAssertTrue(dependencies.isSubset(of: coord.authorizedZoneRemovals))
                }
            }
        }
    }

    func testUnshareRemovesLateFirstSavesEvenWhenPhotoArrivesLast() throws {
        let folder = makeFolder()
        precondition(folder.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL)
        let trip = SyncFixtures.trip("late")
        let photo = SyncFixtures.media("photo", trip: trip.id)
        let local = InMemorySyncLocalStore([trip, photo])
        var selected: Set<String> = [trip.id]
        let coord = SyncCoordinator(accounts: ownerAccounts, state: try SyncStateStore(folder: folder),
                                    database: .privateDatabase, space: .shared, local: local)
        let writer = PhoneSyncWriter(coordinator: coord, zone: .shared,
            libraryWritePolicy: .stage3(isOwner: { true }, ownerSharedTripIDs: { selected }))
        writer.shareTrips(selected, localRecords: [trip, photo])
        let uploading = coord.outgoingBatch(markInFlight: true)
        XCTAssertEqual(uploading.count, 2)
        selected = []
        writer.unshareTrips([trip.id], remainingSharedTripIDs: [])
        for case let .save(record, name, _, change) in uploading {
            coord.didSave(change, serverRecord: record, recordName: name, systemFields: nil)
            try coord.flush()
            XCTAssertEqual(coord.pending.pending(change.key)?.operation, .delete)
        }
        XCTAssertEqual(coord.authorizedZoneRemovals, [trip.key, photo.key])
        XCTAssertEqual(local.records.count, 2)
    }

    func testOfflineUnshareDiscardsUnsentSavesAndReshareClearsAuthorizedZoneRemovals() throws {
        let server = InMemorySyncServer()
        let t1 = SyncFixtures.trip("t1")
        let m1 = SyncFixtures.media("m1", trip: "t1")
        let t2 = SyncFixtures.trip("t2")
        let m2 = SyncFixtures.media("m2", trip: "t2")
        let local = InMemorySyncLocalStore([t1, m1, t2, m2])
        var sharedTrips: Set<String> = ["t1"]
        let coord = SyncCoordinator(accounts: ownerAccounts, state: try SyncStateStore(folder: makeFolder()), database: .privateDatabase, space: .shared, local: local)
        let writer = PhoneSyncWriter(
            coordinator: coord,
            zone: .shared,
            libraryWritePolicy: .stage3(isOwner: { true }, ownerSharedTripIDs: { sharedTrips })
        )
        let driver = InMemorySyncDriver(coordinator: coord, server: server)

        // Push t1 to server.
        writer.shareTrips(["t1"], localRecords: Array(local.records.values))
        driver.send()
        XCTAssertTrue(coord.isInZone(t1.key))

        // Share t2 while offline (unsent), then unshare t2 before sending -> unsent saves discarded cleanly.
        sharedTrips = ["t1", "t2"]
        writer.shareTrips(["t2"], localRecords: Array(local.records.values))
        XCTAssertTrue(coord.isQueuedToSave(t2.key))
        XCTAssertTrue(coord.isQueuedToSave(m2.key))
        sharedTrips = ["t1"]
        writer.unshareTrips(["t2"], remainingSharedTripIDs: ["t1"])
        XCTAssertFalse(coord.isQueuedToSave(t2.key))
        XCTAssertFalse(coord.isQueuedToSave(m2.key))
        XCTAssertTrue(coord.authorizedZoneRemovals.isEmpty)

        // Unshare t1 while offline, then re-share t1 before sending -> authorizedZoneRemovals clears!
        sharedTrips = []
        let dropped = writer.unshareTrips(["t1"], remainingSharedTripIDs: [])
        XCTAssertEqual(dropped, [t1.key, m1.key])
        XCTAssertEqual(coord.authorizedZoneRemovals, [t1.key, m1.key])

        sharedTrips = ["t1"]
        writer.shareTrips(["t1"], localRecords: Array(local.records.values))
        XCTAssertTrue(coord.authorizedZoneRemovals.isEmpty, "re-sharing must revoke pending zone-removal authorization")
        XCTAssertEqual(coord.pending.pending(t1.key)?.operation, .save)
        XCTAssertEqual(coord.pending.pending(m1.key)?.operation, .save)
    }

    func testCatchUpSendsOfflineStage3LibraryWritesWithoutDeletingMissingRecords() throws {
        let local = InMemorySyncLocalStore()
        let coord = SyncCoordinator(accounts: ownerAccounts, state: try SyncStateStore(folder: makeFolder()), database: .privateDatabase, space: .own, local: local)
        let ownScope = OwnZoneScope(accounts: ownerAccounts, othersTrips: [])
        let writer = PhoneSyncWriter(
            coordinator: coord,
            zone: .own(belongs: { ownScope.verdict(for: $0, lookup: local.record(for:)) == .belongs }),
            libraryWritePolicy: .stage3(isOwner: true)
        )
        let place = SyncFixtures.place("p-off", name: "Offline Spot")
        let trip = SyncFixtures.trip("t-off", name: "Offline Trip")
        let media = SyncFixtures.media("m-off", trip: "t-off", place: "p-off")
        for r in [place, trip, media] { local.write(r) }

        writer.catchUp(localRecords: Array(local.records.values))
        XCTAssertEqual(Set(coord.pending.keys(for: .save)), [place.key, trip.key, media.key])
        XCTAssertTrue(coord.pending.keys(for: .delete).isEmpty)
    }

    // MARK: 9. MF-2 Regressions — private Place leak, illegal queued day/placeNote, multi-pass & catchUp Place churn

    func testPrivatePlaceDoesNotLeakIntoSharedOutgoingBatchWhenTripUnsharedOrPhotoMoved() throws {
        // Case A: ownerSharedTripIDs drops t1 before outgoingBatch() runs.
        let secretPlace = SyncFixtures.place("p-secret", name: "Secret Home")
        let t1 = SyncFixtures.trip("t1", name: "Briefly Shared")
        let m1 = SyncFixtures.media("m1", trip: "t1", place: "p-secret", day: "2026-08-01")
        let localA = InMemorySyncLocalStore([secretPlace, t1, m1])
        var sharedTripsA: Set<String> = ["t1"]
        let coordA = SyncCoordinator(accounts: ownerAccounts, state: try SyncStateStore(folder: makeFolder()), database: .privateDatabase, space: .shared, local: localA)
        let writerA = PhoneSyncWriter(
            coordinator: coordA,
            zone: .shared,
            libraryWritePolicy: .stage3(isOwner: { true }, ownerSharedTripIDs: { sharedTripsA })
        )
        writerA.shareTrips(["t1"], localRecords: Array(localA.records.values))
        XCTAssertTrue(coordA.isQueuedToSave(secretPlace.key))

        sharedTripsA = []
        let batchA = coordA.outgoingBatch()
        XCTAssertTrue(batchA.isEmpty, "private Place must not leak into .shared when ownerSharedTripIDs drops t1")
        XCTAssertTrue(coordA.pending.isEmpty)

        // Case B: photo moves locally to a private trip before outgoingBatch() runs.
        let localB = InMemorySyncLocalStore([secretPlace, t1, m1])
        let coordB = SyncCoordinator(accounts: ownerAccounts, state: try SyncStateStore(folder: makeFolder()), database: .privateDatabase, space: .shared, local: localB)
        let writerB = PhoneSyncWriter(
            coordinator: coordB,
            zone: .shared,
            libraryWritePolicy: .stage3(isOwner: true, ownerSharedTripIDs: ["t1"])
        )
        writerB.shareTrips(["t1"], localRecords: Array(localB.records.values))
        var moved = m1
        moved["tripID"] = .reference("t-private")
        localB.write(moved)
        let batchB = coordB.outgoingBatch()
        let savedKeysB: [SyncRecordKey] = batchB.compactMap { if case .save(_, _, _, let ch) = $0 { return ch.key }; return nil }
        XCTAssertFalse(savedKeysB.contains(secretPlace.key), "Place must not leak into .shared after its photo moved to a private trip")
        XCTAssertFalse(savedKeysB.contains(m1.key))
    }

    func testDayNoteAndPlaceNoteRejectIllegalQueuedMediaAndPlaceInStage3() {
        final class QueuedStubZoneCopy: SyncZoneCopy {
            let queuedRecords: [SyncRecordKey: SyncRecord]
            init(_ records: [SyncRecord]) {
                self.queuedRecords = Dictionary(records.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
            }
            func isInZone(_ key: SyncRecordKey) -> Bool { false }
            func zoneRecord(for key: SyncRecordKey) -> SyncRecord? { nil }
            func isQueuedToSave(_ key: SyncRecordKey) -> Bool { queuedRecords[key] != nil }
            func zoneDayKeys() -> Set<String> { [] }
            func zonePlaceNoteKeys() -> Set<String> { [] }
            func queuedRecord(for key: SyncRecordKey) -> SyncRecord? { queuedRecords[key] }
            func queuedSaveRecords() -> [SyncRecord] { Array(queuedRecords.values) }
        }

        let rule = PhoneWriteRule(
            accounts: ownerAccounts,
            zone: .shared,
            libraryWritePolicy: .stage3(isOwner: true, ownerSharedTripIDs: ["t-shared"])
        )
        var softDeletedPrivate = SyncFixtures.media("m-bad", trip: "t-private", place: "p-bad", day: "2026-09-09")
        softDeletedPrivate["deletedAt"] = .date(SyncFixtures.at(10))
        let unallowedPlace = SyncFixtures.place("p-bad", name: "Private Alley")
        let illegalZone = QueuedStubZoneCopy([softDeletedPrivate, unallowedPlace])

        XCTAssertFalse(rule.maySend(PhoneRuleFixtures.dayNote("dn-bad", day: "2026-09-09"), in: illegalZone))
        XCTAssertFalse(rule.maySend(PhoneRuleFixtures.placeNote("pn-bad", placeKey: "private alley"), in: illegalZone))
    }

    func testMultiPassOfflinePhotoAndPlaceOnQueuedSharedTripAndNoCatchUpPlaceChurn() throws {
        // Multi-pass offline save: pass 1 queues shared trip t1; pass 2 adds photo + new place on t1.
        let t1 = SyncFixtures.trip("t1", name: "Offline Shared Trip")
        let local = InMemorySyncLocalStore([t1])
        let coord = SyncCoordinator(accounts: ownerAccounts, state: try SyncStateStore(folder: makeFolder()), database: .privateDatabase, space: .shared, local: local)
        let writer = PhoneSyncWriter(
            coordinator: coord,
            zone: .shared,
            libraryWritePolicy: .stage3(isOwner: true, ownerSharedTripIDs: ["t1"])
        )
        writer.saved([t1.key], deleted: [])
        XCTAssertTrue(coord.isQueuedToSave(t1.key))

        let p2 = SyncFixtures.place("p-second-pass", name: "Second Pass Cove")
        let m2 = SyncFixtures.media("m-second-pass", trip: "t1", place: "p-second-pass", day: "2026-10-01")
        local.write(p2)
        local.write(m2)
        writer.saved([p2.key, m2.key], deleted: [])
        XCTAssertEqual(Set(coord.pending.keys(for: .save)), [t1.key, p2.key, m2.key])
        XCTAssertEqual(coord.outgoingBatch().count, 3)

        // Sync everything to server, then make a standalone local Place edit: catchUp must NOT enqueue it!
        let server = InMemorySyncServer()
        InMemorySyncDriver(coordinator: coord, server: server).send()
        XCTAssertTrue(coord.pending.isEmpty)

        var editedPlace = p2
        editedPlace["name"] = .string("Standalone Place Rename")
        editedPlace["updatedAt"] = .date(SyncFixtures.at(50))
        local.write(editedPlace)
        writer.catchUp(localRecords: Array(local.records.values))
        XCTAssertTrue(coord.pending.isEmpty, "standalone Place edit must not be enqueued during catchUp")
    }

    // MARK: 10. MF-3 Regressions — in-flight localRecordDeleted guard & sendRefused cleanup

    func testInFlightLocalRecordDeletedOnStage3LibraryRecordEmitsZeroDeletes() throws {
        let t1 = SyncFixtures.trip("t-inflight")
        let m1 = SyncFixtures.media("m-inflight", trip: "t-inflight")
        let local = InMemorySyncLocalStore([t1, m1])
        let coord = SyncCoordinator(accounts: ownerAccounts, state: try SyncStateStore(folder: makeFolder()), database: .privateDatabase, space: .shared, local: local)
        let writer = PhoneSyncWriter(
            coordinator: coord,
            zone: .shared,
            libraryWritePolicy: .stage3(isOwner: true, ownerSharedTripIDs: ["t-inflight"])
        )

        writer.saved([t1.key, m1.key], deleted: [])
        let firstBatch = coord.outgoingBatch(markInFlight: true)
        XCTAssertEqual(firstBatch.count, 2)
        XCTAssertFalse(coord.isInZone(m1.key), "first save is in-flight, state.base is still nil")

        // Direct localRecordDeleted while first save is in flight MUST NOT enqueue or emit a .delete!
        coord.localRecordDeleted(m1.key)
        coord.localRecordDeleted(t1.key)
        XCTAssertNotEqual(coord.pending.pending(m1.key)?.operation, .delete)
        XCTAssertNotEqual(coord.pending.pending(t1.key)?.operation, .delete)

        let secondBatch = coord.outgoingBatch(markInFlight: false)
        let emittedDeletes = secondBatch.filter { if case .delete = $0 { return true }; return false }
        XCTAssertTrue(emittedDeletes.isEmpty, "in-flight library delete must never leave the phone")
    }

    func testSendRefusedOnAuthorizedZoneRemovalClearsPersistedAuthorization() throws {
        let server = InMemorySyncServer()
        let folder = makeFolder()
        let t1 = SyncFixtures.trip("t-refused")
        let m1 = SyncFixtures.media("m-refused", trip: "t-refused")
        let local = InMemorySyncLocalStore([t1, m1])
        let coord = SyncCoordinator(accounts: ownerAccounts, state: try SyncStateStore(folder: folder), database: .privateDatabase, space: .shared, local: local)
        let writer = PhoneSyncWriter(
            coordinator: coord,
            zone: .shared,
            libraryWritePolicy: .stage3(isOwner: true, ownerSharedTripIDs: ["t-refused"])
        )
        writer.shareTrips(["t-refused"], localRecords: Array(local.records.values))
        InMemorySyncDriver(coordinator: coord, server: server).send()

        let dropped = writer.unshareTrips(["t-refused"], remainingSharedTripIDs: [])
        XCTAssertEqual(dropped, [t1.key, m1.key])
        XCTAssertEqual(coord.authorizedZoneRemovals, [t1.key, m1.key])

        let batch = coord.outgoingBatch()
        for item in batch {
            if case .delete(_, _, let change) = item {
                coord.sendRefused(change)
            }
        }
        XCTAssertTrue(coord.pending.isEmpty)
        XCTAssertTrue(coord.authorizedZoneRemovals.isEmpty, "sendRefused must clear authorizedZoneRemovals")
        try coord.flush(force: true)
        let reloaded = try SyncStateStore(folder: folder).loadAuthorizedZoneRemovals()
        XCTAssertTrue(reloaded.isEmpty, "authorized-zone-removals.json must be cleared after sendRefused + flush")
    }

    private func syntheticRecord(of type: SyncRecordType) -> SyncRecord {
        switch type {
        case .circleMeta:
            return SyncRecord(type: .circleMeta, id: "c1", fields: ["ownerAccountID": .string(SyncAccountMap.localAlias), "name": .string("Friends")])
        case .dailyMoment:
            return dailyMoment("dm-new")
        case .dailyReply:
            return SyncRecord(type: .dailyReply, id: "dr1", fields: ["dailyMomentID": .reference("dm1"), "authorAccountID": .string(SyncAccountMap.localAlias), "text": .string("hi")])
        case .dailyReaction:
            return SyncRecord(type: .dailyReaction, id: "dm1:\(SyncAccountMap.localAlias)", fields: ["dailyMomentID": .reference("dm1"), "accountID": .string(SyncAccountMap.localAlias), "emoji": .string("heart")])
        case .trip: return SyncFixtures.trip("t1")
        case .mediaItem: return SyncFixtures.media("m2", trip: "t1")
        case .previewAsset: return preview("m1")
        case .place: return SyncFixtures.place("p1", name: "Spot")
        case .tag: return SyncFixtures.tag("tag1", name: "Tag")
        case .mediaTag: return SyncFixtures.mediaTag(media: "m1", tag: "tag1")
        case .userGroup: return SyncFixtures.group("g1", name: "Group")
        case .userGroupItem: return SyncFixtures.groupItem(group: "g1", media: "m1")
        case .memory: return SyncFixtures.memory("mem2", media: "m1", text: "words")
        case .memoryRevision: return PhoneRuleFixtures.revision("rev1", of: "mem1", by: SyncAccountMap.localAlias)
        case .comment: return SyncFixtures.comment("com1", memory: "mem1", text: "c")
        case .favorite: return SyncFixtures.favorite(media: "m1", on: true)
        case .placeOverride: return PhoneRuleFixtures.placeName(media: "m1", place: "p1")
        case .photoNote: return PhoneRuleFixtures.photoNote("pn1", media: "m1")
        case .placeNote: return PhoneRuleFixtures.placeNote("pl1", placeKey: "spot")
        case .collectionMemory: return PhoneRuleFixtures.chapterNote("cm1", trip: "t1")
        case .person: return SyncRecord(type: .person, id: "per1", fields: ["ownerAccountID": .string(SyncAccountMap.localAlias), "name": .string("Alex")])
        case .peopleGroup: return SyncRecord(type: .peopleGroup, id: "pg1", fields: ["ownerAccountID": .string(SyncAccountMap.localAlias)])
        case .knownPlaceBook: return SyncRecord(type: .knownPlaceBook, id: "kpb1", fields: ["ownerAccountID": .string(SyncAccountMap.localAlias)])
        case .faceObservation: return SyncRecord(type: .faceObservation, id: "fo1", fields: ["ownerAccountID": .string(SyncAccountMap.localAlias)])
        case .memoryStamp: return SyncRecord(type: .memoryStamp, id: "mem1:\(SyncAccountMap.localAlias)", fields: ["memoryID": .reference("mem1"), "accountID": .string(SyncAccountMap.localAlias)])
        case .timeCapsule: return SyncRecord(type: .timeCapsule, id: "tc1", fields: ["authorAccountID": .string(SyncAccountMap.localAlias)])
        case .milestoneDate: return SyncRecord(type: .milestoneDate, id: "ms1", fields: ["title": .string("Day")])
        case .wishlistPlace: return SyncRecord(type: .wishlistPlace, id: "wp1", fields: ["name": .string("Place")])
        case .voiceMemory: return voiceMemory("vm1", media: "m1")
        }
    }
}
