import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

@MainActor
final class CrossPartnerDuplicateMacP13aTests: XCTestCase {
    private let subsecondBase = Date(timeIntervalSince1970: 1_781_517_600.425)
    private var wasReplicaEnabled = false

    override func setUp() async throws {
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasReplicaEnabled
    }

    private func makeStackModel() -> PhotoStackModel {
        PhotoStackModel(analysis: PhotoStackAnalysisStore(fileURL: nil))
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

    func testPhotoStackModelFoldsCrossPartnerPhotoAndVideoWithoutBurstBadge() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext

        // 1. Cross-partner AirDrop photo where synced partner item has perceptualHash == nil.
        let ownPhoto = makeMediaItem(
            id: "own-photo",
            captureDate: subsecondBase,
            latitude: 35.0116,
            longitude: 135.7681,
            kind: .photo,
            width: 4032,
            height: 3024,
            perceptualHash: "0123456789abcdef",
            sourceRaw: MediaSource.photos.rawValue,
            ownerAccountID: MomentsAccount.localID
        )
        let partnerPhoto = makeMediaItem(
            id: "partner-photo",
            captureDate: subsecondBase.addingTimeInterval(0.02),
            latitude: 35.01162,
            longitude: 135.7681,
            kind: .photo,
            width: 2048,
            height: 1536,
            perceptualHash: nil,
            sourceRaw: SyncModelCoding.sharedSourceRaw,
            ownerAccountID: "partner-account"
        )

        // 2. Cross-partner AirDrop video (traditionally ignored by burst stacks!).
        let ownVideo = makeMediaItem(
            id: "own-video",
            captureDate: subsecondBase.addingTimeInterval(30),
            latitude: 35.0116,
            longitude: 135.7681,
            kind: .video,
            width: 1920,
            height: 1080,
            duration: 12.50,
            perceptualHash: nil,
            sourceRaw: MediaSource.photos.rawValue,
            ownerAccountID: MomentsAccount.localID
        )
        let partnerVideo = makeMediaItem(
            id: "partner-video",
            captureDate: subsecondBase.addingTimeInterval(30.03),
            latitude: 35.01162,
            longitude: 135.7681,
            kind: .video,
            width: 1920,
            height: 1080,
            duration: 12.55,
            perceptualHash: nil,
            sourceRaw: SyncModelCoding.sharedSourceRaw,
            ownerAccountID: "partner-account"
        )

        let items = [ownPhoto, partnerPhoto, ownVideo, partnerVideo]
        for item in items { context.insert(item) }
        try context.save()

        let stacks = makeStackModel()
        _ = stacks.update(items: items, decisions: [], waits: true)

        // Both cross-partner pairs fold cleanly with ZERO burst stack badge (count == 1, isStack == false).
        let collapsed = stacks.collapse(["partner-photo", "own-photo", "partner-video", "own-video"])
        XCTAssertEqual(collapsed, [
            StackedEntry(id: "own-photo", stackID: nil, count: 1),
            StackedEntry(id: "own-video", stackID: nil, count: 1),
        ])
        XCTAssertFalse(collapsed[0].isStack)
        XCTAssertFalse(collapsed[1].isStack)
        XCTAssertEqual(stacks.foldedCount(["own-photo", "partner-photo", "own-video", "partner-video"]), 2)
        XCTAssertEqual(stacks.counterpartIDs(for: "own-photo"), ["partner-photo"])
        XCTAssertEqual(stacks.counterpartIDs(for: "own-video"), ["partner-video"])
        XCTAssertEqual(stacks.primaryID(for: "partner-photo"), "own-photo")
        XCTAssertEqual(stacks.primaryID(for: "partner-video"), "own-video")
        XCTAssertTrue(stacks.index.isEmpty, "cross-partner duplicates must not produce misleading 2-count burst stacks")
        withExtendedLifetime(container) {}
    }

    func testPhotoStackModelPreservesSingleOwnerBurstAlongsideCrossPartnerFold() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext

        // 3 own burst shots + 1 partner copy of shot #0.
        let ownBurst: [MediaItem] = (0..<3).map { index in
            makeMediaItem(
                id: "own-burst-\(index)",
                captureDate: subsecondBase.addingTimeInterval(Double(index)),
                kind: .photo,
                width: 4032,
                height: 3024,
                perceptualHash: String(format: "%016llx", UInt64(index)),
                sourceRaw: MediaSource.photos.rawValue,
                ownerAccountID: MomentsAccount.localID
            )
        }
        let partnerCopyOfShot0 = makeMediaItem(
            id: "partner-copy-0",
            captureDate: subsecondBase.addingTimeInterval(0.01),
            kind: .photo,
            width: 2048,
            height: 1536,
            perceptualHash: "0000000000000000",
            sourceRaw: SyncModelCoding.sharedSourceRaw,
            ownerAccountID: "partner-account"
        )

        let items = ownBurst + [partnerCopyOfShot0]
        for item in items { context.insert(item) }
        try context.save()

        let stacks = makeStackModel()
        _ = stacks.update(items: items, decisions: [], waits: true)

        let collapsed = stacks.collapse(items.map(\.id))
        XCTAssertEqual(collapsed.count, 1)
        XCTAssertTrue(collapsed[0].isStack)
        XCTAssertEqual(collapsed[0].count, 3, "burst stack keeps its true 3 shots, not 4 with the partner clone")
        XCTAssertEqual(stacks.counterpartIDs(for: "own-burst-0"), ["partner-copy-0"])
        withExtendedLifetime(container) {}
    }

    func testPhotoStackModelNeverFolds100msBurstAcrossPartners() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext

        let own = makeMediaItem(
            id: "own-frame",
            captureDate: subsecondBase,
            kind: .photo,
            width: 4032,
            height: 3024,
            perceptualHash: "0123456789abcdef",
            sourceRaw: MediaSource.photos.rawValue,
            ownerAccountID: MomentsAccount.localID
        )
        let partnerNextBurst = makeMediaItem(
            id: "partner-100ms",
            captureDate: subsecondBase.addingTimeInterval(0.10),
            kind: .photo,
            width: 4032,
            height: 3024,
            perceptualHash: "0123456789abcdef",
            sourceRaw: SyncModelCoding.sharedSourceRaw,
            ownerAccountID: "partner-account"
        )
        context.insert(own)
        context.insert(partnerNextBurst)
        try context.save()

        let stacks = makeStackModel()
        _ = stacks.update(items: [own, partnerNextBurst], decisions: [], waits: true)

        XCTAssertTrue(stacks.duplicates.isEmpty, "100 ms burst neighbour must never be treated as a cross-partner duplicate")
        XCTAssertTrue(stacks.counterpartIDs(for: "own-frame").isEmpty)
        withExtendedLifetime(container) {}
    }

    func testPhotoInfoPanelMergesDualAuthorMemoriesChronologicallyAndRoutesEditsCorrectly() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext

        let primary = makeMediaItem(
            id: "own-primary",
            captureDate: subsecondBase,
            kind: .photo,
            width: 4032,
            height: 3024,
            sourceRaw: MediaSource.photos.rawValue,
            ownerAccountID: MomentsAccount.localID
        )
        let counterpart = makeMediaItem(
            id: "partner-counterpart",
            captureDate: subsecondBase.addingTimeInterval(0.01),
            kind: .photo,
            width: 2048,
            height: 1536,
            sourceRaw: SyncModelCoding.sharedSourceRaw,
            ownerAccountID: "partner-account"
        )
        context.insert(primary)
        context.insert(counterpart)

        // Partner wrote first on counterpart (using author == .me + partner authorAccountID, as synced records do);
        // I wrote second on primary.
        let partnerMemory = Memory(
            id: "mem-partner",
            text: "We caught the last ferry just in time!",
            author: .me,
            authorAccountID: "partner-account",
            createdAt: subsecondBase.addingTimeInterval(60),
            mediaItem: counterpart
        )
        let ownMemory = Memory(
            id: "mem-own",
            text: "Windy deck and warm tea.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: subsecondBase.addingTimeInterval(120),
            mediaItem: primary
        )
        // Exact duplicate copy of partner's memory should deduplicate cleanly.
        let partnerDup = Memory(
            id: "mem-partner-dup",
            text: "  We caught the last ferry just in time!  ",
            author: .me,
            authorAccountID: "partner-account",
            createdAt: subsecondBase.addingTimeInterval(180),
            mediaItem: primary
        )
        context.insert(partnerMemory)
        context.insert(ownMemory)
        context.insert(partnerDup)
        try context.save()

        let merged = PhotoInfoPanel.mergedMemoryState(primary: primary, counterparts: [counterpart])
        XCTAssertEqual(merged.orderedMemories.map { $0.id }, ["mem-partner", "mem-own"])
        XCTAssertEqual(merged.ownTargetItem.id, "own-primary")
        XCTAssertEqual(merged.ownMemory?.id, "mem-own")

        // When my only existing own memory sits on the counterpart, editing routes to the counterpart's MediaItem!
        context.delete(ownMemory)
        let ownOnCounterpart = Memory(
            id: "mem-own-counterpart",
            text: "Written earlier on partner's shared photo",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: subsecondBase.addingTimeInterval(90),
            mediaItem: counterpart
        )
        context.insert(ownOnCounterpart)
        try context.save()

        let rerouted = PhotoInfoPanel.mergedMemoryState(primary: primary, counterparts: [counterpart])
        XCTAssertEqual(rerouted.orderedMemories.map { $0.id }, ["mem-partner", "mem-own-counterpart"])
        XCTAssertEqual(rerouted.ownTargetItem.id, "partner-counterpart")
        XCTAssertEqual(rerouted.ownMemory?.id, "mem-own-counterpart")

        // When no own memory exists yet, brand-new memory writes to primary!
        context.delete(ownOnCounterpart)
        try context.save()

        let brandNew = PhotoInfoPanel.mergedMemoryState(primary: primary, counterparts: [counterpart])
        XCTAssertEqual(brandNew.orderedMemories.map { $0.id }, ["mem-partner"])
        XCTAssertEqual(brandNew.ownTargetItem.id, "own-primary")
        XCTAssertNil(brandNew.ownMemory)
        withExtendedLifetime(container) {}
    }

    func testChapterShelfFoldsCrossPartnerPhotoAndVideoAndMergesMemoriesAndFavorites() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let trip = Trip(id: "shared-trip", name: "Kyoto")
        context.insert(trip)

        let ownPhoto = makeMediaItem(
            id: "own-kyoto-photo",
            captureDate: subsecondBase,
            latitude: 35.0116,
            longitude: 135.7681,
            kind: .photo,
            width: 4032,
            height: 3024,
            perceptualHash: "0123456789abcdef",
            trip: trip,
            sourceRaw: MediaSource.photos.rawValue,
            ownerAccountID: MomentsAccount.localID
        )
        let partnerPhoto = makeMediaItem(
            id: "partner-kyoto-photo",
            captureDate: subsecondBase.addingTimeInterval(0.02),
            latitude: 35.01161,
            longitude: 135.7681,
            kind: .photo,
            width: 2048,
            height: 1536,
            perceptualHash: nil,
            trip: trip,
            sourceRaw: SyncModelCoding.sharedSourceRaw,
            ownerAccountID: "partner-account"
        )
        let ownVideo = makeMediaItem(
            id: "own-kyoto-video",
            captureDate: subsecondBase.addingTimeInterval(60),
            kind: .video,
            width: 1920,
            height: 1080,
            duration: 9.20,
            trip: trip,
            sourceRaw: MediaSource.photos.rawValue,
            ownerAccountID: MomentsAccount.localID
        )
        let partnerVideo = makeMediaItem(
            id: "partner-kyoto-video",
            captureDate: subsecondBase.addingTimeInterval(60.03),
            kind: .video,
            width: 1920,
            height: 1080,
            duration: 9.25,
            trip: trip,
            sourceRaw: SyncModelCoding.sharedSourceRaw,
            ownerAccountID: "partner-account"
        )
        for item in [ownPhoto, partnerPhoto, ownVideo, partnerVideo] {
            context.insert(item)
        }

        let partnerMem = Memory(
            id: "mem-partner-kyoto",
            text: "Bamboo grove at dawn",
            author: .me,
            authorAccountID: "partner-account",
            createdAt: subsecondBase.addingTimeInterval(10),
            mediaItem: partnerPhoto
        )
        let ownMem = Memory(
            id: "mem-own-kyoto",
            text: "Not another soul in sight",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: subsecondBase.addingTimeInterval(20),
            mediaItem: ownPhoto
        )
        context.insert(partnerMem)
        context.insert(ownMem)

        // Partner copy is favorited locally -> merged favorite should be true on primary!
        let fav = Favorite(accountID: MomentsAccount.localID, isFavorite: true, mediaItem: partnerPhoto)
        context.insert(fav)
        try context.save()

        let store = LibraryStore()
        store.start(context: context)
        let shelf = ChapterShelf(store: store)
        let deadline = Date().addingTimeInterval(5)
        while !(await shelf.refresh()) || !shelf.isBuilt, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(shelf.isBuilt)

        let card = try XCTUnwrap(shelf.cards.first(where: { $0.id == trip.id }))
        XCTAssertEqual(card.photoCount, 1, "folded photo pair counts as 1 photo")
        XCTAssertEqual(card.videoCount, 1, "folded video pair counts as 1 video")
        XCTAssertEqual(card.ownMemoryCount, 1)
        XCTAssertEqual(card.partnerMemoryCount, 1)

        let chapter = try XCTUnwrap(shelf.chapter(id: trip.id))
        XCTAssertEqual(chapter.orderedItems.map(\.id), ["own-kyoto-photo", "own-kyoto-video"])

        let mergedPhoto = try XCTUnwrap(shelf.photo(id: "own-kyoto-photo"))
        XCTAssertEqual(mergedPhoto.memories.map(\.memoryID), ["mem-partner-kyoto", "mem-own-kyoto"])
        XCTAssertEqual(shelf.photo(id: "partner-kyoto-photo")?.id, "own-kyoto-photo")
        XCTAssertEqual(shelf.photoID(ofMemory: "mem-partner-kyoto"), "own-kyoto-photo")
        XCTAssertTrue(shelf.isMergedFavorite(photoID: "own-kyoto-photo"))

        // daySlots emits zero burst stack badge for cross-partner duplicates.
        let slots = shelf.daySlots(
            orderedPhotoIDs: ["own-kyoto-photo", "partner-kyoto-photo", "own-kyoto-video", "partner-kyoto-video"],
            unpackedPhotoIDs: []
        )
        XCTAssertEqual(slots.map(\.photoID), ["own-kyoto-photo", "own-kyoto-video"])
        XCTAssertTrue(slots.allSatisfy { !$0.isCollapsedStack && $0.count == 1 })

        // Underlying SwiftData records stay 100% separate and sovereign!
        let persistedCount = try context.fetch(FetchDescriptor<MediaItem>()).count
        XCTAssertEqual(persistedCount, 4)
        withExtendedLifetime(container) {}
    }
}
