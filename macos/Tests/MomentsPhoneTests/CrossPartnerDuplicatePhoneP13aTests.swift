import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

@MainActor
final class CrossPartnerDuplicatePhoneP13aTests: XCTestCase {
    private let subsecondBase = Date(timeIntervalSince1970: 1_781_517_600.625)
    private var wasReplicaEnabled = false

    override func setUp() async throws {
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasReplicaEnabled
    }

    private func makeStore() throws -> (ModelContainer, LibraryStore) {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let store = LibraryStore()
        store.start(context: container.mainContext)
        return (container, store)
    }

    private func makeMediaItem(
        id: String,
        captureDate: Date?,
        latitude: Double? = nil,
        longitude: Double? = nil,
        kind: MediaKind = .photo,
        width: Int = 4032,
        height: Int = 3024,
        duration: Double? = nil,
        perceptualHash: String? = nil,
        trip: Trip? = nil,
        sourceRaw: String,
        ownerAccountID: String?
    ) -> MediaItem {
        let item = MediaItem(
            id: id,
            captureDate: captureDate,
            latitude: latitude,
            longitude: longitude,
            kind: kind,
            width: width,
            height: height,
            tripID: trip?.id,
            trip: trip,
            duration: duration,
            perceptualHash: perceptualHash
        )
        item.sourceRaw = sourceRaw
        item.ownerAccountID = ownerAccountID
        return item
    }

    private func waitForShelf(_ shelf: ChapterShelf, timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await shelf.refresh(), shelf.isBuilt {
                return true
            }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return shelf.isBuilt
    }

    func testChapterShelfFoldsCrossPartnerDuplicatesWithZeroBurstBadgeAndMergedMemories() async throws {
        let (container, store) = try makeStore()
        let context = container.mainContext
        let trip = Trip(id: "phone-trip", name: "Lisbon")
        context.insert(trip)

        let ownPhoto = makeMediaItem(
            id: "own-tram",
            captureDate: subsecondBase,
            latitude: 38.7139,
            longitude: -9.1394,
            kind: .photo,
            width: 4032,
            height: 3024,
            perceptualHash: "aabbccddeeff0011",
            trip: trip,
            sourceRaw: MediaSource.photos.rawValue,
            ownerAccountID: MomentsAccount.localID
        )
        let partnerPhoto = makeMediaItem(
            id: "partner-tram",
            captureDate: subsecondBase.addingTimeInterval(0.03),
            latitude: 38.71392,
            longitude: -9.1394,
            kind: .photo,
            width: 2048,
            height: 1536,
            perceptualHash: nil, // synced item without dHash
            trip: trip,
            sourceRaw: SyncModelCoding.sharedSourceRaw,
            ownerAccountID: "partner-lisbon"
        )
        let ownVideo = makeMediaItem(
            id: "own-fado-video",
            captureDate: subsecondBase.addingTimeInterval(90),
            kind: .video,
            width: 1920,
            height: 1080,
            duration: 18.40,
            trip: trip,
            sourceRaw: MediaSource.photos.rawValue,
            ownerAccountID: MomentsAccount.localID
        )
        let partnerVideo = makeMediaItem(
            id: "partner-fado-video",
            captureDate: subsecondBase.addingTimeInterval(90.02),
            kind: .video,
            width: 1920,
            height: 1080,
            duration: 18.45,
            trip: trip,
            sourceRaw: SyncModelCoding.sharedSourceRaw,
            ownerAccountID: "partner-lisbon"
        )
        for item in [ownPhoto, partnerPhoto, ownVideo, partnerVideo] {
            context.insert(item)
        }

        let partnerMemory = Memory(
            id: "mem-partner-tram",
            text: "Yellow tram ringing around the corner",
            author: .me,
            authorAccountID: "partner-lisbon",
            createdAt: subsecondBase.addingTimeInterval(15),
            mediaItem: partnerPhoto
        )
        let ownMemory = Memory(
            id: "mem-own-tram",
            text: "Pastel de nata right after!",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: subsecondBase.addingTimeInterval(30),
            mediaItem: ownPhoto
        )
        context.insert(partnerMemory)
        context.insert(ownMemory)
        try context.save()

        let shelf = ChapterShelf(store: store)
        let ready = await waitForShelf(shelf)
        XCTAssertTrue(ready)

        let card = try XCTUnwrap(shelf.cards.first(where: { $0.id == trip.id }))
        XCTAssertEqual(card.photoCount, 1)
        XCTAssertEqual(card.videoCount, 1)
        XCTAssertEqual(card.ownMemoryCount, 1)
        XCTAssertEqual(card.partnerMemoryCount, 1)

        // Day slots show 0 burst stack badges.
        let slots = shelf.daySlots(
            orderedPhotoIDs: ["own-tram", "partner-tram", "own-fado-video", "partner-fado-video"],
            unpackedPhotoIDs: []
        )
        XCTAssertEqual(slots.map(\.photoID), ["own-tram", "own-fado-video"])
        XCTAssertTrue(slots.allSatisfy { !$0.isCollapsedStack && $0.count == 1 })

        // Merged memories appear in natural order with their true Memory IDs.
        let primarySnapshot = try XCTUnwrap(shelf.photo(id: "own-tram"))
        XCTAssertEqual(primarySnapshot.memories.map(\.memoryID), ["mem-partner-tram", "mem-own-tram"])
        XCTAssertEqual(shelf.photo(id: "partner-tram")?.id, "own-tram")
        XCTAssertEqual(shelf.primaryPhotoID(for: "partner-tram"), "own-tram")
        XCTAssertEqual(shelf.counterpartIDs(for: "own-tram"), ["partner-tram"])
        XCTAssertEqual(shelf.photoID(ofMemory: "mem-partner-tram"), "own-tram")

        // Underlying SwiftData rows stay separate and sovereign.
        XCTAssertEqual(try context.fetch(FetchDescriptor<MediaItem>()).count, 4)
        withExtendedLifetime(container) {}
    }

    func testMomentsGridProjectionFoldsTwinClonesAndMergesFavoritesMemoriesCommentsAndPeople() async throws {
        let (container, store) = try makeStore()
        let context = container.mainContext
        let trip = Trip(id: "moments-trip", name: "Porto")
        context.insert(trip)

        let ownPhoto = makeMediaItem(
            id: "own-porto",
            captureDate: subsecondBase,
            kind: .photo,
            width: 4032,
            height: 3024,
            perceptualHash: "1122334455667788",
            trip: trip,
            sourceRaw: MediaSource.photos.rawValue,
            ownerAccountID: MomentsAccount.localID
        )
        let partnerPhoto = makeMediaItem(
            id: "partner-porto",
            captureDate: subsecondBase.addingTimeInterval(0.02),
            kind: .photo,
            width: 2048,
            height: 1536,
            perceptualHash: "1122334455667788",
            trip: trip,
            sourceRaw: SyncModelCoding.sharedSourceRaw,
            ownerAccountID: "partner-porto"
        )
        context.insert(ownPhoto)
        context.insert(partnerPhoto)

        let partnerMemory = Memory(
            id: "mem-partner-porto",
            text: "Bridge lights over the Douro",
            author: .me,
            authorAccountID: "partner-porto",
            createdAt: subsecondBase.addingTimeInterval(10),
            mediaItem: partnerPhoto
        )
        context.insert(partnerMemory)

        // Reply attached to partner's memory on counterpart + favorite on counterpart.
        let reply = Comment(
            id: "reply-on-partner-mem",
            memoryID: partnerMemory.id,
            text: "Best view in Portugal",
            authorAccountID: MomentsAccount.localID,
            createdAt: subsecondBase.addingTimeInterval(25)
        )
        let favorite = Favorite(accountID: MomentsAccount.localID, isFavorite: true, mediaItem: partnerPhoto)
        context.insert(reply)
        context.insert(favorite)
        try context.save()

        let shelf = ChapterShelf(store: store)
        let ready = await waitForShelf(shelf)
        XCTAssertTrue(ready)

        let notes = PhotoNoteService(makeOrganizers: { [] })
        let actions = PhoneActions(store: store, context: context, notes: notes)
        let inputs = MomentsGridProjection.inputs(
            from: shelf,
            actions: actions,
            personIDsByPhoto: ["own-porto": ["person-me"], "partner-porto": ["person-partner"]],
            includeComments: true
        )

        XCTAssertEqual(inputs.count, 1)
        XCTAssertEqual(inputs[0].photos.count, 1, "twin AirDrop clones must fold into 1 grid tile")
        let tile = try XCTUnwrap(inputs[0].photos.first)
        XCTAssertEqual(tile.id, "own-porto")
        XCTAssertTrue(tile.isFavorite, "counterpart favorite merges into primary tile")
        XCTAssertEqual(tile.writers, PhoneWriters.partner)
        XCTAssertEqual(tile.memoryTexts, ["Bridge lights over the Douro"])
        XCTAssertEqual(tile.commentTexts, ["Best view in Portugal"])
        XCTAssertEqual(tile.personIDs, ["person-me", "person-partner"])

        // Pure helper also folds pre-built MomentsSectionInput directly.
        let directInput = MomentsSectionInput(
            id: "direct",
            chapterID: "direct",
            title: "Direct",
            startDate: subsecondBase,
            endDate: subsecondBase,
            isShared: true,
            photos: [
                MomentsPhotoEntry(
                    id: "own-1",
                    chapterID: "direct",
                    chapterName: "Direct",
                    title: "Own",
                    date: subsecondBase,
                    isVideo: false,
                    isFavorite: false,
                    writers: .me,
                    placeNames: ["Bridge"],
                    memoryTexts: ["My words"],
                    commentTexts: ["My comment"],
                    personIDs: ["p1"]
                ),
                MomentsPhotoEntry(
                    id: "partner-1",
                    chapterID: "direct",
                    chapterName: "Direct",
                    title: "Partner",
                    date: subsecondBase,
                    isVideo: false,
                    isFavorite: true,
                    writers: .partner,
                    placeNames: ["Porto"],
                    memoryTexts: ["Partner words"],
                    commentTexts: ["Partner comment"],
                    personIDs: ["p2"]
                ),
            ]
        )
        let resolution = CrossPartnerDuplicateResolution(groups: [
            CrossPartnerDuplicateGroup(representativeID: "own-1", counterpartIDs: ["partner-1"], isFavorite: true),
        ])
        let foldedDirect = MomentsGridProjection.foldingCrossPartnerDuplicates([directInput], resolution: resolution)
        XCTAssertEqual(foldedDirect[0].photos.count, 1)
        XCTAssertEqual(foldedDirect[0].photos[0].id, "own-1")
        XCTAssertTrue(foldedDirect[0].photos[0].isFavorite)
        XCTAssertEqual(foldedDirect[0].photos[0].writers, PhoneWriters.both)
        XCTAssertEqual(foldedDirect[0].photos[0].memoryTexts, ["My words", "Partner words"])
        XCTAssertEqual(foldedDirect[0].photos[0].commentTexts, ["My comment", "Partner comment"])
        XCTAssertEqual(foldedDirect[0].photos[0].placeNames, ["Bridge", "Porto"])
        XCTAssertEqual(foldedDirect[0].photos[0].personIDs, ["p1", "p2"])
        withExtendedLifetime(container) {}
    }

    func testWritingPageRoutingAndSupplementaryMergingAcrossFoldedCounterparts() async throws {
        let (container, store) = try makeStore()
        let context = container.mainContext
        let trip = Trip(id: "writing-trip", name: "Sintra")
        context.insert(trip)

        let ownPhoto = makeMediaItem(
            id: "own-sintra",
            captureDate: subsecondBase,
            kind: .photo,
            width: 4032,
            height: 3024,
            perceptualHash: "00ff00ff00ff00ff",
            trip: trip,
            sourceRaw: MediaSource.photos.rawValue,
            ownerAccountID: MomentsAccount.localID
        )
        let partnerPhoto = makeMediaItem(
            id: "partner-sintra",
            captureDate: subsecondBase.addingTimeInterval(0.01),
            kind: .photo,
            width: 2048,
            height: 1536,
            perceptualHash: "00ff00ff00ff00ff",
            trip: trip,
            sourceRaw: SyncModelCoding.sharedSourceRaw,
            ownerAccountID: "partner-sintra"
        )
        context.insert(ownPhoto)
        context.insert(partnerPhoto)

        let partnerMemory = Memory(
            id: "mem-partner-sintra",
            text: "Fog rolling over the palace",
            author: .me,
            authorAccountID: "partner-sintra",
            createdAt: subsecondBase.addingTimeInterval(5),
            mediaItem: partnerPhoto
        )
        context.insert(partnerMemory)
        try context.save()

        let shelf = ChapterShelf(store: store)
        let ready = await waitForShelf(shelf)
        XCTAssertTrue(ready)

        // Brand-new own memory writes to primary.
        XCTAssertEqual(shelf.ownWritingTargetPhotoID(for: "own-sintra"), "own-sintra")
        XCTAssertEqual(shelf.ownWritingTargetPhotoID(for: "partner-sintra"), "own-sintra")

        // Replying to partner's memory attaches directly to partner's true Memory.id.
        let notes = PhotoNoteService(makeOrganizers: { [] })
        let actions = PhoneActions(store: store, context: context, notes: notes)
        let reply = actions.addComment(
            "Looked straight out of a fairytale",
            to: "mem-partner-sintra"
        )
        XCTAssertEqual(reply?.memoryID, "mem-partner-sintra")
        XCTAssertEqual(actions.comments(for: "mem-partner-sintra").map { $0.text }, ["Looked straight out of a fairytale"])

        // When an existing own memory already lives on the counterpart, editing targets that counterpart.
        let ownOnCounterpart = Memory(
            id: "mem-own-on-partner",
            text: "My earlier note on partner's item",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: subsecondBase.addingTimeInterval(20),
            mediaItem: partnerPhoto
        )
        context.insert(ownOnCounterpart)
        try context.save()
        store.refreshNow()
        let refreshed = await waitForShelf(shelf)
        XCTAssertTrue(refreshed)
        XCTAssertEqual(shelf.ownWritingTargetPhotoID(for: "own-sintra"), "partner-sintra")

        // WritingPage.mergedSupplementary merges earlier versions across primary and counterpart.
        let primaryHistory = WritingMemoryVersionHistory(
            memoryID: "mem-own",
            isOwn: true,
            authorName: "Me",
            currentText: "Now",
            currentUpdatedAt: subsecondBase,
            earlier: [
                WritingEarlierVersion(id: "rev-1", text: "Before", editedAt: subsecondBase, reason: "Edit"),
            ]
        )
        let partnerHistory = WritingMemoryVersionHistory(
            memoryID: "mem-partner-sintra",
            isOwn: false,
            authorName: "Partner",
            currentText: "Fog rolling over the palace",
            currentUpdatedAt: subsecondBase,
            earlier: [
                WritingEarlierVersion(id: "rev-2", text: "Foggy palace", editedAt: subsecondBase, reason: "Edit"),
            ]
        )
        let mergedSupp = WritingPage.mergedSupplementary(
            primaryID: "own-sintra",
            counterpartIDs: ["partner-sintra"],
            lookup: { id in
                if id == "own-sintra" {
                    return WritingSupplementaryData(
                        correctedFrom: "Old Place",
                        placeDescription: nil,
                        versionsByMemoryID: ["mem-own": primaryHistory]
                    )
                }
                return WritingSupplementaryData(
                    correctedFrom: nil,
                    placeDescription: nil,
                    versionsByMemoryID: ["mem-partner-sintra": partnerHistory]
                )
            }
        )
        XCTAssertEqual(mergedSupp.correctedFrom, "Old Place")
        XCTAssertEqual(Set(mergedSupp.versionsByMemoryID.keys), ["mem-own", "mem-partner-sintra"])
        withExtendedLifetime(container) {}
    }
}
