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

    func testCoupleRitualsFlagDefaultsOnAndHonorsOverrides() {
        let suiteName = "org.example.MomentsTests.CoupleRitualsFlag.\(UUID().uuidString)"
        let defaults = temporaryDefaults(suiteName)!

        XCTAssertTrue(CoupleRitualsFlag.defaultEnabled)
        XCTAssertTrue(CoupleRitualsFlag.isEnabled(in: defaults))

        CoupleRitualsFlag.setEnabled(false, in: defaults)
        XCTAssertFalse(CoupleRitualsFlag.isEnabled(in: defaults))

        CoupleRitualsFlag.setEnabled(true, in: defaults)
        XCTAssertTrue(CoupleRitualsFlag.isEnabled(in: defaults))

        defaults.set("NO", forKey: CoupleRitualsFlag.defaultsKey)
        XCTAssertFalse(CoupleRitualsFlag.isEnabled(in: defaults))
        defaults.set("YES", forKey: CoupleRitualsFlag.defaultsKey)
        XCTAssertTrue(CoupleRitualsFlag.isEnabled(in: defaults))

        CoupleRitualsFlag.setEnabled(nil, in: defaults)
        XCTAssertTrue(CoupleRitualsFlag.isEnabled(in: defaults))
    }

    func testThePartnersVoiceWaitsWithTheirSealedMemory() throws {
        let store = try makeInMemoryStore()
        defer { _ = store.container }
        let photo = MediaItem(id: "photo-sealed-voice", kind: .photo)
        let sealed = Memory(
            id: "mem-sealed-voice", text: "Synthetic sealed words.", author: .partner,
            authorAccountID: "acct-partner", mediaItem: photo, sealedUntilBothWritten: true
        )
        let own = Memory(
            id: "mem-own-voice", text: "Synthetic own words.", author: .me,
            authorAccountID: MomentsAccount.localID, mediaItem: photo
        )
        let voices: [VoiceMemory] = [("voice-partner", "acct-partner"), ("voice-own", MomentsAccount.localID)].map { (id: String, author: String) -> VoiceMemory in
            VoiceMemory(
                id: id, mediaID: photo.id, authorAccountID: author, durationSeconds: 4, byteCount: 1, audioSHA256: id,
                waveformBins: Data(), transcript: "Synthetic sealed words."
            )
        }

        let before = MacCoupleRitualPolicy.isAnsweringBlindBox(own: nil, others: [sealed], enabled: true)
        XCTAssertEqual(MacPartnerVoiceSection.visible(voices, isSealed: before).map(\.id), [])

        let after = MacCoupleRitualPolicy.isAnsweringBlindBox(own: own, others: [sealed], enabled: true)
        XCTAssertEqual(MacPartnerVoiceSection.visible(voices, isSealed: after).map(\.id), ["voice-partner"])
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

    func testBlindBoxPartnerTextNeverLeaksThroughMomentsSearchUntilOwnMemorySaved() throws {
        let hadExplicitFlag = UserDefaults.standard.object(forKey: CoupleRitualsFlag.defaultsKey) != nil
        let previousFlag = CoupleRitualsFlag.isEnabled
        defer {
            CoupleRitualsFlag.setEnabled(hadExplicitFlag ? previousFlag : nil)
            LibrarySearchIndex.reset()
        }

        let store = try makeInMemoryStore()
        let context = store.context
        defer { _ = store.container }

        let sealedPhoto = MediaItem(id: "photo-search-sealed", kind: .photo)
        let unsealedPhoto = MediaItem(id: "photo-search-unsealed", kind: .photo)
        let sealedPartner = Memory(
            id: "mem-search-partner-sealed",
            text: "Starlight rooftop surprise",
            author: .partner,
            authorAccountID: "acct-partner",
            mediaItem: sealedPhoto,
            sealedUntilBothWritten: true
        )
        let sealedComment = Comment(
            id: "comment-search-sealed",
            memoryID: sealedPartner.id,
            text: "Hidden candle note",
            authorAccountID: "acct-partner"
        )
        let openPartner = Memory(
            id: "mem-search-partner-open",
            text: "Harbor breeze afternoon",
            author: .partner,
            authorAccountID: "acct-partner",
            mediaItem: unsealedPhoto
        )
        context.insert(sealedPhoto)
        context.insert(unsealedPhoto)
        context.insert(sealedPartner)
        context.insert(sealedComment)
        context.insert(openPartner)
        try context.save()

        let libraryStore = LibraryStore()
        libraryStore.start(context: context)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC") ?? .gmt

        // 1. Flag ON + no own memory: sealed partner text and its comment must not match search.
        CoupleRitualsFlag.setEnabled(true)
        LibrarySearchIndex.reset()

        XCTAssertFalse(LibraryFilterEngine.matchesSearch(sealedPhoto, "Starlight"))
        XCTAssertTrue(LibraryFilterEngine.matchesSearch(unsealedPhoto, "Harbor"))

        let veiledTextHits = LibrarySearchIndex.matchingIDs(
            query: "Starlight", store: libraryStore, people: [], personIndex: [:], context: context, calendar: utc
        ) ?? []
        XCTAssertFalse(veiledTextHits.contains(sealedPhoto.id), "Sealed partner memory text must not leak into LibrarySearchIndex")

        let veiledCommentHits = LibrarySearchIndex.matchingIDs(
            query: "candle", store: libraryStore, people: [], personIndex: [:], context: context, calendar: utc
        ) ?? []
        XCTAssertFalse(veiledCommentHits.contains(sealedPhoto.id), "Comments on a sealed partner memory must not leak into LibrarySearchIndex")

        let openHits = LibrarySearchIndex.matchingIDs(
            query: "Harbor", store: libraryStore, people: [], personIndex: [:], context: context, calendar: utc
        ) ?? []
        XCTAssertTrue(openHits.contains(unsealedPhoto.id))

        // 2. Saving local user's own memory unseals both the partner memory and its comments for search.
        let ownMemory = Memory(
            id: "mem-search-own",
            text: "Our twilight walk",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            mediaItem: sealedPhoto
        )
        context.insert(ownMemory)
        try context.save()

        XCTAssertTrue(LibraryFilterEngine.matchesSearch(sealedPhoto, "Starlight"))
        let revealedTextHits = LibrarySearchIndex.matchingIDs(
            query: "Starlight", store: libraryStore, people: [], personIndex: [:], context: context, calendar: utc
        ) ?? []
        XCTAssertTrue(revealedTextHits.contains(sealedPhoto.id), "Partner memory must become searchable once both have written")

        let revealedCommentHits = LibrarySearchIndex.matchingIDs(
            query: "candle", store: libraryStore, people: [], personIndex: [:], context: context, calendar: utc
        ) ?? []
        XCTAssertTrue(revealedCommentHits.contains(sealedPhoto.id))

        // 3. Deleting own memory masks the sealed partner memory in search again.
        context.delete(ownMemory)
        try context.save()

        XCTAssertFalse(LibraryFilterEngine.matchesSearch(sealedPhoto, "Starlight"))
        let remaskedHits = LibrarySearchIndex.matchingIDs(
            query: "Starlight", store: libraryStore, people: [], personIndex: [:], context: context, calendar: utc
        ) ?? []
        XCTAssertFalse(remaskedHits.contains(sealedPhoto.id))

        // 4. Search anti-spoiler (V13-2) stays fail-closed even with flag OFF until unsealed.
        CoupleRitualsFlag.setEnabled(false)
        XCTAssertFalse(LibraryFilterEngine.matchesSearch(sealedPhoto, "Starlight"))
        let flagOffVeiledHits = LibrarySearchIndex.matchingIDs(
            query: "Starlight", store: libraryStore, people: [], personIndex: [:], context: context, calendar: utc
        ) ?? []
        XCTAssertFalse(flagOffVeiledHits.contains(sealedPhoto.id))

        sealedPartner.sealedUntilBothWritten = nil
        try context.save()
        XCTAssertTrue(LibraryFilterEngine.matchesSearch(sealedPhoto, "Starlight"))
        let unsealedHits = LibrarySearchIndex.matchingIDs(
            query: "Starlight", store: libraryStore, people: [], personIndex: [:], context: context, calendar: utc
        ) ?? []
        XCTAssertTrue(unsealedHits.contains(sealedPhoto.id))
    }

    func testPinchCanvasFooterMasksSealedPartnerMemoryUntilOwnMemorySaved() throws {
        let store = try makeInMemoryStore()
        let context = store.context
        defer { _ = store.container }

        let photo = MediaItem(id: "photo-pinch-sealed", kind: .photo)
        let sealedPartner = Memory(
            id: "mem-pinch-partner-sealed",
            text: "Secret anniversary lantern promise on the bridge.",
            author: .partner,
            authorAccountID: "acct-partner",
            mediaItem: photo,
            sealedUntilBothWritten: true
        )
        let revision = MemoryRevision(
            text: "Earlier secret draft",
            editedBy: "acct-partner",
            baseRevision: 1,
            reason: "edit",
            memory: sealedPartner
        )
        context.insert(photo)
        context.insert(sealedPartner)
        context.insert(revision)
        try context.save()

        // 1. Flag ON + no own memory: masked placeholder, no secret text, no revisions, no comments.
        let veiled = LibraryPinchTextRenderer.otherMemoryDisplay(for: sealedPartner, own: nil, ritualsEnabled: true)
        XCTAssertTrue(veiled.isMasked)
        XCTAssertEqual(veiled.text, MacCoupleRitualPolicy.blindBoxMaskText(for: .blindBoxWaitingForViewer))
        XCTAssertFalse(veiled.text.contains("lantern"))
        XCTAssertFalse(veiled.showsRevisions)
        XCTAssertFalse(veiled.showsComments)

        // 2. Flag OFF: exact main behavior (plaintext, revisions, comments).
        let flagOff = LibraryPinchTextRenderer.otherMemoryDisplay(for: sealedPartner, own: nil, ritualsEnabled: false)
        XCTAssertFalse(flagOff.isMasked)
        XCTAssertEqual(flagOff.text, sealedPartner.text)
        XCTAssertTrue(flagOff.showsRevisions)
        XCTAssertTrue(flagOff.showsComments)

        // 3. Saved own memory unseals the pinch canvas display.
        let own = Memory(
            id: "mem-pinch-own",
            text: "Watching the bridge lights reflect in the river.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            mediaItem: photo
        )
        context.insert(own)
        try context.save()

        let revealed = LibraryPinchTextRenderer.otherMemoryDisplay(for: sealedPartner, own: own, ritualsEnabled: true)
        XCTAssertFalse(revealed.isMasked)
        XCTAssertEqual(revealed.text, sealedPartner.text)
        XCTAssertTrue(revealed.showsRevisions)
        XCTAssertTrue(revealed.showsComments)
    }

    func testCalendarQuickLookDrawerMasksSealedPartnerMemoryUntilOwnMemorySaved() throws {
        let store = try makeInMemoryStore()
        let context = store.context
        defer { _ = store.container }

        let photo = MediaItem(id: "photo-cal-sealed", kind: .photo, localDayKey: "2026-11-14")
        let sealedPartner = Memory(
            id: "mem-cal-partner-sealed",
            text: "Secret seaside letter tucked in your coat pocket.",
            author: .partner,
            authorAccountID: "acct-partner",
            mediaItem: photo,
            sealedUntilBothWritten: true
        )
        context.insert(photo)
        context.insert(sealedPartner)
        try context.save()

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let calendarSnapshot = CalendarBrowseBuilder.build(
            input: CalendarAggregationInput(
                photos: [CalendarPhotoItem(id: photo.id, localDayKey: "2026-11-14", hasPartnerMemory: true)],
                dayMemories: [],
                ownPhotoByID: [photo.id: true]
            ),
            calendar: utc
        )
        let day = try XCTUnwrap(calendarSnapshot.index.monthSummary(year: 2026, month: 11)?.day(number: 14))

        // 1. Flag ON + no own memory: drawer shows blind-box placeholder, never secret text.
        let veiledEntries = CalendarBrowseBuilder.dayMemoryEntries(
            for: day,
            memories: [sealedPartner],
            dayMemories: [],
            ritualsEnabled: true
        )
        XCTAssertEqual(veiledEntries.count, 1)
        XCTAssertEqual(veiledEntries[0].text, MacCoupleRitualPolicy.blindBoxMaskText(for: .blindBoxWaitingForViewer))
        XCTAssertFalse(veiledEntries[0].text.contains("coat pocket"))

        // 2. Flag OFF: drawer shows exact main behavior (plaintext).
        let flagOffEntries = CalendarBrowseBuilder.dayMemoryEntries(
            for: day,
            memories: [sealedPartner],
            dayMemories: [],
            ritualsEnabled: false
        )
        XCTAssertEqual(flagOffEntries.count, 1)
        XCTAssertEqual(flagOffEntries[0].text, sealedPartner.text)

        // 3. Saved own memory unseals the drawer entry.
        let own = Memory(
            id: "mem-cal-own",
            text: "Cold wind on the pier and warm coffee.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            mediaItem: photo
        )
        context.insert(own)
        try context.save()

        let revealedEntries = CalendarBrowseBuilder.dayMemoryEntries(
            for: day,
            memories: [sealedPartner, own],
            dayMemories: [],
            ritualsEnabled: true
        )
        XCTAssertEqual(revealedEntries.count, 2)
        XCTAssertTrue(revealedEntries.contains { $0.text == sealedPartner.text })
        XCTAssertTrue(revealedEntries.contains { $0.text == own.text })
    }

    func testOwnMemoryBylineRowVisibilityInFlightPartnerNameAndAutoReplyTarget() throws {
        // 1. MacOwnMemoryBylineRow emits no stray Spacer row when unstamped with no byline.
        XCTAssertFalse(MacOwnMemoryBylineRow.shouldRenderRow(showsNames: false, hasRevisions: false, hasPartnerStamp: false))
        XCTAssertTrue(MacOwnMemoryBylineRow.shouldRenderRow(showsNames: true, hasRevisions: false, hasPartnerStamp: false))
        XCTAssertTrue(MacOwnMemoryBylineRow.shouldRenderRow(showsNames: false, hasRevisions: true, hasPartnerStamp: false))
        XCTAssertTrue(MacOwnMemoryBylineRow.shouldRenderRow(showsNames: false, hasRevisions: false, hasPartnerStamp: true))

        // 2. inFlightPartnerName honors configured partner name instead of hardcoding empty strings.
        let suiteName = "org.example.MomentsTests.InFlightPartnerName.\(UUID().uuidString)"
        let defaults = temporaryDefaults(suiteName)!

        XCTAssertEqual(
            PhotoInfoPanel.inFlightPartnerName(defaults: defaults),
            AuthorNames.label(isOwn: false, myName: "", partnerName: "")
        )
        defaults.set("Lina", forKey: AuthorNames.partnerNameKey)
        XCTAssertEqual(PhotoInfoPanel.inFlightPartnerName(defaults: defaults), "Lina")

        // 3. autoReplyTargetMemoryID never targets a masked partner memory when rituals are enabled.
        let store = try makeInMemoryStore()
        let context = store.context
        defer { _ = store.container }

        let photo = MediaItem(id: "photo-autoreply-sealed", kind: .photo)
        let sealedPartner = Memory(
            id: "mem-autoreply-partner-sealed",
            text: "Hidden partner memory.",
            author: .partner,
            authorAccountID: "acct-partner",
            mediaItem: photo,
            sealedUntilBothWritten: true
        )
        context.insert(photo)
        context.insert(sealedPartner)
        try context.save()

        XCTAssertNil(
            PhotoInfoPanel.autoReplyTargetMemoryID(orderedMemories: [sealedPartner], ritualsEnabled: true),
            "Masked partner memory must never be selected as the auto-reply target"
        )
        XCTAssertEqual(
            PhotoInfoPanel.autoReplyTargetMemoryID(orderedMemories: [sealedPartner], ritualsEnabled: false),
            sealedPartner.id
        )

        let own = Memory(
            id: "mem-autoreply-own",
            text: "My saved memory.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            mediaItem: photo
        )
        context.insert(own)
        try context.save()

        XCTAssertEqual(
            PhotoInfoPanel.autoReplyTargetMemoryID(orderedMemories: [sealedPartner, own], ritualsEnabled: true),
            sealedPartner.id
        )
    }
}
