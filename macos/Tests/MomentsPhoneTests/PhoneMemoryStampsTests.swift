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
            sharing: .joined, sharedChapterIDs: ["trip-shared"], isWritingOwnMemory: true, enabled: true
        )
        XCTAssertTrue(stateNewShared.showsRevealTogetherToggle)

        // Review Fix #2: clean reading mode (not typing) must hide the Reveal together toggle.
        let stateNewReading = PhoneWritingRitualState.resolve(
            photo: newSnapshot, writingTargetID: unwrittenPhoto.id, actions: actions,
            sharing: .joined, sharedChapterIDs: ["trip-shared"], isWritingOwnMemory: false, enabled: true
        )
        XCTAssertFalse(stateNewReading.showsRevealTogetherToggle)

        // Review Non-Blocking #4: photoTripID fallback works when photo.tripID is nil.
        let tripLessPhoto = TimelineItemSnapshot(id: "toggle-photo-tripless", date: now, tripID: nil, memories: [])
        let stateTripFallback = PhoneWritingRitualState.resolve(
            photo: tripLessPhoto, writingTargetID: tripLessPhoto.id, actions: actions,
            sharing: .joined, sharedChapterIDs: ["trip-shared"], photoTripID: "trip-shared", isWritingOwnMemory: true, enabled: true
        )
        XCTAssertTrue(stateTripFallback.showsRevealTogetherToggle)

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

        // Review Fix #2: toggling without an active session or clearing a draft back to empty
        // must both clear pendingSealedPhotoIDs so reopening defaults OFF.
        actions.setOwnMemorySealed(true, for: untouchedPhoto.id)
        XCTAssertTrue(actions.isOwnMemorySealed(for: untouchedPhoto.id))
        XCTAssertTrue(actions.leaveWriting(for: untouchedPhoto.id))
        XCTAssertFalse(actions.isOwnMemorySealed(for: untouchedPhoto.id), "leaveWriting without session must clear pending seal")

        actions.beginWriting(for: untouchedPhoto.id)
        actions.setOwnMemorySealed(true, for: untouchedPhoto.id)
        actions.updateDraft("Temporary words", for: untouchedPhoto.id)
        actions.updateDraft("", for: untouchedPhoto.id)
        XCTAssertTrue(actions.leaveWriting(for: untouchedPhoto.id))
        XCTAssertFalse(actions.isOwnMemorySealed(for: untouchedPhoto.id), "Clearing draft back to empty (.unchanged) must clear pending seal")
    }

    func testBlindBoxMaskDecisionsDeferAutosaveAndOwnMemoryNeverMasked() async throws {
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

        // Review Fix #1 & #5: typing with deferAutosave: true must NOT persist after autosaveDelay,
        // nor on saveDraft / flushAllDrafts / commitForBackground (app switcher / phone call / background).
        actions.beginWriting(for: photo.id)
        actions.updateDraft("Still typing my answer...", for: photo.id, deferAutosave: true)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(actions.savedOwnMemoryText(for: photo.id), "Deferred blind-box draft must not autosave past autosaveDelay")
        XCTAssertNil(photo.ownMemory, "Deferred blind-box draft must not insert a SwiftData Memory row on autosave timer")
        XCTAssertTrue(PhoneCoupleRitualPolicy.isAnsweringBlindBox(for: snapshot, savedOwnMemoryText: actions.savedOwnMemoryText(for: photo.id), enabled: true))

        XCTAssertTrue(actions.saveDraft(for: photo.id))
        actions.flushAllDrafts()
        XCTAssertTrue(actions.commitForBackground(for: photo.id))
        XCTAssertNil(actions.savedOwnMemoryText(for: photo.id), "saveDraft/flushAllDrafts/commitForBackground must not persist or unseal an unfinished blind-box answer")
        XCTAssertNil(photo.ownMemory)
        XCTAssertEqual(actions.memoryText(for: photo.id), "Still typing my answer...", "In-memory draft text must remain intact while deferred")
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

    /// Review Fix #3: toggling Reveal together after an intermediate autosave must refresh
    /// WritingSession.baseline so continuing to type and finishing does not fabricate a conflict revision.
    func testSetOwnMemorySealedAfterAutosaveUpdatesBaselineWithoutSpuriousConflictRevision() throws {
        let (_, context, store) = try makeInMemoryStore()
        let now = Date(timeIntervalSince1970: 1_763_350_000)
        let photo = MediaItem(id: "seal-baseline-photo", captureDate: now, kind: .photo, tripID: "trip-shared")
        context.insert(photo)
        try context.save()

        let actions = PhoneActions(store: store, context: context, notes: PhotoNoteService(makeOrganizers: { [] }))
        actions.beginWriting(for: photo.id)
        actions.updateDraft("First line.", for: photo.id)
        XCTAssertTrue(actions.saveDraft(for: photo.id))
        let persistedBeforeSeal = try XCTUnwrap(photo.ownMemory)
        XCTAssertEqual(persistedBeforeSeal.revision, 1)

        actions.setOwnMemorySealed(true, for: photo.id)
        XCTAssertEqual(persistedBeforeSeal.revision, 2)
        XCTAssertEqual(persistedBeforeSeal.sealedUntilBothWritten, true)

        actions.updateDraft("First line. Second line.", for: photo.id)
        XCTAssertTrue(actions.finishWriting(for: photo.id, ritualsEnabled: true))
        let own = try XCTUnwrap(photo.ownMemory)
        XCTAssertEqual(own.text, "First line. Second line.")
        XCTAssertEqual(own.sealedUntilBothWritten, true)
        XCTAssertTrue(own.revisions.isEmpty, "Toggling Reveal together mid-sitting must not create a spurious conflict revision")
    }

    /// Review Fix #4: incoming synced MemoryStamp rows saved directly to SwiftData must bump
    /// stampsRevision so observing views refresh immediately without waiting for another local edit.
    func testIncomingSyncedMemoryStampBumpsStampsRevisionAndRefreshesPartnerStamp() throws {
        let (_, context, store) = try makeInMemoryStore()
        let now = Date(timeIntervalSince1970: 1_763_400_000)
        let photo = MediaItem(id: "sync-stamp-photo", captureDate: now, kind: .photo)
        let ownMemory = Memory(
            id: "sync-stamp-own-mem",
            text: "Synthetic harbor dusk.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: now,
            updatedAt: now,
            mediaItem: photo
        )
        context.insert(photo)
        context.insert(ownMemory)
        try context.save()

        let actions = PhoneActions(store: store, context: context, notes: PhotoNoteService(makeOrganizers: { [] }))
        XCTAssertNil(actions.partnerStamp(for: ownMemory.id))
        let rev0 = actions.stampsRevision

        let incoming = MemoryStamp(
            memoryID: ownMemory.id,
            accountID: "acct-partner",
            stampKindRaw: MemoryStampKind.wantToGoAgain.rawValue,
            changedAt: now.addingTimeInterval(60)
        )
        context.insert(incoming)
        try context.save()

        XCTAssertGreaterThan(actions.stampsRevision, rev0, "Synced MemoryStamp insert must bump stampsRevision")
        XCTAssertEqual(actions.partnerStamp(for: ownMemory.id), .wantToGoAgain)

        let rev1 = actions.stampsRevision
        incoming.stampKind = nil
        incoming.changedAt = now.addingTimeInterval(120)
        try context.save()

        XCTAssertGreaterThan(actions.stampsRevision, rev1, "Synced MemoryStamp soft-clear must bump stampsRevision")
        XCTAssertNil(actions.partnerStamp(for: ownMemory.id))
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
