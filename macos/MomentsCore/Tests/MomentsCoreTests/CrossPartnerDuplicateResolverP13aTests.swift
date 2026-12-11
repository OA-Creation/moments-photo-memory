import Foundation
import XCTest
@testable import MomentsCore

final class CrossPartnerDuplicateResolverP13aTests: XCTestCase {
    /// 2026-06-15 10:00:00.345 UTC (carries sub-second precision).
    private let subsecondBase = Date(timeIntervalSince1970: 1_781_517_600.345)
    /// 2026-06-15 10:00:00.000 UTC (whole-second EXIF precision).
    private let wholeSecondBase = Date(timeIntervalSince1970: 1_781_517_600.0)
    private let kyoto = GeoPoint(latitude: 35.0116, longitude: 135.7681)
    private let kyotoTenMetersAway = GeoPoint(latitude: 35.01168, longitude: 135.7681)
    private let kyotoHundredMetersAway = GeoPoint(latitude: 35.0126, longitude: 135.7681)

    // MARK: - Strict Anti-Burst & Same-Owner Protection

    func testNeverCollapsesTwoItemsOwnedBySamePerson() {
        let frame1 = CrossPartnerDuplicateCandidate(
            id: "own-1",
            isOwn: true,
            hasLocalOriginal: true,
            mediaKind: .photo,
            captureDate: subsecondBase,
            width: 4032,
            height: 3024,
            perceptualHash: "0123456789abcdef",
            location: kyoto
        )
        let frame2 = CrossPartnerDuplicateCandidate(
            id: "own-2",
            isOwn: true,
            hasLocalOriginal: true,
            mediaKind: .photo,
            captureDate: subsecondBase.addingTimeInterval(0.01),
            width: 4032,
            height: 3024,
            perceptualHash: "0123456789abcdef",
            location: kyoto
        )
        XCTAssertFalse(CrossPartnerDuplicateResolver.isMatch(frame1, frame2))
        XCTAssertTrue(CrossPartnerDuplicateResolver.resolve([frame1, frame2]).isEmpty)

        // Same for two partner-owned items.
        let p1 = CrossPartnerDuplicateCandidate(
            id: "partner-1",
            isOwn: false,
            hasLocalOriginal: false,
            mediaKind: .photo,
            captureDate: subsecondBase,
            width: 4032,
            height: 3024,
            perceptualHash: "0123456789abcdef"
        )
        let p2 = CrossPartnerDuplicateCandidate(
            id: "partner-2",
            isOwn: false,
            hasLocalOriginal: false,
            mediaKind: .photo,
            captureDate: subsecondBase.addingTimeInterval(0.01),
            width: 4032,
            height: 3024,
            perceptualHash: "0123456789abcdef"
        )
        XCTAssertFalse(CrossPartnerDuplicateResolver.isMatch(p1, p2))
        XCTAssertTrue(CrossPartnerDuplicateResolver.resolve([p1, p2]).isEmpty)
    }

    func testRejects100msBurstNeighbourEvenAcrossPartners() {
        // 0.1s burst neighbour with identical dHash & dimensions:
        // sub-second lock (<= 50 ms) rejects 100 ms delta cleanly!
        let own = CrossPartnerDuplicateCandidate(
            id: "own-shot",
            isOwn: true,
            hasLocalOriginal: true,
            mediaKind: .photo,
            captureDate: subsecondBase,
            width: 4032,
            height: 3024,
            perceptualHash: "0123456789abcdef",
            location: kyoto
        )
        let partnerBurstNext = CrossPartnerDuplicateCandidate(
            id: "partner-burst-next",
            isOwn: false,
            hasLocalOriginal: false,
            mediaKind: .photo,
            captureDate: subsecondBase.addingTimeInterval(0.10),
            width: 4032,
            height: 3024,
            perceptualHash: "0123456789abcdef",
            location: kyoto
        )
        XCTAssertFalse(CrossPartnerDuplicateResolver.isMatch(own, partnerBurstNext))
        XCTAssertTrue(CrossPartnerDuplicateResolver.resolve([own, partnerBurstNext]).isEmpty)
    }

    // MARK: - Sub-Second Photo, Live Photo, Hashless & Video Matching

    func testMatchesSubsecondAirDropPhotoAndSelectsOwnLocalOriginalAsPrimary() {
        let own = CrossPartnerDuplicateCandidate(
            id: "own-photo",
            isOwn: true,
            hasLocalOriginal: true,
            mediaKind: .photo,
            captureDate: subsecondBase,
            width: 4032,
            height: 3024,
            perceptualHash: "0123456789abcdef",
            location: kyoto,
            isFavorite: false
        )
        let partner = CrossPartnerDuplicateCandidate(
            id: "partner-photo",
            isOwn: false,
            hasLocalOriginal: false,
            mediaKind: .photo,
            captureDate: subsecondBase.addingTimeInterval(0.03),
            width: 2048,
            height: 1536, // 4:3 shared preview downscale
            perceptualHash: "0123456789abcde0", // 4 bits differing -> allowed (<= 4)
            location: kyotoTenMetersAway,
            isFavorite: true
        )

        let resolution = CrossPartnerDuplicateResolver.resolve([partner, own])
        XCTAssertEqual(resolution.groups.count, 1)
        XCTAssertEqual(resolution.groups[0].representativeID, "own-photo")
        XCTAssertEqual(resolution.groups[0].counterpartIDs, ["partner-photo"])
        XCTAssertTrue(resolution.groups[0].isFavorite)
        XCTAssertEqual(resolution.primaryID(for: "partner-photo"), "own-photo")
        XCTAssertEqual(resolution.counterpartIDs(for: "own-photo"), ["partner-photo"])
        XCTAssertEqual(resolution.foldOrderedIDs(["partner-photo", "own-photo"]), ["own-photo"])
    }

    func testMatchesLivePhotoWithStillPhotoAcrossPartners() {
        let ownLive = CrossPartnerDuplicateCandidate(
            id: "own-live",
            isOwn: true,
            hasLocalOriginal: true,
            mediaKind: CrossPartnerMediaKind(kindRaw: "live"),
            captureDate: subsecondBase,
            width: 4032,
            height: 3024,
            perceptualHash: "fedcba9876543210"
        )
        let partnerStill = CrossPartnerDuplicateCandidate(
            id: "partner-still",
            isOwn: false,
            hasLocalOriginal: false,
            mediaKind: CrossPartnerMediaKind(kindRaw: "photo"),
            captureDate: subsecondBase.addingTimeInterval(0.02),
            width: 4032,
            height: 3024,
            perceptualHash: "fedcba9876543210"
        )
        XCTAssertTrue(CrossPartnerDuplicateResolver.isMatch(ownLive, partnerStill))
    }

    func testMatchesTransposed90DegreeOrientationOnlyWhenTransposed() {
        let own = CrossPartnerDuplicateCandidate(
            id: "own-landscape",
            isOwn: true,
            hasLocalOriginal: true,
            mediaKind: .photo,
            captureDate: subsecondBase,
            width: 4032,
            height: 3024,
            perceptualHash: "0011223344556677"
        )
        let partnerTransposed = CrossPartnerDuplicateCandidate(
            id: "partner-portrait",
            isOwn: false,
            hasLocalOriginal: false,
            mediaKind: .photo,
            captureDate: subsecondBase,
            width: 3024,
            height: 4032,
            perceptualHash: "0011223344556677"
        )
        XCTAssertTrue(CrossPartnerDuplicateResolver.isMatch(own, partnerTransposed))

        // Different aspect ratio (16:9 vs 4:3) must NOT match.
        let partnerCropped = CrossPartnerDuplicateCandidate(
            id: "partner-crop",
            isOwn: false,
            hasLocalOriginal: false,
            mediaKind: .photo,
            captureDate: subsecondBase,
            width: 3840,
            height: 2160,
            perceptualHash: "0011223344556677"
        )
        XCTAssertFalse(CrossPartnerDuplicateResolver.isMatch(own, partnerCropped))
    }

    func testMatchesPartnerPhotoWithoutPerceptualHashWhenSubsecondExactAspectAndGPSLock() {
        let own = CrossPartnerDuplicateCandidate(
            id: "own-full",
            isOwn: true,
            hasLocalOriginal: true,
            mediaKind: .photo,
            captureDate: subsecondBase,
            width: 4032,
            height: 3024,
            perceptualHash: "0123456789abcdef",
            location: kyoto
        )
        let partnerNoHash = CrossPartnerDuplicateCandidate(
            id: "partner-no-hash",
            isOwn: false,
            hasLocalOriginal: false,
            mediaKind: .photo,
            captureDate: subsecondBase.addingTimeInterval(0.04),
            width: 2048,
            height: 1536, // 0.0% aspect diff <= 0.2%
            perceptualHash: nil,
            location: kyotoTenMetersAway
        )
        XCTAssertTrue(CrossPartnerDuplicateResolver.isMatch(own, partnerNoHash))

        // If GPS > 50m away -> rejected!
        let partnerFarGPS = CrossPartnerDuplicateCandidate(
            id: "partner-far",
            isOwn: false,
            hasLocalOriginal: false,
            mediaKind: .photo,
            captureDate: subsecondBase.addingTimeInterval(0.01),
            width: 2048,
            height: 1536,
            perceptualHash: nil,
            location: kyotoHundredMetersAway
        )
        XCTAssertFalse(CrossPartnerDuplicateResolver.isMatch(own, partnerFarGPS))

        // If aspect ratio differs by 0.4% (> 0.2%) without perceptualHash -> rejected!
        let partnerSlightlyOffAspect = CrossPartnerDuplicateCandidate(
            id: "partner-off-aspect",
            isOwn: false,
            hasLocalOriginal: false,
            mediaKind: .photo,
            captureDate: subsecondBase.addingTimeInterval(0.01),
            width: 2048,
            height: 1543, // ~0.45% off 4:3
            perceptualHash: nil,
            location: kyotoTenMetersAway
        )
        XCTAssertFalse(CrossPartnerDuplicateResolver.isMatch(own, partnerSlightlyOffAspect))
    }

    func testWholeSecondEXIFFallbackRequiresStrictHashOrVideoDuration() {
        let ownFolder = CrossPartnerDuplicateCandidate(
            id: "own-folder",
            isOwn: true,
            hasLocalOriginal: true,
            mediaKind: .photo,
            captureDate: wholeSecondBase,
            width: 4032,
            height: 3024,
            perceptualHash: "0123456789abcdef"
        )
        // dHash diff == 2 (0xf ^ 0xc = 0b0011 -> 2 bits) within 1.0s -> MATCH
        let partnerCloseHash = CrossPartnerDuplicateCandidate(
            id: "partner-close-hash",
            isOwn: false,
            hasLocalOriginal: false,
            mediaKind: .photo,
            captureDate: wholeSecondBase.addingTimeInterval(0.75),
            width: 4032,
            height: 3024,
            perceptualHash: "0123456789abcdec"
        )
        XCTAssertTrue(CrossPartnerDuplicateResolver.isMatch(ownFolder, partnerCloseHash))

        // dHash diff == 3 (0xf ^ 0x8 = 0b0111 -> 3 bits) on whole-second -> REJECT (> 2)
        let partnerLooserHash = CrossPartnerDuplicateCandidate(
            id: "partner-loose-hash",
            isOwn: false,
            hasLocalOriginal: false,
            mediaKind: .photo,
            captureDate: wholeSecondBase.addingTimeInterval(0.5),
            width: 4032,
            height: 3024,
            perceptualHash: "0123456789abcde8"
        )
        XCTAssertFalse(CrossPartnerDuplicateResolver.isMatch(ownFolder, partnerLooserHash))

        // Hashless photo on whole-second timestamp -> REJECT
        let partnerHashless = CrossPartnerDuplicateCandidate(
            id: "partner-hashless",
            isOwn: false,
            hasLocalOriginal: false,
            mediaKind: .photo,
            captureDate: wholeSecondBase,
            width: 4032,
            height: 3024,
            perceptualHash: nil
        )
        XCTAssertFalse(CrossPartnerDuplicateResolver.isMatch(ownFolder, partnerHashless))
    }

    func testMatchesSameVideoAcrossPartnersAndRejectsDifferentDurationsOrKinds() {
        let ownVideo = CrossPartnerDuplicateCandidate(
            id: "own-video",
            isOwn: true,
            hasLocalOriginal: true,
            mediaKind: .video,
            captureDate: wholeSecondBase,
            width: 1920,
            height: 1080,
            duration: 14.32,
            perceptualHash: nil,
            location: kyoto
        )
        let partnerVideo = CrossPartnerDuplicateCandidate(
            id: "partner-video",
            isOwn: false,
            hasLocalOriginal: false,
            mediaKind: .video,
            captureDate: wholeSecondBase.addingTimeInterval(0.6),
            width: 1920,
            height: 1080,
            duration: 14.40, // 0.08s diff <= 0.15s
            perceptualHash: nil,
            location: kyotoTenMetersAway
        )
        XCTAssertTrue(CrossPartnerDuplicateResolver.isMatch(ownVideo, partnerVideo))

        // Different duration (0.4s diff) -> REJECT
        let partnerDifferentDuration = CrossPartnerDuplicateCandidate(
            id: "partner-video-long",
            isOwn: false,
            hasLocalOriginal: false,
            mediaKind: .video,
            captureDate: wholeSecondBase,
            width: 1920,
            height: 1080,
            duration: 14.72,
            perceptualHash: nil,
            location: kyoto
        )
        XCTAssertFalse(CrossPartnerDuplicateResolver.isMatch(ownVideo, partnerDifferentDuration))

        // Photo vs Video -> REJECT
        let partnerPhoto = CrossPartnerDuplicateCandidate(
            id: "partner-photo",
            isOwn: false,
            hasLocalOriginal: false,
            mediaKind: .photo,
            captureDate: wholeSecondBase,
            width: 1920,
            height: 1080,
            duration: 14.32,
            perceptualHash: nil,
            location: kyoto
        )
        XCTAssertFalse(CrossPartnerDuplicateResolver.isMatch(ownVideo, partnerPhoto))
    }

    // MARK: - Memory, Comment, Favorite & Writing Target Merging

    func testMergesMemoriesChronologicallyAndDeduplicatesExactAuthorTextOnly() {
        let t1 = subsecondBase.addingTimeInterval(10)
        let t2 = subsecondBase.addingTimeInterval(20)
        let t3 = subsecondBase.addingTimeInterval(30)

        let entries: [CrossPartnerMemoryEntry] = [
            CrossPartnerMemoryEntry(
                id: "m-partner",
                mediaItemID: "partner-photo",
                authorAccountID: "partner-1",
                isOwn: false,
                text: "Sunset over the river",
                createdAt: t1
            ),
            CrossPartnerMemoryEntry(
                id: "m-own-dup",
                mediaItemID: "partner-photo",
                authorAccountID: "local-me",
                isOwn: true,
                text: "  Best coffee of the trip! ",
                createdAt: t3
            ),
            CrossPartnerMemoryEntry(
                id: "m-own-primary",
                mediaItemID: "own-photo",
                authorAccountID: "local-me",
                isOwn: true,
                text: "Best coffee of the trip!",
                createdAt: t2
            ),
            // Different author writing the exact same text must BOTH be kept!
            CrossPartnerMemoryEntry(
                id: "m-partner-same-words",
                mediaItemID: "partner-photo",
                authorAccountID: "partner-1",
                isOwn: false,
                text: "Best coffee of the trip!",
                createdAt: t3
            ),
            // Whitespace-only entry is dropped.
            CrossPartnerMemoryEntry(
                id: "m-blank",
                mediaItemID: "own-photo",
                authorAccountID: "local-me",
                isOwn: true,
                text: "   \n ",
                createdAt: t1
            ),
        ]

        let merged = CrossPartnerDuplicateResolver.mergeMemories(entries, primaryID: "own-photo")
        XCTAssertEqual(merged.map(\.id), ["m-partner", "m-own-primary", "m-partner-same-words"])
    }

    func testMergesCommentsKeepingMemoryRepliesAttachedAndDeduplicatingStandalone() {
        let t1 = subsecondBase.addingTimeInterval(10)
        let t2 = subsecondBase.addingTimeInterval(20)
        let t3 = subsecondBase.addingTimeInterval(30)

        let comments: [CrossPartnerCommentEntry] = [
            CrossPartnerCommentEntry(
                id: "c-reply-on-counterpart-memory",
                memoryID: "m-partner",
                parentCommentID: nil,
                authorAccountID: "local-me",
                isOwn: true,
                text: "Haha yes!",
                createdAt: t2
            ),
            CrossPartnerCommentEntry(
                id: "c-reply-on-primary-memory",
                memoryID: "m-own",
                parentCommentID: nil,
                authorAccountID: "local-me",
                isOwn: true,
                text: "Haha yes!", // Same text on a DIFFERENT memory -> MUST be kept!
                createdAt: t3
            ),
            CrossPartnerCommentEntry(
                id: "c-standalone-1",
                memoryID: nil,
                authorAccountID: "partner-1",
                isOwn: false,
                text: "Love this angle",
                createdAt: t1
            ),
            CrossPartnerCommentEntry(
                id: "c-standalone-dup",
                memoryID: nil,
                authorAccountID: "partner-1",
                isOwn: false,
                text: "  Love this angle  ",
                createdAt: t3
            ),
        ]

        let merged = CrossPartnerDuplicateResolver.mergeComments(comments)
        XCTAssertEqual(merged.map(\.id), [
            "c-standalone-1",
            "c-reply-on-counterpart-memory",
            "c-reply-on-primary-memory",
        ])
        XCTAssertEqual(merged[1].memoryID, "m-partner")
        XCTAssertEqual(merged[2].memoryID, "m-own")
    }

    func testOwnWritingTargetRoutesExistingCounterpartOwnMemoryAndNewMemoryToPrimary() {
        let t1 = subsecondBase
        let partnerOnly = [
            CrossPartnerMemoryEntry(
                id: "m-partner",
                mediaItemID: "partner-photo",
                authorAccountID: "partner-1",
                isOwn: false,
                text: "Great view",
                createdAt: t1
            ),
        ]
        // Brand-new own memory -> writes to primary.
        XCTAssertEqual(
            CrossPartnerDuplicateResolver.ownWritingTargetID(primaryID: "own-photo", memories: partnerOnly),
            "own-photo"
        )

        // Existing own memory sitting on counterpart -> editing routes to counterpart's true MediaItem!
        let ownOnCounterpart = partnerOnly + [
            CrossPartnerMemoryEntry(
                id: "m-own-on-partner-item",
                mediaItemID: "partner-photo",
                authorAccountID: "local-me",
                isOwn: true,
                text: "Written before I imported my copy",
                createdAt: t1.addingTimeInterval(5)
            ),
        ]
        XCTAssertEqual(
            CrossPartnerDuplicateResolver.ownWritingTargetID(primaryID: "own-photo", memories: ownOnCounterpart),
            "partner-photo"
        )

        // Once primary also has an own memory -> primary wins.
        let ownOnPrimary = ownOnCounterpart + [
            CrossPartnerMemoryEntry(
                id: "m-own-on-primary",
                mediaItemID: "own-photo",
                authorAccountID: "local-me",
                isOwn: true,
                text: "Primary note",
                createdAt: t1.addingTimeInterval(10)
            ),
        ]
        XCTAssertEqual(
            CrossPartnerDuplicateResolver.ownWritingTargetID(primaryID: "own-photo", memories: ownOnPrimary),
            "own-photo"
        )
    }

    func testFoldOrderedIDsPreservesCounterpartWhenPrimaryIsFilteredOut() {
        let resolution = CrossPartnerDuplicateResolution(groups: [
            CrossPartnerDuplicateGroup(representativeID: "own-1", counterpartIDs: ["partner-1"], isFavorite: true),
        ])
        XCTAssertEqual(resolution.foldOrderedIDs(["own-1", "partner-1", "other"]), ["own-1", "other"])
        XCTAssertEqual(resolution.foldOrderedIDs(["partner-1", "own-1", "other"]), ["own-1", "other"])
        // Filtered subset containing ONLY the counterpart keeps it visible!
        XCTAssertEqual(resolution.foldOrderedIDs(["partner-1", "other"]), ["partner-1", "other"])
    }
}
