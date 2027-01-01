import Foundation
import MomentsCore
import SwiftData
import XCTest
#if os(iOS)
@testable import MomentsPhone
#else
@testable import Moments
#endif

/// Leaving a share, or its end from the other side: this person's own words
/// on the other's photos are in a text file before the photos go. Both apps.
@MainActor
final class WordsKeptOnLeavingTests: XCTestCase {
    private var folder: URL!
    private var kept: URL!
    private var container: ModelContainer!
    private let t0 = Date(timeIntervalSince1970: 1_767_268_800)
    private let me = MomentsAccount.localID
    private let partner = "partner-account"

    override func setUpWithError() throws {
        folder = URL.temporaryDirectory.appending(path: "WordsKeptOnLeavingTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        kept = folder.appending(path: "Kept", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        container = try MomentsPersistence.makeContainer(inMemory: true)
    }

    override func tearDown() {
        container = nil
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    func testEveryOwnWordThatGoesIsInTheFileAndNothingOfTheOther() throws {
        let photo = try addReceivedPhoto()
        let context: ModelContext = container.mainContext
        let sealed = Memory(id: "m-me", text: "Own sealed words", authorAccountID: me, createdAt: t0, mediaItem: photo, sealedUntilBothWritten: true)
        let theirs = Memory(id: "m-partner", text: "SECRET memory", author: .partner, authorAccountID: partner, createdAt: t0, mediaItem: photo, sealedUntilBothWritten: true)
        let rows: [any PersistentModel] = [
            sealed, theirs,
            Comment(id: "c1", memoryID: "m-partner", text: "Own reply to them", authorAccountID: me),
            Comment(id: "c2", memoryID: "m-me", text: "Own reply to me", authorAccountID: me),
            Comment(id: "c3", memoryID: "m-me", text: "SECRET reply", authorAccountID: partner),
            PhotoNote(id: "n1", mediaID: photo.id, authorAccountID: me, text: "Own sealed", status: .done),
            PhotoNote(id: "n2", mediaID: photo.id, authorAccountID: me, text: "Own rough note", status: .done),
            PhotoNote(id: "n3", mediaID: photo.id, authorAccountID: partner, text: "SECRET note", status: .done),
            CollectionMemory(id: "cm1", scope: .trip, scopeKey: "t-shared", text: "Own chapter line", authorAccountID: me),
            CollectionMemory(id: "cm2", scope: .trip, scopeKey: "t-shared", text: "SECRET chapter line", authorAccountID: partner),
            CollectionMemory(id: "cm3", scope: .photo, scopeKey: photo.id, text: "Own photo line", authorAccountID: me),
            TimeCapsule(id: "tc1", mediaID: photo.id, authorAccountID: me, title: "Own title", text: "Own letter", unlockDayKey: "2030-01-01"),
            TimeCapsule(id: "tc2", mediaID: photo.id, authorAccountID: partner, text: "SECRET letter", unlockDayKey: "2030-01-01"),
            VoiceMemory(id: "v1", mediaID: photo.id, authorAccountID: me, durationSeconds: 1, byteCount: 1, audioSHA256: "x", transcript: "Own spoken words")
        ]
        rows.forEach { context.insert($0) }
        // An own photo stays with its words, which are none of the file's business.
        let own = MediaItem(id: "p-own", captureDate: t0, width: 1, height: 1, source: .file)
        own.ownerAccountID = me
        context.insert(own)
        context.insert(Memory(id: "m-own", text: "SECRET private words", authorAccountID: me, mediaItem: own))
        try context.save()

        try remove()

        let text: String = try onlyFile()
        for words in ["sealed words", "reply to them", "reply to me", "rough note", "chapter line", "photo line", "title", "letter", "spoken words"] {
            XCTAssertTrue(text.contains("Own " + words), "\(words) is missing in:\n\(text)")
        }
        XCTAssertTrue(text.contains("Shared trip"))
        XCTAssertFalse(text.contains("SECRET"), text)
        XCTAssertEqual(text.components(separatedBy: "Own sealed").count, 2, "a note already in the memory is not repeated")
        XCTAssertEqual(try photoIDs(), ["p-own"])
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<Memory>()).map(\.id), ["m-own"])
    }

    /// The photo, or the chapter, left before the share ended: its words are in
    /// the library and on no page. They go into the file and stay where they are.
    func testWordsWhosePhotoLeftEarlierAreInTheFileAndStay() throws {
        let context: ModelContext = container.mainContext
        let own = MediaItem(id: "p-own", captureDate: t0, width: 1, height: 1, source: .file)
        own.ownerAccountID = me
        let byHand = UserGroup(id: "g-own", name: "Chapter by hand", kind: .chapter)
        let rows: [any PersistentModel] = [
            own, byHand,
            Memory(id: "m-gone", text: "Own early words", authorAccountID: me, createdAt: t0, mediaID: "p-gone"),
            Comment(id: "c-gone", memoryID: "m-gone", text: "Own early reply", authorAccountID: me),
            Comment(id: "c-theirs", memoryID: "m-theirs-gone", text: "Own reply to what left", authorAccountID: me),
            Comment(id: "c-other", memoryID: "m-gone", text: "SECRET reply", authorAccountID: partner),
            PhotoNote(id: "n-gone", mediaID: "p-gone-2", authorAccountID: me, text: "Own early note", status: .waiting),
            PhotoNote(id: "n-deleted", mediaID: "p-gone-3", authorAccountID: me, text: "SECRET words deleted by hand", status: .done),
            CollectionMemory(id: "cm-gone", scope: .trip, scopeKey: "t-gone", text: "Own early chapter line", authorAccountID: me),
            VoiceMemory(id: "v-gone", mediaID: "p-gone", authorAccountID: me, durationSeconds: 1, byteCount: 1, audioSHA256: "x", transcript: "Own early spoken words"),
            // All of this is still on a page.
            Memory(id: "m-own", text: "SECRET seen words", authorAccountID: me, mediaItem: own),
            Comment(id: "c-own", memoryID: "m-own", text: "SECRET seen reply", authorAccountID: me),
            PhotoNote(id: "n-own", mediaID: "p-own", authorAccountID: me, text: "SECRET seen note", status: .waiting),
            CollectionMemory(id: "cm-own", scope: .trip, scopeKey: "g-own", text: "SECRET seen line", authorAccountID: me),
            CollectionMemory(id: "cm-draft", scope: .photo, scopeKey: CrossDeviceSyncKeys.recentDraftPrefix + "cloud-1", text: "SECRET draft", authorAccountID: me)
        ]
        rows.forEach { context.insert($0) }
        try context.save()

        try remove()

        let text: String = try onlyFile()
        for words in ["early words", "early reply", "reply to what left", "early note", "early chapter line", "early spoken words"] {
            XCTAssertEqual(text.components(separatedBy: "Own " + words).count, 2, "\(words) is not there once in:\n\(text)")
        }
        XCTAssertFalse(text.contains("SECRET"), text)
        let after = ModelContext(container)
        XCTAssertEqual(Set(try after.fetch(FetchDescriptor<Memory>()).map(\.id)), ["m-gone", "m-own"])
        XCTAssertEqual(Set(try after.fetch(FetchDescriptor<Comment>()).map(\.id)), ["c-gone", "c-theirs", "c-own", "c-other"])
        XCTAssertEqual(try after.fetchCount(FetchDescriptor<PhotoNote>()), 3)
        XCTAssertEqual(try after.fetchCount(FetchDescriptor<CollectionMemory>()), 3)
        XCTAssertEqual(try after.fetchCount(FetchDescriptor<VoiceMemory>()), 1)
    }

    func testWithoutTheFileNothingGoes() throws {
        try addReceivedPhoto(words: "Must survive")
        // A file where the folder should be: it can't be made, as with no permission.
        try Data().write(to: kept)

        XCTAssertThrowsError(try remove())

        XCTAssertEqual(try photoIDs(), ["p-shared"])
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<Memory>()).map(\.text), ["Must survive"])

        try FileManager.default.removeItem(at: kept)
        try remove()
        XCTAssertTrue(try onlyFile().contains("Must survive"))
        XCTAssertTrue(try photoIDs().isEmpty)
    }

    func testOwnWordsInASmallGroupAreInTheFileBeforeTheGroupGoes() throws {
        let context: ModelContext = container.mainContext
        let draft: Data = try XCTUnwrap(LibraryDecisions.encode("Own half reply"))
        let rows: [any PersistentModel] = [
            DailyCircle(id: "g1", name: "Hiking friends"),
            DailyMoment(id: "d1", circleID: "g1", createdAt: t0, remarkText: "Own post"),
            DailyMoment(id: "d2", circleID: "g1", authorAccountID: partner, createdAt: t0, remarkText: "SECRET post"),
            DailyMoment(id: "d3", circleID: "g2", createdAt: t0, remarkText: "SECRET other group"),
            DailyReply(id: "r1", dailyMomentID: "d2", text: "Own reply", createdAt: t0),
            DailyReply(id: "r2", dailyMomentID: "d1", authorAccountID: partner, text: "SECRET reply", createdAt: t0),
            LocalDecision(key: DailyReplyDraftKeeper.key(momentID: "d2"), value: draft)
        ]
        rows.forEach { context.insert($0) }
        try context.save()

        // Without the file nothing goes.
        try Data().write(to: kept)
        XCTAssertThrowsError(try CircleSharingManager.purgeLocalCircleData(circleID: "g1", in: container, previews: nil, keptWordsFolder: kept))
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<DailyMoment>()), 3)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<DailyCircle>()), 1)
        try FileManager.default.removeItem(at: kept)

        for left in [2, 0] {
            XCTAssertEqual(try CircleSharingManager.purgeLocalCircleData(circleID: "g1", in: container, previews: nil, keptWordsFolder: kept), left)
        }
        let text: String = try onlyFile()
        for words in ["Hiking friends", "Own post", "Own reply", "Own half reply"] {
            XCTAssertTrue(text.contains(words), "\(words) is missing in:\n\(text)")
        }
        XCTAssertFalse(text.contains("SECRET"), text)
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<DailyMoment>()).map(\.id), ["d3"])
    }

    /// "Just us" after leaving: the other person's posts go with what hangs on
    /// them, one's own stay. Nothing goes before one's own words are in the file.
    func testTheOthersDailyGoesAndOnesOwnStays() throws {
        try addDaily()
        let previews = SharedPreviewFiles(folder: folder.appending(path: "previews", directoryHint: .isDirectory))
        for id in ["d-me", "d-partner", "d-group"] {
            _ = try previews.write(Data([1, 2, 3]), mediaID: SharedPreview.dailyMomentPreviewKey(momentID: id))
        }
        func pictures() -> [String] {
            ["d-me", "d-partner", "d-group"].filter {
                FileManager.default.fileExists(atPath: previews.url(mediaID: SharedPreview.dailyMomentPreviewKey(momentID: $0)).path)
            }
        }
        func leave() throws {
            try SharingController.removeReceivedRecords(
                in: container, dailyOf: [SharingController.accountMark(of: partner)], previews: previews,
                voiceAudioRoot: nil, removeThumbnails: false, keptWordsFolder: kept
            )
        }
        try Data().write(to: kept)
        XCTAssertThrowsError(try leave())
        XCTAssertEqual(try ids(DailyMoment.self, \.id), ["d-blank", "d-group", "d-me", "d-partner"])
        XCTAssertEqual(pictures(), ["d-me", "d-partner", "d-group"])
        try FileManager.default.removeItem(at: kept)

        try leave()

        let text: String = try onlyFile()
        for words in ["Own reply to them", "Own half reply"] { XCTAssertTrue(text.contains(words), "\(words) is missing in:\n\(text)") }
        XCTAssertFalse(text.contains("SECRET"), text)
        XCTAssertEqual(try ids(DailyMoment.self, \.id), ["d-blank", "d-group", "d-me"])
        XCTAssertEqual(try ids(DailyReply.self, \.id), ["r-group", "r-me"])
        XCTAssertEqual(try ids(DailyReaction.self, \.dailyMomentID), ["d-group", "d-me"])
        XCTAssertEqual(pictures(), ["d-me", "d-group"])
        XCTAssertNil(try ModelContext(container).fetch(FetchDescriptor<DailyReply>()).first { $0.id == "r-me" }?.parentReplyID)
    }

    /// A share left before the app did this: who it was is written down first,
    /// then the posts go. Who shared their own library keeps them.
    func testTheDailyLeftBehindGoesOnceItIsKnownWhoseItWas() async throws {
        for (name, traces) in [("guest", [SyncStateStore.Role.participant]), ("owner", [.owner, .participant]), ("neither", [])] {
            container = try MomentsPersistence.makeContainer(inMemory: true)
            try addDaily()
            let (controller, store, newFiles) = try sharingOver(name, traces: traces)
            try await controller.testDiscoverRole(accountID: "me-account", store: store)
            let isGuest: Bool = name == "guest"
            XCTAssertEqual(try ids(DailyMoment.self, \.id), isGuest ? ["d-blank", "d-group", "d-me"] : ["d-blank", "d-group", "d-me", "d-partner"], name)
            XCTAssertEqual(try newFiles().count, isGuest ? 1 : 0, name)
            XCTAssertEqual(store.loadShareHosts(), isGuest ? [SharingController.accountMark(of: partner)] : [], name)
            guard isGuest else { continue }
            XCTAssertTrue(ShareHistory(store.loadShareHistory() ?? []).hasEnded(ShareHistory.unknownPartner), "somebody was in a share")

            // A backup brings them back.
            let again = DailyMoment(id: "d-again", circleID: SyncModelCoding.coupleCircleID, authorAccountID: partner, createdAt: t0, remarkText: "SECRET")
            container.mainContext.insert(again)
            try container.mainContext.save()
            try FileManager.default.removeItem(at: SyncStateStore.engineFolder(accountFolder: store.folder, role: .participant))
            try await controller.testDiscoverRole(accountID: "me-account", store: store)
            XCTAssertEqual(try ids(DailyMoment.self, \.id), ["d-blank", "d-group", "d-me"])
        }
    }

    /// The settings were lost, but this device never let go of the share, or
    /// iCloud lists its zone without the share: nobody knows that it is over.
    func testALateAnswerFromICloudTakesNothingAway() async throws {
        for case let (name, hasState, isListed) in [("state", true, false), ("listed", false, true)] {
            container = try MomentsPersistence.makeContainer(inMemory: true)
            try addDaily()
            let (controller, store, _) = try sharingOver(name, traces: [.participant])
            if hasState {
                let state = try SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: store.folder, role: .participant))
                state.setBase(SyncRecord(type: .dailyMoment, id: "d-partner", fields: [:]), recordName: "d-partner", systemFields: nil)
                try state.flushBases()
            }
            if isListed {
                controller.testRoleDiscoverySnapshot = { (account: String) in
                    ShareRoleDiscovery.Snapshot(currentAccountID: account, sharedZones: [
                        .init(zoneName: SharingController.zoneName, ownerName: "_partner", hasShare: false)
                    ])
                }
            }
            try await controller.testDiscoverRole(accountID: "me-account", store: store)
            XCTAssertTrue(try ids(DailyMoment.self, \.id).contains("d-partner"), name)
        }
    }

    /// The person's other device heard of the end first and has joined the same
    /// person again: what is known about that stays as it is.
    func testAShareJoinedAgainElsewhereIsNotTakenForAnUnknownOne() async throws {
        try addDaily()
        let host: String = SharingController.accountMark(of: partner)
        let first = ShareHistory.Entry(.start, partner: host, at: t0)
        let marks: Set<ShareHistory.Entry> = [
            first, .init(.end, partner: host, at: t0.addingTimeInterval(60)), .init(.start, partner: host, at: t0.addingTimeInterval(120))
        ]
        _ = try ShareHistoryMarks.add(marks, to: container)
        let place: URL = WordsKeptOnLeaving.folder(for: container)
        let before: Set<URL> = Set(try files(in: place))
        defer { (try? files(in: place))?.filter { !before.contains($0) }.forEach { try? FileManager.default.removeItem(at: $0) } }
        let (controller, store) = try partnerController()
        try store.saveShareHistory([first])
        controller.testLoadShareHistory()
        controller.testOnRebuildEngines = { _ in }

        await controller.shareEnded()

        XCTAssertFalse(try ids(DailyMoment.self, \.id).contains("d-partner"))
        let all: Set<ShareHistory.Entry> = try ShareHistoryMarks.entries(in: ModelContext(container)).union(store.loadShareHistory() ?? [])
        XCTAssertEqual(Set(all.map(\.partner)), [host])
    }

    /// The partner of an own share that ended, then a guest in somebody
    /// else's: only the host's posts go when that ends.
    func testAnEarlierPartnersPostsStayWhenAnotherShareEnds() async throws {
        try addDaily()
        container.mainContext.insert(DailyMoment(
            id: "d-earlier", circleID: SyncModelCoding.coupleCircleID, authorAccountID: "_earlier", createdAt: t0, remarkText: "SECRET earlier"
        ))
        try container.mainContext.save()
        let place: URL = WordsKeptOnLeaving.folder(for: container)
        let before: Set<URL> = Set(try files(in: place))
        defer { (try? files(in: place))?.filter { !before.contains($0) }.forEach { try? FileManager.default.removeItem(at: $0) } }
        let (controller, store) = try partnerController()
        try store.saveShareHistory([
            .init(.start, partner: SharingController.accountMark(of: "_earlier"), at: t0),
            .init(.end, partner: SharingController.accountMark(of: "_earlier"), at: t0.addingTimeInterval(60))
        ])
        _ = try SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: store.folder, role: .owner))
        controller.testOnRebuildEngines = { _ in }

        await controller.shareEnded()

        XCTAssertEqual(try ids(DailyMoment.self, \.id), ["d-blank", "d-earlier", "d-group", "d-me"])
        XCTAssertEqual(store.loadShareHosts(), [SharingController.accountMark(of: partner)])
        XCTAssertTrue(ShareHistory(store.loadShareHistory() ?? []).hasEnded(SharingController.accountMark(of: partner)))
    }

    func testEndingTwiceAndJoiningAgainNeverTouchTheFirstFile() throws {
        try addReceivedPhoto(words: "First words")
        try remove()
        try remove()
        let first: String = try onlyFile()

        // The same photo is back after joining again: no old words with it.
        let again: MediaItem = try addReceivedPhoto()
        XCTAssertTrue(try ModelContext(container).fetch(FetchDescriptor<Memory>()).isEmpty)
        container.mainContext.insert(Memory(id: "m-new", text: "Newer words", authorAccountID: me, mediaItem: again))
        try container.mainContext.save()
        try remove()

        let texts: [String] = try files().map { try String(contentsOf: $0, encoding: .utf8) }
        XCTAssertEqual(texts.count, 2)
        XCTAssertTrue(texts.contains(first))
        XCTAssertEqual(texts.filter { $0.contains("Newer words") && !$0.contains("First words") }.count, 1)
    }

    func testAShareThatEndsTakesTheLastEditsAndNotWhatWasDeleted() async throws {
        let photo: MediaItem = try addReceivedPhoto(words: "Before the edit")
        let deleted = Memory(id: "m-deleted", text: "Deleted words", authorAccountID: me, mediaItem: photo)
        container.mainContext.insert(deleted)
        // A second photo whose only memory was deleted; the AI's note stays behind.
        let other = MediaItem(id: "p-other", captureDate: t0, width: 1, height: 1, source: .file)
        other.sourceRaw = SyncModelCoding.sharedSourceRaw
        other.ownerAccountID = partner
        container.mainContext.insert(other)
        container.mainContext.insert(PhotoNote(id: "n-old", mediaID: "p-other", authorAccountID: me, text: "Deleted words too", status: .done))
        container.mainContext.insert(PhotoNote(id: "n-new", mediaID: "p-other", authorAccountID: me, text: "Not organized yet", status: .waiting))
        try container.mainContext.save()
        // Not saved yet when the end arrives.
        try XCTUnwrap(photo.memories.first { $0.id == "m-1" }).text = "After the edit"
        container.mainContext.delete(deleted)

        let place: URL = WordsKeptOnLeaving.folder(for: container)
        let before: Set<URL> = Set(try files(in: place))
        let (controller, _) = try partnerController()
        await controller.shareEnded()

        let new: [URL] = try files(in: place).filter { !before.contains($0) }
        defer { new.forEach { try? FileManager.default.removeItem(at: $0) } }
        XCTAssertEqual(new.count, 1)
        let text: String = try String(contentsOf: XCTUnwrap(new.first), encoding: .utf8)
        XCTAssertTrue(text.contains("After the edit") && text.contains("Not organized yet"))
        XCTAssertFalse(text.contains("Before the edit") || text.contains("Deleted words"), text)
        XCTAssertTrue(try photoIDs().isEmpty)
        XCTAssertNil(controller.testSettingsSnapshot.receivedStays)
    }

    func testWhatCouldNotGoIsTriedAgainBeforeSharingAnew() async throws {
        try addReceivedPhoto()
        let (controller, store) = try partnerController()
        controller.testRemoveReceivedOverride = { throw CocoaError(.fileWriteOutOfSpace) }
        var asked = 0
        controller.testRoleDiscoverySnapshot = { _ in
            asked += 1
            throw CocoaError(.featureUnsupported)
        }
        await controller.shareEnded()
        XCTAssertEqual(store.loadSettings().receivedStays, true)
        XCTAssertNil(store.loadSettings().role)

        // Heard twice, and a new share: neither forgets it.
        await controller.shareEnded()
        XCTAssertEqual(store.loadSettings().receivedStays, true)
        // No syncing either: the other's chapters would enter the own zone.
        var engineStarts = 0
        controller.testOnRebuildEngines = { _ in engineStarts += 1 }
        try await controller.testDiscoverRole(accountID: "me-account", store: store)
        XCTAssertEqual(controller.phase, .notShared)
        XCTAssertFalse(controller.scheduleSync())
        do {
            try await controller.testDiscoverRole(accountID: "me-account", store: store, rebuildWhenNone: false)
            XCTFail("a share must not be taken up while the old photos are here")
        } catch { XCTAssertEqual((error as? CocoaError)?.code, .fileWriteOutOfSpace) }
        XCTAssertEqual(asked, 0)
        XCTAssertEqual(engineStarts, 0)
        XCTAssertEqual(try photoIDs(), ["p-shared"])

        #if os(iOS)
        await controller.appBecameActive()
        XCTAssertEqual(try photoIDs(), ["p-shared"])
        controller.testRemoveReceivedOverride = nil
        await controller.appBecameActive()
        XCTAssertTrue(try photoIDs().isEmpty, "coming back to the app tries again")
        #endif
        controller.testRemoveReceivedOverride = nil
        try? await controller.testDiscoverRole(accountID: "me-account", store: store, rebuildWhenNone: false)
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(engineStarts, 1, "syncing goes on once they are gone")
        XCTAssertTrue(try photoIDs().isEmpty)
        XCTAssertNil(store.loadSettings().receivedStays)
    }

    func testJoiningAnewWaitsWhileTheOldPhotosCannotGo() async throws {
        try addReceivedPhoto()
        let (controller, store) = try partnerController()
        controller.testRemoveReceivedOverride = { throw CocoaError(.fileWriteOutOfSpace) }
        do {
            try await controller.resetStaleParticipantStateIfNeeded(store: store, newZoneOwnerName: "someone-new", newSharingSince: t0)
            XCTFail("the old photos must not mix with a new share")
        } catch { XCTAssertEqual((error as? CocoaError)?.code, .fileWriteOutOfSpace) }
        XCTAssertEqual(store.loadSettings().receivedStays, true)
        XCTAssertEqual(controller.phase, .notShared)
    }

    func testTheFileLiesWhereTheDialogSays() throws {
        let library = try MomentsPersistence.makeContainer(url: folder.appending(path: "Library/Moments.store"))
        let place: String = WordsKeptOnLeaving.folder(for: library).standardizedFileURL.path(percentEncoded: false)
        #if os(iOS)
        XCTAssertEqual(place, URL.documentsDirectory.standardizedFileURL.path(percentEncoded: false))
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "UIFileSharingEnabled") as? Bool, true)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "LSSupportsOpeningDocumentsInPlace") as? Bool, true)
        // The library itself is never in the folder that Files shows.
        let store: String = MomentsPersistence.defaultStoreFolder().path(percentEncoded: false)
        XCTAssertFalse(store.hasPrefix(place), store)
        #else
        XCTAssertTrue(place.hasSuffix("/Library/Backups/"), place)
        #endif
    }

    // MARK: Helpers

    @discardableResult
    private func addReceivedPhoto(words: String? = nil) throws -> MediaItem {
        let context: ModelContext = container.mainContext
        let trip = Trip(id: "t-shared", name: "Shared trip", startDate: t0, endDate: t0)
        let photo = MediaItem(id: "p-shared", captureDate: t0, width: 1, height: 1, source: .file, tripID: trip.id, trip: trip, localDayKey: "2026-01-01")
        photo.sourceRaw = SyncModelCoding.sharedSourceRaw
        photo.ownerAccountID = partner
        context.insert(trip)
        context.insert(photo)
        if let words {
            context.insert(Memory(id: "m-1", text: words, authorAccountID: me, createdAt: t0, mediaItem: photo))
        }
        try context.save()
        return photo
    }

    /// An account in no share any more, and what its words' folder got since.
    private func sharingOver(_ name: String, traces: [SyncStateStore.Role]) throws -> (SharingController, SyncStateStore, @MainActor () throws -> [URL]) {
        let store = try SyncStateStore(folder: folder.appending(path: name, directoryHint: .isDirectory))
        for role in traces { _ = try SyncStateStore(folder: SyncStateStore.engineFolder(accountFolder: store.folder, role: role)) }
        try store.saveSettings(.init())
        #if os(iOS)
        let controller = SharingController(phonePushOnly: true)
        #else
        let controller = SharingController()
        #endif
        controller.testConfigureAccountSwitchState(container: container, accountID: "me-account", settingsStore: store)
        controller.testRoleDiscoverySnapshot = { (account: String) in ShareRoleDiscovery.Snapshot(currentAccountID: account) }
        controller.testOnRebuildEngines = { _ in }
        let place: URL = WordsKeptOnLeaving.folder(for: container)
        let before: Set<URL> = Set(try files(in: place))
        addTeardownBlock { @MainActor in
            let now: [URL] = (try? FileManager.default.contentsOfDirectory(at: place, includingPropertiesForKeys: nil)) ?? []
            now.filter { !before.contains($0) }.forEach { try? FileManager.default.removeItem(at: $0) }
        }
        return (controller, store, { [unowned self] in try self.files(in: place).filter { !before.contains($0) } })
    }

    private func addDaily() throws {
        let context: ModelContext = container.mainContext
        let couple: String = SyncModelCoding.coupleCircleID
        let draft: Data = try XCTUnwrap(LibraryDecisions.encode("Own half reply"))
        let rows: [any PersistentModel] = [
            DailyMoment(id: "d-me", circleID: couple, createdAt: t0, remarkText: "SECRET own post that stays"),
            DailyMoment(id: "d-blank", circleID: couple, authorAccountID: "", createdAt: t0, remarkText: "SECRET nobody's post"),
            DailyMoment(id: "d-partner", circleID: couple, authorAccountID: partner, createdAt: t0, remarkText: "SECRET post"),
            DailyMoment(id: "d-group", circleID: "g1", authorAccountID: partner, createdAt: t0, remarkText: "SECRET in a group"),
            DailyReply(id: "r-partner", dailyMomentID: "d-me", authorAccountID: partner, text: "SECRET reply", createdAt: t0),
            DailyReply(id: "r-me", dailyMomentID: "d-me", parentReplyID: "r-partner", text: "SECRET reply that stays", createdAt: t0),
            DailyReply(id: "r-theirs", dailyMomentID: "d-partner", text: "Own reply to them", createdAt: t0),
            DailyReply(id: "r-group", dailyMomentID: "d-group", authorAccountID: partner, text: "SECRET group reply", createdAt: t0),
            DailyReaction(dailyMomentID: "d-me"),
            DailyReaction(dailyMomentID: "d-me", accountID: partner),
            DailyReaction(dailyMomentID: "d-partner"),
            DailyReaction(dailyMomentID: "d-group", accountID: partner),
            LocalDecision(key: DailyReplyDraftKeeper.key(momentID: "d-partner"), value: draft)
        ]
        rows.forEach { context.insert($0) }
        try context.save()
    }

    private func ids<Model: PersistentModel>(_ type: Model.Type, _ id: KeyPath<Model, String>) throws -> [String] {
        try ModelContext(container).fetch(FetchDescriptor<Model>()).map { $0[keyPath: id] }.sorted()
    }

    private func partnerController() throws -> (SharingController, SyncStateStore) {
        let store = try SyncStateStore(folder: folder.appending(path: "Account", directoryHint: .isDirectory))
        let settings = SyncStateStore.Settings(partnerAccountID: partner, role: .participant, zoneOwnerName: partner, sharingSince: t0.addingTimeInterval(-60))
        try store.saveSettings(settings)
        #if os(iOS)
        let controller = SharingController(phonePushOnly: true)
        #else
        let controller = SharingController()
        #endif
        controller.testConfigureLifecycleState(container: container, settingsStore: store, settings: settings, phase: .shared(isOwner: false))
        return (controller, store)
    }

    private func remove() throws {
        try SharingController.removeReceivedRecords(in: container, previews: nil, voiceAudioRoot: nil, removeThumbnails: false, keptWordsFolder: kept)
    }

    private func photoIDs() throws -> [String] {
        try ModelContext(container).fetch(FetchDescriptor<MediaItem>()).map(\.id)
    }

    private func files(in folder: URL? = nil) throws -> [URL] {
        let folder: URL = folder ?? kept
        guard FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    }

    private func onlyFile() throws -> String {
        let all: [URL] = try files()
        XCTAssertEqual(all.count, 1)
        return try String(contentsOf: XCTUnwrap(all.first), encoding: .utf8)
    }
}
