import CloudKit
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// The SwiftData side of sync, with synthetic data and in-memory stores only.
@MainActor
final class SyncModelCodingTests: XCTestCase {
    private let ownerAccount = "_owner0000000000000000000000000001"
    private let partnerAccount = "_partner00000000000000000000000002"
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private var containers: [ModelContainer] = []

    override func tearDown() {
        containers.removeAll()
        super.tearDown()
    }

    private func makeContext() throws -> ModelContext {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        return container.mainContext
    }

    private func store(_ context: ModelContext, account: String, partner: String) -> SwiftDataSyncStore {
        SwiftDataSyncStore(
            context: context,
            accounts: SyncAccountMap(currentAccountID: account, partnerAccountID: partner),
            orphans: SyncOrphanLinks(file: nil)
        )
    }

    /// One of everything that syncs, plus local-only data that must not.
    private func seedLibrary(_ context: ModelContext) throws {
        let city = Place(id: "p-city", name: "Synthetic City", kind: .city, latitude: 0.01, longitude: 0.02, updatedAt: t0)
        let spot = Place(id: "p-spot", name: "Synthetic Spot", kind: .spot, latitude: 0.011, longitude: 0.021, parent: city, updatedAt: t0)
        let trip = Trip(id: "t1", name: "Synthetic trip", startDate: t0, endDate: t0.addingTimeInterval(86_400), updatedAt: t0)
        trip.overrideName = "Renamed trip"
        let item = MediaItem(
            id: "m1", captureDate: t0, latitude: 0.011, longitude: 0.021, width: 4000, height: 3000,
            title: "Synthetic photo", place: spot, trip: trip, updatedAt: t0,
            originalBookmarkData: Data([0xDE, 0xAD]), originalFileName: "IMG_0001.HEIC", originalContentHash: "hash-1",
            localDayKey: "2023-11-14", photosLocalIdentifier: "local-photos-id"
        )
        let memory = Memory(id: "mem1", text: "Synthetic words", authorAccountID: SyncAccountMap.localAlias, createdAt: t0, updatedAt: t0, mediaItem: item)
        let revision = MemoryRevision(id: "rev1", text: "Older words", editedBy: SyncAccountMap.localAlias, editedAt: t0, baseRevision: 1, reason: "edit", memory: memory)
        let comment = Comment(id: "c1", memoryID: "mem1", text: "Synthetic comment", createdAt: t0, updatedAt: t0)
        let reply = Comment(id: "c2", memoryID: "mem1", parentCommentID: "c1", text: "Synthetic reply", createdAt: t0, updatedAt: t0)
        let tag = Tag(id: "tg1", displayName: "Beach", updatedAt: t0)
        let join = MediaTag(id: "m1:tg1", updatedAt: t0, mediaItem: item, tag: tag)
        let favorite = Favorite(isFavorite: true, changedAt: t0, mediaItem: item)
        let override = PlaceOverride(nameOverride: "Our spot", updatedAt: t0, mediaItem: item)
        let group = UserGroup(id: "g1", name: "Synthetic chapter", kind: .chapter, createdAt: t0, updatedAt: t0)
        let groupItem = UserGroupItem(id: "gi1", groupID: "g1", mediaID: "m1", addedAt: t0)
        let note = PhotoNote(id: "n1", mediaID: "m1", text: "Synthetic note", createdAt: t0, status: .ready)
        note.suggestionsData = Data("[]".utf8)
        let placeNote = PlaceNote(id: "pn1", placeName: "Synthetic Spot", text: "Quiet corner", updatedAt: t0, sourceNoteID: "n1")
        let dayMemory = CollectionMemory(id: "cm1", scope: .day, scopeKey: "2023-11-14", text: "A whole day", createdAt: t0, sourceNoteID: "n1")
        let person = Person(id: "person-1", name: "Synthetic Person", hidden: false, createdAt: t0, updatedAt: t0)
        let face = FaceObservation(
            id: "face-1",
            mediaID: "m1",
            rect: (0.125, 0.125, 0.25, 0.25),
            embedding: Data([0xFE, 0xED]),
            cropData: Data([0xCA, 0xFE]),
            quality: 0.875,
            personID: "person-1",
            clusterID: "cluster-1",
            confirmed: true,
            rejectedPersonIDs: "person-9",
            assignmentSource: "user",
            createdAt: t0,
            updatedAt: t0
        )
        let relationsDecision = LocalDecision(
            key: PeopleDecisionKeys.relations,
            value: LibraryDecisions.encode(["person-1": PersonRelation.kind(.me).storedValue])!,
            updatedAt: t0
        )
        let keyFacesDecision = LocalDecision(
            key: PeopleDecisionKeys.keyFaces,
            value: LibraryDecisions.encode(["person-1": "face-1"])!,
            updatedAt: t0
        )
        let groupsData = try JSONEncoder().encode([PeopleGroup(id: "pg-1", name: "Family")])
        let groupsDecision = LocalDecision(
            key: PeopleDecisionKeys.groups,
            value: LibraryDecisions.encode(groupsData)!,
            updatedAt: t0
        )
        let membersData = try JSONEncoder().encode(["pg-1": ["person-1"]])
        let membersDecision = LocalDecision(
            key: PeopleDecisionKeys.groupMembers,
            value: LibraryDecisions.encode(membersData)!,
            updatedAt: t0
        )
        var book = KnownPlaceBook()
        book.add(KnownPlace(id: "kp-1", name: "Synthetic Home", role: .home, centre: GeoPoint(latitude: 0.01, longitude: 0.02), addedAt: t0))
        let knownPlaceDecision = LocalDecision(
            key: KnownPlaceStore.key,
            value: LibraryDecisions.encode(book.encoded())!,
            updatedAt: t0
        )
        let dailyCircle = DailyCircle(
            id: "circle-1",
            zoneName: SyncStateStore.circleZoneName(for: "circle-1"),
            zoneOwnerName: ShareRoleDiscovery.defaultZoneOwnerName,
            isSharedDatabase: false,
            name: "Coffee Friends",
            kind: .group,
            iconGlyph: "cup.and.saucer",
            ownerAccountID: SyncAccountMap.localAlias,
            memberNamesJSON: #"{"local-me":"Me"}"#,
            createdAt: t0,
            updatedAt: t0,
            lastSentAt: t0,
            lastReadAt: t0
        )
        let dailyMoment = DailyMoment(
            id: "dm-1",
            circleID: SyncModelCoding.coupleCircleID,
            authorAccountID: SyncAccountMap.localAlias,
            authorDisplayName: "Me",
            captureDate: t0,
            createdAt: t0,
            updatedAt: t0,
            mediaKind: .photo,
            originalContentHash: "daily-hash-1",
            photosLocalIdentifier: "local-photos-id",
            promotedMediaID: "m1",
            promotedTripID: "t1",
            placeName: "Synthetic Roastery",
            remarkText: "Morning coffee",
            aiPlaceName: "Roastery",
            aiPlaceNote: "Sunny window"
        )
        let dailyReply = DailyReply(
            id: "dr-1",
            dailyMomentID: "dm-1",
            parentReplyID: nil,
            authorAccountID: SyncAccountMap.localAlias,
            authorDisplayName: "Me",
            text: "Looks cozy",
            createdAt: t0,
            updatedAt: t0
        )
        let dailyReaction = DailyReaction(
            dailyMomentID: "dm-1",
            accountID: SyncAccountMap.localAlias,
            isLiked: true,
            changedAt: t0
        )
        let memoryStamp = MemoryStamp(
            memoryID: "mem1",
            accountID: SyncAccountMap.localAlias,
            stampKindRaw: MemoryStampKind.love.rawValue,
            changedAt: t0
        )
        let timeCapsule = TimeCapsule(
            id: "cap-1",
            groupID: "cap-group-1",
            mediaID: "m1",
            tripID: "t1",
            authorAccountID: SyncAccountMap.localAlias,
            title: "For next year",
            text: "Synthetic sealed capsule words",
            unlockDayKey: "2027-11-14",
            sealedAt: t0,
            createdAt: t0,
            updatedAt: t0
        )
        let milestone = MilestoneDate(
            id: MilestoneDate.togetherStartID,
            title: "Together",
            kind: .togetherStart,
            dayKey: "2022-06-15",
            repeatsYearly: true,
            note: "Synthetic milestone note",
            linkedTripID: "t1",
            createdByAccountID: SyncAccountMap.localAlias,
            createdAt: t0,
            updatedAt: t0,
            updatedBy: SyncAccountMap.localAlias
        )
        let wishlistPlace = WishlistPlace(
            id: "wish-1",
            displayName: "Synthetic Harbor",
            cityName: "Synthetic Harbor",
            countryCode: "JP",
            latitude: 0.015,
            longitude: 0.025,
            proposedByAccountID: SyncAccountMap.localAlias,
            reason: "Autumn light",
            visitedAt: t0,
            visitedTripID: "t1",
            createdAt: t0,
            updatedAt: t0,
            updatedBy: SyncAccountMap.localAlias
        )
        let voiceMemory = VoiceMemory(
            id: "voice-1",
            mediaID: "m1",
            authorAccountID: SyncAccountMap.localAlias,
            durationSeconds: 12.5,
            codecRaw: VoiceMemoryRules.defaultCodecRaw,
            byteCount: 48_000,
            audioSHA256: String(repeating: "a", count: 64),
            waveformBins: WaveformBins.normalize(samples: [0.2, 0.8, 0.5]),
            transcript: "Synthetic voice memory words",
            transcriptLocale: "en-US",
            transcriptStatusRaw: VoiceTranscriptState.edited.rawValue,
            createdAt: t0,
            updatedAt: t0
        )
        context.insert(city)
        context.insert(spot)
        context.insert(trip)
        context.insert(item)
        context.insert(memory)
        context.insert(revision)
        context.insert(comment)
        context.insert(reply)
        context.insert(tag)
        context.insert(join)
        context.insert(favorite)
        context.insert(override)
        context.insert(group)
        context.insert(groupItem)
        context.insert(note)
        context.insert(placeNote)
        context.insert(dayMemory)
        context.insert(person)
        context.insert(face)
        context.insert(relationsDecision)
        context.insert(keyFacesDecision)
        context.insert(groupsDecision)
        context.insert(membersDecision)
        context.insert(knownPlaceDecision)
        context.insert(dailyCircle)
        context.insert(dailyMoment)
        context.insert(dailyReply)
        context.insert(dailyReaction)
        context.insert(memoryStamp)
        context.insert(timeCapsule)
        context.insert(milestone)
        context.insert(wishlistPlace)
        context.insert(voiceMemory)
        try context.save()
    }

    private func sorted(_ records: [SyncRecord]) -> [SyncRecord] {
        records.map(\.normalized).sorted { $0.key < $1.key }
    }

    func testEveryRecordRoundTripsThroughAnotherStore() throws {
        let source: ModelContext = try makeContext()
        try seedLibrary(source)
        let sent: [SyncRecord] = try store(source, account: ownerAccount, partner: partnerAccount).allRecords()
        XCTAssertEqual(Set(sent.map(\.type)).count, SyncRecordType.allCases.count - 1, "every type but previews")

        let target: ModelContext = try makeContext()
        let receiver: SwiftDataSyncStore = store(target, account: ownerAccount, partner: partnerAccount)
        for record in sent.reversed() { receiver.apply(record) }
        try receiver.save()
        XCTAssertNil(receiver.lastApplyError)

        let received: [SyncRecord] = try receiver.allRecords()
        XCTAssertEqual(sorted(received), sorted(sent))
    }

    func testOnlySchemaFieldsAreEncoded() throws {
        let context: ModelContext = try makeContext()
        try seedLibrary(context)
        for record in try store(context, account: ownerAccount, partner: partnerAccount).allRecords() {
            XCTAssertEqual(SyncSchema.unknownFields(in: record), [], "\(record.key)")
            for value in record.fields.values {
                XCTAssertNotEqual(value, .data(Data([0xDE, 0xAD])), "bookmarks never leave the Mac")
                XCTAssertNotEqual(value, .data(Data([0xFE, 0xED])), "face embeddings never leave the Mac")
                XCTAssertNotEqual(value, .data(Data([0xCA, 0xFE])), "raw face crops never leave the Mac")
                XCTAssertNotEqual(value, .string("local-photos-id"))
                XCTAssertNotEqual(value, .string("IMG_0001.HEIC"))
                XCTAssertNotEqual(value, .string("Synthetic photo"), "titles are file names and stay on this Mac")
            }
        }
    }

    func testChildrenArrivingFirstAreLinkedWhenTheParentArrives() throws {
        let source: ModelContext = try makeContext()
        try seedLibrary(source)
        let sent: [SyncRecord] = try store(source, account: ownerAccount, partner: partnerAccount).allRecords()
        func one(_ type: SyncRecordType, _ id: String) -> SyncRecord { sent.first { $0.key == SyncRecordKey(type, id) }! }

        let target: ModelContext = try makeContext()
        let receiver: SwiftDataSyncStore = store(target, account: ownerAccount, partner: partnerAccount)
        receiver.apply(one(.memory, "mem1"))
        receiver.apply(one(.mediaItem, "m1"))
        receiver.apply(one(.place, "p-spot"))
        XCTAssertEqual(receiver.record(for: SyncRecordKey(.place, "p-spot"))?["parentID"], .reference("p-city"), "a missing parent is still reported")
        receiver.apply(one(.place, "p-city"))
        receiver.apply(one(.trip, "t1"))
        try receiver.save()

        let item: MediaItem? = try target.fetch(FetchDescriptor<MediaItem>()).first
        XCTAssertEqual(item?.trip?.id, "t1")
        XCTAssertEqual(item?.place?.id, "p-spot")
        XCTAssertEqual(item?.place?.parent?.id, "p-city")
        XCTAssertEqual(item?.memories.map(\.id), ["mem1"])
        XCTAssertEqual(receiver.orphans.waiting(.placeParent, on: "p-city"), [])
    }

    func testThePartnersWordsArriveAsTheirsAndAreNotReorganized() throws {
        let context: ModelContext = try makeContext()
        let receiver: SwiftDataSyncStore = store(context, account: ownerAccount, partner: partnerAccount)
        receiver.apply(SyncRecord(type: .memory, id: "her-mem", fields: [
            "text": .string("Her words"), "authorAccountID": .string(partnerAccount),
            "createdAt": .date(t0), "updatedAt": .date(t0), "revision": .int(1)
        ]))
        receiver.apply(SyncRecord(type: .photoNote, id: "her-note", fields: [
            "mediaID": .reference("m1"), "text": .string("Her note"), "authorAccountID": .string(partnerAccount),
            "createdAt": .date(t0), "updatedAt": .date(t0)
        ]))
        try receiver.save()

        let memory: Memory? = try context.fetch(FetchDescriptor<Memory>()).first
        XCTAssertEqual(memory?.author, .partner)
        XCTAssertEqual(memory?.authorAccountID, partnerAccount)
        let note: PhotoNote? = try context.fetch(FetchDescriptor<PhotoNote>()).first
        XCTAssertEqual(note?.status, .done)
        XCTAssertEqual(note?.authorAccountID, partnerAccount)
    }

    /// Issue #28: her comment and reply arrive as hers, before or after the
    /// memory they belong to, and a deletion from the zone removes them.
    func testThePartnersCommentsArriveAsHersInAnyOrder() throws {
        let context: ModelContext = try makeContext()
        let receiver: SwiftDataSyncStore = store(context, account: ownerAccount, partner: partnerAccount)
        receiver.apply(SyncRecord(type: .comment, id: "her-reply", fields: [
            "memoryID": .reference("mem1"), "parentCommentID": .reference("his-comment"),
            "text": .string("Her reply"), "authorAccountID": .string(partnerAccount),
            "createdAt": .date(t0), "updatedAt": .date(t0)
        ]))
        try receiver.save()
        let reply: Comment? = try context.fetch(FetchDescriptor<Comment>()).first
        XCTAssertEqual(reply?.memoryID, "mem1")
        XCTAssertEqual(reply?.parentCommentID, "his-comment")
        XCTAssertEqual(reply?.authorAccountID, partnerAccount)
        XCTAssertEqual(receiver.record(for: SyncRecordKey(.comment, "her-reply"))?["parentCommentID"], .reference("his-comment"))

        receiver.applyDeletion(SyncRecordKey(.comment, "her-reply"))
        try receiver.save()
        XCTAssertTrue(try context.fetch(FetchDescriptor<Comment>()).isEmpty)
    }

    func testDeletionFromTheZoneNeverRemovesThisMacsOwnPhoto() throws {
        let context: ModelContext = try makeContext()
        try seedLibrary(context)
        let receiver: SwiftDataSyncStore = store(context, account: ownerAccount, partner: partnerAccount)
        XCTAssertEqual(receiver.applyDeletion(SyncRecordKey(.mediaItem, "m1")), [], "nothing left this Mac")
        try receiver.save()
        XCTAssertEqual(try context.fetch(FetchDescriptor<MediaItem>()).count, 1)

        receiver.apply(SyncRecord(type: .mediaItem, id: "shared-1", fields: ["updatedAt": .date(t0), "kindRaw": .string("photo")]))
        try receiver.save()
        XCTAssertEqual(try context.fetch(FetchDescriptor<MediaItem>()).count, 2)
        XCTAssertEqual(receiver.applyDeletion(SyncRecordKey(.mediaItem, "shared-1")), [SyncRecordKey(.mediaItem, "shared-1")])
        try receiver.save()
        XCTAssertEqual(try context.fetch(FetchDescriptor<MediaItem>()).map(\.id), ["m1"])
    }

    /// The other person's photo leaving the zone takes its memories, with
    /// their earlier versions, off this Mac with it, and the store says so,
    /// as it does for a memory: after a restore the sync layer tells that
    /// from a delete made here. A comment stays until its own deletion.
    func testDeletionFromTheZoneSaysWhatLeftWithIt() throws {
        let context: ModelContext = try makeContext()
        try seedLibrary(context)
        let item: MediaItem = try XCTUnwrap(context.fetch(FetchDescriptor<MediaItem>()).first { $0.id == "m1" })
        item.sourceRaw = SyncModelCoding.sharedSourceRaw
        try context.save()
        let receiver: SwiftDataSyncStore = store(context, account: ownerAccount, partner: partnerAccount)

        let left: Set<SyncRecordKey> = receiver.applyDeletion(SyncRecordKey(.mediaItem, "m1"))
        try receiver.save()
        let expected: Set<SyncRecordKey> = [SyncRecordKey(.mediaItem, "m1"), SyncRecordKey(.memory, "mem1"), SyncRecordKey(.memoryRevision, "rev1")]
        XCTAssertEqual(left, expected)
        XCTAssertTrue(try context.fetch(FetchDescriptor<Memory>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<MemoryRevision>()).isEmpty)
        XCTAssertEqual(receiver.applyDeletion(SyncRecordKey(.memory, "mem1")), [], "gone already")
        XCTAssertEqual(receiver.applyDeletion(SyncRecordKey(.comment, "c1")), [SyncRecordKey(.comment, "c1")])

        // The owner's own words on the partner's photo stay without it.
        let mine: ModelContext = try makeContext()
        try seedLibrary(mine)
        let theirs: MediaItem = try XCTUnwrap(mine.fetch(FetchDescriptor<MediaItem>()).first { $0.id == "m1" })
        theirs.sourceRaw = SyncModelCoding.sharedSourceRaw
        theirs.ownerAccountID = partnerAccount
        for memory in theirs.memories { memory.authorAccountID = MomentsAccount.localID }
        try mine.save()
        let keeper: SwiftDataSyncStore = store(mine, account: ownerAccount, partner: partnerAccount)
        keeper.keepsOwnMemoriesWithoutPhoto = true
        let photo: SyncRecord = try XCTUnwrap(keeper.record(for: SyncRecordKey(.mediaItem, "m1")))
        XCTAssertEqual(keeper.applyDeletion(SyncRecordKey(.mediaItem, "m1")), [SyncRecordKey(.mediaItem, "m1")])
        try keeper.save()
        let kept: Memory = try XCTUnwrap(mine.fetch(FetchDescriptor<Memory>()).first)
        XCTAssertNil(kept.mediaItem)
        XCTAssertEqual(kept.mediaID, "m1")
        XCTAssertEqual(kept.revisions.map(\.id), ["rev1"])
        keeper.apply(photo)
        try keeper.save()
        XCTAssertEqual(kept.mediaItem?.id, "m1", "on the photo again when it returns")

        let other: ModelContext = try makeContext()
        try seedLibrary(other)
        let words: SwiftDataSyncStore = store(other, account: ownerAccount, partner: partnerAccount)
        let memoryLeft: Set<SyncRecordKey> = words.applyDeletion(SyncRecordKey(.memory, "mem1"))
        XCTAssertEqual(memoryLeft, [SyncRecordKey(.memory, "mem1"), SyncRecordKey(.memoryRevision, "rev1")])
    }

    /// A tag or place leaves the zone when the other Mac no longer shares a
    /// photo that uses it; this Mac's own photos keep it, and a chapter this
    /// person made stays too. One only the other Mac's photos used goes.
    func testDeletionFromTheZoneKeepsWhatThisMacsOwnPhotosUse() throws {
        let context: ModelContext = try makeContext()
        try seedLibrary(context)
        let theirs = MediaItem(id: "shared-1", captureDate: t0, width: 10, height: 10, title: "", updatedAt: t0)
        theirs.sourceRaw = SyncModelCoding.sharedSourceRaw
        let theirTag = Tag(id: "tg2", displayName: "Theirs", updatedAt: t0)
        context.insert(theirs)
        context.insert(theirTag)
        context.insert(MediaTag(id: "shared-1:tg2", updatedAt: t0, mediaItem: theirs, tag: theirTag))
        // Imports file a photo under city, area and spot.
        let places: [Place] = try context.fetch(FetchDescriptor<Place>())
        let city: Place = try XCTUnwrap(places.first { $0.id == "p-city" })
        let area = Place(id: "p-area", name: "Synthetic Area", kind: .area, latitude: 0.011, longitude: 0.021, parent: city, updatedAt: t0)
        context.insert(area)
        try XCTUnwrap(places.first { $0.id == "p-spot" }).parent = area
        try context.save()
        let receiver: SwiftDataSyncStore = store(context, account: partnerAccount, partner: ownerAccount)

        let gone: [SyncRecordKey] = [
            SyncRecordKey(.tag, "tg1"), SyncRecordKey(.place, "p-spot"), SyncRecordKey(.place, "p-area"),
            SyncRecordKey(.place, "p-city"), SyncRecordKey(.userGroup, "g1"), SyncRecordKey(.tag, "tg2")
        ]
        var left = Set<SyncRecordKey>()
        for key in gone { left.formUnion(receiver.applyDeletion(key)) }
        try receiver.save()
        XCTAssertEqual(left, [SyncRecordKey(.tag, "tg2")], "only what left this Mac is said to have left")

        let tags: [String] = try context.fetch(FetchDescriptor<Tag>()).map(\.id).sorted()
        XCTAssertEqual(tags, ["tg1"], "the tag on this Mac's photo stays; the other Mac's goes")
        let kept: [String] = try context.fetch(FetchDescriptor<Place>()).map(\.id).sorted()
        XCTAssertEqual(kept, ["p-area", "p-city", "p-spot"], "the city stays through its area and spot")
        XCTAssertEqual(try context.fetch(FetchDescriptor<Place>()).first { $0.id == "p-spot" }?.parent?.id, "p-area")
        XCTAssertEqual(try context.fetch(FetchDescriptor<UserGroup>()).map(\.id), ["g1"])
        XCTAssertEqual(try context.fetch(FetchDescriptor<MediaItem>()).first { $0.id == "m1" }?.tags.map(\.id), ["tg1"])
    }

    /// A preview is only a file here: its deletion says it left when the
    /// file was here, and nothing once it is gone.
    func testAPreviewDeletionSaysItLeftOnlyWhenItsFileWasHere() throws {
        let context: ModelContext = try makeContext()
        let folder: URL = FileManager.default.temporaryDirectory
            .appending(path: "moments-previews-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = SharedPreviewFiles(folder: folder)
        let receiver = SwiftDataSyncStore(
            context: context,
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            orphans: SyncOrphanLinks(file: nil),
            previews: files
        )
        _ = try files.write(Data([1, 2, 3]), mediaID: "shared-1")
        let key = SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: "shared-1"))
        XCTAssertNotNil(receiver.record(for: key))

        XCTAssertEqual(receiver.applyDeletion(key), [key])
        XCTAssertNil(files.data(mediaID: "shared-1"))
        XCTAssertNil(receiver.record(for: key))
        XCTAssertEqual(receiver.applyDeletion(key), [], "gone already")
    }

    /// The same file she joined to his trip was his photo in the zone. When
    /// it leaves the zone, her copy stays and is hers again.
    func testHerOwnFileLeavingTheZoneIsHersAgain() throws {
        let context: ModelContext = try makeContext()
        try seedLibrary(context)
        let item: MediaItem = try XCTUnwrap(context.fetch(FetchDescriptor<MediaItem>()).first { $0.id == "m1" })
        item.ownerAccountID = ownerAccount
        try context.save()
        let receiver: SwiftDataSyncStore = store(context, account: partnerAccount, partner: ownerAccount)

        XCTAssertEqual(receiver.applyDeletion(SyncRecordKey(.mediaItem, "m1")), [], "nothing left this Mac")
        try receiver.save()

        let kept: MediaItem? = try context.fetch(FetchDescriptor<MediaItem>()).first { $0.id == "m1" }
        XCTAssertNotNil(kept)
        XCTAssertNil(kept?.ownerAccountID, "this Mac's person owns it again")
        XCTAssertEqual(kept?.memories.map(\.id), ["mem1"], "with what was written on it")
    }

    /// On her Mac his shared trip is deleted and his photo taken out of it
    /// (a merge the wrong way round, say). Reconcile puts both back in
    /// SwiftData and sends nothing, so his Mac keeps them.
    func testHerMacPutsBackHisTripAndPhotoThroughSwiftData() throws {
        let server = InMemorySyncServer()
        let hisContext: ModelContext = try makeContext()
        try seedLibrary(hisContext)
        let herContext: ModelContext = try makeContext()
        let folder = FileManager.default.temporaryDirectory.appending(path: "moments-sync-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let his: SwiftDataSyncStore = store(hisContext, account: ownerAccount, partner: partnerAccount)
        let hers: SwiftDataSyncStore = store(herContext, account: partnerAccount, partner: ownerAccount)
        let hisSync = SyncCoordinator(accounts: his.accounts, state: try SyncStateStore(folder: folder.appending(path: "his")), database: .privateDatabase, local: his)
        let herSync = SyncCoordinator(accounts: hers.accounts, state: try SyncStateStore(folder: folder.appending(path: "hers")), database: .sharedDatabase, local: hers)
        let hisRecords: [SyncRecord] = try his.allRecords()
        hisSync.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: hisRecords))
        InMemorySyncDriver(coordinator: hisSync, server: server).send()
        InMemorySyncDriver(coordinator: herSync, server: server).fetch()
        try hers.save()

        let photo: MediaItem = try XCTUnwrap(herContext.fetch(FetchDescriptor<MediaItem>()).first)
        photo.trip = nil
        photo.tripID = nil
        photo.updatedAt = t0.addingTimeInterval(120)
        let trip: Trip = try XCTUnwrap(herContext.fetch(FetchDescriptor<Trip>()).first)
        herContext.delete(trip)
        try herContext.save()

        let herRecords: [SyncRecord] = try hers.allRecords()
        herSync.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips([]), records: herRecords))
        herSync.reconcile(localRecords: herRecords)
        try hers.save()

        XCTAssertTrue(herSync.pending.isEmpty, "nothing of his is changed or deleted from her Mac")
        let trips: [String] = try herContext.fetch(FetchDescriptor<Trip>()).map(\.id)
        XCTAssertEqual(trips, ["t1"])
        let back: MediaItem? = try herContext.fetch(FetchDescriptor<MediaItem>()).first
        XCTAssertEqual(back?.tripID, "t1")
        XCTAssertEqual(back?.trip?.id, "t1")
    }

    /// The whole path on SwiftData: his Mac shares one trip, hers receives
    /// it, she writes a memory, he receives it under her name.
    func testTwoMacsShareATripThroughSwiftData() throws {
        try shareATripBetweenTwoMacs(transport: { (record: SyncRecord, _: String) -> SyncRecord in record })
    }

    /// The same, with every save going through the app's CloudKit encoding
    /// (a real `CKRecord`, no container) and coming back as CloudKit hands it
    /// out: named by its record name.
    func testTwoMacsShareATripThroughCloudKitRecords() throws {
        let zone = CKRecordZone.ID(zoneName: "moments-shared", ownerName: CKCurrentUserDefaultName)
        try shareATripBetweenTwoMacs(transport: { (record: SyncRecord, name: String) -> SyncRecord in
            let ckRecord: CKRecord = CloudKitRecordCoding.ckRecord(
                from: record, recordName: name, zoneID: zone, systemFields: nil,
                assetFile: { (_: SyncAssetRef) -> URL? in nil }
            )
            XCTAssertEqual(ckRecord.recordID.recordName, name)
            return CloudKitRecordCoding.syncRecord(from: ckRecord, storeAsset: { (_: URL) -> SyncAssetRef? in nil }) ?? record
        })
    }

    private func shareATripBetweenTwoMacs(transport: @escaping (SyncRecord, String) -> SyncRecord) throws {
        let server = InMemorySyncServer()
        let hisContext: ModelContext = try makeContext()
        try seedLibrary(hisContext)
        hisContext.insert(Trip(id: "t-private", name: "Private trip", updatedAt: t0))
        hisContext.insert(MediaItem(id: "m-private", title: "Private photo", tripID: "t-private", updatedAt: t0))
        try hisContext.save()
        let herContext: ModelContext = try makeContext()

        let folder = FileManager.default.temporaryDirectory.appending(path: "moments-sync-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let his: SwiftDataSyncStore = store(hisContext, account: ownerAccount, partner: partnerAccount)
        let hers: SwiftDataSyncStore = store(herContext, account: partnerAccount, partner: ownerAccount)
        let hisSync = SyncCoordinator(
            accounts: his.accounts,
            state: try SyncStateStore(folder: folder.appending(path: "his")),
            database: .privateDatabase,
            local: his
        )
        let herSync = SyncCoordinator(
            accounts: hers.accounts,
            state: try SyncStateStore(folder: folder.appending(path: "hers")),
            database: .sharedDatabase,
            local: hers
        )
        let hisDriver = InMemorySyncDriver(coordinator: hisSync, server: server, transport: transport)
        let herDriver = InMemorySyncDriver(coordinator: herSync, server: server, transport: transport)

        let hisRecords: [SyncRecord] = try his.allRecords()
        hisSync.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips(["t1"]), records: hisRecords))
        hisDriver.send()
        herDriver.fetch()
        try hers.save()

        let herTrips: [String] = try herContext.fetch(FetchDescriptor<Trip>()).map(\.id)
        XCTAssertEqual(herTrips, ["t1"])
        let herPhotos: [MediaItem] = try herContext.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(herPhotos.map(\.id), ["m1"])
        XCTAssertEqual(herPhotos.first?.sourceRaw, SyncModelCoding.sharedSourceRaw)
        XCTAssertNil(herPhotos.first?.originalBookmarkData)
        XCTAssertEqual(herPhotos.first?.trip?.id, "t1")
        XCTAssertEqual(herPhotos.first?.memories.first?.author, .partner)
        XCTAssertFalse(herPhotos.first?.isFavorite ?? true, "his favorite is not hers")

        let photo: MediaItem = herPhotos[0]
        herContext.insert(Memory(id: "her-mem", text: "Her words", authorAccountID: SyncAccountMap.localAlias, createdAt: t0, updatedAt: t0.addingTimeInterval(60), mediaItem: photo))
        try herContext.save()
        herSync.reconcile(localRecords: try hers.allRecords())
        XCTAssertEqual(herSync.pending.count, 1, "only her new memory goes out")
        herDriver.send()
        hisDriver.fetch()
        try his.save()

        let hisView: Memory? = try hisContext.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "her-mem" })).first
        XCTAssertEqual(hisView?.text, "Her words")
        XCTAssertEqual(hisView?.author, .partner)
        XCTAssertEqual(hisView?.mediaItem?.id, "m1")

        hisSync.reconcile(localRecords: try his.allRecords())
        herSync.reconcile(localRecords: try hers.allRecords())
        XCTAssertTrue(hisSync.pending.isEmpty, "received records are not sent back")
        XCTAssertTrue(herSync.pending.isEmpty)
    }

    func testDailyRecordsPreserveLocalOnlyFieldsAndApplyDeletions() throws {
        let context: ModelContext = try makeContext()
        let existingCircle = DailyCircle(
            id: "circle-1",
            zoneName: SyncStateStore.circleZoneName(for: "circle-1"),
            zoneOwnerName: "_owner",
            isSharedDatabase: true,
            name: "Old Name",
            ownerAccountID: ownerAccount,
            createdAt: t0,
            updatedAt: t0,
            lastSentAt: t0.addingTimeInterval(30),
            lastReadAt: t0.addingTimeInterval(45)
        )
        let existingMoment = DailyMoment(
            id: "dm-1",
            circleID: "circle-1",
            authorAccountID: ownerAccount,
            authorDisplayName: "Owner",
            createdAt: t0,
            updatedAt: t0,
            photosLocalIdentifier: "keep-local-photo-id",
            promotedMediaID: "keep-media-id",
            promotedTripID: "keep-trip-id",
            remarkText: "Old remark"
        )
        context.insert(existingCircle)
        context.insert(existingMoment)
        try context.save()

        let receiver: SwiftDataSyncStore = store(context, account: partnerAccount, partner: ownerAccount)
        receiver.apply(SyncRecord(type: .circleMeta, id: "circle-1", fields: [
            "name": .string("Updated Name"),
            "kindRaw": .string("group"),
            "iconGlyph": .string("sparkles"),
            "ownerAccountID": .string(ownerAccount),
            "memberNamesJSON": .string(#"{"_owner":"Owner"}"#),
            "createdAt": .date(t0),
            "updatedAt": .date(t0.addingTimeInterval(60))
        ]))
        receiver.apply(SyncRecord(type: .dailyMoment, id: "dm-1", fields: [
            "authorAccountID": .string(ownerAccount),
            "authorDisplayName": .string("Owner"),
            "createdAt": .date(t0),
            "updatedAt": .date(t0.addingTimeInterval(60)),
            "mediaKindRaw": .string("photo"),
            "remarkText": .string("Updated remark")
        ]))
        receiver.apply(SyncRecord(type: .dailyReply, id: "dr-1", fields: [
            "dailyMomentID": .reference("dm-1"),
            "authorAccountID": .string(ownerAccount),
            "authorDisplayName": .string("Owner"),
            "text": .string("Reply"),
            "createdAt": .date(t0),
            "updatedAt": .date(t0)
        ]))
        receiver.apply(SyncRecord(type: .dailyReaction, id: "dm-1:\(ownerAccount)", fields: [
            "dailyMomentID": .reference("dm-1"),
            "accountID": .string(ownerAccount),
            "isLiked": .bool(true),
            "changedAt": .date(t0)
        ]))
        try receiver.save()

        let updatedCircle = try XCTUnwrap(context.fetch(FetchDescriptor<DailyCircle>()).first)
        XCTAssertEqual(updatedCircle.name, "Updated Name")
        XCTAssertEqual(updatedCircle.zoneOwnerName, "_owner")
        XCTAssertTrue(updatedCircle.isSharedDatabase)
        XCTAssertEqual(updatedCircle.lastSentAt, t0.addingTimeInterval(30))
        XCTAssertEqual(updatedCircle.lastReadAt, t0.addingTimeInterval(45))

        let updatedMoment = try XCTUnwrap(context.fetch(FetchDescriptor<DailyMoment>()).first)
        XCTAssertEqual(updatedMoment.remarkText, "Updated remark")
        XCTAssertEqual(updatedMoment.circleID, "circle-1")
        XCTAssertEqual(updatedMoment.photosLocalIdentifier, "keep-local-photo-id")
        XCTAssertEqual(updatedMoment.promotedMediaID, "keep-media-id")
        XCTAssertEqual(updatedMoment.promotedTripID, "keep-trip-id")

        XCTAssertEqual(receiver.applyDeletion(SyncRecordKey(.dailyReaction, "dm-1:\(ownerAccount)")), [SyncRecordKey(.dailyReaction, "dm-1:\(ownerAccount)")])
        XCTAssertEqual(receiver.applyDeletion(SyncRecordKey(.dailyReply, "dr-1")), [SyncRecordKey(.dailyReply, "dr-1")])
        XCTAssertEqual(receiver.applyDeletion(SyncRecordKey(.dailyMoment, "dm-1")), [SyncRecordKey(.dailyMoment, "dm-1")])
        XCTAssertEqual(receiver.applyDeletion(SyncRecordKey(.circleMeta, "circle-1")), [SyncRecordKey(.circleMeta, "circle-1")])
        try receiver.save()

        XCTAssertTrue(try context.fetch(FetchDescriptor<DailyCircle>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<DailyMoment>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<DailyReply>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<DailyReaction>()).isEmpty)
    }

    func testDefaultMediaAndMemoryOmitV13OptionalFieldsOnWire() throws {
        let context = try makeContext()
        try seedLibrary(context)
        let records = try store(context, account: ownerAccount, partner: partnerAccount).allRecords()

        let media = try XCTUnwrap(records.first { $0.key == SyncRecordKey(.mediaItem, "m1") })
        XCTAssertNil(media.fields["dailySourceJSON"], "ordinary MediaItem must omit dailySourceJSON to stay byte-identical to format1")

        let memory = try XCTUnwrap(records.first { $0.key == SyncRecordKey(.memory, "mem1") })
        XCTAssertNil(memory.fields["sealedUntilBothWritten"], "ordinary Memory must omit sealedUntilBothWritten to stay byte-identical to format1")

        let explicitlyFalse = Memory(
            id: "mem-unsealed-false",
            text: "Plain words",
            authorAccountID: SyncAccountMap.localAlias,
            createdAt: t0,
            updatedAt: t0,
            sealedUntilBothWritten: false
        )
        XCTAssertNil(SyncModelCoding.record(explicitlyFalse).fields["sealedUntilBothWritten"])
    }

    func testV13ExtendedFieldsRoundTripAndUnsealThroughStoreAndCloudKit() throws {
        let source = try makeContext()
        let promotedSource = PromotedDailySource(
            authorDisplayName: "A-Jie",
            circleName: "Coffee Friends",
            circleKindRaw: "group",
            publishedAtMs: PromotedDailySource.timestampMs(t0),
            remarkText: "Morning espresso",
            friendReplies: [
                PromotedDailyReplySnapshot(id: "r1", authorDisplayName: "Lin", text: "Looks great", createdAtMs: PromotedDailySource.timestampMs(t0) + 1_000)
            ],
            sourceDailyMomentID: "dm-origin"
        )
        let expectedJSON = try XCTUnwrap(promotedSource.encodedJSON())

        let item = MediaItem(
            id: "m-promoted",
            captureDate: t0,
            width: 800,
            height: 600,
            updatedAt: t0,
            dailySourceJSON: expectedJSON
        )
        let sealed = Memory(
            id: "mem-sealed",
            text: "Blind box words",
            authorAccountID: SyncAccountMap.localAlias,
            createdAt: t0,
            updatedAt: t0,
            mediaItem: item,
            sealedUntilBothWritten: true
        )
        source.insert(item)
        source.insert(sealed)
        try source.save()

        let sender = store(source, account: ownerAccount, partner: partnerAccount)
        let mediaRecord = try XCTUnwrap(sender.record(for: SyncRecordKey(.mediaItem, "m-promoted")))
        let memoryRecord = try XCTUnwrap(sender.record(for: SyncRecordKey(.memory, "mem-sealed")))
        XCTAssertEqual(mediaRecord.string("dailySourceJSON"), expectedJSON)
        XCTAssertEqual(memoryRecord.bool("sealedUntilBothWritten"), true)
        XCTAssertEqual(SyncSchema.unknownFields(in: mediaRecord), [])
        XCTAssertEqual(SyncSchema.unknownFields(in: memoryRecord), [])

        // Verify CloudKit coding in both `.shared` (plaintext) and `.own` (encrypted).
        let sharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let ownZone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        for (space, zoneID) in [(SyncSpace.shared, sharedZone), (SyncSpace.own, ownZone)] {
            let ckMedia = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
                from: mediaRecord, space: space, recordName: "m-promoted", zoneID: zoneID, systemFields: nil, assetFile: { _ in nil }
            ))
            let decodedMedia = try XCTUnwrap(CloudKitRecordCoding.syncRecord(from: ckMedia, expectedSpace: space, storeAsset: { _, _, _ in nil }))
            XCTAssertEqual(decodedMedia.string("dailySourceJSON"), expectedJSON)

            let ckMemory = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
                from: memoryRecord, space: space, recordName: "mem-sealed", zoneID: zoneID, systemFields: nil, assetFile: { _ in nil }
            ))
            let decodedMemory = try XCTUnwrap(CloudKitRecordCoding.syncRecord(from: ckMemory, expectedSpace: space, storeAsset: { _, _, _ in nil }))
            XCTAssertEqual(decodedMemory.bool("sealedUntilBothWritten"), true)
        }

        // Apply onto receiver store and verify round-trip + unseal.
        let target = try makeContext()
        let receiver = store(target, account: partnerAccount, partner: ownerAccount)
        receiver.apply(mediaRecord)
        receiver.apply(memoryRecord)
        try receiver.save()

        let receivedItem = try XCTUnwrap(try target.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "m-promoted" })).first)
        XCTAssertEqual(receivedItem.dailySourceJSON, expectedJSON)
        let receivedMemory = try XCTUnwrap(try target.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "mem-sealed" })).first)
        XCTAssertEqual(receivedMemory.sealedUntilBothWritten, true)
        XCTAssertTrue(receivedMemory.isSealedUntilBothWritten)

        // Unsealing clears `sealedUntilBothWritten` back to nil on receiver.
        sealed.sealedUntilBothWritten = false
        sealed.updatedAt = t0.addingTimeInterval(60)
        try source.save()
        let unsealedRecord = try XCTUnwrap(sender.record(for: SyncRecordKey(.memory, "mem-sealed")))
        XCTAssertNil(unsealedRecord.fields["sealedUntilBothWritten"])
        receiver.apply(unsealedRecord)
        try receiver.save()
        let updatedMemory = try XCTUnwrap(try target.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == "mem-sealed" })).first)
        XCTAssertNil(updatedMemory.sealedUntilBothWritten)
        XCTAssertFalse(updatedMemory.isSealedUntilBothWritten)
    }

    func testCapsuleOpenedIDsDecisionSyncsInOwnPeopleGroupWithMonotonicUnionAndFlagGate() throws {
        let source = try makeContext()
        let encodedA = try XCTUnwrap(CrossDeviceSyncKeys.encodeStringSet(["cap-a"]))
        source.insert(LocalDecision(
            key: CrossDeviceSyncKeys.capsuleOpenedIDsKey,
            value: try XCTUnwrap(LibraryDecisions.encode(encodedA)),
            updatedAt: t0
        ))
        // Unrelated decision must coexist without interference.
        source.insert(LocalDecision(
            key: CrossDeviceSyncKeys.recentReadActivityIDs,
            value: try XCTUnwrap(LibraryDecisions.encode(try XCTUnwrap(CrossDeviceSyncKeys.encodeStringSet(["act-1"])))),
            updatedAt: t0
        ))
        try source.save()

        // Flag OFF: zero openedIDs record emitted; unrelated decision still emitted.
        let storeOff = SwiftDataSyncStore(
            context: source,
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            orphans: SyncOrphanLinks(file: nil),
            coupleRitualsEnabled: { false }
        )
        XCTAssertNil(storeOff.record(for: SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.capsuleOpenedIDsRecordID)))
        XCTAssertNotNil(storeOff.record(for: SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.syncedDecisionRecordID(forKey: CrossDeviceSyncKeys.recentReadActivityIDs))))

        // Flag ON: encoded as encrypted OwnPeopleGroup decision envelope.
        let storeOn = SwiftDataSyncStore(
            context: source,
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            orphans: SyncOrphanLinks(file: nil),
            coupleRitualsEnabled: { true }
        )
        let openedRecord = try XCTUnwrap(storeOn.record(for: SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.capsuleOpenedIDsRecordID)))
        XCTAssertEqual(openedRecord.string("memberPersonIDs"), #"["cap-a"]"#)

        // Target device already opened `cap-b`.
        let target = try makeContext()
        let encodedB = try XCTUnwrap(CrossDeviceSyncKeys.encodeStringSet(["cap-b"]))
        target.insert(LocalDecision(
            key: CrossDeviceSyncKeys.capsuleOpenedIDsKey,
            value: try XCTUnwrap(LibraryDecisions.encode(encodedB)),
            updatedAt: t0
        ))
        try target.save()

        // Flag OFF receiver ignores incoming openedIDs envelope and deletions.
        let receiverOff = SwiftDataSyncStore(
            context: target,
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            orphans: SyncOrphanLinks(file: nil),
            coupleRitualsEnabled: { false }
        )
        receiverOff.apply(openedRecord)
        try receiverOff.save()
        let decisionKey = CrossDeviceSyncKeys.capsuleOpenedIDsKey
        let rowWhileOff = try XCTUnwrap(try target.fetch(FetchDescriptor<LocalDecision>(predicate: #Predicate { $0.key == decisionKey })).first)
        XCTAssertEqual(CrossDeviceSyncKeys.decodeStringSet(LibraryDecisions.decode(rowWhileOff.value)), ["cap-b"])
        XCTAssertTrue(receiverOff.applyDeletion(SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.capsuleOpenedIDsRecordID)).isEmpty)

        // Flag ON receiver monotonically unions `cap-a` + `cap-b` -> `["cap-a", "cap-b"]`.
        let receiverOn = SwiftDataSyncStore(
            context: target,
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            orphans: SyncOrphanLinks(file: nil),
            coupleRitualsEnabled: { true }
        )
        receiverOn.apply(openedRecord)
        try receiverOn.save()
        let rowWhileOn = try XCTUnwrap(try target.fetch(FetchDescriptor<LocalDecision>(predicate: #Predicate { $0.key == decisionKey })).first)
        XCTAssertEqual(CrossDeviceSyncKeys.decodeStringSet(LibraryDecisions.decode(rowWhileOn.value)), ["cap-a", "cap-b"])

        // MemoryStamp & TimeCapsule incremental SyncLibrarySnapshot reread + deletion work cleanly.
        let stamp = MemoryStamp(memoryID: "mem1", accountID: SyncAccountMap.localAlias, stampKindRaw: MemoryStampKind.hug.rawValue, changedAt: t0)
        let capsule = TimeCapsule(id: "cap-snap", text: "Later", unlockDayKey: "2027-05-01", sealedAt: t0, createdAt: t0, updatedAt: t0)
        target.insert(stamp)
        target.insert(capsule)
        try target.save()
        let allAfter = try receiverOn.allRecords()
        XCTAssertTrue(allAfter.contains { $0.key == SyncRecordKey(.memoryStamp, stamp.id) })
        XCTAssertTrue(allAfter.contains { $0.key == SyncRecordKey(.timeCapsule, capsule.id) })
        XCTAssertEqual(receiverOn.applyDeletion(SyncRecordKey(.memoryStamp, stamp.id)), [SyncRecordKey(.memoryStamp, stamp.id)])
        XCTAssertEqual(receiverOn.applyDeletion(SyncRecordKey(.timeCapsule, capsule.id)), [SyncRecordKey(.timeCapsule, capsule.id)])
        try receiverOn.save()
        XCTAssertTrue(try target.fetch(FetchDescriptor<MemoryStamp>()).isEmpty)
        XCTAssertTrue(try target.fetch(FetchDescriptor<TimeCapsule>()).isEmpty)
    }

    func testApplyTimeCapsuleRejectsMalformedUnlockDayKeyAndPreservesImmutableFields() throws {
        for scale in [false, true] {
            let context = try makeContext()
            let receiver = SwiftDataSyncStore(
                context: context,
                accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
                orphans: SyncOrphanLinks(file: nil),
                coupleRitualsEnabled: { true },
                scaleEnabled: { scale }
            )

            // 1) Missing, empty, whitespace, and malformed unlockDayKey must all be rejected on insert.
            let invalidUnlockKeys: [String?] = [nil, "", "   ", "not-a-date", "2027-13-40", "2027-1-1"]
            for (index, badKey) in invalidUnlockKeys.enumerated() {
                var fields: [String: SyncValue] = [
                    "authorAccountID": .string(partnerAccount),
                    "text": .string("Should never insert"),
                    "sealedAt": .date(t0),
                    "createdAt": .date(t0),
                    "updatedAt": .date(t0),
                ]
                if let badKey { fields["unlockDayKey"] = .string(badKey) }
                let badRecord = SyncRecord(type: .timeCapsule, id: "cap-bad-\(index)", fields: fields)
                XCTAssertFalse(receiver.applyCheckingPresence(badRecord), "scale=\(scale) badKey=\(String(describing: badKey))")
            }
            try receiver.save()
            XCTAssertTrue(try context.fetch(FetchDescriptor<TimeCapsule>()).isEmpty)

            // 2) Valid insert populates immutable fields and stays sealed.
            let validInsert = SyncRecord(type: .timeCapsule, id: "cap-valid", fields: [
                "groupID": .string("grp-original"),
                "mediaID": .reference("m-private"),
                "tripID": .reference("t1"),
                "authorAccountID": .string(partnerAccount),
                "title": .string("Original Title"),
                "text": .string("Sealed letter"),
                "unlockDayKey": .string("2027-11-14"),
                "sealedAt": .date(t0),
                "createdAt": .date(t0),
                "updatedAt": .date(t0),
            ])
            XCTAssertTrue(receiver.applyCheckingPresence(validInsert))
            try receiver.save()

            // 3) Malformed/empty unlockDayKey update must NOT unseal, and omitted/mutated immutable fields must be preserved.
            let t1 = t0.addingTimeInterval(300)
            let hostileUpdate = SyncRecord(type: .timeCapsule, id: "cap-valid", fields: [
                "tripID": .reference("t2"),
                "authorAccountID": .string(ownerAccount),
                "title": .string("Updated Title"),
                "text": .string("Updated sealed letter"),
                "unlockDayKey": .string(""),
                "sealedAt": .date(t1),
                "createdAt": .date(t1),
                "updatedAt": .date(t1),
            ])
            XCTAssertTrue(receiver.applyCheckingPresence(hostileUpdate))
            try receiver.save()

            let saved = try XCTUnwrap(try context.fetch(FetchDescriptor<TimeCapsule>()).first)
            XCTAssertEqual(saved.unlockDayKey, "2027-11-14", "empty unlockDayKey update must not unseal capsule")
            XCTAssertEqual(saved.mediaID, "m-private", "omitted mediaID on update must not turn private capsule standalone")
            XCTAssertEqual(saved.groupID, "grp-original", "immutable groupID must be preserved on update")
            XCTAssertEqual(saved.authorAccountID, partnerAccount, "immutable authorAccountID must be preserved on update")
            XCTAssertEqual(saved.createdAt, t0, "immutable createdAt must be preserved on update")
            XCTAssertEqual(saved.title, "Updated Title")
            XCTAssertEqual(saved.text, "Updated sealed letter")
            XCTAssertEqual(saved.tripID, "t2")
            XCTAssertEqual(saved.sealedAt, t1)

            var utc = Calendar(identifier: .gregorian)
            utc.timeZone = TimeZone(secondsFromGMT: 0)!
            let sealedState = TimeCapsuleRules.evaluate(
                unlockDay: CalendarDay(isoString: saved.unlockDayKey),
                sealedAt: saved.sealedAt,
                isOpened: false,
                author: .partner,
                viewer: .me,
                now: t1,
                calendar: utc
            )
            XCTAssertFalse(sealedState.isBodyVisible, "capsule must remain sealed after malformed update")
        }
    }

    func testUnsealingMemoryClearsCloudKitChangedKeysInSharedAndOwnAndConcurrentMerge() throws {
        let source = try makeContext()
        let item = MediaItem(id: "m-unseal", captureDate: t0, width: 640, height: 480, updatedAt: t0)
        let sealed = Memory(
            id: "mem-unseal-ck",
            text: "Surprise letter",
            authorAccountID: SyncAccountMap.localAlias,
            createdAt: t0,
            updatedAt: t0,
            mediaItem: item,
            sealedUntilBothWritten: true
        )
        source.insert(item)
        source.insert(sealed)
        try source.save()

        let sender = store(source, account: ownerAccount, partner: partnerAccount)
        let sealedRecord = try XCTUnwrap(sender.record(for: SyncRecordKey(.memory, "mem-unseal-ck")))
        XCTAssertEqual(sealedRecord.bool("sealedUntilBothWritten"), true)

        sealed.sealedUntilBothWritten = false
        sealed.updatedAt = t0.addingTimeInterval(60)
        try source.save()
        let unsealedRecord = try XCTUnwrap(sender.record(for: SyncRecordKey(.memory, "mem-unseal-ck")))
        XCTAssertNil(unsealedRecord.fields["sealedUntilBothWritten"])

        let sharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let ownZone = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)

        // 1. `.shared` zone: rehydrating from sealed systemFields marks `sealedUntilBothWritten` in changedKeys with nil value.
        let ckSealedShared = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: sealedRecord, space: .shared, recordName: "mem-unseal-ck", zoneID: sharedZone, systemFields: nil, assetFile: { _ in nil }
        ))
        let sharedSystemFields = CloudKitRecordCoding.encodeSystemFields(ckSealedShared)
        let ckUnsealedShared = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: unsealedRecord, space: .shared, recordName: "mem-unseal-ck", zoneID: sharedZone, systemFields: sharedSystemFields, assetFile: { _ in nil }
        ))
        XCTAssertTrue(ckUnsealedShared.changedKeys().contains("sealedUntilBothWritten"))
        XCTAssertNil(ckUnsealedShared["sealedUntilBothWritten"])
        let decodedShared = try XCTUnwrap(CloudKitRecordCoding.syncRecord(
            from: ckUnsealedShared, expectedSpace: .shared, storeAsset: { _, _, _ in nil }
        ))
        XCTAssertNil(decodedShared.fields["sealedUntilBothWritten"])

        // 2. `.own` zone: rehydrating from sealed systemFields marks `sealedUntilBothWritten` in encryptedValues.changedKeys with nil value.
        let ckSealedOwn = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: sealedRecord, space: .own, recordName: "mem-unseal-ck", zoneID: ownZone, systemFields: nil, assetFile: { _ in nil }
        ))
        let ownSystemFields = CloudKitRecordCoding.encodeSystemFields(ckSealedOwn)
        let ckUnsealedOwn = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: unsealedRecord, space: .own, recordName: "mem-unseal-ck", zoneID: ownZone, systemFields: ownSystemFields, assetFile: { _ in nil }
        ))
        XCTAssertTrue(ckUnsealedOwn.encryptedValues.changedKeys().contains("sealedUntilBothWritten"))
        XCTAssertNil(ckUnsealedOwn.encryptedValues["sealedUntilBothWritten"])
        let decodedOwn = try XCTUnwrap(CloudKitRecordCoding.syncRecord(
            from: ckUnsealedOwn, expectedSpace: .own, storeAsset: { _, _, _ in nil }
        ))
        XCTAssertNil(decodedOwn.fields["sealedUntilBothWritten"])

        // 3. Concurrent three-way merge clears `sealedUntilBothWritten` and marks needsUpload = true.
        let merged = SyncMerger.merge(base: sealedRecord, local: unsealedRecord, server: sealedRecord)
        XCTAssertNil(merged.merged.fields["sealedUntilBothWritten"])
        XCTAssertTrue(merged.needsUpload)
    }

    func testPartnerCannotOverwriteOrInjectDailySourceJSONOnOwnersMediaItems() throws {
        let originalJSON = try XCTUnwrap(PromotedDailySource(
            authorDisplayName: "A-Jie",
            circleName: "Coffee Friends",
            circleKindRaw: "group",
            publishedAtMs: PromotedDailySource.timestampMs(t0),
            remarkText: "Original provenance",
            sourceDailyMomentID: "dm-orig"
        ).encodedJSON())
        let forgedJSON = try XCTUnwrap(PromotedDailySource(
            authorDisplayName: "Forged",
            circleName: "Fake Circle",
            circleKindRaw: "group",
            publishedAtMs: PromotedDailySource.timestampMs(t0),
            remarkText: "Forged provenance",
            sourceDailyMomentID: "dm-forged"
        ).encodedJSON())

        // Seed owner's Mac store with:
        // (1) an own promoted copy (`sourceRaw == "shared"`, `dailySourceJSON == originalJSON`),
        // (2) an own ordinary local-original photo (`sourceRaw == "file"`, `dailySourceJSON == nil`),
        // (3) an own synced zone copy awaiting 1.0.2 -> 1.1.0 backfill (`sourceRaw == "shared"`, `dailySourceJSON == nil`).
        let ownerContext = try makeContext()
        let trip = Trip(id: "t-guard", name: "Shared Trip", startDate: t0, endDate: t0, updatedAt: t0)
        let promotedItem = MediaItem(
            id: "m-owner-promoted",
            captureDate: t0,
            width: 800,
            height: 600,
            source: .file,
            trip: trip,
            updatedAt: t0,
            updatedBy: MomentsAccount.localID,
            dailySourceJSON: originalJSON
        )
        promotedItem.sourceRaw = SyncModelCoding.sharedSourceRaw
        promotedItem.ownerAccountID = MomentsAccount.localID

        let ordinaryItem = MediaItem(
            id: "m-owner-ordinary",
            captureDate: t0,
            width: 800,
            height: 600,
            source: .file,
            trip: trip,
            updatedAt: t0,
            updatedBy: MomentsAccount.localID,
            dailySourceJSON: nil
        )
        ordinaryItem.ownerAccountID = MomentsAccount.localID

        let backfillItem = MediaItem(
            id: "m-owner-backfill",
            captureDate: t0,
            width: 800,
            height: 600,
            source: .file,
            trip: trip,
            updatedAt: t0,
            updatedBy: MomentsAccount.localID,
            dailySourceJSON: nil
        )
        backfillItem.sourceRaw = SyncModelCoding.sharedSourceRaw
        backfillItem.ownerAccountID = MomentsAccount.localID

        ownerContext.insert(trip)
        ownerContext.insert(promotedItem)
        ownerContext.insert(ordinaryItem)
        ownerContext.insert(backfillItem)
        try ownerContext.save()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncModelCodingTests-dailySource-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let ownerAccounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let ownerStore = store(ownerContext, account: ownerAccount, partner: partnerAccount)
        let ownerState = try SyncStateStore(folder: tempDir.appendingPathComponent("owner-state"))
        let ownerCoordinator = SyncCoordinator(
            accounts: ownerAccounts,
            state: ownerState,
            database: .privateDatabase,
            space: .shared,
            local: ownerStore
        )

        // (a) Partner sends forged update for owner's promoted copy -> original dailySourceJSON must survive.
        var forgedPromoted = try XCTUnwrap(ownerStore.record(for: SyncRecordKey(.mediaItem, "m-owner-promoted")))
        forgedPromoted["dailySourceJSON"] = .string(forgedJSON)
        forgedPromoted["updatedAt"] = .date(t0.addingTimeInterval(60))
        forgedPromoted["updatedBy"] = .string(partnerAccount)
        let wirePromoted = ownerAccounts.toWire(forgedPromoted)
        _ = ownerCoordinator.fetched(wirePromoted, recordName: "m-owner-promoted", systemFields: nil, recordChangeTag: "tag-1")
        try ownerStore.save()
        XCTAssertEqual(promotedItem.dailySourceJSON, originalJSON, "Partner must not overwrite owner's promoted dailySourceJSON")

        // (b) Partner sends forged injection onto owner's local-original ordinary photo -> must stay nil.
        var forgedOrdinary = try XCTUnwrap(ownerStore.record(for: SyncRecordKey(.mediaItem, "m-owner-ordinary")))
        forgedOrdinary["dailySourceJSON"] = .string(forgedJSON)
        forgedOrdinary["updatedAt"] = .date(t0.addingTimeInterval(60))
        forgedOrdinary["updatedBy"] = .string(partnerAccount)
        let wireOrdinary = ownerAccounts.toWire(forgedOrdinary)
        _ = ownerCoordinator.fetched(wireOrdinary, recordName: "m-owner-ordinary", systemFields: nil, recordChangeTag: "tag-2")
        try ownerStore.save()
        XCTAssertNil(ordinaryItem.dailySourceJSON, "Partner must not inject dailySourceJSON onto owner's ordinary local-original photo")

        // (c) Malformed JSON is rejected on backfill, valid backfill with raw account ID is scrubbed and accepted once, then immutable.
        var badBackfill = try XCTUnwrap(ownerStore.record(for: SyncRecordKey(.mediaItem, "m-owner-backfill")))
        badBackfill["dailySourceJSON"] = .string("{not-valid-json")
        badBackfill["updatedAt"] = .date(t0.addingTimeInterval(60))
        ownerStore.apply(badBackfill)
        try ownerStore.save()
        XCTAssertNil(backfillItem.dailySourceJSON, "Malformed dailySourceJSON must never be persisted")

        let dirtyBackfillRaw = """
        {"authorDisplayName":"_0123456789abcdef0123","circleKindRaw":"group","circleName":"__defaultOwner__","friendReplies":[],"publishedAtMs":1765800000000,"remarkText":"Backfilled","schemaVersion":1,"sourceDailyMomentID":"dm-backfill"}
        """
        var dirtyBackfill = try XCTUnwrap(ownerStore.record(for: SyncRecordKey(.mediaItem, "m-owner-backfill")))
        dirtyBackfill["dailySourceJSON"] = .string(dirtyBackfillRaw)
        dirtyBackfill["updatedAt"] = .date(t0.addingTimeInterval(70))
        ownerStore.apply(dirtyBackfill)
        try ownerStore.save()
        let storedBackfill = try XCTUnwrap(backfillItem.dailySourceJSON)
        XCTAssertFalse(storedBackfill.contains("_0123456789abcdef0123"))
        XCTAssertFalse(storedBackfill.contains("__defaultOwner__"))
        XCTAssertEqual(PromotedDailySource.decode(from: storedBackfill)?.remarkText, "Backfilled")

        // Once backfilled, a subsequent overwrite attempt is rejected (write-once immutable).
        var secondBackfill = try XCTUnwrap(ownerStore.record(for: SyncRecordKey(.mediaItem, "m-owner-backfill")))
        secondBackfill["dailySourceJSON"] = .string(forgedJSON)
        secondBackfill["updatedAt"] = .date(t0.addingTimeInterval(80))
        ownerStore.apply(secondBackfill)
        try ownerStore.save()
        XCTAssertEqual(backfillItem.dailySourceJSON, storedBackfill)

        // (d) On the partner's (non-owner) SwiftData store + SyncCoordinator, local tampering of dailySourceJSON
        // on owner's promoted or ordinary photo is reverted back to base and never queued for upload.
        let partnerContext = try makeContext()
        let partnerAccounts = SyncAccountMap(currentAccountID: partnerAccount, partnerAccountID: ownerAccount)
        let partnerStore = store(partnerContext, account: partnerAccount, partner: ownerAccount)
        let partnerState = try SyncStateStore(folder: tempDir.appendingPathComponent("partner-state"))
        let partnerCoordinator = SyncCoordinator(
            accounts: partnerAccounts,
            state: partnerState,
            database: .sharedDatabase,
            space: .shared,
            local: partnerStore
        )
        let ownerPromotedWire = ownerAccounts.toWire(try XCTUnwrap(ownerStore.record(for: SyncRecordKey(.mediaItem, "m-owner-promoted"))))
        let ownerOrdinaryWire = ownerAccounts.toWire(try XCTUnwrap(ownerStore.record(for: SyncRecordKey(.mediaItem, "m-owner-ordinary"))))
        let ownerTripWire = ownerAccounts.toWire(try XCTUnwrap(ownerStore.record(for: SyncRecordKey(.trip, "t-guard"))))
        _ = partnerCoordinator.fetched(ownerTripWire, recordName: "t-guard", systemFields: nil, recordChangeTag: "t1")
        _ = partnerCoordinator.fetched(ownerPromotedWire, recordName: "m-owner-promoted", systemFields: nil, recordChangeTag: "p1")
        _ = partnerCoordinator.fetched(ownerOrdinaryWire, recordName: "m-owner-ordinary", systemFields: nil, recordChangeTag: "o1")
        try partnerStore.save()

        let partnerCopyPromoted = try XCTUnwrap(try partnerContext.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "m-owner-promoted" })).first)
        let partnerCopyOrdinary = try XCTUnwrap(try partnerContext.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "m-owner-ordinary" })).first)
        XCTAssertEqual(partnerCopyPromoted.dailySourceJSON, originalJSON)
        XCTAssertNil(partnerCopyOrdinary.dailySourceJSON)

        partnerCopyPromoted.dailySourceJSON = forgedJSON
        partnerCopyPromoted.updatedAt = t0.addingTimeInterval(120)
        partnerCopyOrdinary.dailySourceJSON = forgedJSON
        partnerCopyOrdinary.updatedAt = t0.addingTimeInterval(120)
        try partnerContext.save()

        partnerCoordinator.localRecordChanged(SyncRecordKey(.mediaItem, "m-owner-promoted"))
        partnerCoordinator.localRecordChanged(SyncRecordKey(.mediaItem, "m-owner-ordinary"))
        try partnerStore.save()

        XCTAssertEqual(partnerCopyPromoted.dailySourceJSON, originalJSON, "Non-owner SyncCoordinator must revert tampered dailySourceJSON")
        XCTAssertNil(partnerCopyOrdinary.dailySourceJSON, "Non-owner SyncCoordinator must revert injected dailySourceJSON back to nil")
        XCTAssertTrue(partnerCoordinator.pendingRecordNames().isEmpty, "Tampered owner-only dailySourceJSON must never be queued for upload")
    }

    func testApplyMilestoneDateAndWishlistPlaceValidateAndPreserveImmutableFields() throws {
        for scale in [false, true] {
            let context = try makeContext()
            let receiver = SwiftDataSyncStore(
                context: context,
                accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
                orphans: SyncOrphanLinks(file: nil),
                coupleRitualsEnabled: { true },
                scaleEnabled: { scale }
            )

            // Reject invalid MilestoneDate dayKey & empty WishlistPlace displayName on insert.
            for (idx, badDay) in ([nil, "", "   ", "2027-13-40", "2025-02-29", "2026-04-31", "2022-6-5"] as [String?]).enumerated() {
                var fields: [String: SyncValue] = [
                    "title": .string("Bad"),
                    "kindRaw": .string("custom"),
                    "createdByAccountID": .string(partnerAccount),
                    "createdAt": .date(t0),
                    "updatedAt": .date(t0),
                ]
                if let badDay { fields["dayKey"] = .string(badDay) }
                XCTAssertFalse(receiver.applyCheckingPresence(SyncRecord(type: .milestoneDate, id: "ms-bad-\(idx)", fields: fields)))
            }
            for (idx, badName) in ([nil, "", "   "] as [String?]).enumerated() {
                var fields: [String: SyncValue] = [
                    "proposedByAccountID": .string(partnerAccount),
                    "createdAt": .date(t0),
                    "updatedAt": .date(t0),
                ]
                if let badName { fields["displayName"] = .string(badName) }
                XCTAssertFalse(receiver.applyCheckingPresence(SyncRecord(type: .wishlistPlace, id: "wp-bad-\(idx)", fields: fields)))
            }
            try receiver.save()
            XCTAssertTrue(try context.fetch(FetchDescriptor<MilestoneDate>()).isEmpty)
            XCTAssertTrue(try context.fetch(FetchDescriptor<WishlistPlace>()).isEmpty)

            // Valid insert, then update attempting to corrupt dayKey/displayName & immutable creator/proposer/createdAt.
            XCTAssertTrue(receiver.applyCheckingPresence(SyncRecord(type: .milestoneDate, id: "ms-custom-1", fields: [
                "title": .string("Anniversary"),
                "kindRaw": .string("anniversary"),
                "dayKey": .string("2022-06-15"),
                "repeatsYearly": .bool(true),
                "createdByAccountID": .string(partnerAccount),
                "createdAt": .date(t0),
                "updatedAt": .date(t0),
            ])))
            XCTAssertTrue(receiver.applyCheckingPresence(SyncRecord(type: .milestoneDate, id: MilestoneDate.togetherStartID, fields: [
                "title": .string("Together"),
                "kindRaw": .string("togetherStart"),
                "dayKey": .string("2022-06-15"),
                "repeatsYearly": .bool(true),
                "createdByAccountID": .string(partnerAccount),
                "createdAt": .date(t0),
                "updatedAt": .date(t0),
            ])))
            XCTAssertTrue(receiver.applyCheckingPresence(SyncRecord(type: .wishlistPlace, id: "wp-1", fields: [
                "displayName": .string("Synthetic Harbor"),
                "proposedByAccountID": .string(partnerAccount),
                "reason": .string("Sea breeze"),
                "createdAt": .date(t0),
                "updatedAt": .date(t0),
            ])))
            try receiver.save()

            let t1 = t0.addingTimeInterval(120)
            XCTAssertTrue(receiver.applyCheckingPresence(SyncRecord(type: .milestoneDate, id: "ms-custom-1", fields: [
                "title": .string("Our Start"),
                "kindRaw": .string("invalidKind"),
                "dayKey": .string("not-a-date"),
                "repeatsYearly": .bool(false),
                "createdByAccountID": .string(ownerAccount),
                "createdAt": .date(t1),
                "updatedAt": .date(t1),
                "updatedBy": .string(ownerAccount),
            ])))
            // Partial singleton update omitting createdAt and blanking createdByAccountID must preserve existing values.
            XCTAssertTrue(receiver.applyCheckingPresence(SyncRecord(type: .milestoneDate, id: MilestoneDate.togetherStartID, fields: [
                "title": .string("Together Still"),
                "kindRaw": .string("invalidKind"),
                "dayKey": .string("2025-02-29"),
                "repeatsYearly": .bool(true),
                "createdByAccountID": .string("   "),
                "updatedAt": .date(t1),
                "updatedBy": .string(ownerAccount),
            ])))
            XCTAssertTrue(receiver.applyCheckingPresence(SyncRecord(type: .wishlistPlace, id: "wp-1", fields: [
                "displayName": .string("   "),
                "proposedByAccountID": .string(ownerAccount),
                "reason": .string("Updated reason"),
                "visitedAt": .date(t1),
                "visitedTripID": .reference("t1"),
                "createdAt": .date(t1),
                "updatedAt": .date(t1),
                "updatedBy": .string(ownerAccount),
            ])))
            try receiver.save()

            let customID = "ms-custom-1"
            let ms = try XCTUnwrap(try context.fetch(FetchDescriptor<MilestoneDate>(predicate: #Predicate { $0.id == customID })).first)
            XCTAssertEqual(ms.dayKey, "2022-06-15")
            XCTAssertEqual(ms.kindRaw, MilestoneDate.Kind.anniversary.rawValue)
            XCTAssertEqual(ms.createdByAccountID, partnerAccount)
            XCTAssertEqual(ms.createdAt, t0)
            XCTAssertEqual(ms.title, "Our Start")
            XCTAssertFalse(ms.repeatsYearly)

            let singletonID = MilestoneDate.togetherStartID
            let singleton = try XCTUnwrap(try context.fetch(FetchDescriptor<MilestoneDate>(predicate: #Predicate { $0.id == singletonID })).first)
            XCTAssertEqual(singleton.dayKey, "2022-06-15")
            XCTAssertEqual(singleton.kindRaw, MilestoneDate.Kind.togetherStart.rawValue)
            XCTAssertEqual(singleton.createdByAccountID, partnerAccount)
            XCTAssertEqual(singleton.createdAt, t0)
            XCTAssertEqual(singleton.title, "Together Still")

            let wp = try XCTUnwrap(try context.fetch(FetchDescriptor<WishlistPlace>()).first)
            XCTAssertEqual(wp.displayName, "Synthetic Harbor")
            XCTAssertEqual(wp.proposedByAccountID, partnerAccount)
            XCTAssertEqual(wp.createdAt, t0)
            XCTAssertEqual(wp.reason, "Updated reason")
            XCTAssertEqual(wp.visitedAt, t1)
            XCTAssertEqual(wp.visitedTripID, "t1")

            // Deletion cleans both cleanly.
            XCTAssertEqual(receiver.applyDeletion(SyncRecordKey(.milestoneDate, "ms-custom-1")), [SyncRecordKey(.milestoneDate, "ms-custom-1")])
            XCTAssertEqual(receiver.applyDeletion(SyncRecordKey(.milestoneDate, MilestoneDate.togetherStartID)), [SyncRecordKey(.milestoneDate, MilestoneDate.togetherStartID)])
            XCTAssertEqual(receiver.applyDeletion(SyncRecordKey(.wishlistPlace, "wp-1")), [SyncRecordKey(.wishlistPlace, "wp-1")])
            try receiver.save()
            XCTAssertTrue(try context.fetch(FetchDescriptor<MilestoneDate>()).isEmpty)
            XCTAssertTrue(try context.fetch(FetchDescriptor<WishlistPlace>()).isEmpty)
        }
    }

    func testTogetherStartSingletonConvergesAcrossTwoSwiftDataStoresWithoutPingPong() throws {
        let tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL
        let tempDir = tempRoot
            .appendingPathComponent("SyncModelCodingTests-togetherStart-\(UUID().uuidString)", isDirectory: true)
        guard tempDir.path.hasPrefix(tempRoot.path) else {
            XCTFail("Test directory must live inside temporary directory")
            return
        }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tOwner = t0
        let tPartnerCreated = t0.addingTimeInterval(60)
        let tPartnerUpdated = t0.addingTimeInterval(180)
        let server = InMemorySyncServer()

        // Owner and partner each create `"couple:together-start"` independently before syncing.
        let ownerContext = try makeContext()
        ownerContext.insert(MilestoneDate(
            id: MilestoneDate.togetherStartID,
            title: "Together",
            kind: .togetherStart,
            dayKey: "2022-06-15",
            repeatsYearly: true,
            createdByAccountID: SyncAccountMap.localAlias,
            createdAt: tOwner,
            updatedAt: tOwner,
            updatedBy: SyncAccountMap.localAlias
        ))
        try ownerContext.save()

        let partnerContext = try makeContext()
        partnerContext.insert(MilestoneDate(
            id: MilestoneDate.togetherStartID,
            title: "Together",
            kind: .togetherStart,
            dayKey: "2022-06-16",
            repeatsYearly: true,
            createdByAccountID: SyncAccountMap.localAlias,
            createdAt: tPartnerCreated,
            updatedAt: tPartnerUpdated,
            updatedBy: SyncAccountMap.localAlias
        ))
        try partnerContext.save()

        let ownerAccounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let partnerAccounts = SyncAccountMap(currentAccountID: partnerAccount, partnerAccountID: ownerAccount)
        let ownerStore = SwiftDataSyncStore(
            context: ownerContext,
            accounts: ownerAccounts,
            orphans: SyncOrphanLinks(file: nil),
            coupleRitualsEnabled: { true }
        )
        let partnerStore = SwiftDataSyncStore(
            context: partnerContext,
            accounts: partnerAccounts,
            orphans: SyncOrphanLinks(file: nil),
            coupleRitualsEnabled: { true }
        )
        let ownerCoord = SyncCoordinator(
            accounts: ownerAccounts,
            state: try SyncStateStore(folder: tempDir.appendingPathComponent("owner-state")),
            database: .privateDatabase,
            space: .shared,
            local: ownerStore
        )
        let partnerCoord = SyncCoordinator(
            accounts: partnerAccounts,
            state: try SyncStateStore(folder: tempDir.appendingPathComponent("partner-state")),
            database: .sharedDatabase,
            space: .shared,
            local: partnerStore
        )
        ownerCoord.coupleRitualsEnabled = { true }
        partnerCoord.coupleRitualsEnabled = { true }
        let ownerDriver = InMemorySyncDriver(coordinator: ownerCoord, server: server)
        let partnerDriver = InMemorySyncDriver(coordinator: partnerCoord, server: server)

        // Owner uploads first (first-write-wins for createdByAccountID & createdAt).
        let ownerInitial = try ownerStore.allRecords()
        ownerCoord.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips([]), records: ownerInitial, coupleRitualsEnabled: true))
        ownerDriver.send()
        try ownerStore.save()

        // Partner syncs, merges newer dayKey with server's first-write-wins creator/createdAt, and pushes.
        let partnerInitial = try partnerStore.allRecords()
        partnerCoord.updateSharedKeys(SharingScopeResolver.includedKeys(scope: .selectedTrips([]), records: partnerInitial, coupleRitualsEnabled: true))
        partnerDriver.fetch()
        try partnerStore.save()
        partnerDriver.send()
        try partnerStore.save()

        // Owner fetches partner's newer dayKey.
        ownerDriver.fetch()
        try ownerStore.save()

        // Both SwiftData stores must hold one identical singleton with owner's first-write-wins metadata.
        let ownerRows = try ownerContext.fetch(FetchDescriptor<MilestoneDate>())
        let partnerRows = try partnerContext.fetch(FetchDescriptor<MilestoneDate>())
        XCTAssertEqual(ownerRows.count, 1)
        XCTAssertEqual(partnerRows.count, 1)
        let ownerRow = try XCTUnwrap(ownerRows.first)
        let partnerRow = try XCTUnwrap(partnerRows.first)
        XCTAssertEqual(ownerRow.dayKey, "2022-06-16")
        XCTAssertEqual(partnerRow.dayKey, "2022-06-16")
        XCTAssertEqual(ownerRow.createdByAccountID, SyncAccountMap.localAlias)
        XCTAssertEqual(partnerRow.createdByAccountID, ownerAccount, "partner must adopt server first-write-wins creator")
        XCTAssertEqual(ownerRow.createdAt, tOwner)
        XCTAssertEqual(partnerRow.createdAt, tOwner, "partner must adopt server first-write-wins createdAt")

        // Subsequent reconciles on BOTH devices must produce zero pending saves (zero ping-pong).
        ownerCoord.reconcile(localRecords: try ownerStore.allRecords())
        partnerCoord.reconcile(localRecords: try partnerStore.allRecords())
        XCTAssertTrue(ownerCoord.pending.isEmpty, "owner reconcile must not ping-pong couple:together-start")
        XCTAssertTrue(partnerCoord.pending.isEmpty, "partner reconcile must not ping-pong couple:together-start")
    }

    func testWishlistDismissalDecisionStaysLocalOnlyEvenWhenCoupleRitualsEnabled() throws {
        // Q5: wishlist arrived/ignored state (`moments.wishlist.dismissedArrivals`) is strictly local-only.
        XCTAssertFalse(CrossDeviceSyncKeys.isSyncedDecisionKey(
            WishlistDismissalState.decisionKey,
            dailyCirclesEnabled: false,
            coupleRitualsEnabled: false
        ))
        XCTAssertFalse(CrossDeviceSyncKeys.isSyncedDecisionKey(
            WishlistDismissalState.decisionKey,
            dailyCirclesEnabled: true,
            coupleRitualsEnabled: true
        ))

        let context = try makeContext()
        var dismissal = WishlistDismissalState.empty
        dismissal.dismiss(wishID: "wish-q5", cityKey: "jp:synthetic-harbor", at: t0)
        let encodedDismissal = dismissal.encoded()
        context.insert(LocalDecision(
            key: WishlistDismissalState.decisionKey,
            value: try XCTUnwrap(LibraryDecisions.encode(encodedDismissal)),
            updatedAt: t0
        ))
        // Positive controls: WishlistPlace and capsuleOpenedIDs DO sync when CoupleRitualsFlag is ON.
        context.insert(WishlistPlace(
            id: "wish-q5",
            displayName: "Synthetic Harbor",
            proposedByAccountID: SyncAccountMap.localAlias,
            reason: "Quiet bay",
            createdAt: t0,
            updatedAt: t0,
            updatedBy: SyncAccountMap.localAlias
        ))
        let encodedOpened = try XCTUnwrap(CrossDeviceSyncKeys.encodeStringSet(["cap-q5"]))
        context.insert(LocalDecision(
            key: CrossDeviceSyncKeys.capsuleOpenedIDsKey,
            value: try XCTUnwrap(LibraryDecisions.encode(encodedOpened)),
            updatedAt: t0
        ))
        try context.save()

        let storeOn = SwiftDataSyncStore(
            context: context,
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            orphans: SyncOrphanLinks(file: nil),
            dailyCirclesEnabled: { true },
            coupleRitualsEnabled: { true }
        )
        let dismissalRecordID = CrossDeviceSyncKeys.syncedDecisionRecordID(forKey: WishlistDismissalState.decisionKey)
        let dismissalKey = SyncRecordKey(.peopleGroup, dismissalRecordID)

        let all = try storeOn.allRecords()
        XCTAssertTrue(all.contains { $0.key == SyncRecordKey(.wishlistPlace, "wish-q5") })
        XCTAssertTrue(all.contains { $0.key == SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.capsuleOpenedIDsRecordID) })
        XCTAssertFalse(all.contains { $0.key == dismissalKey }, "wishlist dismissal decision must never be emitted for sync")
        XCTAssertNil(storeOn.record(for: dismissalKey))

        // Forged inbound apply/delete of a wishlist-dismissal decision envelope must leave local row untouched.
        let forged = SyncModelCoding.syncedDecisionRecord(
            key: WishlistDismissalState.decisionKey,
            payload: "{}",
            updatedAt: t0.addingTimeInterval(60)
        )
        XCTAssertFalse(storeOn.applyCheckingPresence(forged))
        XCTAssertTrue(storeOn.applyDeletion(dismissalKey).isEmpty)
        try storeOn.save()

        let key = WishlistDismissalState.decisionKey
        let storedRow = try XCTUnwrap(try context.fetch(FetchDescriptor<LocalDecision>(predicate: #Predicate { $0.key == key })).first)
        let storedState = WishlistDismissalState.decode(LibraryDecisions.decode(storedRow.value) as? String)
        XCTAssertTrue(storedState.contains(wishID: "wish-q5"), "local wishlist dismissal state must survive forged sync apply/delete")
    }
}
