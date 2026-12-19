import CloudKit
import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Tests for S4-1a ``DailyPromotionService``:
/// - Only the user's own daily moments (`authorAccountID == MomentsAccount.localID`) can be promoted;
///   others' moments (partner or friend) throw `.notOwnMoment`.
/// - A promoted photo simply follows its chapter: own `.couple`, `.circle`, and `.onlyMe` moments
///   can be promoted into any chapter (shared, private, or new), and `SharingScopeResolver` /
///   `CloudSyncEngine` include it whenever its chapter is shared, like any other own photo.
/// - Words (maple rule 12-16): the user's own words become the first as own `Memory`, the rest as
///   own `Comment`s in time order (including when `remarkText` is empty and only own replies exist);
///   never creates `Memory` or `Comment` rows authored by someone else.
/// - Isolation: promotion runs in its own `ModelContext(context.container)`, so preview-copy or
///   save failure drops only the work context and never rolls back unrelated unsaved caller edits.
final class DailyPromotionServiceTests: XCTestCase {
    private var folder: URL!
    private var containers: [ModelContainer] = []
    private let t0 = Date(timeIntervalSince1970: 1_765_800_000) // 2025-12-15
    private let ownKey = Data(repeating: 0x4D, count: 32)
    private let accounts = SyncAccountMap(currentAccountID: "_owner", partnerAccountID: "_partner")
    private let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownPreviewsZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "DailyPromotionServiceTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        containers.removeAll()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func dir(_ name: String) -> URL { folder.appending(path: name, directoryHint: .isDirectory) }

    private func circleZoneID(_ id: String) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: id), ownerName: CKCurrentUserDefaultName)
    }

    private func makePreviewJPEG(width: Int = 640, height: Int = 480) throws -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.78, green: 0.56, blue: 0.42, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(ctx.makeImage())
        return try XCTUnwrap(SharedPreview.render(image, maxPixelSize: 1024, stripMetadata: true)).data
    }

    @MainActor
    private func makeContainer() throws -> ModelContainer {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        return container
    }

    @MainActor
    private func makeSyncEnvironment(circleIDs: [String] = ["c-friends"]) throws -> (
        container: ModelContainer,
        previews: SharedPreviewFiles,
        engine: CloudSyncEngine,
        circleZoneIDs: [String: CKRecordZone.ID]
    ) {
        let container = try makeContainer()
        let previews = SharedPreviewFiles(folder: dir("previews-\(UUID().uuidString)"))
        var zones: [CloudSyncEngine.ZoneRegistration] = [
            .init(kind: .partnerShared, zoneID: sharedZoneID, stateFolder: dir("shared-\(UUID().uuidString)")),
            .init(kind: .own, zoneID: ownZoneID, stateFolder: dir("own-\(UUID().uuidString)"), recordNameKey: ownKey)
        ]
        var zoneMap: [String: CKRecordZone.ID] = [:]
        for cid in circleIDs {
            let z = circleZoneID(cid)
            zoneMap[cid] = z
            zones.append(.init(kind: .circle(id: cid), zoneID: z, stateFolder: dir("circle-\(cid)-\(UUID().uuidString)")))
        }
        let engine = try CloudSyncEngine.makeForTesting(
            container: container, scope: .privateDatabase, zones: zones,
            excludedZoneIDs: [ownPreviewsZoneID], accounts: accounts, previews: previews,
            dailyCirclesEnabled: { true }
        )
        return (container, previews, engine, zoneMap)
    }

    // MARK: - 1. Own Couple / Circle / OnlyMe Moments Promote Freely & Follow Their Chapter

    @MainActor
    func testOwnMomentsAcrossAllRecipientsPromoteAndFollowChapterSharingScope() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let previews = SharedPreviewFiles(folder: dir("previews-own"))
        let previewJPEG = try makePreviewJPEG(width: 800, height: 600)

        let sharedTrip = Trip(id: "trip-shared", name: "December Walk", startDate: t0, endDate: t0, updatedAt: t0)
        let privateTrip = Trip(id: "trip-private", name: "Winter Notes", startDate: t0.addingTimeInterval(-86_400 * 5), endDate: t0.addingTimeInterval(-86_400 * 4), updatedAt: t0)
        context.insert(sharedTrip)
        context.insert(privateTrip)

        let cases: [(id: String, circleID: String, expected: DailyRecipient)] = [
            ("dm-own-couple", SyncModelCoding.coupleCircleID, .couple),
            ("dm-own-circle", "c-friends", .circle(id: "c-friends")),
            ("dm-own-onlyme", "", .onlyMe)
        ]
        for item in cases {
            let m = DailyMoment(
                id: item.id, circleID: item.circleID, authorAccountID: MomentsAccount.localID,
                captureDate: t0, createdAt: t0, updatedAt: t0, placeName: "Corner Cafe", remarkText: "Sunlight \(item.id)"
            )
            context.insert(m)
            _ = try previews.write(previewJPEG, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: m.id))
        }
        try context.save()

        let scope: SharingScope = .selectedTrips([sharedTrip.id])

        // Recommendations never filter out shared chapters for any own moment, and preserve date ordering.
        for item in cases {
            let id = item.id
            let moment = try XCTUnwrap(try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == id }, in: context))
            XCTAssertTrue(DailyPromotionService.canPromote(moment: moment))
            XCTAssertEqual(DailyPromotionService.sourceRecipient(for: moment), item.expected)

            let recs = try DailyPromotionService.recommendedChapters(
                for: moment, sharingScope: scope, in: context, dailyCirclesEnabled: true
            )
            XCTAssertEqual(recs.map(\.tripID), [sharedTrip.id, privateTrip.id])
            XCTAssertEqual(recs.map(\.isSharedWithPartner), [true, false])
            XCTAssertEqual(recs.map(\.matchesCaptureDate), [true, false])

            let wholeRecs = try DailyPromotionService.recommendedChapters(
                for: moment, sharingScope: .wholeLibrary, in: context, dailyCirclesEnabled: true
            )
            XCTAssertEqual(wholeRecs.map(\.tripID), [sharedTrip.id, privateTrip.id])
            XCTAssertEqual(wholeRecs.map(\.isSharedWithPartner), [true, true])
        }

        // Promote all three own moments (including circle and onlyMe) into the shared chapter.
        var promotedResults: [DailyPromotionResult] = []
        for item in cases {
            let result = try DailyPromotionService.promote(
                momentID: item.id, to: .existingChapter(tripID: sharedTrip.id),
                in: context, previews: previews, now: t0.addingTimeInterval(60), dailyCirclesEnabled: true
            )
            XCTAssertEqual(result.sourceRecipient, item.expected)
            XCTAssertEqual(result.tripID, sharedTrip.id)
            XCTAssertFalse(result.createdNewChapter)
            XCTAssertFalse(result.linkedExistingMedia)
            XCTAssertFalse(result.alreadyPromoted)
            promotedResults.append(result)

            let readContext = ModelContext(container)
            let mediaID = result.mediaItemID
            let media = try XCTUnwrap(try SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == mediaID }, in: readContext))
            XCTAssertEqual(media.ownerAccountID, MomentsAccount.localID)
            XCTAssertEqual(media.sourceRaw, SyncModelCoding.sharedSourceRaw)
            XCTAssertEqual(media.width, 800)
            XCTAssertEqual(media.height, 600)
            XCTAssertNil(media.latitude)
            XCTAssertNil(media.longitude)
            XCTAssertNotNil(previews.data(mediaID: media.id))

            let momentID = item.id
            let moment = try XCTUnwrap(try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == momentID }, in: readContext))
            XCTAssertEqual(moment.promotedMediaID, media.id)
            XCTAssertEqual(moment.promotedTripID, sharedTrip.id)
            XCTAssertEqual(moment.updatedAt, t0, "Promotion markers are local-only and must not bump moment.updatedAt")
        }

        // SharingScopeResolver includes every promoted photo in the shared chapter just like any own photo.
        let store = SwiftDataSyncStore(context: ModelContext(container), accounts: accounts, orphans: SyncOrphanLinks(file: nil), previews: previews)
        let records = try store.allRecords()
        let includedSelected = SharingScopeResolver.includedKeys(scope: scope, records: records)
        let includedWhole = SharingScopeResolver.includedKeys(scope: .wholeLibrary, records: records)
        for result in promotedResults {
            let memID = try XCTUnwrap(result.memoryID)
            let expectedKeys: [SyncRecordKey] = [
                SyncRecordKey(.mediaItem, result.mediaItemID),
                SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: result.mediaItemID)),
                SyncRecordKey(.memory, memID),
                SyncRecordKey(.placeOverride, "\(result.mediaItemID):\(MomentsAccount.localID)")
            ]
            for key in expectedKeys {
                XCTAssertTrue(includedSelected.contains(key), "Expected \(key) included under selectedTrips")
                XCTAssertTrue(includedWhole.contains(key), "Expected \(key) included under wholeLibrary")
            }
        }

        // Also promote an own circle moment into a brand-new private chapter: not in selectedTrips([sharedTrip.id]),
        // but follows the chapter if that chapter is later included in scope.
        let privateCircleMoment = DailyMoment(
            id: "dm-own-new-chapter", circleID: "c-friends", authorAccountID: MomentsAccount.localID,
            captureDate: t0, createdAt: t0, updatedAt: t0, remarkText: "Quiet afternoon"
        )
        context.insert(privateCircleMoment)
        try context.save()

        let newChapterResult = try DailyPromotionService.promote(
            momentID: privateCircleMoment.id, to: .newChapter(name: "Weekend Coffee"),
            in: context, previews: previews, dailyCirclesEnabled: true
        )
        XCTAssertTrue(newChapterResult.createdNewChapter)
        let recordsAfterNew = try SwiftDataSyncStore(context: ModelContext(container), accounts: accounts, orphans: SyncOrphanLinks(file: nil), previews: previews).allRecords()
        let newMediaKey = SyncRecordKey(.mediaItem, newChapterResult.mediaItemID)
        XCTAssertFalse(SharingScopeResolver.includedKeys(scope: scope, records: recordsAfterNew).contains(newMediaKey))
        XCTAssertTrue(SharingScopeResolver.includedKeys(scope: .selectedTrips([newChapterResult.tripID]), records: recordsAfterNew).contains(newMediaKey))
    }

    // MARK: - 2. Others' Moments (Partner or Friend) Throw .notOwnMoment

    @MainActor
    func testOthersMomentsThrowNotOwnMomentWithZeroMutations() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let previews = SharedPreviewFiles(folder: dir("previews-others"))
        let previewJPEG = try makePreviewJPEG()

        let sharedTrip = Trip(id: "trip-shared", name: "Shared Walk", startDate: t0, endDate: t0, updatedAt: t0)
        let privateTrip = Trip(id: "trip-private", name: "Private Walk", startDate: t0, endDate: t0, updatedAt: t0)
        // Even if partner already has a matching synced MediaItem in the library, S4-1a refuses others' moments.
        let partnerMedia = MediaItem(id: "partner-media-1", captureDate: t0, trip: sharedTrip, originalContentHash: "hash-partner")
        partnerMedia.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerMedia.ownerAccountID = "_partner"
        context.insert(sharedTrip); context.insert(privateTrip); context.insert(partnerMedia)

        let foreignCases: [(id: String, circleID: String, author: String)] = [
            ("dm-partner-couple", SyncModelCoding.coupleCircleID, "_partner"),
            ("dm-friend-circle", "c-friends", "_friend-ajie"),
            ("dm-family-circle", "c-family", "_family-mom"),
            ("dm-other-onlyme", "", "_other")
        ]
        for item in foreignCases {
            let m = DailyMoment(
                id: item.id, circleID: item.circleID, authorAccountID: item.author,
                captureDate: t0, createdAt: t0, updatedAt: t0,
                originalContentHash: "hash-partner", remarkText: "Someone else's remark"
            )
            context.insert(m)
            _ = try previews.write(previewJPEG, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: m.id))
        }
        try context.save()

        let scope: SharingScope = .selectedTrips([sharedTrip.id])
        for item in foreignCases {
            let id = item.id
            let m = try XCTUnwrap(try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == id }, in: context))
            XCTAssertFalse(DailyPromotionService.canPromote(moment: m), "Expected canPromote == false for \(id)")
            XCTAssertTrue(try DailyPromotionService.recommendedChapters(for: m, sharingScope: scope, in: context, dailyCirclesEnabled: true).isEmpty)

            for target in [DailyPromotionTarget.existingChapter(tripID: sharedTrip.id), .existingChapter(tripID: privateTrip.id), .newChapter(name: "Should Not Exist")] {
                XCTAssertThrowsError(try DailyPromotionService.promote(
                    momentID: id, to: target, in: context, previews: previews, dailyCirclesEnabled: true
                )) { error in
                    XCTAssertEqual(error as? DailyPromotionError, .notOwnMoment, "Expected .notOwnMoment for \(id) -> \(target)")
                }
            }
        }

        let readContext = ModelContext(container)
        XCTAssertEqual(try readContext.fetch(FetchDescriptor<Trip>()).count, 2)
        XCTAssertEqual(try readContext.fetch(FetchDescriptor<MediaItem>()).count, 1)
        XCTAssertTrue(try readContext.fetch(FetchDescriptor<Memory>()).isEmpty)
        XCTAssertTrue(try readContext.fetch(FetchDescriptor<Comment>()).isEmpty)
    }

    // MARK: - 3. Words Migration: First Own Word -> Memory, Rest -> Comments In Time Order

    @MainActor
    func testOwnWordsMigrationMatrix() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let previews = SharedPreviewFiles(folder: dir("previews-words"))

        let trip = Trip(id: "trip-words", name: "Autumn", startDate: t0, endDate: t0, updatedAt: t0)
        context.insert(trip)

        // Case A: Remark + own replies (plus partner/friend/blank replies excluded).
        let mRemarkAndReplies = DailyMoment(
            id: "dm-remark-replies", circleID: "c-friends", authorAccountID: MomentsAccount.localID,
            captureDate: t0, createdAt: t0, updatedAt: t0, remarkText: "  First rain of autumn  "
        )
        context.insert(mRemarkAndReplies)
        context.insert(DailyReply(id: "ra-2", dailyMomentID: mRemarkAndReplies.id, authorAccountID: MomentsAccount.localID, text: "Brought an umbrella", createdAt: t0.addingTimeInterval(50), updatedAt: t0.addingTimeInterval(50)))
        context.insert(DailyReply(id: "ra-1", dailyMomentID: mRemarkAndReplies.id, authorAccountID: MomentsAccount.localID, text: "Smells like cedar", createdAt: t0.addingTimeInterval(10), updatedAt: t0.addingTimeInterval(10)))
        context.insert(DailyReply(id: "ra-partner", dailyMomentID: mRemarkAndReplies.id, authorAccountID: "_partner", text: "Partner comment", createdAt: t0.addingTimeInterval(20), updatedAt: t0.addingTimeInterval(20)))
        context.insert(DailyReply(id: "ra-friend", dailyMomentID: mRemarkAndReplies.id, authorAccountID: "_friend-ajie", text: "Friend comment", createdAt: t0.addingTimeInterval(30), updatedAt: t0.addingTimeInterval(30)))
        context.insert(DailyReply(id: "ra-blank", dailyMomentID: mRemarkAndReplies.id, authorAccountID: MomentsAccount.localID, text: "   \n  ", createdAt: t0.addingTimeInterval(40), updatedAt: t0.addingTimeInterval(40)))

        // Case B: No remark + 1 own reply (plus partner/friend replies excluded) -> that 1 own reply becomes Memory, 0 comments.
        let mNoRemarkOneReply = DailyMoment(
            id: "dm-no-remark-1", circleID: "c-friends", authorAccountID: MomentsAccount.localID,
            captureDate: t0, createdAt: t0, updatedAt: t0, remarkText: "   "
        )
        let rOneTime = t0.addingTimeInterval(15)
        context.insert(mNoRemarkOneReply)
        context.insert(DailyReply(id: "rb-friend", dailyMomentID: mNoRemarkOneReply.id, authorAccountID: "_friend-ajie", text: "Friend arrived earlier", createdAt: t0.addingTimeInterval(5), updatedAt: t0.addingTimeInterval(5)))
        context.insert(DailyReply(id: "rb-me-1", dailyMomentID: mNoRemarkOneReply.id, authorAccountID: MomentsAccount.localID, text: "  Late caption in reply  ", createdAt: rOneTime, updatedAt: rOneTime))

        // Case C: No remark + 3 own replies (inserted out of chronological order, plus others excluded)
        // -> earliest own reply becomes Memory, later 2 become Comments in time order.
        let mNoRemarkThreeReplies = DailyMoment(
            id: "dm-no-remark-3", circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID,
            captureDate: t0, createdAt: t0, updatedAt: t0, remarkText: ""
        )
        context.insert(mNoRemarkThreeReplies)
        context.insert(DailyReply(id: "rc-3", dailyMomentID: mNoRemarkThreeReplies.id, authorAccountID: MomentsAccount.localID, text: "Third own line", createdAt: t0.addingTimeInterval(30), updatedAt: t0.addingTimeInterval(30)))
        context.insert(DailyReply(id: "rc-partner", dailyMomentID: mNoRemarkThreeReplies.id, authorAccountID: "_partner", text: "Partner reply skipped", createdAt: t0.addingTimeInterval(2), updatedAt: t0.addingTimeInterval(2)))
        context.insert(DailyReply(id: "rc-1", dailyMomentID: mNoRemarkThreeReplies.id, authorAccountID: MomentsAccount.localID, text: "First own line", createdAt: t0.addingTimeInterval(10), updatedAt: t0.addingTimeInterval(10)))
        context.insert(DailyReply(id: "rc-2", dailyMomentID: mNoRemarkThreeReplies.id, authorAccountID: MomentsAccount.localID, text: "Second own line", createdAt: t0.addingTimeInterval(20), updatedAt: t0.addingTimeInterval(20)))

        // Case D: No own words at all (empty remark + only others' / blank replies) -> no Memory, no Comments.
        let mNoOwnWords = DailyMoment(
            id: "dm-no-own-words", circleID: "c-friends", authorAccountID: MomentsAccount.localID,
            captureDate: t0, createdAt: t0, updatedAt: t0, remarkText: "  \n "
        )
        context.insert(mNoOwnWords)
        context.insert(DailyReply(id: "rd-friend", dailyMomentID: mNoOwnWords.id, authorAccountID: "_friend-ajie", text: "Nice photo!", createdAt: t0.addingTimeInterval(10), updatedAt: t0.addingTimeInterval(10)))
        context.insert(DailyReply(id: "rd-blank", dailyMomentID: mNoOwnWords.id, authorAccountID: MomentsAccount.localID, text: "  ", createdAt: t0.addingTimeInterval(20), updatedAt: t0.addingTimeInterval(20)))

        // Case E: includeReplies: false skips replies.
        let mSkipReplies = DailyMoment(
            id: "dm-skip-replies", circleID: "", authorAccountID: MomentsAccount.localID,
            captureDate: t0, createdAt: t0, updatedAt: t0, remarkText: "Only caption"
        )
        context.insert(mSkipReplies)
        context.insert(DailyReply(id: "re-1", dailyMomentID: mSkipReplies.id, authorAccountID: MomentsAccount.localID, text: "Excluded by flag", createdAt: t0.addingTimeInterval(10), updatedAt: t0.addingTimeInterval(10)))
        try context.save()

        // Verify Case A: remark -> Memory, 2 own replies -> Comments in time order.
        let rA = try DailyPromotionService.promote(momentID: mRemarkAndReplies.id, to: .existingChapter(tripID: trip.id), in: context, previews: previews, includeReplies: true, dailyCirclesEnabled: true)
        let readA = ModelContext(container)
        let memAID = try XCTUnwrap(rA.memoryID)
        let memA = try XCTUnwrap(try SyncModelCoding.find(Memory.self, #Predicate { $0.id == memAID }, in: readA))
        XCTAssertEqual(memA.text, "First rain of autumn")
        XCTAssertEqual(memA.author, .me)
        XCTAssertEqual(memA.authorAccountID, MomentsAccount.localID)
        XCTAssertEqual(memA.updatedBy, MomentsAccount.localID)
        let commentsA = try readA.fetch(FetchDescriptor<Comment>(predicate: #Predicate { $0.memoryID == memAID })).sorted { $0.createdAt < $1.createdAt }
        XCTAssertEqual(commentsA.map(\.text), ["Smells like cedar", "Brought an umbrella"])
        XCTAssertTrue(commentsA.allSatisfy { $0.authorAccountID == MomentsAccount.localID })

        // Verify Case B: no remark + 1 own reply -> Memory only, 0 Comments, idempotent second call returns same memoryID.
        let rB = try DailyPromotionService.promote(momentID: mNoRemarkOneReply.id, to: .existingChapter(tripID: trip.id), in: context, previews: previews, includeReplies: true, dailyCirclesEnabled: true)
        let readB = ModelContext(container)
        let memBID = try XCTUnwrap(rB.memoryID)
        let memB = try XCTUnwrap(try SyncModelCoding.find(Memory.self, #Predicate { $0.id == memBID }, in: readB))
        XCTAssertEqual(memB.text, "Late caption in reply")
        XCTAssertEqual(memB.createdAt, rOneTime)
        XCTAssertEqual(memB.author, .me)
        XCTAssertEqual(memB.authorAccountID, MomentsAccount.localID)
        XCTAssertTrue(try readB.fetch(FetchDescriptor<Comment>(predicate: #Predicate { $0.memoryID == memBID })).isEmpty)

        let rBAgain = try DailyPromotionService.promote(momentID: mNoRemarkOneReply.id, to: .existingChapter(tripID: trip.id), in: context, previews: previews, includeReplies: true, dailyCirclesEnabled: true)
        XCTAssertTrue(rBAgain.alreadyPromoted)
        XCTAssertEqual(rBAgain.memoryID, memBID)

        // Verify Case C: no remark + 3 own replies -> earliest becomes Memory, next 2 become Comments in time order.
        let rC = try DailyPromotionService.promote(momentID: mNoRemarkThreeReplies.id, to: .existingChapter(tripID: trip.id), in: context, previews: previews, includeReplies: true, dailyCirclesEnabled: true)
        let readC = ModelContext(container)
        let memCID = try XCTUnwrap(rC.memoryID)
        let memC = try XCTUnwrap(try SyncModelCoding.find(Memory.self, #Predicate { $0.id == memCID }, in: readC))
        XCTAssertEqual(memC.text, "First own line")
        XCTAssertEqual(memC.author, .me)
        XCTAssertEqual(memC.authorAccountID, MomentsAccount.localID)
        let commentsC = try readC.fetch(FetchDescriptor<Comment>(predicate: #Predicate { $0.memoryID == memCID })).sorted { $0.createdAt < $1.createdAt }
        XCTAssertEqual(commentsC.map(\.text), ["Second own line", "Third own line"])
        XCTAssertTrue(commentsC.allSatisfy { $0.authorAccountID == MomentsAccount.localID })

        // Verify Case D: no own words -> no Memory and no Comments created.
        let rD = try DailyPromotionService.promote(momentID: mNoOwnWords.id, to: .existingChapter(tripID: trip.id), in: context, previews: previews, includeReplies: true, dailyCirclesEnabled: true)
        XCTAssertNil(rD.memoryID)
        let readD = ModelContext(container)
        let mediaDID = rD.mediaItemID
        let mediaD = try XCTUnwrap(try SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == mediaDID }, in: readD))
        XCTAssertTrue(mediaD.memories.isEmpty)

        // Verify Case E: includeReplies: false skips replies.
        let rE = try DailyPromotionService.promote(momentID: mSkipReplies.id, to: .existingChapter(tripID: trip.id), in: context, previews: previews, includeReplies: false, dailyCirclesEnabled: true)
        let memEID = try XCTUnwrap(rE.memoryID)
        let readE = ModelContext(container)
        XCTAssertTrue(try readE.fetch(FetchDescriptor<Comment>(predicate: #Predicate { $0.memoryID == memEID })).isEmpty)

        // Global check: every migrated Memory and Comment is authored by localID.
        let allMemories = try readE.fetch(FetchDescriptor<Memory>())
        let allComments = try readE.fetch(FetchDescriptor<Comment>())
        XCTAssertEqual(allMemories.count, 4)
        XCTAssertEqual(allComments.count, 4)
        XCTAssertTrue(allMemories.allSatisfy { $0.author == .me && $0.authorAccountID == MomentsAccount.localID })
        XCTAssertTrue(allComments.allSatisfy { $0.authorAccountID == MomentsAccount.localID })
    }

    // MARK: - 4. Own Existing Media Reuse & Idempotency

    @MainActor
    func testOwnExistingMediaDeduplicationAndIdempotency() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let previews = SharedPreviewFiles(folder: dir("previews-dedup"))

        let targetTrip = Trip(id: "trip-target", name: "Target", startDate: t0, endDate: t0, updatedAt: t0)
        let otherTrip = Trip(id: "trip-other", name: "Other", startDate: t0, endDate: t0, updatedAt: t0)

        let unattachedOwn = MediaItem(id: "own-unattached", captureDate: t0, originalContentHash: "sha-unattached")
        unattachedOwn.ownerAccountID = MomentsAccount.localID

        let alreadyInTargetOwn = MediaItem(id: "own-in-target", captureDate: t0, trip: targetTrip, photosLocalIdentifier: "ph-in-target")
        alreadyInTargetOwn.ownerAccountID = MomentsAccount.localID

        let inOtherTripOwn = MediaItem(id: "own-in-other", captureDate: t0, trip: otherTrip, originalContentHash: "sha-other-trip")
        inOtherTripOwn.ownerAccountID = MomentsAccount.localID

        let partnerSameHash = MediaItem(id: "partner-same-hash", captureDate: t0, trip: targetTrip, originalContentHash: "sha-partner-only")
        partnerSameHash.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerSameHash.ownerAccountID = "_partner"

        let mUnattached = DailyMoment(id: "dm-1", circleID: "c-friends", authorAccountID: MomentsAccount.localID, captureDate: t0, createdAt: t0, updatedAt: t0, originalContentHash: "sha-unattached", remarkText: "Reused unattached")
        let mInTarget = DailyMoment(id: "dm-2", circleID: "c-friends", authorAccountID: MomentsAccount.localID, captureDate: t0, createdAt: t0, updatedAt: t0, photosLocalIdentifier: "ph-in-target", remarkText: "Reused in target")
        let mInOther = DailyMoment(id: "dm-3", circleID: "c-friends", authorAccountID: MomentsAccount.localID, captureDate: t0, createdAt: t0, updatedAt: t0, originalContentHash: "sha-other-trip", remarkText: "Do not steal from other chapter")
        let mPartnerHash = DailyMoment(id: "dm-4", circleID: "c-friends", authorAccountID: MomentsAccount.localID, captureDate: t0, createdAt: t0, updatedAt: t0, originalContentHash: "sha-partner-only", remarkText: "Never reuse partner photo")

        context.insert(targetTrip); context.insert(otherTrip)
        context.insert(unattachedOwn); context.insert(alreadyInTargetOwn); context.insert(inOtherTripOwn); context.insert(partnerSameHash)
        context.insert(mUnattached); context.insert(mInTarget); context.insert(mInOther); context.insert(mPartnerHash)
        try context.save()

        // 1. Links unattached own media & attaches it to targetTrip.
        let r1 = try DailyPromotionService.promote(momentID: mUnattached.id, to: .existingChapter(tripID: targetTrip.id), in: context, previews: previews, dailyCirclesEnabled: true)
        XCTAssertTrue(r1.linkedExistingMedia)
        XCTAssertEqual(r1.mediaItemID, unattachedOwn.id)

        let read1 = ModelContext(container)
        let savedUnattached = try XCTUnwrap(try SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "own-unattached" }, in: read1))
        XCTAssertEqual(savedUnattached.trip?.id, targetTrip.id)

        // Idempotent re-promotion returns alreadyPromoted with matching IDs and no duplicate Memory.
        let r1Again = try DailyPromotionService.promote(momentID: mUnattached.id, to: .existingChapter(tripID: targetTrip.id), in: context, previews: previews, dailyCirclesEnabled: true)
        XCTAssertTrue(r1Again.alreadyPromoted)
        XCTAssertEqual(r1Again.mediaItemID, r1.mediaItemID)
        XCTAssertEqual(r1Again.tripID, r1.tripID)
        XCTAssertEqual(r1Again.memoryID, r1.memoryID)
        let read1Again = ModelContext(container)
        let savedUnattachedAgain = try XCTUnwrap(try SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "own-unattached" }, in: read1Again))
        XCTAssertEqual(savedUnattachedAgain.memories.count, 1)

        // 2. Links own media already inside targetTrip (even if targetTrip is shared).
        let r2 = try DailyPromotionService.promote(momentID: mInTarget.id, to: .existingChapter(tripID: targetTrip.id), in: context, previews: previews, dailyCirclesEnabled: true)
        XCTAssertTrue(r2.linkedExistingMedia)
        XCTAssertEqual(r2.mediaItemID, alreadyInTargetOwn.id)

        // 3. Does not steal own media from another chapter.
        let r3 = try DailyPromotionService.promote(momentID: mInOther.id, to: .existingChapter(tripID: targetTrip.id), in: context, previews: previews, dailyCirclesEnabled: true)
        XCTAssertFalse(r3.linkedExistingMedia)
        XCTAssertNotEqual(r3.mediaItemID, inOtherTripOwn.id)
        let read3 = ModelContext(container)
        let savedInOther = try XCTUnwrap(try SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "own-in-other" }, in: read3))
        XCTAssertEqual(savedInOther.trip?.id, otherTrip.id)

        // 4. Never links to a partner's MediaItem even when hashes match.
        let r4 = try DailyPromotionService.promote(momentID: mPartnerHash.id, to: .existingChapter(tripID: targetTrip.id), in: context, previews: previews, dailyCirclesEnabled: true)
        XCTAssertFalse(r4.linkedExistingMedia)
        XCTAssertNotEqual(r4.mediaItemID, partnerSameHash.id)
        let read4 = ModelContext(container)
        let savedPartner = try XCTUnwrap(try SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == "partner-same-hash" }, in: read4))
        XCTAssertTrue(savedPartner.memories.isEmpty)
    }

    // MARK: - 5. Flag Off, Error Guards & Isolated Context (Caller Unsaved Edits Survive Failures)

    @MainActor
    func testFlagOffErrorGuardsAndCallerUnsavedEditsSurvivePreviewAndSaveFailures() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let previews = SharedPreviewFiles(folder: dir("previews-guards"))

        let existingTrip = Trip(id: "trip-1", name: "Existing", startDate: t0, endDate: t0, updatedAt: t0)
        let unrelatedTrip = Trip(id: "trip-unrelated", name: "Original Name", startDate: t0, endDate: t0, updatedAt: t0)
        let moment = DailyMoment(id: "dm-ok", circleID: "c-friends", authorAccountID: MomentsAccount.localID, captureDate: t0, createdAt: t0, updatedAt: t0, remarkText: "Hi")
        let deletedMoment = DailyMoment(id: "dm-del", circleID: "c-friends", authorAccountID: MomentsAccount.localID, captureDate: t0, createdAt: t0, updatedAt: t0, deletedAt: t0)
        context.insert(existingTrip); context.insert(unrelatedTrip); context.insert(moment); context.insert(deletedMoment)
        try context.save()

        // Default flag is on; explicit flag-off override refuses cleanly.
        XCTAssertTrue(DailyCirclesFlag.isEnabled)
        XCTAssertTrue(try DailyPromotionService.recommendedChapters(for: moment, sharingScope: .selectedTrips([]), in: context, dailyCirclesEnabled: false).isEmpty)
        XCTAssertThrowsError(try DailyPromotionService.promote(
            momentID: moment.id, to: .existingChapter(tripID: existingTrip.id), in: context, previews: previews, dailyCirclesEnabled: false
        )) { XCTAssertEqual($0 as? DailyPromotionError, .featureDisabled) }

        // Missing / deleted moment & invalid chapter targets.
        XCTAssertTrue(try DailyPromotionService.recommendedChapters(for: deletedMoment, sharingScope: .selectedTrips([]), in: context, dailyCirclesEnabled: true).isEmpty)
        XCTAssertThrowsError(try DailyPromotionService.promote(
            momentID: "missing-id", to: .existingChapter(tripID: existingTrip.id), in: context, previews: previews, dailyCirclesEnabled: true
        )) { XCTAssertEqual($0 as? DailyPromotionError, .momentNotFound) }
        XCTAssertThrowsError(try DailyPromotionService.promote(
            momentID: deletedMoment.id, to: .existingChapter(tripID: existingTrip.id), in: context, previews: previews, dailyCirclesEnabled: true
        )) { XCTAssertEqual($0 as? DailyPromotionError, .momentDeleted) }
        XCTAssertThrowsError(try DailyPromotionService.promote(
            momentID: moment.id, to: .existingChapter(tripID: "missing-trip"), in: context, previews: previews, dailyCirclesEnabled: true
        )) { XCTAssertEqual($0 as? DailyPromotionError, .targetChapterNotFound) }
        XCTAssertThrowsError(try DailyPromotionService.promote(
            momentID: moment.id, to: .newChapter(name: "   "), in: context, previews: previews, dailyCirclesEnabled: true
        )) { XCTAssertEqual($0 as? DailyPromotionError, .emptyChapterName) }

        // Put unrelated unsaved edits into the caller's context (simulating user editing on mainContext).
        unrelatedTrip.name = "Unsaved User Rename"
        let unsavedDraftTrip = Trip(id: "trip-unsaved-draft", name: "Unsaved Draft", startDate: t0, endDate: t0, updatedAt: t0)
        context.insert(unsavedDraftTrip)
        XCTAssertTrue(context.hasChanges)

        // A) Forced preview-copy failure drops only the isolated work context; caller's unsaved edits survive.
        let previewJPEG = try makePreviewJPEG()
        let readOnlyDir = dir("readonly-previews")
        try FileManager.default.createDirectory(at: readOnlyDir, withIntermediateDirectories: true)
        let roPreviews = SharedPreviewFiles(folder: readOnlyDir)
        _ = try roPreviews.write(previewJPEG, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: moment.id))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnlyDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnlyDir.path) }

        XCTAssertThrowsError(try DailyPromotionService.promote(
            momentID: moment.id, to: .newChapter(name: "Dropped Preview Chapter"), in: context, previews: roPreviews, dailyCirclesEnabled: true
        )) { XCTAssertEqual($0 as? DailyPromotionError, .previewCopyFailed) }

        XCTAssertTrue(context.hasChanges, "Caller context must still hold its unsaved edits after preview-copy failure")
        XCTAssertEqual(unrelatedTrip.name, "Unsaved User Rename")
        XCTAssertEqual(try context.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == "trip-unsaved-draft" })).count, 1)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Trip>()).count, 3, "Caller context must have zero leaked chapters after preview-copy failure")
        XCTAssertTrue(try context.fetch(FetchDescriptor<MediaItem>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<Memory>()).isEmpty)
        XCTAssertNil(moment.promotedMediaID)
        XCTAssertNil(moment.promotedTripID)
        let afterPreviewFailStore = ModelContext(container)
        XCTAssertEqual(try afterPreviewFailStore.fetch(FetchDescriptor<Trip>()).count, 2)
        XCTAssertTrue(try afterPreviewFailStore.fetch(FetchDescriptor<MediaItem>()).isEmpty)
        XCTAssertNil(try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == "dm-ok" }, in: afterPreviewFailStore)?.promotedMediaID)

        // B) Forced save failure cleans up the copied preview, persists nothing, and leaves caller's unsaved edits intact.
        let writableDir = dir("writable-previews-savefail")
        let writablePreviews = SharedPreviewFiles(folder: writableDir)
        let sourceKey = SharedPreview.dailyMomentPreviewKey(momentID: moment.id)
        _ = try writablePreviews.write(previewJPEG, mediaID: sourceKey)
        let filesBeforeSaveFail = try Set(FileManager.default.contentsOfDirectory(atPath: writableDir.path))
        let forcedSaveError = NSError(domain: "DailyPromotionServiceTests", code: 500, userInfo: [NSLocalizedDescriptionKey: "Forced save failure"])

        XCTAssertThrowsError(try DailyPromotionService.promote(
            momentID: moment.id, to: .newChapter(name: "Dropped Save Chapter"),
            in: context, previews: writablePreviews, dailyCirclesEnabled: true,
            saveWorkContext: { _ in throw forcedSaveError }
        )) { XCTAssertEqual($0 as? DailyPromotionError, .saveFailed) }

        XCTAssertTrue(context.hasChanges, "Caller context must still hold its unsaved edits after save failure")
        XCTAssertEqual(unrelatedTrip.name, "Unsaved User Rename")
        XCTAssertEqual(try context.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == "trip-unsaved-draft" })).count, 1)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Trip>()).count, 3, "Caller context must have zero leaked chapters after save failure")
        XCTAssertTrue(try context.fetch(FetchDescriptor<MediaItem>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<Memory>()).isEmpty)
        XCTAssertNil(moment.promotedMediaID)
        XCTAssertNil(moment.promotedTripID)
        let afterSaveFailStore = ModelContext(container)
        XCTAssertEqual(try afterSaveFailStore.fetch(FetchDescriptor<Trip>()).count, 2)
        XCTAssertTrue(try afterSaveFailStore.fetch(FetchDescriptor<MediaItem>()).isEmpty)
        XCTAssertTrue(try afterSaveFailStore.fetch(FetchDescriptor<Memory>()).isEmpty)
        XCTAssertNil(try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == "dm-ok" }, in: afterSaveFailStore)?.promotedMediaID)
        let filesAfterSaveFail = try Set(FileManager.default.contentsOfDirectory(atPath: writableDir.path))
        XCTAssertEqual(filesAfterSaveFail, filesBeforeSaveFail, "Copied preview must be removed when workContext save fails")

        // Caller's context must still save its own edits cleanly afterward with zero leaked promotion rows.
        try context.save()
        let committedStore = ModelContext(container)
        XCTAssertEqual(try committedStore.fetch(FetchDescriptor<Trip>()).count, 3)
        XCTAssertEqual(try SyncModelCoding.find(Trip.self, #Predicate { $0.id == "trip-unrelated" }, in: committedStore)?.name, "Unsaved User Rename")
        XCTAssertNotNil(try SyncModelCoding.find(Trip.self, #Predicate { $0.id == "trip-unsaved-draft" }, in: committedStore))
        XCTAssertTrue(try committedStore.fetch(FetchDescriptor<MediaItem>()).isEmpty)
        XCTAssertTrue(try committedStore.fetch(FetchDescriptor<Memory>()).isEmpty)
        let committedMoment = try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == "dm-ok" }, in: committedStore)
        XCTAssertNil(committedMoment?.promotedMediaID)
        XCTAssertNil(committedMoment?.promotedTripID)
    }

    // MARK: - 6. CloudSyncEngine Syncs Promoted Media Strictly By Chapter Scope

    @MainActor
    func testCloudSyncEngineFollowsChapterScopeForPromotedOwnCircleMoments() async throws {
        let (container, previews, engine, circleZoneIDs) = try makeSyncEnvironment(circleIDs: ["c-friends"])
        let context = container.mainContext
        let previewJPEG = try makePreviewJPEG()

        let sharedTrip = Trip(id: "trip-shared", name: "Shared Walk", startDate: t0, endDate: t0, updatedAt: t0)
        let privateTrip = Trip(id: "trip-private", name: "Private Desk", startDate: t0, endDate: t0, updatedAt: t0)
        let circleToShared = DailyMoment(
            id: "dm-circle-to-shared", circleID: "c-friends", authorAccountID: MomentsAccount.localID,
            captureDate: t0, createdAt: t0, updatedAt: t0, placeName: "Bakery", remarkText: "Warm croissant"
        )
        let ownReply = DailyReply(id: "r-own", dailyMomentID: circleToShared.id, authorAccountID: MomentsAccount.localID, text: "Best in town", createdAt: t0.addingTimeInterval(5), updatedAt: t0.addingTimeInterval(5))
        let friendReply = DailyReply(id: "r-friend", dailyMomentID: circleToShared.id, authorAccountID: "_friend-ajie", text: "Friend note", createdAt: t0.addingTimeInterval(10), updatedAt: t0.addingTimeInterval(10))

        let circleToPrivate = DailyMoment(
            id: "dm-circle-to-private", circleID: "c-friends", authorAccountID: MomentsAccount.localID,
            captureDate: t0, createdAt: t0, updatedAt: t0, remarkText: "Keep in private chapter"
        )

        context.insert(DailyCircle(id: "c-friends", zoneName: SyncStateStore.circleZoneName(for: "c-friends"), name: "Friends"))
        context.insert(sharedTrip); context.insert(privateTrip)
        context.insert(circleToShared); context.insert(ownReply); context.insert(friendReply); context.insert(circleToPrivate)
        _ = try previews.write(previewJPEG, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: circleToShared.id))
        _ = try previews.write(previewJPEG, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: circleToPrivate.id))
        try context.save()

        let scope: SharingScope = .selectedTrips([sharedTrip.id])
        // Drain baseline sync state first (including asset-bearing daily moments).
        await engine.reconcile(sharingScope: scope, localChanges: .unknown)
        for zID in [sharedZoneID, ownZoneID] + Array(circleZoneIDs.values) {
            let outgoing = await engine.testBuildOutgoingRecords(forZoneID: zID)
            while await !engine.testSendAndConfirmNextBatch(forZoneID: zID).isEmpty {}
            let dailyMods = outgoing.saves.filter { $0.recordType == SyncRecordType.dailyMoment.rawValue }
            if !dailyMods.isEmpty {
                await engine.testApplyFetched(modifications: dailyMods)
            }
        }

        let sharedRes = try DailyPromotionService.promote(
            momentID: circleToShared.id, to: .existingChapter(tripID: sharedTrip.id),
            in: context, previews: previews, dailyCirclesEnabled: true
        )
        let privateRes = try DailyPromotionService.promote(
            momentID: circleToPrivate.id, to: .existingChapter(tripID: privateTrip.id),
            in: context, previews: previews, dailyCirclesEnabled: true
        )

        let readContext = ModelContext(container)
        let sharedMemID = try XCTUnwrap(sharedRes.memoryID)
        let sharedComments = try readContext.fetch(FetchDescriptor<Comment>(predicate: #Predicate { $0.memoryID == sharedMemID }))
        XCTAssertEqual(sharedComments.count, 1)
        XCTAssertEqual(sharedComments[0].authorAccountID, MomentsAccount.localID)

        await engine.reconcile(sharingScope: scope, localChanges: .unknown)
        let sharedPending = await engine.testPendingKeys(for: sharedZoneID)
        XCTAssertTrue(sharedPending.saves.contains(SyncRecordKey(.mediaItem, sharedRes.mediaItemID)))
        XCTAssertTrue(sharedPending.saves.contains(SyncRecordKey(.memory, sharedMemID)))
        XCTAssertTrue(sharedPending.saves.contains(SyncRecordKey(.comment, sharedComments[0].id)))
        XCTAssertFalse(sharedPending.saves.contains(SyncRecordKey(.mediaItem, privateRes.mediaItemID)))

        // Friend circle zone has zero outgoing writes from promoting.
        let friendZoneID = try XCTUnwrap(circleZoneIDs["c-friends"])
        let friendPending = await engine.testPendingKeys(for: friendZoneID)
        XCTAssertTrue(friendPending.saves.isEmpty)
        XCTAssertTrue(friendPending.deletes.isEmpty)

        // When the private chapter is later shared, its promoted own photo follows the chapter.
        await engine.reconcile(sharingScope: .selectedTrips([sharedTrip.id, privateTrip.id]), localChanges: .unknown)
        let expandedPending = await engine.testPendingKeys(for: sharedZoneID)
        XCTAssertTrue(expandedPending.saves.contains(SyncRecordKey(.mediaItem, privateRes.mediaItemID)))
    }

    // MARK: - 7. S4-1b Friend & Partner Daily Promotion With Sanitized Provenance Copy

    @MainActor
    func testS41bPromotesFriendAndPartnerMomentsWithSanitizedDailySourceJSON() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let previews = SharedPreviewFiles(folder: dir("previews-s41b"))
        let cleanJPEG = try makePreviewJPEG(width: 640, height: 480)
        // Inject a synthetic APP1 EXIF segment right after SOI (FF D8) to verify EXIF stripping.
        var exifPayload = Data([0xFF, 0xE1, 0x00, 0x10])
        exifPayload.append(Data("Exif\0\0FAKEEXIF".utf8))
        var dirtyJPEG = Data(cleanJPEG.prefix(2))
        dirtyJPEG.append(exifPayload)
        dirtyJPEG.append(cleanJPEG.dropFirst(2))
        XCTAssertTrue(dirtyJPEG.range(of: Data("FAKEEXIF".utf8)) != nil)

        let sharedTrip = Trip(id: "trip-shared", name: "December Walk", startDate: t0, endDate: t0, updatedAt: t0)
        let friendCircle = DailyCircle(
            id: "c-friends",
            zoneName: SyncStateStore.circleZoneName(for: "c-friends"),
            name: "Coffee Friends",
            kind: .group,
            memberNamesJSON: #"{"_friend-ajie":"A-Jie","_friend-lin":"Lin"}"#
        )
        context.insert(sharedTrip)
        context.insert(friendCircle)

        let friendMoment = DailyMoment(
            id: "dm-friend-s41b",
            circleID: "c-friends",
            authorAccountID: "_friend-ajie",
            authorDisplayName: "",
            captureDate: t0,
            createdAt: t0,
            updatedAt: t0,
            originalContentHash: "friend-hash-must-not-copy",
            photosLocalIdentifier: "friend-local-id-must-not-copy",
            placeName: "Corner Bakery",
            remarkText: "  Fresh croissants right out of the oven  "
        )
        let partnerMoment = DailyMoment(
            id: "dm-partner-s41b",
            circleID: SyncModelCoding.coupleCircleID,
            authorAccountID: "_partner",
            authorDisplayName: "Sam",
            captureDate: t0,
            createdAt: t0.addingTimeInterval(30),
            updatedAt: t0.addingTimeInterval(30),
            remarkText: "Sunset by the harbor"
        )
        let foreignOnlyMe = DailyMoment(
            id: "dm-foreign-onlyme",
            circleID: "",
            authorAccountID: "_other",
            authorDisplayName: "Other",
            captureDate: t0,
            createdAt: t0,
            updatedAt: t0
        )
        context.insert(friendMoment)
        context.insert(partnerMoment)
        context.insert(foreignOnlyMe)

        // Replies under friendMoment: 2 friend replies (out of order) + 2 promoter own replies + 1 blank reply.
        context.insert(DailyReply(id: "fr-2", dailyMomentID: friendMoment.id, authorAccountID: "_friend-lin", authorDisplayName: "", text: "Save me one!", createdAt: t0.addingTimeInterval(40), updatedAt: t0.addingTimeInterval(40)))
        context.insert(DailyReply(id: "fr-1", dailyMomentID: friendMoment.id, authorAccountID: "_friend-ajie", authorDisplayName: "A-Jie", text: "Still warm", createdAt: t0.addingTimeInterval(10), updatedAt: t0.addingTimeInterval(10)))
        context.insert(DailyReply(id: "own-2", dailyMomentID: friendMoment.id, authorAccountID: MomentsAccount.localID, authorDisplayName: "Me", text: "Let's go again next Sunday", createdAt: t0.addingTimeInterval(50), updatedAt: t0.addingTimeInterval(50)))
        context.insert(DailyReply(id: "own-1", dailyMomentID: friendMoment.id, authorAccountID: MomentsAccount.localID, authorDisplayName: "Me", text: "My favorite bakery in town", createdAt: t0.addingTimeInterval(20), updatedAt: t0.addingTimeInterval(20)))
        context.insert(DailyReply(id: "fr-blank", dailyMomentID: friendMoment.id, authorAccountID: "_friend-lin", authorDisplayName: "Lin", text: "   ", createdAt: t0.addingTimeInterval(25), updatedAt: t0.addingTimeInterval(25)))

        _ = try previews.write(dirtyJPEG, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: friendMoment.id))
        _ = try previews.write(cleanJPEG, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: partnerMoment.id))
        try context.save()

        XCTAssertTrue(DailyPromotionService.canPromote(moment: friendMoment, allowOthers: true))
        XCTAssertTrue(DailyPromotionService.canPromote(moment: partnerMoment, allowOthers: true))
        XCTAssertFalse(DailyPromotionService.canPromote(moment: foreignOnlyMe, allowOthers: true))

        XCTAssertThrowsError(try DailyPromotionService.promote(
            momentID: foreignOnlyMe.id, to: .existingChapter(tripID: sharedTrip.id),
            in: context, previews: previews, dailyCirclesEnabled: true, allowOthers: true
        )) { XCTAssertEqual($0 as? DailyPromotionError, .notOwnMoment) }

        // 1. Promote friend moment into sharedTrip.
        let friendResult = try DailyPromotionService.promote(
            momentID: friendMoment.id, to: .existingChapter(tripID: sharedTrip.id),
            in: context, previews: previews, includeReplies: true, now: t0.addingTimeInterval(100),
            dailyCirclesEnabled: true, allowOthers: true
        )
        XCTAssertFalse(friendResult.linkedExistingMedia)
        XCTAssertFalse(friendResult.alreadyPromoted)

        let read1 = ModelContext(container)
        let friendMediaID = friendResult.mediaItemID
        let copiedMedia = try XCTUnwrap(try SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == friendMediaID }, in: read1))
        XCTAssertEqual(copiedMedia.ownerAccountID, MomentsAccount.localID)
        XCTAssertEqual(copiedMedia.sourceRaw, SyncModelCoding.sharedSourceRaw)
        XCTAssertNil(copiedMedia.latitude)
        XCTAssertNil(copiedMedia.longitude)
        XCTAssertNil(copiedMedia.photosLocalIdentifier)
        XCTAssertNil(copiedMedia.originalContentHash)

        // Copied preview must be EXIF-stripped.
        let copiedPreview = try XCTUnwrap(previews.data(mediaID: copiedMedia.id))
        XCTAssertNil(copiedPreview.range(of: Data("FAKEEXIF".utf8)), "EXIF must be stripped from S4-1b promoted preview")

        // Verify dailySourceJSON provenance and zero raw accountID leaks.
        let rawJSON = try XCTUnwrap(copiedMedia.dailySourceJSON)
        XCTAssertFalse(rawJSON.contains("_friend-ajie"))
        XCTAssertFalse(rawJSON.contains("_friend-lin"))
        XCTAssertFalse(rawJSON.contains(MomentsAccount.localID))
        let decodedSource = try XCTUnwrap(PromotedDailySource.decode(from: rawJSON))
        XCTAssertEqual(decodedSource.schemaVersion, 1)
        XCTAssertEqual(decodedSource.authorDisplayName, "A-Jie")
        XCTAssertEqual(decodedSource.circleName, "Coffee Friends")
        XCTAssertEqual(decodedSource.circleKind, .group)
        XCTAssertEqual(decodedSource.remarkText, "Fresh croissants right out of the oven")
        XCTAssertEqual(decodedSource.sourceDailyMomentID, friendMoment.id)
        XCTAssertEqual(decodedSource.friendReplies.map(\.id), ["fr-1", "fr-2"])
        XCTAssertEqual(decodedSource.friendReplies.map(\.authorDisplayName), ["A-Jie", "Lin"])
        XCTAssertEqual(decodedSource.friendReplies.map(\.text), ["Still warm", "Save me one!"])

        // Promoter's own replies became normal own Memory + own Comment; friend's remark did NOT become Memory.
        let ownMemID = try XCTUnwrap(friendResult.memoryID)
        let ownMem = try XCTUnwrap(try SyncModelCoding.find(Memory.self, #Predicate { $0.id == ownMemID }, in: read1))
        XCTAssertEqual(ownMem.text, "My favorite bakery in town")
        XCTAssertEqual(ownMem.author, .me)
        XCTAssertEqual(ownMem.authorAccountID, MomentsAccount.localID)
        let ownComments = try read1.fetch(FetchDescriptor<Comment>(predicate: #Predicate { $0.memoryID == ownMemID }))
        XCTAssertEqual(ownComments.map(\.text), ["Let's go again next Sunday"])
        XCTAssertTrue(ownComments.allSatisfy { $0.authorAccountID == MomentsAccount.localID })

        // 2. Promote partner moment (no own replies -> memoryID == nil, provenance stays in dailySourceJSON).
        let partnerResult = try DailyPromotionService.promote(
            momentID: partnerMoment.id, to: .existingChapter(tripID: sharedTrip.id),
            in: context, previews: previews, includeReplies: true, dailyCirclesEnabled: true, allowOthers: true
        )
        XCTAssertNil(partnerResult.memoryID)
        let read2 = ModelContext(container)
        let partnerMediaID = partnerResult.mediaItemID
        let partnerCopy = try XCTUnwrap(try SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == partnerMediaID }, in: read2))
        XCTAssertTrue(partnerCopy.memories.isEmpty)
        let partnerSource = try XCTUnwrap(PromotedDailySource.decode(from: partnerCopy.dailySourceJSON))
        XCTAssertEqual(partnerSource.authorDisplayName, "Sam")
        XCTAssertEqual(partnerSource.circleKind, .couple)
        XCTAssertEqual(partnerSource.remarkText, "Sunset by the harbor")
        XCTAssertTrue(partnerSource.friendReplies.isEmpty)
    }

    @MainActor
    func testS41bPromotedCopySurvivesOriginalDeletionEditAndCircleLeave() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let previews = SharedPreviewFiles(folder: dir("previews-s41b-survive"))
        let previewJPEG = try makePreviewJPEG()

        let sharedTrip = Trip(id: "trip-keep", name: "Keep Forever", startDate: t0, endDate: t0, updatedAt: t0)
        let circle = DailyCircle(id: "c-leave", zoneName: SyncStateStore.circleZoneName(for: "c-leave"), name: "Weekend Crew", kind: .direct)
        let moment = DailyMoment(
            id: "dm-leave", circleID: "c-leave", authorAccountID: "_friend-sam", authorDisplayName: "Sam",
            captureDate: t0, createdAt: t0, updatedAt: t0, remarkText: "Original moment words"
        )
        let reply = DailyReply(id: "r-leave", dailyMomentID: moment.id, authorAccountID: "_friend-sam", authorDisplayName: "Sam", text: "Friend reply", createdAt: t0.addingTimeInterval(5), updatedAt: t0.addingTimeInterval(5))
        let ownReply = DailyReply(id: "r-own", dailyMomentID: moment.id, authorAccountID: MomentsAccount.localID, text: "My memory of that day", createdAt: t0.addingTimeInterval(10), updatedAt: t0.addingTimeInterval(10))
        context.insert(sharedTrip); context.insert(circle); context.insert(moment); context.insert(reply); context.insert(ownReply)
        _ = try previews.write(previewJPEG, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: moment.id))
        try context.save()

        let result = try DailyPromotionService.promote(
            momentID: moment.id, to: .existingChapter(tripID: sharedTrip.id),
            in: context, previews: previews, dailyCirclesEnabled: true, allowOthers: true
        )

        // Mutate, delete original moment/replies/circle, and remove original daily preview file.
        moment.remarkText = "Edited after promotion"
        context.delete(reply)
        context.delete(ownReply)
        context.delete(moment)
        context.delete(circle)
        try context.save()
        previews.remove(mediaID: SharedPreview.dailyMomentPreviewKey(momentID: "dm-leave"))

        // Promoted copy, dailySourceJSON, preview file, and own Memory stay 100% intact.
        let verifyContext = ModelContext(container)
        let mediaID = result.mediaItemID
        let copy = try XCTUnwrap(try SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == mediaID }, in: verifyContext))
        let source = try XCTUnwrap(PromotedDailySource.decode(from: copy.dailySourceJSON))
        XCTAssertEqual(source.authorDisplayName, "Sam")
        XCTAssertEqual(source.circleName, "Weekend Crew")
        XCTAssertEqual(source.circleKind, .direct)
        XCTAssertEqual(source.remarkText, "Original moment words")
        XCTAssertEqual(source.friendReplies.map(\.text), ["Friend reply"])
        XCTAssertNotNil(previews.data(mediaID: copy.id))
        XCTAssertEqual(copy.memories.map(\.text), ["My memory of that day"])

        // Promoted copy follows its chapter into SharingScopeResolver.
        let syncStore = SwiftDataSyncStore(context: verifyContext, accounts: accounts, orphans: SyncOrphanLinks(file: nil), previews: previews)
        let records = try syncStore.allRecords()
        let included = SharingScopeResolver.includedKeys(scope: .selectedTrips([sharedTrip.id]), records: records)
        XCTAssertTrue(included.contains(SyncRecordKey(.mediaItem, copy.id)))
    }

    @MainActor
    func testS41bDeleteAndRePromoteCreatesNewMediaItemUUIDWithFreshDailySourceJSON() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let previews = SharedPreviewFiles(folder: dir("previews-s41b-repromote"))
        let previewJPEG = try makePreviewJPEG()

        let trip = Trip(id: "trip-repromote", name: "Re-Promote Chapter", startDate: t0, endDate: t0, updatedAt: t0)
        let circle = DailyCircle(id: "c-repromote", zoneName: SyncStateStore.circleZoneName(for: "c-repromote"), name: "Weekend Crew", kind: .group)
        let moment = DailyMoment(
            id: "dm-repromote", circleID: "c-repromote", authorAccountID: "_friend-lin", authorDisplayName: "Lin",
            captureDate: t0, createdAt: t0, updatedAt: t0, remarkText: "First capture"
        )
        context.insert(trip); context.insert(circle); context.insert(moment)
        _ = try previews.write(previewJPEG, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: moment.id))
        try context.save()

        let first = try DailyPromotionService.promote(
            momentID: moment.id, to: .existingChapter(tripID: trip.id),
            in: context, previews: previews, dailyCirclesEnabled: true, allowOthers: true
        )
        XCTAssertFalse(first.alreadyPromoted)

        // Soft-delete the first promoted copy and re-promote -> fresh MediaItem UUID + fresh dailySourceJSON.
        let deleteCtx = ModelContext(container)
        let firstID = first.mediaItemID
        let firstMedia = try XCTUnwrap(try SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == firstID }, in: deleteCtx))
        firstMedia.deletedAt = t0.addingTimeInterval(60)
        try deleteCtx.save()

        let second = try DailyPromotionService.promote(
            momentID: moment.id, to: .existingChapter(tripID: trip.id),
            in: context, previews: previews, dailyCirclesEnabled: true, allowOthers: true
        )
        XCTAssertFalse(second.alreadyPromoted)
        XCTAssertNotEqual(second.mediaItemID, first.mediaItemID, "Re-promoting after delete must allocate a new MediaItem UUID")

        let readCtx = ModelContext(container)
        let secondID = second.mediaItemID
        let secondMedia = try XCTUnwrap(try SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == secondID }, in: readCtx))
        let secondSource = try XCTUnwrap(PromotedDailySource.decode(from: secondMedia.dailySourceJSON))
        XCTAssertEqual(secondSource.authorDisplayName, "Lin")
        XCTAssertEqual(secondSource.remarkText, "First capture")
    }

    @MainActor
    func testS41bOversizedNamesClampInsteadOfSilentlyNilAndFailClosedWhenUnencodable() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let previews = SharedPreviewFiles(folder: dir("previews-s41b-oversized"))
        let previewJPEG = try makePreviewJPEG()

        let trip = Trip(id: "trip-oversized", name: "Oversized Test", startDate: t0, endDate: t0, updatedAt: t0)
        let hugeCircleName = String(repeating: "Coffee", count: 8_000) // 48 KB
        let hugeAuthorName = String(repeating: "Friend", count: 8_000) // 48 KB
        let circle = DailyCircle(id: "c-huge", zoneName: SyncStateStore.circleZoneName(for: "c-huge"), name: hugeCircleName, kind: .group)
        let moment = DailyMoment(
            id: "dm-huge-names", circleID: "c-huge", authorAccountID: "_friend-huge", authorDisplayName: hugeAuthorName,
            captureDate: t0, createdAt: t0, updatedAt: t0, remarkText: "Great afternoon"
        )
        context.insert(trip); context.insert(circle); context.insert(moment)
        _ = try previews.write(previewJPEG, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: moment.id))
        try context.save()

        let result = try DailyPromotionService.promote(
            momentID: moment.id, to: .existingChapter(tripID: trip.id),
            in: context, previews: previews, dailyCirclesEnabled: true, allowOthers: true
        )
        let readCtx = ModelContext(container)
        let mediaID = result.mediaItemID
        let copied = try XCTUnwrap(try SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == mediaID }, in: readCtx))
        let rawJSON = try XCTUnwrap(copied.dailySourceJSON, "Oversized names must clamp cleanly and never silently yield dailySourceJSON = nil")
        XCTAssertLessThanOrEqual(rawJSON.utf8.count, PromotedDailySource.maxEncodedBytes)
        let decoded = try XCTUnwrap(PromotedDailySource.decode(from: rawJSON))
        XCTAssertEqual(decoded.circleName.count, PromotedDailySource.maxNameCharacters)
        XCTAssertEqual(decoded.authorDisplayName.count, PromotedDailySource.maxNameCharacters)

        // If encoding itself ever fails (e.g., an absurdly huge 40 KB sourceDailyMomentID), fail closed with zero persistence.
        let unencodableID = String(repeating: "m", count: 40_000)
        let impossibleMoment = DailyMoment(
            id: unencodableID, circleID: "c-huge", authorAccountID: "_friend-huge", authorDisplayName: "Lin",
            captureDate: t0, createdAt: t0, updatedAt: t0, remarkText: "Note"
        )
        context.insert(impossibleMoment)
        try context.save()
        let mediaCountBefore = try readCtx.fetch(FetchDescriptor<MediaItem>()).count
        XCTAssertThrowsError(try DailyPromotionService.promote(
            momentID: unencodableID, to: .existingChapter(tripID: trip.id),
            in: context, previews: previews, dailyCirclesEnabled: true, allowOthers: true
        )) { error in
            XCTAssertEqual(error as? DailyPromotionError, .sourceEncodingFailed)
        }
        let mediaCountAfter = try ModelContext(container).fetch(FetchDescriptor<MediaItem>()).count
        XCTAssertEqual(mediaCountAfter, mediaCountBefore, "Failed source encoding must persist zero MediaItems")
    }

    @MainActor
    func testS41bScrubsMemberNamesKeysAndCKCurrentUserDefaultNameAndFallsBackToMemberName() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let previews = SharedPreviewFiles(folder: dir("previews-s41b-scrub"))
        let previewJPEG = try makePreviewJPEG()

        let trip = Trip(id: "trip-scrub", name: "Scrub Test", startDate: t0, endDate: t0, updatedAt: t0)
        let circle = DailyCircle(
            id: "c-scrub",
            zoneName: SyncStateStore.circleZoneName(for: "c-scrub"),
            name: "member-lurker-id", // matches a non-participating memberNames key -> must be scrubbed!
            kind: .group,
            memberNamesJSON: #"{"_friend-ajie":"A-Jie","member-lurker-id":"Lurker","reply-acct":"Lin"}"#
        )
        // Moment author's explicit display name is CKCurrentUserDefaultName -> scrubs empty and falls back to memberNames["_friend-ajie"] = "A-Jie".
        let moment = DailyMoment(
            id: "dm-scrub", circleID: "c-scrub", authorAccountID: "_friend-ajie",
            authorDisplayName: CKCurrentUserDefaultName,
            captureDate: t0, createdAt: t0, updatedAt: t0, remarkText: "Scrub check"
        )
        // Reply 1: explicit display name is another member's account key -> scrubs empty and falls back to "Lin".
        let replyFallback = DailyReply(
            id: "r-fallback", dailyMomentID: moment.id, authorAccountID: "reply-acct",
            authorDisplayName: "member-lurker-id", text: "Fallback reply",
            createdAt: t0.addingTimeInterval(10), updatedAt: t0.addingTimeInterval(10)
        )
        // Reply 2: explicit display name is CKCurrentUserDefaultName and account is absent from memberNames -> becomes "".
        let replyDefaultOwner = DailyReply(
            id: "r-default-owner", dailyMomentID: moment.id, authorAccountID: "_unlisted-friend",
            authorDisplayName: CKCurrentUserDefaultName, text: "Default owner reply",
            createdAt: t0.addingTimeInterval(20), updatedAt: t0.addingTimeInterval(20)
        )
        context.insert(trip); context.insert(circle); context.insert(moment)
        context.insert(replyFallback); context.insert(replyDefaultOwner)
        _ = try previews.write(previewJPEG, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: moment.id))
        try context.save()

        let result = try DailyPromotionService.promote(
            momentID: moment.id, to: .existingChapter(tripID: trip.id),
            in: context, previews: previews, dailyCirclesEnabled: true, allowOthers: true
        )
        let readCtx = ModelContext(container)
        let mediaID = result.mediaItemID
        let copied = try XCTUnwrap(try SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == mediaID }, in: readCtx))
        let rawJSON = try XCTUnwrap(copied.dailySourceJSON)
        XCTAssertFalse(rawJSON.contains("member-lurker-id"))
        XCTAssertFalse(rawJSON.contains(CKCurrentUserDefaultName))
        XCTAssertFalse(rawJSON.contains("_friend-ajie"))
        XCTAssertFalse(rawJSON.contains("reply-acct"))

        let decoded = try XCTUnwrap(PromotedDailySource.decode(from: rawJSON))
        XCTAssertEqual(decoded.circleName, "", "circleName matching memberNames.keys must be scrubbed")
        XCTAssertEqual(decoded.authorDisplayName, "A-Jie", "Scrubbed explicit display name should fall back to memberNames")
        XCTAssertEqual(decoded.friendReplies.map(\.authorDisplayName), ["Lin", ""])
    }

    @MainActor
    func testS41bCorruptPreviewFailsClosedAndNonJPEGFallsBackToScrubbedJPEG() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let previewFolder = dir("previews-s41b-corrupt-png")
        let previews = SharedPreviewFiles(folder: previewFolder)

        let trip = Trip(id: "trip-img", name: "Image Paths", startDate: t0, endDate: t0, updatedAt: t0)
        let circle = DailyCircle(id: "c-img", zoneName: SyncStateStore.circleZoneName(for: "c-img"), name: "Photo Friends", kind: .group)
        let corruptMoment = DailyMoment(
            id: "dm-corrupt", circleID: "c-img", authorAccountID: "_friend-a", authorDisplayName: "A-Jie",
            captureDate: t0, createdAt: t0, updatedAt: t0, remarkText: "Corrupt bytes"
        )
        let pngMoment = DailyMoment(
            id: "dm-png", circleID: "c-img", authorAccountID: "_friend-a", authorDisplayName: "A-Jie",
            captureDate: t0, createdAt: t0.addingTimeInterval(10), updatedAt: t0.addingTimeInterval(10), remarkText: "PNG bytes"
        )
        context.insert(trip); context.insert(circle); context.insert(corruptMoment); context.insert(pngMoment)

        // 1. Corrupt/unscrubbable preview bytes -> throws .previewCopyFailed with zero MediaItem & zero new preview files saved.
        _ = try previews.write(Data("NOT_AN_IMAGE_AT_ALL_0123456789".utf8), mediaID: SharedPreview.dailyMomentPreviewKey(momentID: corruptMoment.id))
        try context.save()

        let filesBefore = try FileManager.default.contentsOfDirectory(atPath: previewFolder.path)
        XCTAssertThrowsError(try DailyPromotionService.promote(
            momentID: corruptMoment.id, to: .existingChapter(tripID: trip.id),
            in: context, previews: previews, dailyCirclesEnabled: true, allowOthers: true
        )) { error in
            XCTAssertEqual(error as? DailyPromotionError, .previewCopyFailed)
        }
        XCTAssertTrue(try ModelContext(container).fetch(FetchDescriptor<MediaItem>()).isEmpty, "Corrupt preview must persist zero MediaItems")
        let filesAfter = try FileManager.default.contentsOfDirectory(atPath: previewFolder.path)
        XCTAssertEqual(filesAfter, filesBefore, "Corrupt preview must leave zero copied preview files")

        // 2. Non-JPEG PNG with EXIF/GPS metadata -> falls back to SharedPreview.render(imageData:) and outputs clean scrubbed JPEG.
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let cgCtx = try XCTUnwrap(CGContext(
            data: nil, width: 320, height: 240, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        cgCtx.setFillColor(CGColor(srgbRed: 0.25, green: 0.55, blue: 0.75, alpha: 1))
        cgCtx.fill(CGRect(x: 0, y: 0, width: 320, height: 240))
        let cgImage = try XCTUnwrap(cgCtx.makeImage())

        let pngBuffer = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(pngBuffer, "public.png" as CFString, 1, nil))
        let pngMeta: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "SECRET_PNG_EXIF_MARKER"],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 33.5731, kCGImagePropertyGPSLongitude: -7.5898],
        ]
        CGImageDestinationAddImage(dest, cgImage, pngMeta as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let pngData = pngBuffer as Data
        // Verify SharedPreview.stripMetadataSegments returns nil for PNG (forcing the render fallback).
        XCTAssertNil(SharedPreview.stripMetadataSegments(from: pngData))

        _ = try previews.write(pngData, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: pngMoment.id))
        let pngResult = try DailyPromotionService.promote(
            momentID: pngMoment.id, to: .existingChapter(tripID: trip.id),
            in: context, previews: previews, dailyCirclesEnabled: true, allowOthers: true
        )
        let renderedBytes = try XCTUnwrap(previews.data(mediaID: pngResult.mediaItemID))
        XCTAssertEqual(Array(renderedBytes.prefix(2)), [0xFF, 0xD8], "PNG fallback must produce a JPEG preview")
        XCTAssertNil(renderedBytes.range(of: Data("SECRET_PNG_EXIF_MARKER".utf8)))
        let renderedSource = try XCTUnwrap(CGImageSourceCreateWithData(renderedBytes as CFData, nil))
        let renderedProps = (CGImageSourceCopyPropertiesAtIndex(renderedSource, 0, nil) as? [CFString: Any]) ?? [:]
        XCTAssertNil(renderedProps[kCGImagePropertyExifDictionary], "Rendered JPEG must contain zero EXIF dictionary")
        XCTAssertNil(renderedProps[kCGImagePropertyGPSDictionary], "Rendered JPEG must contain zero GPS dictionary")
    }
}
