import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

@MainActor
final class SharingAndBackupPolishD2Tests: XCTestCase {
    private var folder: URL!
    private var location: LibraryLocation!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "moments-d2-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        location = LibraryLocation(
            storeURL: folder.appending(path: "Moments.store"),
            correctionLogURL: folder.appending(path: "trip-corrections.jsonl")
        )
        suiteName = "moments-d2-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: folder)
    }

    private func seedTempStore(_ ids: [String]) throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(url: location.storeURL)
        for id in ids {
            container.mainContext.insert(MediaItem(id: id))
        }
        try container.mainContext.save()
    }

    // MARK: - #10: Select All / Clear & direct single-chapter invite

    func testChapterSelectionSelectAllClearAndStaleIDFiltering() {
        let own = ["trip-1", "trip-2", "trip-3", "trip-4"]

        XCTAssertTrue(SharingChapterSelectionPresentation.canSelectAll(ownTripIDs: own, chosen: []))
        XCTAssertFalse(SharingChapterSelectionPresentation.canClear(ownTripIDs: own, chosen: []))
        XCTAssertFalse(SharingChapterSelectionPresentation.canSelectAll(ownTripIDs: [], chosen: []))
        XCTAssertFalse(SharingChapterSelectionPresentation.canClear(ownTripIDs: [], chosen: ["stale"]))

        let all = SharingChapterSelectionPresentation.selectAll(ownTripIDs: own)
        XCTAssertEqual(all, Set(own))
        XCTAssertFalse(SharingChapterSelectionPresentation.canSelectAll(ownTripIDs: own, chosen: all))
        XCTAssertTrue(SharingChapterSelectionPresentation.canClear(ownTripIDs: own, chosen: all))

        let cleared = SharingChapterSelectionPresentation.clearSelection()
        XCTAssertTrue(cleared.isEmpty)
        XCTAssertTrue(SharingChapterSelectionPresentation.canSelectAll(ownTripIDs: own, chosen: cleared))
        XCTAssertFalse(SharingChapterSelectionPresentation.canClear(ownTripIDs: own, chosen: cleared))

        // Stale non-own IDs must not count toward chosen own chapters.
        let staleOnly: Set<String> = ["deleted-trip"]
        XCTAssertTrue(SharingChapterSelectionPresentation.chosenOwnIDs(ownTripIDs: own, chosen: staleOnly).isEmpty)
        XCTAssertFalse(SharingChapterSelectionPresentation.canClear(ownTripIDs: own, chosen: staleOnly))
        XCTAssertTrue(SharingChapterSelectionPresentation.canSelectAll(ownTripIDs: own, chosen: staleOnly))
    }

    func testDirectSingleChapterInviteActivatesOnlyWhenExactlyOneOwnChapterIsChosen() {
        let own = ["trip-1", "trip-2", "trip-3", "trip-4"]

        XCTAssertNil(SharingChapterSelectionPresentation.directSingleTripID(ownTripIDs: own, chosen: []))
        XCTAssertEqual(
            SharingChapterSelectionPresentation.directSingleTripID(ownTripIDs: own, chosen: ["trip-2"]),
            "trip-2"
        )
        XCTAssertEqual(
            SharingChapterSelectionPresentation.directSingleTripID(ownTripIDs: own, chosen: ["trip-2", "stale-id"]),
            "trip-2"
        )
        XCTAssertNil(SharingChapterSelectionPresentation.directSingleTripID(ownTripIDs: own, chosen: ["trip-1", "trip-2"]))
        XCTAssertNil(SharingChapterSelectionPresentation.directSingleTripID(ownTripIDs: own, chosen: Set(own)))
    }

    // MARK: - #34: Edit both people's display names in Sharing settings

    func testPartnerDisplayNameResolutionAndManualOverrideRespectsMirror() {
        XCTAssertEqual(
            SharingChapterSelectionPresentation.resolvedPartnerDisplayName(stored: "  Lin  ", fallback: "Your partner"),
            "Lin"
        )
        XCTAssertEqual(
            SharingChapterSelectionPresentation.resolvedPartnerDisplayName(stored: "   ", fallback: "Your partner"),
            "Your partner"
        )

        defaults.set("Alex", forKey: AuthorNames.myNameKey)
        defaults.set("Lin", forKey: AuthorNames.partnerNameKey)
        XCTAssertEqual(AuthorNames.label(isOwn: true, defaults: defaults), "Alex")
        XCTAssertEqual(AuthorNames.label(isOwn: false, defaults: defaults), "Lin")

        // When a person was previously mirrored and the user edits the name in Sharing settings,
        // the manual edit persists until the tagged person itself changes.
        let mirrored = AuthorNameMirror.next(
            AuthorNameMirror.State(value: nil, saved: nil, mirrored: nil),
            taggedName: "Old Tagged"
        )
        var edited = mirrored
        edited.value = "Lin"
        let kept = AuthorNameMirror.next(edited, taggedName: "Old Tagged")
        XCTAssertEqual(kept.value, "Lin")
    }

    // MARK: - #36: Back Up Now & Show in Finder

    func testBackUpNowCreatesBackupImmediatelyEvenAfterTodaysAutomaticBackup() async throws {
        try seedTempStore(["synthetic-a"])
        let controller = BackupController()
        controller.configure(location: location)

        let first = await controller.backUpNow(defaultsSuiteName: suiteName)
        XCTAssertTrue(first)
        XCTAssertNil(controller.failure)
        XCTAssertFalse(controller.isRunning)
        XCTAssertEqual(controller.entries.count, 1)

        // Running Back Up Now again on the same day creates a second backup without waiting for tomorrow.
        try seedTempStore(["synthetic-b"])
        let second = await controller.backUpNow(defaultsSuiteName: suiteName)
        XCTAssertTrue(second)
        XCTAssertNil(controller.failure)
        XCTAssertEqual(controller.entries.count, 2)
    }

    func testBackUpNowGuardsWithoutLocationOrStoreOrWithPendingRestore() async throws {
        let unconfigured = BackupController()
        unconfigured.configure(location: nil)
        let noLocationResult = await unconfigured.backUpNow(defaultsSuiteName: suiteName)
        XCTAssertFalse(noLocationResult)

        // Configured location with no store file records a failure and returns false.
        let missingStoreController = BackupController()
        missingStoreController.configure(location: location)
        let missingStoreResult = await missingStoreController.backUpNow(defaultsSuiteName: suiteName)
        XCTAssertFalse(missingStoreResult)
        XCTAssertNotNil(missingStoreController.failure)

        // Pending restore blocks Back Up Now so it never interferes with a scheduled restore.
        try seedTempStore(["synthetic-a"])
        let backup = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults)
        try LibraryBackup.scheduleRestore(from: backup, location: location)
        let pendingController = BackupController()
        pendingController.configure(location: location)
        let pendingResult = await pendingController.backUpNow(defaultsSuiteName: suiteName)
        XCTAssertFalse(pendingResult)
    }

    func testBackupFolderRevealSelectsBackupsFolderWhenPresentOrOpensLibraryFolder() throws {
        XCTAssertEqual(BackupFolderReveal.target(for: location), .open(location.folder))

        try FileManager.default.createDirectory(at: location.backupsFolder, withIntermediateDirectories: true)
        XCTAssertEqual(BackupFolderReveal.target(for: location), .select(location.backupsFolder))
    }

    // MARK: - #37: Moving to a new Mac guide strings present in Settings table

    func testNewSettingsStringsResolveFromSettingsTable() {
        let bundle = Bundle(for: BackupController.self)
        let keys = [
            "Back Up Now",
            "Backup saved",
            "Moving to a new Mac",
            "With iCloud",
            "Offline with a backup"
        ]
        for key in keys {
            let value = L10nTable.settings.localized(key, bundle: bundle)
            XCTAssertFalse(value.isEmpty, "Missing localization for \(key)")
        }
    }
}
