import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// New photos in Apple Photos come into Moments by themselves while it is
/// open, unless that is turned off in the import sheet. All data is
/// synthetic; the Photos library is a fake source.
@MainActor
final class PhotosAutoImportTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_767_225_600)

    func testNewPhotosComeInByThemselves() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-auto-old")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        XCTAssertTrue(controller.addsNewPhotosAutomatically, "on unless turned off")
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        XCTAssertFalse(controller.isAutomaticImport)
        XCTAssertTrue(controller.addsNewPhotosByItself)

        source.assets.append(asset("synthetic-auto-new", offset: 60))
        source.emit(PhotosChangeEvent(insertedLocalIdentifiers: ["synthetic-auto-new"]))
        try await wait(controller) { $0.isAutomaticImport && $0.state == .finished }

        XCTAssertEqual(controller.summary?.importedCount, 1)
        XCTAssertEqual(controller.automaticImportCount, 1)
        XCTAssertTrue(controller.pendingNewAssetIdentifiers.isEmpty)
        XCTAssertTrue(controller.showsResult, "\"Added 1 new photo\" floats over the photos")
        let items = try container.mainContext.fetch(FetchDescriptor<MediaItem>())
        let identifiers = Set(items.compactMap { (item: MediaItem) -> String? in item.photosLocalIdentifier })
        XCTAssertEqual(identifiers, ["synthetic-auto-old", "synthetic-auto-new"])
    }

    func testTheResultClosesByItself() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-auto-close-old")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let timing = PhotosAutoImportTiming(quiet: 0, longestWait: 0, idle: 0, afterLaunch: 0, resultShownFor: 0.2)
        let controller = makeController(source, defaults: defaults, container: container, timing: timing)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }

        source.assets.append(asset("synthetic-auto-close-new", offset: 60))
        source.emit(PhotosChangeEvent(insertedLocalIdentifiers: ["synthetic-auto-close-new"]))
        try await wait(controller) { $0.isAutomaticImport && $0.state == .finished }
        try await wait(controller) { !$0.showsResult }
        XCTAssertEqual(controller.summary?.importedCount, 1)
    }

    func testCountingPhotosDoesNotKeepTheResultShowing() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-auto-count-old")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let timing = PhotosAutoImportTiming(quiet: 0, longestWait: 0, idle: 0, afterLaunch: 0, resultShownFor: 2)
        let controller = makeController(source, defaults: defaults, container: container, timing: timing)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }

        source.assets.append(asset("synthetic-auto-count-new", offset: 60))
        source.emit(PhotosChangeEvent(insertedLocalIdentifiers: ["synthetic-auto-count-new"]))
        try await wait(controller) { $0.isAutomaticImport && $0.state == .finished }
        XCTAssertTrue(controller.showsResult)
        // The person opens the import sheet and counts a selection.
        controller.preview(selection: .all)
        try await wait(controller) { $0.state != .previewing }
        try await wait(controller) { !$0.showsResult }
    }

    /// The line about the person's own import stays in the status rows
    /// while new photos come in by themselves: if it went, the photos would
    /// move and the whole Library would be laid out again. The new photos
    /// show in the floating line instead.
    func testThePersonsResultLineStaysWhileNewPhotosComeIn() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-auto-keep-old")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        let line = PhotosImportController.StatusResult.finished(importedCount: 1, skippedCount: 0)
        XCTAssertEqual(controller.statusResult, line)
        XCTAssertTrue(PhotosImportStatusRows.hasContent(controller))

        source.identifierFetchDelayNanoseconds = 300_000_000
        source.assets.append(asset("synthetic-auto-keep-new", offset: 60))
        source.emit(PhotosChangeEvent(insertedLocalIdentifiers: ["synthetic-auto-keep-new"]))
        try await wait(controller) { $0.isAutomaticImport && $0.state == .importing }
        XCTAssertEqual(controller.statusResult, line, "the line stays while new photos come in")
        XCTAssertTrue(PhotosImportStatusRows.hasContent(controller))
        XCTAssertFalse(AutomaticPhotosImportBar.showsResult(controller))

        try await wait(controller) { $0.isAutomaticImport && $0.state == .finished }
        XCTAssertEqual(controller.statusResult, line)
        XCTAssertTrue(PhotosImportStatusRows.hasContent(controller))
        XCTAssertTrue(AutomaticPhotosImportBar.showsResult(controller), "\"Added 1 new photo\" floats over the photos")

        controller.dismissResult()
        XCTAssertNil(controller.statusResult)
        XCTAssertFalse(PhotosImportStatusRows.hasContent(controller))
        XCTAssertFalse(AutomaticPhotosImportBar.showsResult(controller))
    }

    /// Counting a selection while "Added N new photos" shows ends that line
    /// and puts nothing in the status rows: no empty row with only a close
    /// button, no counting error with Try Again.
    func testCountingWhileNewPhotosShowLeavesTheStatusRowsEmpty() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-auto-empty-old")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        controller.dismissResult()

        source.assets.append(asset("synthetic-auto-empty-new", offset: 60))
        source.emit(PhotosChangeEvent(insertedLocalIdentifiers: ["synthetic-auto-empty-new"]))
        try await wait(controller) { $0.isAutomaticImport && $0.state == .finished }
        XCTAssertTrue(AutomaticPhotosImportBar.showsResult(controller))
        XCTAssertFalse(PhotosImportStatusRows.hasContent(controller), "new photos added by themselves float, not in the rows")

        source.allFetchDelayNanoseconds = 300_000_000
        controller.preview(selection: .all)
        XCTAssertFalse(AutomaticPhotosImportBar.showsResult(controller))
        XCTAssertFalse(PhotosImportStatusRows.hasContent(controller))
        try await wait(controller) { $0.state != .previewing }
        XCTAssertFalse(AutomaticPhotosImportBar.showsResult(controller))
        XCTAssertFalse(PhotosImportStatusRows.hasContent(controller))
        XCTAssertNil(controller.statusResult)
    }

    /// Resume on a stopped import of the person's runs that import again,
    /// also after Moments added new photos by itself meanwhile.
    func testResumeRunsThePersonsImportAfterNewPhotosCameIn() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-auto-resume-old")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        source.allFetchDelayNanoseconds = 5_000_000_000
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .importing }
        // Past asking for access, so Photos' changes are watched.
        try await Task.sleep(nanoseconds: 200_000_000)
        controller.cancel()
        try await wait(controller) { $0.state == .cancelled }
        guard case .cancelled = controller.statusResult else {
            return XCTFail("the stopped import shows with Resume, not \(String(describing: controller.statusResult))")
        }

        source.allFetchDelayNanoseconds = 0
        source.assets.append(asset("synthetic-auto-resume-new", offset: 60))
        source.emit(PhotosChangeEvent(insertedLocalIdentifiers: ["synthetic-auto-resume-new"]))
        try await wait(controller) { $0.isAutomaticImport && $0.state == .finished }
        XCTAssertEqual(controller.summary?.importedCount, 1)
        guard case .cancelled = controller.statusResult else {
            return XCTFail("the stopped import still shows, not \(String(describing: controller.statusResult))")
        }

        controller.retry()
        try await wait(controller) { !$0.isAutomaticImport && $0.state == .finished }
        XCTAssertEqual(controller.statusResult, .finished(importedCount: 1, skippedCount: 1), "Resume imports all photos again, not only the new one")
    }

    /// iCloud can bring photos one by one for a long time: they are still
    /// looked at while they keep coming, not only once they stop.
    func testPhotosArrivingOneByOneAreLookedAtWhileTheyKeepComing() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-auto-stream-old")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        controller.addsNewPhotosAutomatically = false

        // A photo every half second for six seconds.
        var offeredWhileArriving = false
        for index in 0..<12 {
            let identifier = "synthetic-auto-stream-\(index)"
            source.assets.append(asset(identifier, offset: TimeInterval(60 + index)))
            source.emit(PhotosChangeEvent(insertedLocalIdentifiers: [identifier]))
            try await Task.sleep(nanoseconds: 500_000_000)
            if !controller.pendingNewAssetIdentifiers.isEmpty { offeredWhileArriving = true }
        }
        XCTAssertTrue(offeredWhileArriving)
    }

    func testTurnedOffNewPhotosWaitForAClick() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-auto-off-old")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        controller.addsNewPhotosAutomatically = false
        XCTAssertEqual(defaults.object(forKey: PhotosImportController.automaticDefaultsKey) as? Bool, false)
        XCTAssertFalse(controller.addsNewPhotosByItself)

        source.assets.append(asset("synthetic-auto-off-new", offset: 60))
        source.emit(PhotosChangeEvent(insertedLocalIdentifiers: ["synthetic-auto-off-new"]))
        try await wait(controller) { $0.pendingNewAssetIdentifiers == ["synthetic-auto-off-new"] }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(controller.isAutomaticImport)
        XCTAssertEqual(controller.pendingNewAssetIdentifiers, ["synthetic-auto-off-new"])

        // The choice is kept for the next launch.
        let relaunched = makeController(source, defaults: defaults, container: container)
        XCTAssertFalse(relaunched.addsNewPhotosAutomatically)

        // Turned on again, the waiting photo comes in.
        controller.addsNewPhotosAutomatically = true
        try await wait(controller) { $0.isAutomaticImport && $0.state == .finished }
        XCTAssertTrue(controller.pendingNewAssetIdentifiers.isEmpty)
        XCTAssertEqual(controller.summary?.importedCount, 1)
    }

    func testThePersonsTypingHoldsTheImportBack() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-auto-typing-old")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let input = InputClock()
        let timing = PhotosAutoImportTiming(quiet: 0, longestWait: 0, idle: 0.3, afterLaunch: 0, resultShownFor: 60)
        let importer = PhotosImporter(source: source, geocoder: AutoSyntheticGeocoder(), geocodeCache: ImportGeocodeCache())
        let controller = PhotosImportController(importer: importer, userDefaults: defaults, automaticTiming: timing, secondsSinceInput: { input.secondsSinceInput })
        controller.configure(container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }

        // The person keeps typing: the photo waits.
        input.secondsSinceInput = 0
        source.assets.append(asset("synthetic-auto-typing-new", offset: 60))
        source.emit(PhotosChangeEvent(insertedLocalIdentifiers: ["synthetic-auto-typing-new"]))
        try await wait(controller) { $0.pendingNewAssetIdentifiers == ["synthetic-auto-typing-new"] }
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertFalse(controller.isAutomaticImport)
        XCTAssertEqual(controller.pendingNewAssetIdentifiers, ["synthetic-auto-typing-new"])

        // They stop: it comes in.
        input.secondsSinceInput = nil
        try await wait(controller) { $0.isAutomaticImport && $0.state == .finished }
        XCTAssertTrue(controller.pendingNewAssetIdentifiers.isEmpty)
    }

    func testACancelledAutomaticImportWaitsForAClick() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-auto-cancel-old")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }

        source.identifierFetchDelayNanoseconds = 2_000_000_000
        source.assets.append(asset("synthetic-auto-cancel-first", offset: 60))
        source.emit(PhotosChangeEvent(insertedLocalIdentifiers: ["synthetic-auto-cancel-first"]))
        try await wait(controller) { $0.isAutomaticImport && $0.state == .importing }
        controller.cancel()
        try await wait(controller) { $0.state == .cancelled }
        XCTAssertFalse(controller.addsNewPhotosByItself)
        XCTAssertTrue(controller.addsNewPhotosAutomatically, "the setting itself stays on")
        // Stopped, it says so in the status rows with Resume, not floating.
        guard case .cancelled = controller.statusResult else {
            return XCTFail("the stopped automatic import shows with Resume, not \(String(describing: controller.statusResult))")
        }
        XCTAssertTrue(PhotosImportStatusRows.hasContent(controller))
        XCTAssertFalse(AutomaticPhotosImportBar.showsResult(controller))

        // More photos arrive: they wait with the first for a click.
        source.identifierFetchDelayNanoseconds = 0
        source.assets.append(asset("synthetic-auto-cancel-second", offset: 120))
        source.emit(PhotosChangeEvent(insertedLocalIdentifiers: ["synthetic-auto-cancel-second"]))
        try await wait(controller) { $0.pendingNewAssetIdentifiers == ["synthetic-auto-cancel-first", "synthetic-auto-cancel-second"] }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(controller.state, .cancelled)

        // Imported by hand, the automatic import is back on.
        controller.importPendingChanges()
        try await wait(controller) { $0.state == .finished }
        XCTAssertFalse(controller.isAutomaticImport)
        XCTAssertEqual(controller.summary?.importedCount, 2)
        XCTAssertTrue(controller.addsNewPhotosByItself)
    }

    func testNothingComesInBeforeTheFirstImport() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-auto-none")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        await controller.requestAccess()
        XCTAssertFalse(controller.addsNewPhotosByItself, "no scope to add photos to yet")
        source.assets.append(asset("synthetic-auto-none-new", offset: 60))
        source.emit(PhotosChangeEvent(insertedLocalIdentifiers: ["synthetic-auto-none-new"]))
        // Past the second the new photos are gathered for.
        try await Task.sleep(nanoseconds: 1_300_000_000)
        XCTAssertEqual(controller.state, .idle)
        let items = try container.mainContext.fetch(FetchDescriptor<MediaItem>())
        XCTAssertTrue(items.isEmpty)
    }

    func testCountingDuringAnAutomaticImportLeavesItRunning() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-auto-count-old")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }

        source.identifierFetchDelayNanoseconds = 1_000_000_000
        source.assets.append(asset("synthetic-auto-count-new", offset: 60))
        source.emit(PhotosChangeEvent(insertedLocalIdentifiers: ["synthetic-auto-count-new"]))
        try await wait(controller) { $0.isAutomaticImport && $0.state == .importing }
        controller.preview(selection: .all)
        XCTAssertEqual(controller.state, .importing, "counting waits for the import")
        try await wait(controller) { $0.state == .finished }
        XCTAssertTrue(controller.isAutomaticImport)
        XCTAssertEqual(controller.summary?.importedCount, 1)
        XCTAssertTrue(controller.addsNewPhotosByItself)
    }

    func testPhotosThatArriveWhileCountingComeInAfterwards() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-auto-after-count-old")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }

        // Counting takes two seconds; a photo arrives meanwhile.
        source.allFetchDelayNanoseconds = 2_000_000_000
        controller.preview(selection: .all)
        source.assets.append(asset("synthetic-auto-after-count-new", offset: 60))
        source.emit(PhotosChangeEvent(insertedLocalIdentifiers: ["synthetic-auto-after-count-new"]))
        try await wait(controller) { $0.pendingNewAssetIdentifiers == ["synthetic-auto-after-count-new"] }
        XCTAssertEqual(controller.state, .previewing)
        source.allFetchDelayNanoseconds = 0
        try await wait(controller) { $0.isAutomaticImport && $0.state == .finished }
        XCTAssertTrue(controller.pendingNewAssetIdentifiers.isEmpty)
    }

    func testAStoredDateRangeCountsFromItsFirstDayOn() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-auto-range-old")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let first = makeController(source, defaults: defaults, container: container)
        first.start(selection: .dateRange(start: date.addingTimeInterval(-60), end: date.addingTimeInterval(60)))
        try await wait(first) { $0.state == .finished }

        // Moments opens again: the range it reads back is open-ended.
        let relaunched = makeController(source, defaults: defaults, container: container)
        relaunched.addsNewPhotosAutomatically = false
        await relaunched.requestAccess()
        source.assets += [asset("synthetic-auto-range-later", offset: 86_400), asset("synthetic-auto-range-before", offset: -86_400)]
        source.emit(PhotosChangeEvent(insertedLocalIdentifiers: ["synthetic-auto-range-later", "synthetic-auto-range-before"]))
        try await wait(relaunched) { !$0.pendingNewAssetIdentifiers.isEmpty }
        XCTAssertEqual(relaunched.pendingNewAssetIdentifiers, ["synthetic-auto-range-later"])
    }

    func testAPhotoDeletedInPhotosGoesToRecentlyDeletedAndComesBackWhenRestored() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-follow-plain"), asset("synthetic-follow-kept", offset: 60)])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        // Someone wrote under one of them.
        let context = container.mainContext
        let kept = try XCTUnwrap(item("synthetic-follow-kept", in: context))
        context.insert(Memory(text: "Synthetic memory", mediaItem: kept))
        try context.save()

        source.assets = []
        source.emit(PhotosChangeEvent(deletedLocalIdentifiers: ["synthetic-follow-plain", "synthetic-follow-kept"]))
        try await wait(controller) { $0.missingAssetCount == 1 }
        let plain = try XCTUnwrap(item("synthetic-follow-plain", in: ModelContext(container)))
        XCTAssertNotNil(plain.deletedAt, "nobody wrote under it: it follows Photos into Recently Deleted")
        XCTAssertEqual(plain.deletedBy, MomentsAccount.localID)
        let stayed = try XCTUnwrap(item("synthetic-follow-kept", in: ModelContext(container)))
        XCTAssertNil(stayed.deletedAt, "a photo with a memory stays")
        XCTAssertEqual(stayed.photosAssetMissing, true)
        XCTAssertTrue(PhotosDeletedWithPhotos.identifiers().contains("synthetic-follow-plain"))
        XCTAssertFalse(PhotosDeletedWithPhotos.identifiers().contains("synthetic-follow-kept"))

        // Restored in Photos: it comes back, and is not a new photo.
        source.assets = [asset("synthetic-follow-plain")]
        source.emit(PhotosChangeEvent(insertedLocalIdentifiers: ["synthetic-follow-plain"]))
        try await waitUntil {
            guard let found = try? self.item("synthetic-follow-plain", in: ModelContext(container)) else { return false }
            return found.deletedAt == nil
        }
        let back = try XCTUnwrap(item("synthetic-follow-plain", in: ModelContext(container)))
        XCTAssertEqual(back.photosAssetMissing, false)
        XCTAssertFalse(PhotosDeletedWithPhotos.identifiers().contains("synthetic-follow-plain"))
        try await Task.sleep(nanoseconds: 1_300_000_000)
        XCTAssertTrue(controller.pendingNewAssetIdentifiers.isEmpty)
        XCTAssertFalse(controller.isAutomaticImport)
    }

    func testAPhotoWithACommentOrANoteStays() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-follow-comment"), asset("synthetic-follow-note", offset: 60)])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        let context = container.mainContext
        let commented = try XCTUnwrap(item("synthetic-follow-comment", in: context))
        // An empty memory with the partner's comment under it.
        let memory = Memory(text: "", mediaItem: commented)
        context.insert(memory)
        context.insert(Comment(memoryID: memory.id, text: "Synthetic comment", authorAccountID: "synthetic-partner"))
        let noted = try XCTUnwrap(item("synthetic-follow-note", in: context))
        context.insert(PhotoNote(mediaID: noted.id, text: "Synthetic note"))
        try context.save()

        source.assets = []
        source.emit(PhotosChangeEvent(deletedLocalIdentifiers: ["synthetic-follow-comment", "synthetic-follow-note"]))
        try await wait(controller) { $0.missingAssetCount == 2 }
        let items = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
        XCTAssertTrue(items.allSatisfy { (item: MediaItem) -> Bool in item.deletedAt == nil })
    }

    func testTurnedOffADeletedPhotoIsOnlyMarked() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-follow-off")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        controller.addsNewPhotosAutomatically = false

        source.assets = []
        source.emit(PhotosChangeEvent(deletedLocalIdentifiers: ["synthetic-follow-off"]))
        try await wait(controller) { $0.missingAssetCount == 1 }
        let marked = try XCTUnwrap(item("synthetic-follow-off", in: ModelContext(container)))
        XCTAssertNil(marked.deletedAt)
        XCTAssertFalse(PhotosDeletedWithPhotos.identifiers().contains("synthetic-follow-off"))
    }

    /// The count of photos no longer in Photos is worked out off the main
    /// thread. It still lands after an import, and a notice closed before
    /// shows again at the next deletion once the count went down.
    func testTheMissingCountFollowsAnImportThatFindsAPhotoAgain() async throws {
        let defaults = try makeDefaults()
        let kept = [asset("synthetic-count-back"), asset("synthetic-count-other", offset: 60)]
        let source = AutoPhotosSource(assets: kept)
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        // Only marked, not followed into Recently Deleted.
        controller.addsNewPhotosAutomatically = false

        source.assets = [kept[1]]
        source.emit(PhotosChangeEvent(deletedLocalIdentifiers: ["synthetic-count-back"]))
        try await wait(controller) { $0.missingAssetCount == 1 }
        XCTAssertTrue(controller.showsMissingNotice)
        controller.dismissMissingNotice()
        XCTAssertFalse(controller.showsMissingNotice)

        // Found again (as the launch comparison does), then an import: the
        // count after it, no longer waited for, still lands.
        let context = ModelContext(container)
        let marked = try XCTUnwrap(item("synthetic-count-back", in: context))
        marked.photosAssetMissing = false
        try context.save()
        source.assets = kept
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        try await wait(controller) { $0.missingAssetCount == 0 }
        XCTAssertFalse(controller.showsMissingNotice)

        // Gone again: the notice closed at one shows again.
        source.assets = [kept[1]]
        source.emit(PhotosChangeEvent(deletedLocalIdentifiers: ["synthetic-count-back"]))
        try await wait(controller) { $0.missingAssetCount == 1 }
        XCTAssertTrue(controller.showsMissingNotice, "the count went to zero and back")
    }

    /// A photo only marked as no longer in Photos (following turned off,
    /// or someone wrote under it) loses the mark once Photos has it again.
    func testAMarkedPhotoRestoredInPhotosIsNoLongerMarked() async throws {
        let defaults = try makeDefaults()
        let kept = [asset("synthetic-mark-back")]
        let source = AutoPhotosSource(assets: kept)
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        controller.addsNewPhotosAutomatically = false

        source.assets = []
        source.emit(PhotosChangeEvent(deletedLocalIdentifiers: ["synthetic-mark-back"]))
        try await wait(controller) { $0.missingAssetCount == 1 }

        // Restored from Photos' own Recently Deleted.
        source.assets = kept
        source.emit(PhotosChangeEvent(insertedLocalIdentifiers: ["synthetic-mark-back"]))
        try await wait(controller) { $0.missingAssetCount == 0 }
        let back = try XCTUnwrap(item("synthetic-mark-back", in: ModelContext(container)))
        XCTAssertEqual(back.photosAssetMissing, false)
        XCTAssertNil(back.deletedAt)
        XCTAssertFalse(controller.showsMissingNotice)
        // Already in the library: not offered as a new photo.
        try await Task.sleep(nanoseconds: 1_300_000_000)
        XCTAssertTrue(controller.pendingNewAssetIdentifiers.isEmpty)
    }

    /// With access to only some photos, a photo taken out of that selection
    /// looks deleted: it is only marked.
    func testWithAccessToSomePhotosADeletedPhotoIsOnlyMarked() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-follow-limited")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        source.status = .limited

        source.assets = []
        source.emit(PhotosChangeEvent(deletedLocalIdentifiers: ["synthetic-follow-limited"]))
        try await wait(controller) { $0.missingAssetCount == 1 }
        let marked = try XCTUnwrap(item("synthetic-follow-limited", in: ModelContext(container)))
        XCTAssertNil(marked.deletedAt)
        XCTAssertFalse(PhotosDeletedWithPhotos.identifiers().contains("synthetic-follow-limited"))
    }

    func testAPhotoDeletedInMomentsByHandIsNotBroughtBackByPhotos() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-follow-by-hand")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        let context = container.mainContext
        let photo = try XCTUnwrap(item("synthetic-follow-by-hand", in: context))
        RecentlyDeleted.moveToTrash([photo], context: context)

        // Photos says the asset is there again (for example after an edit
        // round trip): the photo stays in Recently Deleted.
        XCTAssertEqual(try PhotosLibraryStore.followRestores(localIdentifiers: ["synthetic-follow-by-hand"], in: container), [])
        XCTAssertNotNil(try XCTUnwrap(item("synthetic-follow-by-hand", in: ModelContext(container))).deletedAt)
    }

    func testADeletionUndoneAtOnceInPhotosLeavesThePhoto() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-follow-undo")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }

        // Deleted and, right away, put back with Undo in Photos.
        source.emit(PhotosChangeEvent(deletedLocalIdentifiers: ["synthetic-follow-undo"]))
        source.emit(PhotosChangeEvent(insertedLocalIdentifiers: ["synthetic-follow-undo"]))
        try await followingSettles(controller)
        let photo = try XCTUnwrap(item("synthetic-follow-undo", in: ModelContext(container)))
        XCTAssertNil(photo.deletedAt)
        XCTAssertEqual(photo.photosAssetMissing, false)
        XCTAssertFalse(PhotosDeletedWithPhotos.identifiers().contains("synthetic-follow-undo"))
        XCTAssertTrue(controller.pendingNewAssetIdentifiers.isEmpty, "not a new photo")
    }

    func testAPhotoBroughtBackByHandAndDeletedByHandStaysDeleted() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-follow-hand-again")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        source.assets = []
        source.emit(PhotosChangeEvent(deletedLocalIdentifiers: ["synthetic-follow-hand-again"]))
        try await followingSettles(controller)
        XCTAssertTrue(PhotosDeletedWithPhotos.identifiers().contains("synthetic-follow-hand-again"))

        // Brought back by hand, then deleted by hand.
        let context = container.mainContext
        let photo = try XCTUnwrap(item("synthetic-follow-hand-again", in: context))
        RecentlyDeleted.recover([photo], context: context)
        XCTAssertFalse(PhotosDeletedWithPhotos.identifiers().contains("synthetic-follow-hand-again"))
        RecentlyDeleted.moveToTrash([photo], context: context)

        // Restored in Photos: it stays in Recently Deleted.
        source.assets = [asset("synthetic-follow-hand-again")]
        XCTAssertEqual(try PhotosLibraryStore.followRestores(localIdentifiers: ["synthetic-follow-hand-again"], in: container), [])
        XCTAssertNotNil(try XCTUnwrap(item("synthetic-follow-hand-again", in: ModelContext(container))).deletedAt)
    }

    func testThePartnersPhotoIsNeverDeletedWithPhotos() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-follow-partner")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        let context = container.mainContext
        let photo = try XCTUnwrap(item("synthetic-follow-partner", in: context))
        photo.ownerAccountID = "synthetic-partner"
        try context.save()

        // An identifier from another library that happens to match.
        source.emit(PhotosChangeEvent(deletedLocalIdentifiers: ["synthetic-follow-partner"]))
        try await followingSettles(controller)
        XCTAssertNil(try XCTUnwrap(item("synthetic-follow-partner", in: ModelContext(container))).deletedAt)
        XCTAssertFalse(PhotosDeletedWithPhotos.identifiers().contains("synthetic-follow-partner"))
    }

    func testANewTimeInPhotosIsFollowed() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-edit-time")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }

        let later = date.addingTimeInterval(3 * 86_400)
        source.assets = [asset("synthetic-edit-time", offset: 3 * 86_400)]
        source.emit(PhotosChangeEvent(changedLocalIdentifiers: ["synthetic-edit-time"]))
        try await wait(controller) { $0.editRounds == 1 }
        let edited = try XCTUnwrap(item("synthetic-edit-time", in: ModelContext(container)))
        XCTAssertEqual(edited.captureDate, later)
        XCTAssertFalse(controller.isAutomaticImport, "following an edit says nothing in the status bar")
    }

    func testATimeCorrectedInMomentsStays() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-edit-corrected")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        let context = container.mainContext
        let photo = try XCTUnwrap(item("synthetic-edit-corrected", in: context))
        let corrected = date.addingTimeInterval(-86_400)
        photo.userCorrectedCaptureDateUTC = corrected
        try context.save()

        source.assets = [asset("synthetic-edit-corrected", offset: 3 * 86_400)]
        source.emit(PhotosChangeEvent(changedLocalIdentifiers: ["synthetic-edit-corrected"]))
        try await wait(controller) { $0.editRounds == 1 }
        let kept = try XCTUnwrap(item("synthetic-edit-corrected", in: ModelContext(container)))
        XCTAssertEqual(kept.userCorrectedCaptureDateUTC, corrected)
        XCTAssertEqual(kept.captureDate, date)
    }

    func testANewPlaceInPhotosMovesThePhoto() async throws {
        let defaults = try makeDefaults()
        let first = GeoPoint(latitude: 10, longitude: 20)
        let moved = GeoPoint(latitude: 11, longitude: 20)
        let source = AutoPhotosSource(assets: [asset("synthetic-edit-place", location: first)])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        let before = try XCTUnwrap(item("synthetic-edit-place", in: ModelContext(container)))
        let oldPlaceID = before.place?.id

        source.assets = [asset("synthetic-edit-place", location: moved)]
        source.emit(PhotosChangeEvent(changedLocalIdentifiers: ["synthetic-edit-place"]))
        try await wait(controller) { $0.editRounds == 1 }
        let after = try XCTUnwrap(item("synthetic-edit-place", in: ModelContext(container)))
        XCTAssertEqual(after.latitude, moved.latitude)
        let place = try XCTUnwrap(after.place, "it joins the spot it was taken at now")
        XCTAssertNotEqual(place.id, oldPlaceID)
        XCTAssertEqual(try XCTUnwrap(place.latitude), moved.latitude, accuracy: 0.0001)
    }

    func testAPlaceSetByHandStays() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-edit-pinned", location: GeoPoint(latitude: 10, longitude: 20))])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        let context = container.mainContext
        let photo = try XCTUnwrap(item("synthetic-edit-pinned", in: context))
        ManualLocationEditing.setLocation(GeoPoint(latitude: 12, longitude: 20), name: "Synthetic Pin", on: [photo], context: context)
        let pinnedPlaceID = try XCTUnwrap(photo.place?.id)

        source.assets = [asset("synthetic-edit-pinned", location: GeoPoint(latitude: 11, longitude: 20))]
        source.emit(PhotosChangeEvent(changedLocalIdentifiers: ["synthetic-edit-pinned"]))
        try await wait(controller) { $0.editRounds == 1 }
        let kept = try XCTUnwrap(item("synthetic-edit-pinned", in: ModelContext(container)))
        XCTAssertEqual(kept.place?.id, pinnedPlaceID)
    }

    /// Stopped after the photo took its new place over but before it moved
    /// there (a quit, or an import started by hand): the next round still
    /// moves it, although comparing with Photos no longer shows the change.
    func testAPlaceMoveStoppedHalfWayIsFinishedNextTime() async throws {
        addTeardownBlock { PhotosEditsOwed.clear() }
        let defaults = try makeDefaults()
        let first = GeoPoint(latitude: 10, longitude: 20)
        let moved = GeoPoint(latitude: 11, longitude: 20)
        let source = AutoPhotosSource(assets: [asset("synthetic-edit-halfway", location: first)])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        let context = container.mainContext
        let photo = try XCTUnwrap(item("synthetic-edit-halfway", in: context))
        let oldPlaceID = photo.place?.id
        // The last round saved the new location, then stopped.
        photo.latitude = moved.latitude
        photo.longitude = moved.longitude
        try context.save()
        PhotosEditsOwed.owe(places: [photo.id], regroups: true)
        source.assets = [asset("synthetic-edit-halfway", location: moved)]

        source.emit(PhotosChangeEvent(changedLocalIdentifiers: ["synthetic-edit-halfway"]))
        try await wait(controller) { $0.editRounds == 1 }
        let after = try XCTUnwrap(item("synthetic-edit-halfway", in: ModelContext(container)))
        let place = try XCTUnwrap(after.place)
        XCTAssertNotEqual(place.id, oldPlaceID)
        XCTAssertEqual(try XCTUnwrap(place.latitude), moved.latitude, accuracy: 0.0001)
        XCTAssertTrue(PhotosEditsOwed.places().isEmpty)
        XCTAssertFalse(PhotosEditsOwed.regroups())
    }

    func testANewLookInPhotosRemakesTheThumbnails() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-edit-look"), asset("synthetic-edit-favorite", offset: 60)])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        var redone: [Set<String>] = []
        var remadeIfOlder: [[String: Date]] = []
        controller.photosLooksChanged = { redo, ifSavedBefore in
            redone.append(redo)
            remadeIfOlder.append(ifSavedBefore)
        }
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }

        // Cropped in Photos; the other one, edited long ago, only became a
        // favorite (Photos moves its modification date for that too).
        source.adjusted = ["synthetic-edit-look", "synthetic-edit-favorite"]
        source.modifiedAt = Date.now.addingTimeInterval(60)
        source.emit(PhotosChangeEvent(
            changedLocalIdentifiers: ["synthetic-edit-look", "synthetic-edit-favorite"],
            contentChangedLocalIdentifiers: ["synthetic-edit-look"]
        ))
        try await wait(controller) { $0.editRounds == 1 }
        let cropped = try XCTUnwrap(item("synthetic-edit-look", in: ModelContext(container)))
        XCTAssertEqual(redone, [[cropped.id]])
        XCTAssertEqual(remadeIfOlder, [[:]], "a favorite is no new picture")
    }

    /// The small copies others get follow the edit too, and an edit that
    /// could not be noted stays waiting, also for a photo in Recently Deleted.
    func testANewLookInPhotosIsNotedForTheSharedCopies() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-copy-look"), asset("synthetic-copy-deleted", offset: 60)])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        var noted: [[SharedPreviewLooks.Edit]] = []
        var canNote = false
        controller.photosLooksChanged = { _, _ in }
        controller.sharedCopiesEdited = { edits in
            noted.append(edits)
            return canNote
        }
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        let context = container.mainContext
        let looked = try XCTUnwrap(item("synthetic-copy-look", in: context))
        let deleted = try XCTUnwrap(item("synthetic-copy-deleted", in: context))
        deleted.deletedAt = date
        try context.save()

        source.adjusted = ["synthetic-copy-look"]
        let event = PhotosChangeEvent(
            changedLocalIdentifiers: ["synthetic-copy-look", "synthetic-copy-deleted"],
            contentChangedLocalIdentifiers: ["synthetic-copy-look", "synthetic-copy-deleted"]
        )
        source.emit(event)
        try await wait(controller) { $0.editRounds == 1 }
        let first = try XCTUnwrap(noted.first)
        XCTAssertEqual(Set(first.map(\.mediaID)), [looked.id, deleted.id])
        XCTAssertEqual(first.first { $0.mediaID == looked.id }?.hasAdjustments, true)
        XCTAssertEqual(first.first { $0.mediaID == deleted.id }?.hasAdjustments, false)
        XCTAssertTrue(first.allSatisfy(\.isNewPicture))

        canNote = true
        source.emit(PhotosChangeEvent(changedLocalIdentifiers: ["synthetic-copy-look"]))
        try await wait(controller) { $0.editRounds == 2 }
        XCTAssertEqual(noted.last.map { Set($0.map(\.mediaID)) }, [looked.id, deleted.id], "the first edits were still waiting")
    }

    func testACropInPhotosUpdatesTheSize() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-edit-crop")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }

        source.assets = [PhotosAssetDescriptor(localIdentifier: "synthetic-edit-crop", creationDate: date, mediaType: .image, pixelWidth: 6, pixelHeight: 4)]
        source.emit(PhotosChangeEvent(changedLocalIdentifiers: ["synthetic-edit-crop"], contentChangedLocalIdentifiers: ["synthetic-edit-crop"]))
        try await wait(controller) { $0.editRounds == 1 }
        let cropped = try XCTUnwrap(item("synthetic-edit-crop", in: ModelContext(container)))
        XCTAssertEqual(cropped.width, 6)
        XCTAssertEqual(cropped.height, 4)
        XCTAssertEqual(cropped.captureDate, date)
    }

    func testTurnedOffEditsAreNotFollowed() async throws {
        let defaults = try makeDefaults()
        let source = AutoPhotosSource(assets: [asset("synthetic-edit-off")])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .all)
        try await wait(controller) { $0.state == .finished }
        controller.addsNewPhotosAutomatically = false

        source.assets = [asset("synthetic-edit-off", offset: 3 * 86_400)]
        source.emit(PhotosChangeEvent(changedLocalIdentifiers: ["synthetic-edit-off"]))
        try await Task.sleep(nanoseconds: 1_300_000_000)
        XCTAssertEqual(controller.editRounds, 0)
        XCTAssertEqual(try XCTUnwrap(item("synthetic-edit-off", in: ModelContext(container))).captureDate, date)
    }

    func testAnOlderPhotoPutIntoAChosenAlbumComesIn() async throws {
        let defaults = try makeDefaults()
        let album = "synthetic-album-\(UUID().uuidString)"
        let source = AutoPhotosSource(assets: [
            asset("synthetic-album-member", albums: [album]),
            asset("synthetic-album-older", offset: -30 * 86_400)
        ])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .albums([album]))
        try await wait(controller) { $0.state == .finished }
        // The album as it is after the import.
        try await wait(controller) { $0.albumChecks == 1 }

        // In Photos, an older photo is put into the album: no photo was
        // added to the library, only the album changed.
        source.assets = [
            asset("synthetic-album-member", albums: [album]),
            asset("synthetic-album-older", offset: -30 * 86_400, albums: [album])
        ]
        source.emit(PhotosChangeEvent())
        try await wait(controller) { $0.isAutomaticImport && $0.state == .finished }
        XCTAssertEqual(controller.summary?.importedCount, 1)
        let items = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
        let identifiers = Set(items.compactMap { (item: MediaItem) -> String? in item.photosLocalIdentifier })
        XCTAssertEqual(identifiers, ["synthetic-album-member", "synthetic-album-older"])
    }

    /// A new album chosen while still empty: photos put into it later come
    /// in, although the first import found nothing.
    func testAnOlderPhotoPutIntoAnEmptyChosenAlbumComesIn() async throws {
        let defaults = try makeDefaults()
        let album = "synthetic-album-\(UUID().uuidString)"
        let source = AutoPhotosSource(assets: [asset("synthetic-album-empty-older", offset: -30 * 86_400)])
        source.emptyAlbums = [album]
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .albums([album]))
        try await wait(controller) { $0.state != .importing }
        try await wait(controller) { $0.albumChecks == 1 }

        source.emptyAlbums = []
        source.assets = [asset("synthetic-album-empty-older", offset: -30 * 86_400, albums: [album])]
        source.emit(PhotosChangeEvent())
        try await wait(controller) { $0.isAutomaticImport && $0.state == .finished }
        XCTAssertEqual(controller.summary?.importedCount, 1)
    }

    /// Quit right after choosing an empty album: photos put into it while
    /// Moments was closed still come in at the next launch.
    func testAnEmptyChosenAlbumFilledWhileClosedIsOfferedAtLaunch() async throws {
        let defaults = try makeDefaults()
        let album = "synthetic-album-\(UUID().uuidString)"
        let source = AutoPhotosSource(assets: [asset("synthetic-album-closed-older", offset: -30 * 86_400)])
        source.emptyAlbums = [album]
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .albums([album]))
        try await wait(controller) { $0.state != .importing }
        try await waitUntil { PhotosAlbumMembers.seen(for: [album]) != nil }

        source.emptyAlbums = []
        source.assets = [asset("synthetic-album-closed-older", offset: -30 * 86_400, albums: [album])]
        let relaunched = makeController(source, defaults: defaults, container: container)
        relaunched.addsNewPhotosAutomatically = false
        await relaunched.requestAccess()
        await relaunched.catchUpAtLaunch()
        try await wait(relaunched) { $0.pendingNewAssetIdentifiers == ["synthetic-album-closed-older"] }
    }

    func testAPhotoPutIntoAnAlbumIsOfferedAgainAfterARelaunch() async throws {
        let defaults = try makeDefaults()
        let album = "synthetic-album-\(UUID().uuidString)"
        let source = AutoPhotosSource(assets: [
            asset("synthetic-album-again-member", albums: [album]),
            asset("synthetic-album-again-older", offset: -30 * 86_400)
        ])
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let controller = makeController(source, defaults: defaults, container: container)
        controller.start(selection: .albums([album]))
        try await wait(controller) { $0.state == .finished }
        try await wait(controller) { $0.albumChecks == 1 }
        // Turned off: the photo put into the album waits for a click.
        controller.addsNewPhotosAutomatically = false
        source.assets = [
            asset("synthetic-album-again-member", albums: [album]),
            asset("synthetic-album-again-older", offset: -30 * 86_400, albums: [album])
        ]
        source.emit(PhotosChangeEvent())
        try await wait(controller) { $0.pendingNewAssetIdentifiers == ["synthetic-album-again-older"] }
        // Photos changes again while it waits: the albums are looked at
        // again, and it is still not taken as seen.
        let looks = controller.albumChecks
        source.emit(PhotosChangeEvent())
        try await wait(controller) { $0.albumChecks > looks }

        // Quit without importing: next time it is offered again.
        let relaunched = makeController(source, defaults: defaults, container: container)
        await relaunched.requestAccess()
        await relaunched.catchUpAtLaunch()
        try await wait(relaunched) { $0.pendingNewAssetIdentifiers == ["synthetic-album-again-older"] }
    }

    // MARK: - Helpers

    /// Waits until the Photos changes sent so far have been followed.
    private func followingSettles(_ controller: PhotosImportController) async throws {
        try await Task.sleep(nanoseconds: 200_000_000)
        await controller.followTask?.value
    }

    private func item(_ localIdentifier: String, in context: ModelContext) throws -> MediaItem? {
        try context.fetch(FetchDescriptor<MediaItem>()).first { (item: MediaItem) -> Bool in item.photosLocalIdentifier == localIdentifier }
    }

    private func waitUntil(_ predicate: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<500 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out")
    }

    private func makeDefaults() throws -> UserDefaults {
        let name = "Moments-PhotosAutoImportTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(temporaryDefaults(name))
        return defaults
    }

    private func makeController(
        _ source: AutoPhotosSource,
        defaults: UserDefaults,
        container: ModelContainer,
        timing: PhotosAutoImportTiming = .immediate
    ) -> PhotosImportController {
        let importer = PhotosImporter(source: source, geocoder: AutoSyntheticGeocoder(), geocodeCache: ImportGeocodeCache())
        let controller = PhotosImportController(importer: importer, userDefaults: defaults, automaticTiming: timing, secondsSinceInput: { nil })
        controller.configure(container: container)
        return controller
    }

    private func asset(_ id: String, offset: TimeInterval = 0, location: GeoPoint? = nil, albums: [String] = []) -> PhotosAssetDescriptor {
        PhotosAssetDescriptor(
            localIdentifier: id,
            creationDate: date.addingTimeInterval(offset),
            location: location,
            mediaType: .image,
            pixelWidth: 10,
            pixelHeight: 10,
            albumIdentifiers: albums
        )
    }

    private func wait(
        _ controller: PhotosImportController,
        _ predicate: @escaping (PhotosImportController) -> Bool
    ) async throws {
        for _ in 0..<500 {
            if predicate(controller) { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for the Photos import controller")
    }
}

@MainActor
private final class InputClock {
    var secondsSinceInput: Double?
}

/// A fake Photos library whose new photos arrive as change events.
///
/// The test changes it while the controller reads it from other threads
/// (a scope check runs off the main actor), so every value is behind one
/// lock: an unguarded array read while the test appended to it crashed
/// with "Index out of range".
private final class AutoPhotosSource: PhotosAssetSource, @unchecked Sendable {
    private let lock = NSLock()
    private var storedAssets: [PhotosAssetDescriptor]
    private var storedIdentifierFetchDelay: UInt64 = 0
    private var storedAllFetchDelay: UInt64 = 0
    private var storedStatus: PhotosAuthorizationStatus = .authorized
    private var storedEmptyAlbums: [String] = []
    private var storedAdjusted: Set<String> = []
    private var storedModifiedAt: Date?
    private var changeHandler: (@Sendable (PhotosChangeEvent) -> Void)?

    init(assets: [PhotosAssetDescriptor]) {
        storedAssets = assets
    }

    var assets: [PhotosAssetDescriptor] {
        get { lock.withLock { storedAssets } }
        set { lock.withLock { storedAssets = newValue } }
    }

    var identifierFetchDelayNanoseconds: UInt64 {
        get { lock.withLock { storedIdentifierFetchDelay } }
        set { lock.withLock { storedIdentifierFetchDelay = newValue } }
    }

    var allFetchDelayNanoseconds: UInt64 {
        get { lock.withLock { storedAllFetchDelay } }
        set { lock.withLock { storedAllFetchDelay = newValue } }
    }

    var status: PhotosAuthorizationStatus {
        get { lock.withLock { storedStatus } }
        set { lock.withLock { storedStatus = newValue } }
    }

    var authorizationStatus: PhotosAuthorizationStatus { status }

    func requestAuthorization() async -> PhotosAuthorizationStatus { status }

    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] {
        switch selection {
        case .all:
            let delay = allFetchDelayNanoseconds
            if delay > 0 {
                try await Task.sleep(nanoseconds: delay)
            }
            return assets
        case .identifiers(let ids):
            let delay = identifierFetchDelayNanoseconds
            if delay > 0 {
                try await Task.sleep(nanoseconds: delay)
            }
            let wanted = Set(ids)
            return assets.filter { wanted.contains($0.localIdentifier) }
        case .albums(let ids): return assets.filter { !$0.albumIdentifiers.filter(ids.contains).isEmpty }
        case .dateRange(let start, let end): return assets.filter { asset in
            guard let date = asset.creationDate else { return false }
            return date >= start && date <= end
        }
        }
    }

    /// Answers at once, so only counting and importing are slowed down.
    func filterLocalIdentifiers(_ identifiers: [String], in selection: PhotosImportSelection) async throws -> [String] {
        let assets = self.assets
        let inScope: [PhotosAssetDescriptor]
        if case .dateRange(let start, let end) = selection {
            inScope = assets.filter { (asset: PhotosAssetDescriptor) -> Bool in
                guard let date = asset.creationDate else { return false }
                return date >= start && date <= end
            }
        } else {
            inScope = assets
        }
        let present = Set(inScope.map { (asset: PhotosAssetDescriptor) -> String in asset.localIdentifier })
        return identifiers.filter { (identifier: String) -> Bool in present.contains(identifier) }
    }

    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        lock.withLock { changeHandler = handler }
        return AutoSyntheticObservation()
    }

    func emit(_ event: PhotosChangeEvent) {
        let handler = lock.withLock { changeHandler }
        handler?(event)
    }

    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? {
        nil
    }

    /// Albums with nothing in them yet.
    var emptyAlbums: [String] {
        get { lock.withLock { storedEmptyAlbums } }
        set { lock.withLock { storedEmptyAlbums = newValue } }
    }

    /// The albums the photos are in.
    func fetchAlbums() async throws -> [PhotosAlbumDescriptor] {
        let identifiers = Set(assets.flatMap { (asset: PhotosAssetDescriptor) -> [String] in asset.albumIdentifiers }).union(emptyAlbums)
        return identifiers.sorted().map { (identifier: String) -> PhotosAlbumDescriptor in PhotosAlbumDescriptor(localIdentifier: identifier, title: identifier) }
    }

    /// Assets edited in Photos, and when Photos last updated any asset.
    var adjusted: Set<String> {
        get { lock.withLock { storedAdjusted } }
        set { lock.withLock { storedAdjusted = newValue } }
    }

    var modifiedAt: Date? {
        get { lock.withLock { storedModifiedAt } }
        set { lock.withLock { storedModifiedAt = newValue } }
    }

    func assetFacts(for identifiers: [String]) async throws -> [PhotosAssetFacts] {
        let wanted = Set(identifiers)
        let adjusted = self.adjusted
        let modifiedAt = self.modifiedAt
        return assets.filter { (asset: PhotosAssetDescriptor) -> Bool in wanted.contains(asset.localIdentifier) }.map { (asset: PhotosAssetDescriptor) -> PhotosAssetFacts in
            PhotosAssetFacts(
                localIdentifier: asset.localIdentifier,
                creationDate: asset.creationDate,
                location: asset.location,
                modificationDate: modifiedAt,
                hasAdjustments: adjusted.contains(asset.localIdentifier),
                pixelWidth: asset.pixelWidth,
                pixelHeight: asset.pixelHeight
            )
        }
    }
}

private final class AutoSyntheticObservation: PhotosChangeObservation {
    func invalidate() {}
}

private struct AutoSyntheticGeocoder: ImportGeocoder {
    func reverseGeocode(coordinate: GeoPoint) async throws -> ImportGeocodeResult {
        ImportGeocodeResult(city: "Synthetic City", area: "Synthetic Area", timeZoneIdentifier: "UTC")
    }
}
