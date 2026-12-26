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
        defaults = try XCTUnwrap(temporaryDefaults(suiteName))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func seedTempStore(_ ids: [String]) throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(url: location.storeURL)
        for id in ids {
            container.mainContext.insert(MediaItem(id: id))
        }
        try container.mainContext.save()
    }

    // MARK: - #10: Select All / Clear, owner unshare safety & direct single-chapter invite

    func testChaptersWithoutADateKeepTheirOrder() throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(url: location.storeURL)
        let context = ModelContext(container)
        for id in ["c", "a", "d", "b"] { context.insert(Trip(id: id, name: id)) }
        context.insert(Trip(id: "z", name: "z", startDate: Date(timeIntervalSince1970: 2_000)))
        context.insert(Trip(id: "y", name: "y", startDate: Date(timeIntervalSince1970: 1_000)))
        try context.save()
        let ids: [String] = try context.fetch(FetchDescriptor<Trip>(sortBy: SharingSettingsSections.tripOrder)).map(\.id)
        XCTAssertEqual(ids, ["z", "y", "a", "b", "c", "d"])
    }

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

    func testOwnerModeClearNeverUnsharesAlreadySharedChaptersAndSelectAllPreservesThem() {
        let own = ["trip-1", "trip-2", "trip-3"]
        // Includes an already-shared trip whose own photos were later removed (not in ownTripIDs).
        let alreadyShared: Set<String> = ["trip-1", "trip-legacy-shared"]

        // With only already-shared chapters selected, Clear is disabled and never unshares.
        XCTAssertFalse(
            SharingChapterSelectionPresentation.canClear(
                ownTripIDs: own,
                chosen: alreadyShared,
                lockedSharedIDs: alreadyShared
            )
        )
        XCTAssertEqual(
            SharingChapterSelectionPresentation.clearSelection(lockedSharedIDs: alreadyShared),
            alreadyShared
        )

        // Select All selects all own trips while keeping alreadyShared intact.
        let selectedAll = SharingChapterSelectionPresentation.selectAll(
            ownTripIDs: own,
            lockedSharedIDs: alreadyShared
        )
        XCTAssertEqual(selectedAll, Set(["trip-1", "trip-2", "trip-3", "trip-legacy-shared"]))
        XCTAssertTrue(
            SharingChapterSelectionPresentation.canClear(
                ownTripIDs: own,
                chosen: selectedAll,
                lockedSharedIDs: alreadyShared
            )
        )

        // After Clear, Share computes zero additions and never unshares anything.
        let afterClear = SharingChapterSelectionPresentation.clearSelection(lockedSharedIDs: alreadyShared)
        XCTAssertEqual(
            SharingChapterSelectionPresentation.ownerChaptersToShare(
                ownTripIDs: own,
                alreadySharedIDs: alreadyShared,
                chosen: afterClear
            ),
            []
        )

        // Share filters additions strictly to ownTripIDs not yet shared (never non-own trips).
        let additions = SharingChapterSelectionPresentation.ownerChaptersToShare(
            ownTripIDs: own,
            alreadySharedIDs: alreadyShared,
            chosen: ["trip-1", "trip-2", "partner-only-trip"]
        )
        XCTAssertEqual(additions, ["trip-2"])
    }

    func testPreselectionReplacesAbandonedChapterConsumesOnceAndIncrementsRevision() {
        let controller = SharingController()
        XCTAssertTrue(controller.preselectedTripIDs.isEmpty)
        XCTAssertEqual(controller.preselectionRevision, 0)

        // Click Share on Trip A, then abandon and click Share on Trip B -> only Trip B is pending.
        controller.preselect(tripID: "trip-a")
        XCTAssertEqual(controller.preselectedTripIDs, ["trip-a"])
        XCTAssertEqual(controller.preselectionRevision, 1)

        controller.preselect(tripID: "trip-b")
        XCTAssertEqual(controller.preselectedTripIDs, ["trip-b"])
        XCTAssertEqual(controller.preselectionRevision, 2)

        // Consuming drains it once; a second consume (tab switch / reopen after Clear) is empty.
        XCTAssertEqual(controller.consumePreselectedTripIDs(), ["trip-b"])
        XCTAssertTrue(controller.preselectedTripIDs.isEmpty)
        XCTAssertTrue(controller.consumePreselectedTripIDs().isEmpty)

        // Re-clicking Share on Trip B after Clear increments revision so open Settings reacts.
        controller.preselect(tripID: "trip-b")
        XCTAssertEqual(controller.preselectedTripIDs, ["trip-b"])
        XCTAssertEqual(controller.preselectionRevision, 3)
        XCTAssertEqual(controller.consumePreselectedTripIDs(), ["trip-b"])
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

    func testBackUpNowReplacesTodaysEarlierCopyWithoutEvicting14PriorDays() async throws {
        try seedTempStore(["synthetic-a"])
        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: .now)
        // Seed 13 earlier calendar days + today's earlier morning backup (14 days total).
        var earlierDayFolders: [String] = []
        for daysAgo in stride(from: BackupPolicy.dailyKeep - 1, through: 1, by: -1) {
            let date = try XCTUnwrap(calendar.date(byAdding: .day, value: -daysAgo, to: todayStart))
                .addingTimeInterval(3_600)
            let url = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: date)
            earlierDayFolders.append(url.lastPathComponent)
        }
        let todayEarlier = max(todayStart, Date.now.addingTimeInterval(-60))
        _ = try LibraryBackup.makeBackup(.daily, location: location, defaults: defaults, now: todayEarlier)
        XCTAssertEqual(LibraryBackup.list(location: location).count, BackupPolicy.dailyKeep)

        let controller = BackupController()
        controller.configure(location: location)

        // Trigger Back Up Now 3 times on the same day after adding new synthetic items.
        for press in 1...3 {
            try seedTempStore(["synthetic-press-\(press)"])
            let succeeded = await controller.backUpNow(defaultsSuiteName: suiteName)
            XCTAssertTrue(succeeded)
            XCTAssertNil(controller.failure)
            XCTAssertFalse(controller.isRunning)
            XCTAssertEqual(controller.entries.count, BackupPolicy.dailyKeep)
        }

        // All 13 prior days survive untouched, and today holds the latest snapshot with all 4 photos.
        let survivingNames = Set(controller.entries.map(\.folderName))
        for folderName in earlierDayFolders {
            XCTAssertTrue(survivingNames.contains(folderName), "Earlier day backup \(folderName) was evicted")
        }
        let distinctDays = Set(controller.entries.map { calendar.startOfDay(for: $0.manifest.createdAt) })
        XCTAssertEqual(distinctDays.count, BackupPolicy.dailyKeep)
        XCTAssertEqual(controller.newest?.manifest.photoCount, 4)
    }

    func testBackUpNowRejectsOverlappingConcurrentCall() async throws {
        try seedTempStore(["synthetic-a"])
        let controller = BackupController()
        controller.configure(location: location)

        let firstTask = Task { await controller.backUpNow(defaultsSuiteName: suiteName) }
        await Task.yield()
        XCTAssertTrue(controller.isRunning)

        let overlappingResult = await controller.backUpNow(defaultsSuiteName: suiteName)
        XCTAssertFalse(overlappingResult, "Overlapping Back Up Now must be rejected while already running")

        let firstResult = await firstTask.value
        XCTAssertTrue(firstResult)
        XCTAssertFalse(controller.isRunning)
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

    // MARK: - #37 & D2 strings: falsifiable localization check across all 9 new keys

    func testNewSettingsStringsResolveFromSettingsTable() throws {
        let bundle = Bundle(for: BackupController.self)
        let zhBundle = try XCTUnwrap(bundle.path(forResource: "zh-Hans", ofType: "lproj").flatMap(Bundle.init(path:)))
        let deBundle = try XCTUnwrap(bundle.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        let sentinel = "__MISSING_SETTINGS_STRING__"

        let expected: [(key: String, zhHans: String, de: String)] = [
            ("Selected: %@", "已选：%@", "Ausgewählt: %@"),
            (
                "Shown next to what you each write. Filled in automatically from People marked “Me” and “Sweetheart”, or type any name here.",
                "会显示在各自写下的回忆旁边。如果已在「人物」里标过「我」和「恋人」会自动带出，也可以直接在这里填写。",
                "Wird neben dem angezeigt, was ihr schreibt. Automatisch aus „Ich“ und „Partner/in“ bei Personen übernommen – oder hier direkt eingeben."
            ),
            ("Back Up Now", "立即备份", "Jetzt sichern"),
            ("Backup saved", "已备份", "Sicherung gespeichert"),
            ("Moving to a new Mac", "换新 Mac 指引", "Auf einen neuen Mac umziehen"),
            ("With iCloud", "使用 iCloud", "Mit iCloud"),
            (
                "Sign in to the same Apple Account on your new Mac and open Moments. Your memories and shared chapters sync automatically.",
                "在新 Mac 上登录同一个 Apple 账号并打开 Moments，你的回忆和结伴的篇章会自动同步回来。",
                "Melde dich auf dem neuen Mac mit demselben Apple Account an und öffne Moments. Deine Erinnerungen und gemeinsamen Kapitel werden automatisch synchronisiert."
            ),
            ("Offline with a backup", "离线拷贝备份", "Offline mit einer Sicherung"),
            (
                "Click “Show in Finder” above to copy a backup folder to your new Mac, then choose Restore from Backup… › Restore from Another Location… there. Original photos stay in Apple Photos or their own folders.",
                "点上面的「在访达中显示」，把备份文件夹拷贝到新 Mac，再在新 Mac 上点「从备份恢复…」›「从其他位置恢复…」。原图留在「照片」App 或原本的文件夹里。",
                "Klicke oben auf „Im Finder zeigen“, kopiere einen Sicherungsordner auf den neuen Mac und wähle dort „Aus Sicherung wiederherstellen …“ › „Von anderem Ort wiederherstellen …“. Originalfotos bleiben in Apple Fotos oder ihren Ordnern."
            )
        ]

        for entry in expected {
            let zh = zhBundle.localizedString(forKey: entry.key, value: sentinel, table: L10nTable.settings.rawValue)
            XCTAssertNotEqual(zh, sentinel, "Missing zh-Hans Settings translation for \(entry.key)")
            XCTAssertEqual(zh, entry.zhHans, "Unexpected zh-Hans Settings translation for \(entry.key)")

            let de = deBundle.localizedString(forKey: entry.key, value: sentinel, table: L10nTable.settings.rawValue)
            XCTAssertNotEqual(de, sentinel, "Missing de Settings translation for \(entry.key)")
            XCTAssertEqual(de, entry.de, "Unexpected de Settings translation for \(entry.key)")
        }
    }
}
