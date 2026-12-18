import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Falsifiable unit tests for CA1c Step 3 (Mac Recent On This Day & Partner Activity
/// blind-box masking). Uses only synthetic data in an in-memory SwiftData store.
@MainActor
final class RecentBlindBoxTests: XCTestCase {
    private let pastDate = Date(timeIntervalSince1970: 1_750_000_000) // 2025-06-15

    func testOnThisDayMemorySummaryMasksSealedPartnerMemoriesOnModelAndReplicaPaths() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let secret = "Sealed anniversary surprise memory"
        let ownText = "My own anniversary note"

        let photo = MediaItem(id: "otd-1", captureDate: pastDate, title: "Coast")
        photo.localDayKey = "2025-06-15"
        context.insert(photo)

        let sealedPartner = Memory(
            id: "otd-mem-sealed",
            text: secret,
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: pastDate,
            mediaItem: photo,
            sealedUntilBothWritten: true
        )
        context.insert(sealedPartner)
        try context.save()

        let records = photo.memories.map(MemoryRecord.init)

        // Flag off: byte-identical to main on both [Memory] and [MemoryRecord].
        XCTAssertEqual(MacRecentSectionBuilder.onThisDayMemorySummary(from: photo.memories, ritualsEnabled: false)?.text, secret)
        XCTAssertEqual(MacRecentSectionBuilder.onThisDayMemorySummary(from: records, ritualsEnabled: false)?.text, secret)

        // Flag on, viewer has not written: masked placeholder on both paths.
        let maskedModel = MacRecentSectionBuilder.onThisDayMemorySummary(from: photo.memories, ritualsEnabled: true)
        let maskedRecord = MacRecentSectionBuilder.onThisDayMemorySummary(from: records, ritualsEnabled: true)
        XCTAssertEqual(maskedModel?.text, BlindBoxVisibility.sealedPartnerPlaceholder)
        XCTAssertEqual(maskedRecord?.text, BlindBoxVisibility.sealedPartnerPlaceholder)
        XCTAssertEqual(maskedModel?.isOwn, false)
        XCTAssertEqual(maskedRecord?.isOwn, false)

        // Whitespace-only own memory must NOT unseal.
        let blankOwn = Memory(
            id: "otd-mem-blank",
            text: "   \n ",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: pastDate.addingTimeInterval(10),
            mediaItem: photo
        )
        context.insert(blankOwn)
        try context.save()
        XCTAssertEqual(
            MacRecentSectionBuilder.onThisDayMemorySummary(from: photo.memories, ritualsEnabled: true)?.text,
            BlindBoxVisibility.sealedPartnerPlaceholder
        )

        // Real saved own memory unseals both paths.
        blankOwn.text = ownText
        try context.save()
        let unlockedRecords = photo.memories.map(MemoryRecord.init)
        let unlockedModel = MacRecentSectionBuilder.onThisDayMemorySummary(from: photo.memories, ritualsEnabled: true)
        let unlockedRecord = MacRecentSectionBuilder.onThisDayMemorySummary(from: unlockedRecords, ritualsEnabled: true)
        XCTAssertNotEqual(unlockedModel?.text, BlindBoxVisibility.sealedPartnerPlaceholder)
        XCTAssertNotEqual(unlockedRecord?.text, BlindBoxVisibility.sealedPartnerPlaceholder)
        XCTAssertTrue([secret, ownText].contains(unlockedModel?.text ?? ""))
        XCTAssertTrue([secret, ownText].contains(unlockedRecord?.text ?? ""))

        withExtendedLifetime(container) {}
    }

    func testBuildFromReplicaMasksSealedPartnerMemoryInOnThisDay() async throws {
        let wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        defer { PhotoReplica.isEnabled = wasReplicaEnabled }

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let secret = "Sealed On This Day replica secret"

        let photo = MediaItem(id: "otd-rep-1", captureDate: pastDate, title: "Lighthouse")
        photo.localDayKey = "2025-06-15"
        context.insert(photo)
        context.insert(Memory(
            id: "otd-rep-mem-sealed",
            text: secret,
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: pastDate,
            mediaItem: photo,
            sealedUntilBothWritten: true
        ))
        try context.save()

        let store = LibraryStore()
        store.start(context: context)
        let deadline = Date().addingTimeInterval(5)
        while !store.photoReplica.isReady, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        let snapshot = try XCTUnwrap(store.photoReplica.photosSnapshot())

        let outputOff = MacRecentSectionBuilder.buildFromReplica(
            regularIDs: store.regularIDs,
            tables: snapshot.tables,
            tripNames: [:],
            dayMemoriesByKey: [:],
            tripMemoriesByID: [:],
            currentYear: 2026,
            month: 6,
            day: 15,
            onThisDayDismissed: false,
            fallbackChapterName: "Chapter",
            ritualsEnabled: false
        )
        XCTAssertEqual(outputOff.onThisDayEntries.first?.snippet, secret)

        let outputOn = MacRecentSectionBuilder.buildFromReplica(
            regularIDs: store.regularIDs,
            tables: snapshot.tables,
            tripNames: [:],
            dayMemoriesByKey: [:],
            tripMemoriesByID: [:],
            currentYear: 2026,
            month: 6,
            day: 15,
            onThisDayDismissed: false,
            fallbackChapterName: "Chapter",
            ritualsEnabled: true
        )
        XCTAssertEqual(outputOn.onThisDayEntries.first?.snippet, BlindBoxVisibility.sealedPartnerPlaceholder)
        XCTAssertFalse(outputOn.onThisDayEntries.contains { ($0.snippet ?? "").contains(secret) })

        withExtendedLifetime(container) {}
    }

    func testPartnerActivityFeedMasksSealedPartnerMemoryAndSkipsItsCommentsWhenFlagOn() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let secret = "Sealed partner activity feed secret"
        let secretComment = "Sealed partner reply clue in Recent"
        let openText = "Open partner activity memory"

        let sealedPhoto = MediaItem(id: "act-sealed", captureDate: pastDate, title: "Harbor")
        let openPhoto = MediaItem(id: "act-open", captureDate: pastDate.addingTimeInterval(60), title: "Cafe")
        context.insert(sealedPhoto)
        context.insert(openPhoto)

        let sealedMem = Memory(
            id: "act-m-sealed",
            text: secret,
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: pastDate,
            updatedAt: pastDate.addingTimeInterval(100),
            mediaItem: sealedPhoto,
            sealedUntilBothWritten: true
        )
        let sealedReply = Comment(
            id: "act-c-sealed",
            memoryID: sealedMem.id,
            text: secretComment,
            authorAccountID: "partner-account",
            createdAt: pastDate.addingTimeInterval(110)
        )
        let openMem = Memory(
            id: "act-m-open",
            text: openText,
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: pastDate.addingTimeInterval(60),
            updatedAt: pastDate.addingTimeInterval(120),
            mediaItem: openPhoto,
            sealedUntilBothWritten: false
        )
        context.insert(sealedMem)
        context.insert(sealedReply)
        context.insert(openMem)
        try context.save()

        // Flag off: byte-identical to main.
        let itemsOff = await PartnerActivityFeed.fetchFromStore(
            container: container, readIDs: [], ritualsEnabled: false
        )
        XCTAssertEqual(itemsOff.first(where: { $0.id == "memory:act-m-sealed" })?.text, secret)
        XCTAssertEqual(itemsOff.first(where: { $0.id == "memory:act-m-sealed" })?.isSealedBlindBox, false)
        XCTAssertEqual(itemsOff.first(where: { $0.id == "comment:act-c-sealed" })?.text, secretComment)

        // Flag on: sealed memory shows placeholder + isSealedBlindBox = true; its comment is withheld; open memory visible.
        let itemsOn = await PartnerActivityFeed.fetchFromStore(
            container: container, readIDs: [], ritualsEnabled: true
        )
        let maskedItem = try XCTUnwrap(itemsOn.first(where: { $0.id == "memory:act-m-sealed" }))
        XCTAssertTrue(maskedItem.isSealedBlindBox)
        XCTAssertEqual(maskedItem.text, BlindBoxVisibility.sealedPartnerPlaceholder)
        XCTAssertNil(itemsOn.first(where: { $0.id == "comment:act-c-sealed" }))
        XCTAssertFalse(itemsOn.contains { $0.text.contains(secret) || $0.text.contains(secretComment) })
        XCTAssertEqual(itemsOn.first(where: { $0.id == "memory:act-m-open" })?.text, openText)
        XCTAssertEqual(itemsOn.first(where: { $0.id == "memory:act-m-open" })?.isSealedBlindBox, false)

        // Once viewer saves own memory, both sealed memory and its comment unseal.
        context.insert(Memory(
            id: "act-m-own",
            text: "Viewer wrote their memory",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: pastDate.addingTimeInterval(200),
            updatedAt: pastDate.addingTimeInterval(200),
            mediaItem: sealedPhoto
        ))
        try context.save()

        let unlocked = await PartnerActivityFeed.fetchFromStore(
            container: container, readIDs: [], ritualsEnabled: true
        )
        let unsealedItem = try XCTUnwrap(unlocked.first(where: { $0.id == "memory:act-m-sealed" }))
        XCTAssertFalse(unsealedItem.isSealedBlindBox)
        XCTAssertEqual(unsealedItem.text, secret)
        XCTAssertEqual(unlocked.first(where: { $0.id == "comment:act-c-sealed" })?.text, secretComment)

        withExtendedLifetime(container) {}
    }

    func testPartnerActivityModelMarkReadAndMarkAllReadPreserveIsSealedBlindBox() throws {
        let suiteName = "RecentBlindBoxTests-\(UUID().uuidString)"
        let decisions = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { decisions.removePersistentDomain(forName: suiteName) }

        let sealedOne = PartnerActivityItem(
            id: "memory:sealed-1",
            kind: .memory,
            text: BlindBoxVisibility.sealedPartnerPlaceholder,
            timestamp: pastDate,
            mediaID: "p-1",
            tripID: nil,
            isUnread: true,
            isSealedBlindBox: true
        )
        let sealedTwo = PartnerActivityItem(
            id: "memory:sealed-2",
            kind: .memory,
            text: BlindBoxVisibility.sealedPartnerPlaceholder,
            timestamp: pastDate.addingTimeInterval(60),
            mediaID: "p-2",
            tripID: nil,
            isUnread: true,
            isSealedBlindBox: true
        )
        let openItem = PartnerActivityItem(
            id: "memory:open-1",
            kind: .memory,
            text: "Open partner memory",
            timestamp: pastDate.addingTimeInterval(120),
            mediaID: "p-3",
            tripID: nil,
            isUnread: true,
            isSealedBlindBox: false
        )

        let model = PartnerActivityModel()
        model.items = [sealedOne, sealedTwo, openItem]

        model.markRead(sealedOne.id, decisions: decisions)
        let afterSingle = try XCTUnwrap(model.items.first(where: { $0.id == sealedOne.id }))
        XCTAssertFalse(afterSingle.isUnread)
        XCTAssertTrue(afterSingle.isSealedBlindBox, "markRead must preserve isSealedBlindBox")

        model.markAllRead(decisions: decisions)
        let sealedTwoAfterAll = try XCTUnwrap(model.items.first(where: { $0.id == sealedTwo.id }))
        let sealedOneAfterAll = try XCTUnwrap(model.items.first(where: { $0.id == sealedOne.id }))
        let openAfterAll = try XCTUnwrap(model.items.first(where: { $0.id == openItem.id }))
        XCTAssertFalse(sealedTwoAfterAll.isUnread)
        XCTAssertTrue(sealedTwoAfterAll.isSealedBlindBox, "markAllRead must preserve isSealedBlindBox")
        XCTAssertTrue(sealedOneAfterAll.isSealedBlindBox, "markAllRead must preserve isSealedBlindBox on already-read items")
        XCTAssertFalse(openAfterAll.isSealedBlindBox)
    }
}
