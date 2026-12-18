import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

/// Falsifiable unit tests for CA3 (iPhone five memory stamps, "Reveal together"
/// opt-in toggle on new own memories when sharing, and frosted blind-box mask).
/// Strictly in-memory SwiftData / pure value snapshots — zero real app data.
@MainActor
final class PhoneMemoryStampsTests: XCTestCase {
    private var activeContainers: [ModelContainer] = []

    override func tearDown() async throws {
        activeContainers.removeAll()
    }

    private func makeInMemoryStore() throws -> (ModelContainer, ModelContext, LibraryStore) {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        activeContainers.append(container)
        let context = container.mainContext
        let store = LibraryStore()
        store.start(context: context)
        return (container, context, store)
    }

    func testStampAddSwitchSoftClearPreservesPartnerAndQueuesSync() throws {
        let (_, context, store) = try makeInMemoryStore()
        let now = Date(timeIntervalSince1970: 1_763_112_000)
        let photo = MediaItem(id: "stamps-photo-1", captureDate: now, kind: .photo)
        let partnerMemory = Memory(
            id: "stamps-mem-partner",
            text: "Synthetic sunset tea on the hill.",
            author: .partner,
            authorAccountID: "acct-partner",
            createdAt: now,
            updatedAt: now,
            mediaItem: photo
        )
        let ownMemory = Memory(
            id: "stamps-mem-own",
            text: "Synthetic street lamps coming on.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: now.addingTimeInterval(60),
            updatedAt: now.addingTimeInterval(60),
            mediaItem: photo
        )
        let partnerExistingStamp = MemoryStamp(
            memoryID: partnerMemory.id,
            accountID: "acct-partner",
            stampKindRaw: MemoryStampKind.hug.rawValue,
            changedAt: now.addingTimeInterval(120)
        )
        let partnerStampOnOwn = MemoryStamp(
            memoryID: ownMemory.id,
            accountID: "acct-partner",
            stampKindRaw: MemoryStampKind.love.rawValue,
            changedAt: now.addingTimeInterval(180)
        )
        context.insert(photo)
        context.insert(partnerMemory)
        context.insert(ownMemory)
        context.insert(partnerExistingStamp)
        context.insert(partnerStampOnOwn)
        try context.save()

        var reportedSaves: [Set<SyncRecordKey>] = []
        let actions = PhoneActions(
            store: store,
            context: context,
            notes: PhotoNoteService(makeOrganizers: { [] }),
            onLocalSave: { saved, _ in reportedSaves.append(saved) }
        )

        XCTAssertNil(actions.myStamp(for: partnerMemory.id))
        XCTAssertEqual(actions.partnerStamp(for: partnerMemory.id), .hug)
        XCTAssertEqual(actions.partnerStamp(for: ownMemory.id), .love)

        // 1. Add stamp -> persists deterministic row & queues .memoryStamp sync.
        let added = actions.toggleMyStamp(.love, on: partnerMemory.id, now: now.addingTimeInterval(240))
        XCTAssertEqual(added, .love)
        XCTAssertEqual(actions.myStamp(for: partnerMemory.id), .love)
        XCTAssertEqual(actions.partnerStamp(for: partnerMemory.id), .hug)
        let expectedID = MemoryStamp.recordID(memoryID: partnerMemory.id, accountID: MomentsAccount.localID)
        XCTAssertEqual(reportedSaves.last, [SyncRecordKey(.memoryStamp, expectedID)])

        // 2. Switch stamp -> updates same row in place, partner stamp untouched.
        let switched = actions.toggleMyStamp(.iRememberToo, on: partnerMemory.id, now: now.addingTimeInterval(300))
        XCTAssertEqual(switched, .iRememberToo)
        XCTAssertEqual(actions.myStamp(for: partnerMemory.id), .iRememberToo)
        XCTAssertEqual(actions.partnerStamp(for: partnerMemory.id), .hug)
        let rowsAfterSwitch = try context.fetch(FetchDescriptor<MemoryStamp>())
        XCTAssertEqual(rowsAfterSwitch.count, 3)

        // 3. Repeat tap active stamp -> soft-clears stampKindRaw = nil (keeps row for sync).
        let cleared = actions.toggleMyStamp(.iRememberToo, on: partnerMemory.id, now: now.addingTimeInterval(360))
        XCTAssertNil(cleared)
        XCTAssertNil(actions.myStamp(for: partnerMemory.id))
        XCTAssertEqual(actions.partnerStamp(for: partnerMemory.id), .hug)
        let ownRow = try XCTUnwrap(MemoryStamp.lookup(memoryID: partnerMemory.id, accountID: MomentsAccount.localID, in: context))
        XCTAssertNil(ownRow.stampKindRaw)
        XCTAssertEqual(reportedSaves.count, 3)

        // Stamps never send push notifications.
        XCTAssertFalse(MemoryStampRules.shouldSendPushNotification(policy: PhoneCoupleRitualPolicy.ritualPolicy))
    }

    func testRevealTogetherToggleOnlyExistsForNewOwnMemoryWhenPartnerSharing() throws {
        // Pure policy matrix:
        XCTAssertFalse(PhoneCoupleRitualPolicy.showsRevealTogetherToggle(
            isWritingOwnMemory: true, hasExistingOwnMemory: false, hasPartnerMemory: false, isPartnerSharing: true, enabled: false
        ), "Flag OFF must hide toggle")
        XCTAssertFalse(PhoneCoupleRitualPolicy.showsRevealTogetherToggle(
            isWritingOwnMemory: false, hasExistingOwnMemory: false, hasPartnerMemory: false, isPartnerSharing: true, enabled: true
        ), "Partner memory must never show toggle")
        XCTAssertFalse(PhoneCoupleRitualPolicy.showsRevealTogetherToggle(
            isWritingOwnMemory: true, hasExistingOwnMemory: true, hasPartnerMemory: false, isPartnerSharing: true, enabled: true
        ), "Existing own memory must never show toggle")
        XCTAssertFalse(PhoneCoupleRitualPolicy.showsRevealTogetherToggle(
            isWritingOwnMemory: true, hasExistingOwnMemory: false, hasPartnerMemory: true, isPartnerSharing: true, enabled: true
        ), "Photo where partner already wrote must not show toggle")
        XCTAssertFalse(PhoneCoupleRitualPolicy.showsRevealTogetherToggle(
            isWritingOwnMemory: true, hasExistingOwnMemory: false, hasPartnerMemory: false, isPartnerSharing: false, enabled: true
        ), "Solo / not sharing must not show toggle")
        XCTAssertTrue(PhoneCoupleRitualPolicy.showsRevealTogetherToggle(
            isWritingOwnMemory: true, hasExistingOwnMemory: false, hasPartnerMemory: false, isPartnerSharing: true, enabled: true
        ), "Brand-new own memory with partner sharing and flag ON must show toggle")

        // Sharing scope checks:
        XCTAssertFalse(PhoneCoupleRitualPolicy.isPartnerSharingPhoto(sharing: .none, photoTripID: "trip-1", sharedChapterIDs: nil))
        XCTAssertFalse(PhoneCoupleRitualPolicy.isPartnerSharingPhoto(sharing: .joining, photoTripID: "trip-1", sharedChapterIDs: nil))
        XCTAssertTrue(PhoneCoupleRitualPolicy.isPartnerSharingPhoto(sharing: .joined, photoTripID: "trip-1", sharedChapterIDs: nil))
        XCTAssertTrue(PhoneCoupleRitualPolicy.isPartnerSharingPhoto(sharing: .joined, photoTripID: "trip-1", sharedChapterIDs: ["trip-1"]))
        XCTAssertFalse(PhoneCoupleRitualPolicy.isPartnerSharingPhoto(sharing: .joined, photoTripID: "trip-personal", sharedChapterIDs: ["trip-1"]))

        // End-to-end PhoneActions new-memory pending seal & persistence:
        let (_, context, store) = try makeInMemoryStore()
        let now = Date(timeIntervalSince1970: 1_763_200_000)
        let unwrittenPhoto = MediaItem(id: "toggle-photo-new", captureDate: now, kind: .photo, tripID: "trip-shared")
        let existingPhoto = MediaItem(id: "toggle-photo-existing", captureDate: now, kind: .photo, tripID: "trip-shared")
        let existingOwn = Memory(
            id: "toggle-mem-existing",
            text: "Already written yesterday.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: now,
            updatedAt: now,
            mediaItem: existingPhoto
        )
        context.insert(unwrittenPhoto)
        context.insert(existingPhoto)
        context.insert(existingOwn)
        try context.save()

        let actions = PhoneActions(store: store, context: context, notes: PhotoNoteService(makeOrganizers: { [] }))
        let newSnapshot = TimelineItemSnapshot(item: unwrittenPhoto)
        let existingSnapshot = TimelineItemSnapshot(item: existingPhoto)

        let stateNewShared = PhoneWritingRitualState.resolve(
            photo: newSnapshot, writingTargetID: unwrittenPhoto.id, actions: actions,
            sharing: .joined, sharedChapterIDs: ["trip-shared"], enabled: true
        )
        XCTAssertTrue(stateNewShared.showsRevealTogetherToggle)

        let stateNewUnshared = PhoneWritingRitualState.resolve(
            photo: newSnapshot, writingTargetID: unwrittenPhoto.id, actions: actions,
            sharing: .joined, sharedChapterIDs: ["other-trip"], enabled: true
        )
        XCTAssertFalse(stateNewUnshared.showsRevealTogetherToggle)

        let stateExistingOwn = PhoneWritingRitualState.resolve(
            photo: existingSnapshot, writingTargetID: existingPhoto.id, actions: actions,
            sharing: .joined, sharedChapterIDs: ["trip-shared"], enabled: true
        )
        XCTAssertFalse(stateExistingOwn.showsRevealTogetherToggle)

        // Default OFF, toggle ON before writing -> persists sealedUntilBothWritten = true on commit.
        XCTAssertFalse(actions.isOwnMemorySealed(for: unwrittenPhoto.id))
        actions.beginWriting(for: unwrittenPhoto.id)
        actions.setOwnMemorySealed(true, for: unwrittenPhoto.id)
        XCTAssertTrue(actions.isOwnMemorySealed(for: unwrittenPhoto.id))
        actions.updateDraft("Sealed anniversary note.", for: unwrittenPhoto.id)
        XCTAssertTrue(actions.isNewMemorySitting(for: unwrittenPhoto.id))
        XCTAssertTrue(actions.finishWriting(for: unwrittenPhoto.id, ritualsEnabled: true))
        XCTAssertEqual(unwrittenPhoto.ownMemory?.sealedUntilBothWritten, true)
        XCTAssertTrue(actions.isOwnMemorySealed(for: unwrittenPhoto.id))
        XCTAssertFalse(actions.isNewMemorySitting(for: unwrittenPhoto.id))
        let afterCommitSnapshot = TimelineItemSnapshot(item: unwrittenPhoto)
        XCTAssertTrue(PhoneCoupleRitualPolicy.isWaitingForPartner(for: afterCommitSnapshot, ownMemoryIsSealed: true, enabled: true))

        // Cancelling an untouched sitting clears any pending seal so next open defaults OFF.
        let untouchedPhoto = MediaItem(id: "toggle-photo-cancel", captureDate: now, kind: .photo, tripID: "trip-shared")
        context.insert(untouchedPhoto)
        try context.save()
        actions.beginWriting(for: untouchedPhoto.id)
        actions.setOwnMemorySealed(true, for: untouchedPhoto.id)
        XCTAssertTrue(actions.isOwnMemorySealed(for: untouchedPhoto.id))
        XCTAssertTrue(actions.leaveWriting(for: untouchedPhoto.id))
        XCTAssertFalse(actions.isOwnMemorySealed(for: untouchedPhoto.id))
    }

    func testBlindBoxMaskDecisionsDeferAutosaveAndOwnMemoryNeverMasked() throws {
        let (_, context, store) = try makeInMemoryStore()
        let now = Date(timeIntervalSince1970: 1_763_300_000)
        let photo = MediaItem(id: "bb-photo-1", captureDate: now, kind: .photo, tripID: "trip-shared")
        let partnerSealed = Memory(
            id: "bb-mem-partner",
            text: "Secret twilight proposal memory.",
            author: .partner,
            authorAccountID: "acct-partner",
            createdAt: now,
            updatedAt: now,
            mediaItem: photo,
            sealedUntilBothWritten: true
        )
        context.insert(photo)
        context.insert(partnerSealed)
        try context.save()

        let actions = PhoneActions(
            store: store,
            context: context,
            notes: PhotoNoteService(makeOrganizers: { [] }),
            autosaveDelay: .milliseconds(50)
        )
        let snapshot = TimelineItemSnapshot(item: photo)

        // Flag OFF -> never answering blind box, never masked, never shows opened badge.
        XCTAssertEqual(
            PhoneWritingRitualState.resolve(
                photo: snapshot, writingTargetID: photo.id, actions: actions,
                sharing: .joined, sharedChapterIDs: nil, enabled: false
            ),
            .disabled
        )
        XCTAssertFalse(ChapterReadMemoryDisplay.resolve(snapshot.memories[0], on: snapshot, ritualsEnabled: false).isMasked)

        // Flag ON -> masked on both Writing (.detail) and ChapterRead (.chapterRead).
        let maskedState = PhoneWritingRitualState.resolve(
            photo: snapshot, writingTargetID: photo.id, actions: actions,
            sharing: .joined, sharedChapterIDs: nil, enabled: true
        )
        XCTAssertTrue(maskedState.isAnsweringBlindBox)
        XCTAssertFalse(maskedState.showsRevealTogetherToggle)
        XCTAssertFalse(maskedState.showsOpenedTogether)
        XCTAssertTrue(ChapterReadMemoryDisplay.resolve(snapshot.memories[0], on: snapshot, ritualsEnabled: true).isMasked)

        // Typing with deferAutosave: true never saves mid-typing or unseals!
        actions.beginWriting(for: photo.id)
        actions.updateDraft("Still typing my answer...", for: photo.id, deferAutosave: true)
        XCTAssertNil(actions.savedOwnMemoryText(for: photo.id))
        XCTAssertTrue(PhoneCoupleRitualPolicy.isAnsweringBlindBox(for: snapshot, savedOwnMemoryText: actions.savedOwnMemoryText(for: photo.id), enabled: true))

        // Committing own memory immediately unseals and enables Opened together badge.
        XCTAssertTrue(actions.finishWriting(for: photo.id, ritualsEnabled: true))
        let savedOwn = actions.savedOwnMemoryText(for: photo.id)
        XCTAssertEqual(savedOwn, "Still typing my answer...")
        XCTAssertFalse(PhoneCoupleRitualPolicy.isAnsweringBlindBox(for: snapshot, savedOwnMemoryText: savedOwn, enabled: true))
        XCTAssertTrue(PhoneCoupleRitualPolicy.showsOpenedTogetherBadge(for: snapshot, savedOwnMemoryText: savedOwn, enabled: true))

        // Own sealed memories are NEVER masked on either surface.
        let ownSealedPhoto = TimelineItemSnapshot(
            id: "own-sealed-only",
            date: now,
            memories: [
                TimelineMemorySnippet(
                    id: "own-sealed-0",
                    text: "My own sealed words.",
                    authorRaw: "me",
                    isOwn: true,
                    memoryID: "mem-own-sealed-only",
                    isSealedUntilBothWritten: true
                ),
            ]
        )
        XCTAssertFalse(ownSealedPhoto.isMasked(ownSealedPhoto.memories[0], surface: .detail, enabled: true))
        XCTAssertFalse(ChapterReadMemoryDisplay.resolve(ownSealedPhoto.memories[0], on: ownSealedPhoto, ritualsEnabled: true).isMasked)
        XCTAssertTrue(PhoneCoupleRitualPolicy.isWaitingForPartner(for: ownSealedPhoto, enabled: true))
    }

    func testAllFiveStampsHaveLocalizedLabels() {
        let kinds = MemoryStampRules.availableKinds(policy: PhoneCoupleRitualPolicy.ritualPolicy)
        XCTAssertEqual(kinds.count, 5)
        for kind in kinds {
            XCTAssertFalse(PhoneCoupleRitualPolicy.stampLabel(kind).isEmpty)
        }
        XCTAssertFalse(PhoneCoupleRitualPolicy.answerBlindBoxPrompt.isEmpty)
    }
}
