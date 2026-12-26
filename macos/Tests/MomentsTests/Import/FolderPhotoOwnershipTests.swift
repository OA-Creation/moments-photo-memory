import Foundation
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// Two people import the same files from folders: each has photos of their
/// own, and photos from before that keep the ID they had. Synthetic pictures
/// in temporary folders, libraries in memory.
@MainActor
final class FolderPhotoOwnershipTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_767_225_600)
    private var folder = FileManager.default.temporaryDirectory

    override func setUp() async throws {
        folder = try SyntheticMediaFixture.makeFolder()
        for index in 1...2 {
            try SyntheticMediaFixture.writeJPEG(
                at: folder.appending(path: "synthetic-\(index).jpg"), date: date.addingTimeInterval(Double(index) * 3_600),
                latitude: 0.001, longitude: 0.002, marker: index)
        }
    }

    override func tearDown() async throws {
        SyntheticMediaFixture.removeFolder(folder)
    }

    func testTwoPeopleHaveTheirOwnPhotosAndChaptersAndOnePersonsMacsTheSame() async throws {
        let mine = try await library(of: "account-me")
        let myOtherMac = try await library(of: "account-me")
        let theirs = try await library(of: "account-them")

        XCTAssertEqual(try photos(mine).map(\.id), try photos(myOtherMac).map(\.id))
        XCTAssertEqual(try trips(mine), try trips(myOtherMac))
        XCTAssertFalse(try trips(mine).isEmpty)
        XCTAssertTrue(Set(try photos(mine).map(\.id)).isDisjoint(with: try photos(theirs).map(\.id)))
        XCTAssertTrue(try trips(mine).isDisjoint(with: try trips(theirs)))
        XCTAssertEqual(try photos(mine).compactMap(\.originalContentHash).sorted(), try photos(theirs).compactMap(\.originalContentHash).sorted())
        // Without an account no one else has them either.
        let nobodys = try await library(of: nil)
        XCTAssertTrue(Set(try photos(nobodys).map(\.id)).isDisjoint(with: try photos(mine).compactMap(\.originalContentHash)))
    }

    /// The partner's photo of the same file, from before, has the checksum as
    /// its ID. The import used to take it for one's own.
    func testThePartnersPhotoOfTheSameFileIsLeftAloneAndBothShowAsOne() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let hash = try MediaMetadataReader.sha256(url: folder.appending(path: "synthetic-1.jpg"))
        let theirs = MediaItem(id: hash, captureDate: date.addingTimeInterval(3_600), width: 4, height: 4, originalContentHash: hash)
        theirs.sourceRaw = SyncModelCoding.sharedSourceRaw
        theirs.ownerAccountID = "_synthetic-partner"
        context.insert(theirs)
        try context.save()

        let summary = try await importer(of: "account-me").importFolder(folder, container: container)

        XCTAssertEqual(summary.importedCount, 2)
        let all = try photos(container)
        let partners = try XCTUnwrap(all.first { $0.id == hash })
        XCTAssertNil(partners.originalBookmarkData, "the partner's photo was tied to this Mac's file")
        XCTAssertTrue(partners.importSourceIDs.isEmpty)
        let own = try XCTUnwrap(all.first { $0.originalContentHash == hash && $0.id != hash })
        XCTAssertTrue(SyncModelCoding.isOwnPhoto(own))
        XCTAssertNotNil(own.originalBookmarkData)
        partners.perceptualHash = own.perceptualHash
        partners.width = own.width
        partners.height = own.height
        partners.latitude = own.latitude
        partners.longitude = own.longitude
        let shown = CrossPartnerDuplicateResolver.resolve(PhotoStackModel.duplicateCandidates(of: [own, partners]))
        XCTAssertEqual(shown.groups.map(\.representativeID), [own.id])
        XCTAssertEqual(shown.groups.first?.counterpartIDs, [hash])
    }

    /// Photos from before keep their ID, and with it all that is written on
    /// them, however often and for whichever account the folder comes again.
    func testAPhotoFromBeforeIsFoundAgainAndKeepsItsIDAndWords() async throws {
        for hasHash in [true, false] {
            let container = try MomentsPersistence.makeContainer(inMemory: true)
            let context = container.mainContext
            let hash = try MediaMetadataReader.sha256(url: folder.appending(path: "synthetic-1.jpg"))
            let old = MediaItem(id: hash, captureDate: date, source: .file, originalContentHash: hasHash ? hash : nil)
            context.insert(old)
            context.insert(Memory(id: "synthetic-note", text: "synthetic words", mediaItem: old))
            old.setFavorite(true, context: context)
            try context.save()

            for person in ["account-me", "account-me", "account-later", nil] {
                _ = try await importer(of: person).importFolder(folder, container: container)
            }

            let all = try photos(container)
            XCTAssertEqual(all.count, 2, "a photo came in twice")
            let kept = try XCTUnwrap(all.first { $0.id == hash })
            XCTAssertTrue(kept.isFavorite)
            XCTAssertEqual(try context.fetch(FetchDescriptor<Memory>()).map(\.mediaItem?.id), [hash])
        }
    }

    /// An ID that some other photo has is not taken a second time.
    func testAnIDInUseIsNotUsedAgain() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let hash = try MediaMetadataReader.sha256(url: folder.appending(path: "synthetic-1.jpg"))
        let taken = FolderPhotoID.make(checksum: hash, person: "account-me")
        let other = MediaItem(id: taken, captureDate: date)
        other.sourceRaw = SyncModelCoding.sharedSourceRaw
        other.ownerAccountID = "_synthetic-partner"
        container.mainContext.insert(other)
        try container.mainContext.save()

        _ = try await importer(of: "account-me").importFolder(folder, container: container)

        XCTAssertEqual(Set(try photos(container).map(\.id)).count, 3)
    }

    /// A new Mac: the import waits, and finds the photos that came meanwhile.
    func testTheImportWaitsForTheLibraryAndTiesItsPhotosToTheFiles() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let hash = try MediaMetadataReader.sha256(url: folder.appending(path: "synthetic-1.jpg"))
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let messages = OSAllocatedUnfairLock(initialState: [ImportProgress]())
        var waiting: FolderImporter = importer(of: "account-me")
        waiting.owner = FolderImportOwner(mayStart: {
            let times: Int = asked.withLock { $0 += 1; return $0 }
            guard times == 2 else { return times > 2 }
            let synced = MediaItem(id: hash, captureDate: Date(timeIntervalSince1970: 0), originalContentHash: hash)
            synced.sourceRaw = SyncModelCoding.sharedSourceRaw
            synced.ownerAccountID = MomentsAccount.localID
            container.mainContext.insert(synced)
            try? container.mainContext.save()
            return false
        }, person: { "account-me" }, pause: .milliseconds(5))

        let summary = try await waiting.importFolder(folder, container: container) { progress in messages.withLock { $0.append(progress) } }

        XCTAssertEqual(asked.withLock { $0 }, 3)
        XCTAssertEqual(summary.importedCount, 1)
        let synced = try XCTUnwrap(try photos(container).first { $0.id == hash })
        XCTAssertNotNil(synced.originalBookmarkData)
        XCTAssertEqual(try photos(container).count, 2)
        let said: String = String(localized: "Syncing your library with iCloud again")
        let lines: [ImportProgress] = messages.withLock { $0 }.filter { $0.message == said }
        XCTAssertEqual(lines.count, 2)
        XCTAssertNil(lines.first?.fraction, "a bar that never moves")
    }

    /// Cancel while it waits: nothing at all is in the store, and Resume
    /// brings everything in.
    func testCancelWhileWaitingLeavesNothingAndResumeBringsAllIn() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let isHere = OSAllocatedUnfairLock(initialState: false)
        let controller = ImportController(userDefaults: try XCTUnwrap(temporaryDefaults("Moments-FolderPhotoOwnershipTests-\(UUID().uuidString)"))) {
            FolderImporter(geocoder: NoPlaces(), geocodeCache: ImportGeocodeCache(), resumeStore: ImportResumeStore(directory: nil))
        }
        controller.configure(container: container, startsBackgroundWork: false)
        let lines = OSAllocatedUnfairLock(initialState: 0)
        controller.makeOwner = {
            lines.withLock { $0 += 1 }
            return FolderImportOwner(
                mayStart: { isHere.withLock { $0 } }, person: { "account-me" }, pause: .milliseconds(5))
        }
        func waitUntil(_ done: () -> Bool) async throws {
            for _ in 0..<2_000 where !done() { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(done())
        }

        controller.start(folder: folder)
        try await waitUntil { controller.progress.message == String(localized: "Syncing your library with iCloud again") }
        controller.cancel()
        try await waitUntil { !controller.isRunning }

        let context = container.mainContext
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MediaItem>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Trip>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Place>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ImportSource>()), 0)
        let stopped = try XCTUnwrap(controller.line.stopped.first)
        isHere.withLock { $0 = true }
        controller.resume(stopped)
        try await waitUntil { !controller.isRunning }
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MediaItem>()), 2)
        XCTAssertEqual(lines.withLock { $0 }, 2, "Resume went on with the old wait")
    }

    /// Whose photos they are: known offline, another account's after a change,
    /// nobody's after signing out. And when there is something to wait for.
    func testTheControllerKnowsThePersonAndWhenToWait() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "own-person-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try OwnLibrary.setPerson(accountID: "_me", root: root)
        let me = try XCTUnwrap(OwnLibrary.person(root: root))
        let own = SyncStateStore.engineFolder(accountFolder: root.appending(path: me), space: .own)
        _ = try SyncStateStore(folder: own)
        try OwnLibrary.noteRead(in: own)
        let controller = SharingController(phonePushOnly: false)

        XCTAssertFalse(controller.ownLibraryIsHere(root: root), "iCloud has not said yet whose Mac this is")
        await controller.testApplyAccountAnswer(.couldNotTell(.offline), root: root)
        XCTAssertEqual(OwnLibrary.person(root: root), me)
        XCTAssertTrue(controller.ownLibraryIsHere(root: root), "offline, with the whole library here")

        await controller.testApplyAccountAnswer(.signedIn("_someone-else"), root: root)
        let someoneElse = try XCTUnwrap(OwnLibrary.person(root: root))
        XCTAssertNotEqual(someoneElse, me)

        await controller.testApplyAccountAnswer(.signedOut, root: root)
        XCTAssertNil(OwnLibrary.person(root: root))
        XCTAssertTrue(controller.ownLibraryIsHere(root: root), "nothing will come")
    }

    // MARK: Helpers

    private struct NoPlaces: ImportGeocoder {
        func reverseGeocode(coordinate: GeoPoint) async throws -> ImportGeocodeResult { ImportGeocodeResult() }
    }

    private func importer(of person: String?) -> FolderImporter {
        var importer = FolderImporter(
            geocoder: NoPlaces(), geocodeCache: ImportGeocodeCache(), resumeStore: ImportResumeStore(directory: nil))
        importer.owner = FolderImportOwner(mayStart: { true }, person: { person })
        return importer
    }

    private func library(of person: String?) async throws -> ModelContainer {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        _ = try await importer(of: person).importFolder(folder, container: container)
        return container
    }

    private func photos(_ container: ModelContainer) throws -> [MediaItem] {
        try ModelContext(container).fetch(FetchDescriptor<MediaItem>()).sorted { $0.id < $1.id }
    }

    private func trips(_ container: ModelContainer) throws -> Set<String> {
        Set(try ModelContext(container).fetch(FetchDescriptor<Trip>()).map(\.id))
    }
}
