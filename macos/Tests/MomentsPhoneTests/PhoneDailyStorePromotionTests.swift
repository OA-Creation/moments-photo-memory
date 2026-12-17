import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

/// Tests for S4-2a `PhoneDailyStore`, synthetic own `DailyMoment` seeding
/// (`DemoSeeder` / `DemoChapters`), `ChapterShelf` cover assembly, isolated
/// SwiftData reads, and own-moment promotion through `DailyPromotionService`.
/// Synthetic in-memory stores and temporary folders only.
@MainActor
final class PhoneDailyStorePromotionTests: XCTestCase {
    private var wasReplicaEnabled = false
    private var tempFolders: [URL] = []

    override func setUp() async throws {
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasReplicaEnabled
        for folder in tempFolders {
            try? FileManager.default.removeItem(at: folder)
        }
        tempFolders = []
    }

    private func makeTempPreviews() throws -> SharedPreviewFiles {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "PhoneDailyStorePromotionTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        tempFolders.append(folder)
        return SharedPreviewFiles(folder: folder)
    }

    private func makePreviewJPEG(width: Int = 320, height: Int = 240) throws -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.72, green: 0.54, blue: 0.44, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(ctx.makeImage())
        return try XCTUnwrap(SharedPreview.render(image, maxPixelSize: 512, stripMetadata: true)).data
    }

    private func waitForShelf(_ session: PhoneSession) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if session.store.photoReplica.isReady {
                await session.shelf.refresh()
                if session.shelf.isBuilt && !session.shelf.cards.isEmpty {
                    return true
                }
            }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return false
    }

    // MARK: - Flag Off & Seeding

    func testFlagOffSeedsNothingAndBlocksPromotion() throws {
        XCTAssertFalse(DailyCirclesFlag.isEnabled)
        let previews = try makeTempPreviews()
        _ = try previews.write(try makePreviewJPEG(), mediaID: SharedPreview.dailyMomentPreviewKey(momentID: DemoSeeder.demoOwnDailyMomentID))

        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            dailyPreviews: previews,
            dailyCirclesEnabled: { false }
        )
        let demo = try XCTUnwrap(session.demo)

        XCTAssertTrue(demo.ownDailyMomentIDs.isEmpty)
        XCTAssertFalse(session.daily.isDailyCirclesEnabled)
        XCTAssertTrue(session.daily.moments.isEmpty)
        XCTAssertNil(session.daily.moment(id: DemoSeeder.demoOwnDailyMomentID))
        XCTAssertNil(session.daily.previewFileURL(for: DemoSeeder.demoOwnDailyMomentID))
        XCTAssertTrue(try session.daily.chapterOptions(for: DemoSeeder.demoOwnDailyMomentID).isEmpty)

        XCTAssertThrowsError(try session.daily.promoteOwn(
            momentID: DemoSeeder.demoOwnDailyMomentID,
            to: .newChapter(name: "Blocked")
        )) { error in
            XCTAssertEqual(error as? DailyPromotionError, .featureDisabled)
        }

        let readContext = ModelContext(session.container)
        XCTAssertTrue(try readContext.fetch(FetchDescriptor<DailyMoment>()).isEmpty)
        XCTAssertTrue(try readContext.fetch(FetchDescriptor<DailyReply>()).isEmpty)
    }

    func testExplicitFlagOffOverrideBlocksSeedingEvenWhenGlobalFlagIsOn() throws {
        let priorValue = UserDefaults.standard.object(forKey: DailyCirclesFlag.defaultsKey) as? Bool
        DailyCirclesFlag.setEnabled(true)
        defer { DailyCirclesFlag.setEnabled(priorValue) }

        XCTAssertTrue(DailyCirclesFlag.isEnabled)
        let session = try PhoneSession.openInMemory(scenario: .threeChapters, dailyCirclesEnabled: { false })
        let demo = try XCTUnwrap(session.demo)

        XCTAssertTrue(demo.ownDailyMomentIDs.isEmpty)
        XCTAssertTrue(session.daily.moments.isEmpty)
        let readContext = ModelContext(session.container)
        XCTAssertTrue(try readContext.fetch(FetchDescriptor<DailyMoment>()).isEmpty)
        XCTAssertTrue(try readContext.fetch(FetchDescriptor<DailyReply>()).isEmpty)
    }

    func testPreviewFileURLAndMomentReturnNilWhenFlagTurnsOffBeforeRefresh() throws {
        let previews = try makeTempPreviews()
        _ = try previews.write(try makePreviewJPEG(), mediaID: SharedPreview.dailyMomentPreviewKey(momentID: DemoSeeder.demoOwnDailyMomentID))

        var enabled = true
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            dailyPreviews: previews,
            dailyCirclesEnabled: { enabled }
        )

        XCTAssertNotNil(session.daily.previewFileURL(for: DemoSeeder.demoOwnDailyMomentID))
        XCTAssertNotNil(session.daily.moment(id: DemoSeeder.demoOwnDailyMomentID))

        // Flip flag off without calling `refresh()` — both readers must still gate immediately.
        enabled = false
        XCTAssertNil(session.daily.previewFileURL(for: DemoSeeder.demoOwnDailyMomentID))
        XCTAssertNil(session.daily.moment(id: DemoSeeder.demoOwnDailyMomentID))
    }

    func testFlagOnSeedsSyntheticOwnDailyMomentsIdempotently() throws {
        let session = try PhoneSession.openInMemory(scenario: .threeChapters, dailyCirclesEnabled: { true })
        let demo = try XCTUnwrap(session.demo)

        XCTAssertEqual(demo.ownDailyMomentIDs, [
            DemoSeeder.demoOwnThirdTripDailyMomentID,
            DemoSeeder.demoOwnDailyMomentID,
        ])
        XCTAssertEqual(session.daily.moments.map(\.id), [
            DemoSeeder.demoOwnThirdTripDailyMomentID,
            DemoSeeder.demoOwnDailyMomentID,
        ])
        XCTAssertTrue(session.daily.moments.allSatisfy { $0.isOwn && $0.canKeepInChapter && !$0.isPromoted })
        XCTAssertEqual(session.daily.moment(id: DemoSeeder.demoOwnDailyMomentID)?.sourceRecipient, .couple)
        XCTAssertEqual(session.daily.moment(id: DemoSeeder.demoOwnThirdTripDailyMomentID)?.sourceRecipient, .onlyMe)

        // Idempotent re-seed inserts zero duplicates.
        let secondInsert = try DemoSeeder.seedSyntheticDailyMomentsIfEnabled(
            context: session.container.mainContext,
            dailyCirclesEnabled: true
        )
        XCTAssertTrue(secondInsert.isEmpty)
        let allMoments = try ModelContext(session.container).fetch(FetchDescriptor<DailyMoment>())
        XCTAssertEqual(allMoments.count, 2)
    }

    // MARK: - ChapterShelf Cover Assembly & Date-Suggested Picker

    func testPickerModelAssemblesChapterShelfCoversAndDateSuggestions() async throws {
        let session = try PhoneSession.openInMemory(scenario: .threeChapters, dailyCirclesEnabled: { true })
        let built = await waitForShelf(session)
        XCTAssertTrue(built)

        let shelfCovers = Dictionary(uniqueKeysWithValues: session.shelf.cards.map { ($0.id, $0.coverPhotoIDs.first) })

        // `demo-daily-own-2` falls inside `journeyC`.
        let thirdPicker = try session.daily.pickerModel(for: DemoSeeder.demoOwnThirdTripDailyMomentID)
        XCTAssertEqual(thirdPicker.suggestedByDate.map(\.id), [DemoSeeder.thirdDemoTripID])
        XCTAssertEqual(Set(thirdPicker.recentChapters.map(\.id)), Set(["journeyA", "journeyB"]))
        XCTAssertEqual(thirdPicker.selection, .existingChapter(tripID: DemoSeeder.thirdDemoTripID))
        XCTAssertEqual(thirdPicker.selectedChapter?.coverPhotoID, shelfCovers[DemoSeeder.thirdDemoTripID] ?? nil)
        XCTAssertNotNil(thirdPicker.selectedChapter?.coverPhotoID)
        XCTAssertEqual(thirdPicker.cta, .keepInChapter(name: DemoSeeder.thirdDemoTripID))
        XCTAssertTrue(thirdPicker.allOptions.allSatisfy(\.isSharedWithPartner))

        // `demo-daily-own-1` falls inside `journeyB`.
        let secondPicker = try session.daily.pickerModel(for: DemoSeeder.demoOwnDailyMomentID)
        XCTAssertEqual(secondPicker.suggestedByDate.map(\.id), ["journeyB"])
        XCTAssertEqual(Set(secondPicker.recentChapters.map(\.id)), Set(["journeyA", DemoSeeder.thirdDemoTripID]))
        XCTAssertEqual(secondPicker.selectedChapter?.coverPhotoID, shelfCovers["journeyB"] ?? nil)
        XCTAssertNotNil(secondPicker.selectedChapter?.coverPhotoID)
    }

    // MARK: - Isolated Reads, Own Promotion & Foreign Moment Guard

    func testIsolatedReadsAndPromoteOwnToExistingAndNewChapter() async throws {
        let previews = try makeTempPreviews()
        let jpeg = try makePreviewJPEG()
        _ = try previews.write(jpeg, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: DemoSeeder.demoOwnDailyMomentID))

        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            dailyPreviews: previews,
            dailyCirclesEnabled: { true }
        )
        let built = await waitForShelf(session)
        XCTAssertTrue(built)
        XCTAssertNotNil(session.daily.previewFileURL(for: DemoSeeder.demoOwnDailyMomentID))
        XCTAssertNil(session.daily.previewFileURL(for: DemoSeeder.demoOwnThirdTripDailyMomentID))

        // Unsaved mainContext edits must not leak into PhoneDailyStore's isolated reads
        // and must survive promotion intact.
        let mainContext = session.container.mainContext
        let unsavedTrip = Trip(id: "unsaved-draft-trip", name: "Unsaved Draft Trip")
        mainContext.insert(unsavedTrip)
        XCTAssertTrue(mainContext.hasChanges)

        let optionsBefore = try session.daily.chapterOptions(for: DemoSeeder.demoOwnDailyMomentID)
        XCTAssertFalse(optionsBefore.contains(where: { $0.id == "unsaved-draft-trip" }))

        // 1. Promote `demo-daily-own-1` into existing chapter `journeyB`.
        let revisionBefore = session.daily.revision
        let existingResult = try session.daily.promoteOwn(
            momentID: DemoSeeder.demoOwnDailyMomentID,
            to: .existingChapter(tripID: "journeyB")
        )
        XCTAssertEqual(existingResult.tripID, "journeyB")
        XCTAssertFalse(existingResult.createdNewChapter)
        XCTAssertFalse(existingResult.alreadyPromoted)
        XCTAssertNotNil(existingResult.memoryID)
        XCTAssertNotNil(previews.data(mediaID: existingResult.mediaItemID))
        XCTAssertGreaterThan(session.daily.revision, revisionBefore)

        let promotedFirst = try XCTUnwrap(session.daily.moment(id: DemoSeeder.demoOwnDailyMomentID))
        XCTAssertTrue(promotedFirst.isPromoted)
        XCTAssertFalse(promotedFirst.canKeepInChapter)
        XCTAssertEqual(promotedFirst.promotedTripID, "journeyB")
        XCTAssertEqual(promotedFirst.promotedTripName, "journeyB")

        // Verify remark became Memory and own reply became Comment.
        let readContext = ModelContext(session.container)
        let memID = try XCTUnwrap(existingResult.memoryID)
        let comments = try readContext.fetch(FetchDescriptor<Comment>(predicate: #Predicate { $0.memoryID == memID }))
        XCTAssertEqual(comments.count, 1)
        XCTAssertEqual(comments.first?.text, "Synthetic daily reply: stayed until sunset.")

        // Caller's unsaved edit on mainContext survived untouched.
        XCTAssertTrue(mainContext.hasChanges)
        XCTAssertEqual(
            try mainContext.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == "unsaved-draft-trip" })).count,
            1
        )

        // 2. Promote `demo-daily-own-2` into a brand-new chapter.
        let newResult = try session.daily.promoteOwn(
            momentID: DemoSeeder.demoOwnThirdTripDailyMomentID,
            to: .newChapter(name: "Harbor Tea")
        )
        XCTAssertTrue(newResult.createdNewChapter)
        let promotedSecond = try XCTUnwrap(session.daily.moment(id: DemoSeeder.demoOwnThirdTripDailyMomentID))
        XCTAssertTrue(promotedSecond.isPromoted)
        XCTAssertEqual(promotedSecond.promotedTripID, newResult.tripID)
        // Name resolves immediately from isolated SwiftData fallback even before ChapterShelf rebuilds.
        XCTAssertEqual(promotedSecond.promotedTripName, "Harbor Tea")
    }

    func testForeignDailyMomentCannotBePromotedThroughPhoneDailyStore() throws {
        let session = try PhoneSession.openInMemory(scenario: .threeChapters, dailyCirclesEnabled: { true })
        let context = session.container.mainContext
        let foreign = DailyMoment(
            id: "dm-partner-1",
            circleID: SyncModelCoding.coupleCircleID,
            authorAccountID: DemoSeeder.demoPartnerAccountID,
            authorDisplayName: "Partner",
            captureDate: Date(timeIntervalSince1970: 949_590_000),
            createdAt: Date(timeIntervalSince1970: 949_590_000),
            updatedAt: Date(timeIntervalSince1970: 949_590_000),
            remarkText: "Synthetic partner moment"
        )
        context.insert(foreign)
        try context.save()
        session.daily.refresh()

        let projected = try XCTUnwrap(session.daily.moment(id: "dm-partner-1"))
        XCTAssertFalse(projected.isOwn)
        XCTAssertFalse(projected.canKeepInChapter)
        XCTAssertTrue(try session.daily.chapterOptions(for: "dm-partner-1").isEmpty)

        XCTAssertThrowsError(try session.daily.promoteOwn(
            momentID: "dm-partner-1",
            to: .existingChapter(tripID: "journeyB")
        )) { error in
            XCTAssertEqual(error as? DailyPromotionError, .notOwnMoment)
        }
    }
}
