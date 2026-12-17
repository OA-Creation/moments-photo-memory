import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

@MainActor
final class MacMemoryStampsTests: XCTestCase {
    private func makeInMemoryStore() throws -> (container: ModelContainer, context: ModelContext) {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        return (container, container.mainContext)
    }

    func testCoupleRitualsFlagDefaultsOffAndHonorsOverrides() {
        let suiteName = "org.example.MomentsTests.CoupleRitualsFlag.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(CoupleRitualsFlag.defaultEnabled)
        XCTAssertFalse(CoupleRitualsFlag.isEnabled(in: defaults))

        CoupleRitualsFlag.setEnabled(true, in: defaults)
        XCTAssertTrue(CoupleRitualsFlag.isEnabled(in: defaults))

        CoupleRitualsFlag.setEnabled(false, in: defaults)
        XCTAssertFalse(CoupleRitualsFlag.isEnabled(in: defaults))

        CoupleRitualsFlag.setEnabled(nil, in: defaults)
        XCTAssertFalse(CoupleRitualsFlag.isEnabled(in: defaults))
    }

    func testMemoryStampStoreToggleAddSwitchSoftClearAndPreservesPartnerStamp() throws {
        let store = try makeInMemoryStore()
        let context = store.context
        defer { _ = store.container }
        let photo = MediaItem(id: "photo-stamps-1", kind: .photo)
        let partnerMemory = Memory(
            id: "mem-partner-1",
            text: "Synthetic sunset memory.",
            author: .partner,
            authorAccountID: "acct-partner",
            mediaItem: photo
        )
        let partnerStamp = MemoryStamp(
            memoryID: partnerMemory.id,
            accountID: "acct-partner",
            stampKindRaw: MemoryStampKind.hug.rawValue,
            changedAt: Date(timeIntervalSince1970: 1_000)
        )
        context.insert(photo)
        context.insert(partnerMemory)
        context.insert(partnerStamp)
        try context.save()

        // 1. Add my stamp.
        let added = MemoryStampStore.toggleMyStamp(.love, on: partnerMemory.id, in: context, now: Date(timeIntervalSince1970: 1_100))
        XCTAssertEqual(added, .love)
        var rows = try context.fetch(FetchDescriptor<MemoryStamp>())
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(MemoryStampStore.myStamp(in: rows), .love)
        XCTAssertEqual(MemoryStampStore.partnerStamp(in: rows), .hug)

        // 2. Switch to another stamp -> updates same deterministic row in place, partner untouched.
        let switched = MemoryStampStore.toggleMyStamp(.iRememberToo, on: partnerMemory.id, in: context, now: Date(timeIntervalSince1970: 1_200))
        XCTAssertEqual(switched, .iRememberToo)
        rows = try context.fetch(FetchDescriptor<MemoryStamp>())
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(MemoryStampStore.myStamp(in: rows), .iRememberToo)
        XCTAssertEqual(MemoryStampStore.partnerStamp(in: rows), .hug)
        let ownRow = try XCTUnwrap(MemoryStamp.lookup(memoryID: partnerMemory.id, accountID: MomentsAccount.localID, in: context))
        XCTAssertEqual(ownRow.id, MemoryStamp.recordID(memoryID: partnerMemory.id, accountID: MomentsAccount.localID))

        // 3. Tap active stamp again -> soft-clears stampKindRaw to nil (keeps row for sync).
        let cleared = MemoryStampStore.toggleMyStamp(.iRememberToo, on: partnerMemory.id, in: context, now: Date(timeIntervalSince1970: 1_300))
        XCTAssertNil(cleared)
        rows = try context.fetch(FetchDescriptor<MemoryStamp>())
        XCTAssertEqual(rows.count, 2, "Soft-clearing must keep the MemoryStamp row with stampKindRaw == nil")
        XCTAssertNil(MemoryStampStore.myStamp(in: rows))
        XCTAssertEqual(MemoryStampStore.partnerStamp(in: rows), .hug)
        XCTAssertNil(try MemoryStamp.lookup(memoryID: partnerMemory.id, accountID: MomentsAccount.localID, in: context)?.stampKindRaw)

        // Stamps never trigger push notifications.
        XCTAssertFalse(MemoryStampRules.shouldSendPushNotification(policy: MacCoupleRitualPolicy.ritualPolicy))
    }

    func testBlindBoxPolicyMasksDetailAndGridUntilSavedOwnMemoryExists() throws {
        let store = try makeInMemoryStore()
        let context = store.context
        defer { _ = store.container }
        let photo = MediaItem(id: "photo-blindbox-1", kind: .photo)
        let sealedPartner = Memory(
            id: "mem-partner-sealed",
            text: "Secret partner memory text.",
            author: .partner,
            authorAccountID: "acct-partner",
            mediaItem: photo,
            sealedUntilBothWritten: true
        )
        context.insert(photo)
        context.insert(sealedPartner)
        try context.save()

        // Flag OFF -> never masks.
        XCTAssertFalse(MacCoupleRitualPolicy.shouldMaskPartner(sealedPartner, own: nil, surface: .detail, enabled: false))
        XCTAssertFalse(MacCoupleRitualPolicy.shouldMaskPartner(sealedPartner, own: nil, surface: .gridPreview, enabled: false))
        XCTAssertFalse(MacCoupleRitualPolicy.isAnsweringBlindBox(own: nil, others: [sealedPartner], enabled: false))
        XCTAssertFalse(MacCoupleRitualPolicy.showsRevealTogetherToggle(own: nil, others: [], enabled: false))

        // Flag ON, no own memory -> masks BOTH detail and gridPreview!
        XCTAssertTrue(MacCoupleRitualPolicy.shouldMaskPartner(sealedPartner, own: nil, surface: .detail, enabled: true))
        XCTAssertTrue(MacCoupleRitualPolicy.shouldMaskPartner(sealedPartner, own: nil, surface: .gridPreview, enabled: true))
        XCTAssertTrue(MacCoupleRitualPolicy.isAnsweringBlindBox(own: nil, others: [sealedPartner], enabled: true))
        XCTAssertFalse(MacCoupleRitualPolicy.showsOpenedTogetherBadge(own: nil, others: [sealedPartner], enabled: true))
        XCTAssertFalse(MacCoupleRitualPolicy.showsRevealTogetherToggle(own: nil, others: [sealedPartner], enabled: true))

        // Whitespace-only own memory does NOT unseal.
        let blankOwn = Memory(id: "mem-own-blank", text: "   \n ", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: photo)
        XCTAssertTrue(MacCoupleRitualPolicy.shouldMaskPartner(sealedPartner, own: blankOwn, surface: .detail, enabled: true))
        XCTAssertTrue(MacCoupleRitualPolicy.shouldMaskPartner(sealedPartner, own: blankOwn, surface: .gridPreview, enabled: true))

        // Saved non-empty own memory -> immediately unseals BOTH surfaces and shows Opened Together badge!
        let savedOwn = Memory(id: "mem-own-1", text: "My own memory saved.", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: photo)
        context.insert(savedOwn)
        try context.save()

        XCTAssertFalse(MacCoupleRitualPolicy.shouldMaskPartner(sealedPartner, own: savedOwn, surface: .detail, enabled: true))
        XCTAssertFalse(MacCoupleRitualPolicy.shouldMaskPartner(sealedPartner, own: savedOwn, surface: .gridPreview, enabled: true))
        XCTAssertFalse(MacCoupleRitualPolicy.isAnsweringBlindBox(own: savedOwn, others: [sealedPartner], enabled: true))
        XCTAssertTrue(MacCoupleRitualPolicy.showsOpenedTogetherBadge(own: savedOwn, others: [sealedPartner], enabled: true))
    }

    func testCoupleRitualDraftStateCarriesPendingSealAndPersistsOnExistingMemory() throws {
        let store = try makeInMemoryStore()
        let context = store.context
        defer { _ = store.container }
        let draftState = CoupleRitualDraftState()
        let photo = MediaItem(id: "photo-toggle-1", kind: .photo)
        context.insert(photo)
        try context.save()

        // Default OFF.
        XCTAssertFalse(draftState.isSealed(itemID: photo.id, ownMemory: nil))
        XCTAssertTrue(MacCoupleRitualPolicy.showsRevealTogetherToggle(own: nil, others: [], enabled: true))

        // Toggle ON before saving -> pending state carried once via consumePendingSeal.
        draftState.setSealed(true, itemID: photo.id, ownMemory: nil, context: context)
        XCTAssertTrue(draftState.isSealed(itemID: photo.id, ownMemory: nil))
        XCTAssertTrue(draftState.consumePendingSeal(for: photo.id))
        XCTAssertFalse(draftState.consumePendingSeal(for: photo.id))

        // Toggle ON/OFF on an existing own memory persists to SwiftData.
        let own = Memory(id: "mem-own-toggle", text: "Anniversary walk.", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: photo)
        context.insert(own)
        try context.save()

        draftState.setSealed(true, itemID: photo.id, ownMemory: own, context: context)
        XCTAssertEqual(own.sealedUntilBothWritten, true)
        XCTAssertTrue(draftState.isSealed(itemID: photo.id, ownMemory: own))

        draftState.setSealed(false, itemID: photo.id, ownMemory: own, context: context)
        XCTAssertNil(own.sealedUntilBothWritten)
        XCTAssertFalse(draftState.isSealed(itemID: photo.id, ownMemory: own))
    }

    func testAllFiveStampsAndBlindBoxCopyAreNonEmpty() {
        XCTAssertEqual(MemoryStampRules.availableKinds(policy: MacCoupleRitualPolicy.ritualPolicy).count, 5)
        for kind in MemoryStampKind.allCases {
            XCTAssertFalse(MacCoupleRitualPolicy.stampLabel(kind).isEmpty)
        }
        XCTAssertFalse(MacCoupleRitualPolicy.blindBoxMaskText(for: .blindBoxWaitingForViewer).isEmpty)
    }
}
