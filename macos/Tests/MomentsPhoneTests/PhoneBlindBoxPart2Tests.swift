import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

/// Falsifiable unit tests for CA1d-iOS-2 (iPhone blind-box masking, part 2):
/// - Gap 2: Writing Detail (`PhoneWritingBlindBoxSupport.orderedMemories`,
///   `PhoneWritingTranslationSupport.partnerTranslationItems`,
///   `PhoneActions.memoryVersionHistory` & `writingSupplementary` earlier versions)
/// - Writer-side AI Organize (`PhoneActions.shouldOrganizeAddedWords`,
///   `finishWriting`, `retryOrganizing`)
/// - Gap 5: Recent & Partner Activity (`PhoneRecentBlindBoxSupport.partnerActivities`,
///   `onThisDayMemoryLines`, `RecentFeed.build` read-state persistence,
///   `OnThisDayPicker.highlights`, `PhonePartnerActivityTracker`)
/// - Widget Snapshot & Masking (`WidgetSnapshot.sanitized()`, `WidgetMemoryLine`)
///
/// All tests run strictly on in-memory SwiftData containers or pure value snapshots —
/// zero real app data, Photos library, or Keychain access.
@MainActor
final class PhoneBlindBoxPart2Tests: XCTestCase {
    private var wasReplicaEnabled = false
    private var activeContainers: [ModelContainer] = []

    override func setUp() async throws {
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws {
        activeContainers.removeAll()
        PhotoReplica.isEnabled = wasReplicaEnabled
    }

    private final class SpyNoteOrganizer: NoteOrganizing, @unchecked Sendable {
        let label = "Spy"
        let staysOnDevice = true
        private let lock = NSLock()
        private var recordedTexts: [String] = []

        var calls: [String] {
            lock.withLock { recordedTexts }
        }

        func organize(_ context: NoteOrganizerContext) async throws -> NoteOrganizerResult {
            lock.withLock { recordedTexts.append(context.noteText) }
            return NoteOrganizerResult()
        }
    }

    private func makeInMemoryStore() throws -> (ModelContainer, ModelContext, LibraryStore) {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        activeContainers.append(container)
        let context = container.mainContext
        let store = LibraryStore()
        store.start(context: context)
        return (container, context, store)
    }

    // MARK: - Gap 2: Writing Detail & Translation Queue

    func testWritingPageOrderedMemoriesAndTranslationMaskSealedPartnerUntilOwnSaved() {
        let now = Date(timeIntervalSince1970: 1_732_000_000)
        let secretText = "Secret rooftop violin surprise."
        let secretComment = "Don't look up until sunset!"
        let ownDraftText = "Still typing an unsaved draft..."
        let ownSavedText = "I wrote my side of the rooftop sunset."
        let unlockedPartnerText = "Shared ferry coffee at dawn."
        let ownSealedText = "My own sealed note about the harbor."

        let photoSealedOnly = TimelineItemSnapshot(
            id: "photo-sealed",
            date: now,
            memories: [
                TimelineMemorySnippet(
                    id: "photo-sealed-memory-0",
                    text: secretText,
                    authorRaw: "partner",
                    isOwn: false,
                    memoryID: "mem-sealed-partner",
                    isSealedUntilBothWritten: true
                ),
            ]
        )

        let commentsByMemory: [String: [PhoneComment]] = [
            "mem-sealed-partner": [
                PhoneComment(
                    id: "c-sealed-partner",
                    memoryID: "mem-sealed-partner",
                    parentCommentID: nil,
                    text: secretComment,
                    isOwn: false,
                    createdAt: now.addingTimeInterval(30),
                    updatedAt: now.addingTimeInterval(30)
                ),
            ],
            "mem-unlocked-partner": [
                PhoneComment(
                    id: "c-unlocked-partner",
                    memoryID: "mem-unlocked-partner",
                    parentCommentID: nil,
                    text: "The seagulls stole a crumb.",
                    isOwn: false,
                    createdAt: now.addingTimeInterval(60),
                    updatedAt: now.addingTimeInterval(60)
                ),
            ],
        ]

        // 1. Flag ON + no saved own memory (even while user types an unsaved draft):
        // partner memory stays masked, isOpened is cleared, secret prose & comments stay out of translation.
        let maskedItems = PhoneWritingBlindBoxSupport.orderedMemories(
            for: photoSealedOnly,
            ownMemoryText: ownDraftText,
            savedOwnMemoryText: nil,
            unsentMemoryIDs: [],
            openedMemoryID: "mem-sealed-partner",
            ritualsEnabled: true
        )
        let partnerRow = maskedItems.first(where: { !$0.isOwn })
        XCTAssertNotNil(partnerRow)
        XCTAssertEqual(partnerRow?.isMasked, true)
        XCTAssertEqual(partnerRow?.text, BlindBoxVisibility.sealedPartnerPlaceholder)
        XCTAssertFalse(partnerRow?.text.contains(secretText) ?? true)
        XCTAssertEqual(partnerRow?.isOpened, false)

        let translationWhileSealed = PhoneWritingTranslationSupport.partnerTranslationItems(
            memories: maskedItems,
            commentsByMemoryID: { commentsByMemory[$0] ?? [] }
        )
        XCTAssertTrue(translationWhileSealed.isEmpty)

        // 2. Flag ON + saved own memory exists (even before shelf rebuilds): unseals immediately.
        let unlockedAfterSave = PhoneWritingBlindBoxSupport.orderedMemories(
            for: photoSealedOnly,
            ownMemoryText: ownSavedText,
            savedOwnMemoryText: ownSavedText,
            unsentMemoryIDs: [],
            openedMemoryID: "mem-sealed-partner",
            ritualsEnabled: true
        )
        let partnerAfterSave = unlockedAfterSave.first(where: { !$0.isOwn })
        XCTAssertEqual(partnerAfterSave?.isMasked, false)
        XCTAssertEqual(partnerAfterSave?.text, secretText)
        XCTAssertEqual(partnerAfterSave?.isOpened, true)

        let translationAfterSave = PhoneWritingTranslationSupport.partnerTranslationItems(
            memories: unlockedAfterSave,
            commentsByMemoryID: { commentsByMemory[$0] ?? [] }
        )
        XCTAssertEqual(Set(translationAfterSave.map(\.id)), Set(["mem-sealed-partner", "c-sealed-partner"]))

        // 3. Flag ON + both memories already in snapshot: unsealed.
        let photoBoth = TimelineItemSnapshot(
            id: "photo-both",
            date: now,
            memories: [
                TimelineMemorySnippet(
                    id: "photo-both-memory-0",
                    text: unlockedPartnerText,
                    authorRaw: "partner",
                    isOwn: false,
                    memoryID: "mem-unlocked-partner",
                    isSealedUntilBothWritten: true
                ),
                TimelineMemorySnippet(
                    id: "photo-both-memory-1",
                    text: ownSavedText,
                    authorRaw: "me",
                    isOwn: true,
                    memoryID: "mem-unlocked-me",
                    isSealedUntilBothWritten: false
                ),
            ]
        )
        let bothItems = PhoneWritingBlindBoxSupport.orderedMemories(
            for: photoBoth,
            ownMemoryText: ownSavedText,
            savedOwnMemoryText: ownSavedText,
            unsentMemoryIDs: [],
            openedMemoryID: nil,
            ritualsEnabled: true
        )
        XCTAssertEqual(bothItems.first(where: { !$0.isOwn })?.isMasked, false)
        XCTAssertEqual(bothItems.first(where: { !$0.isOwn })?.text, unlockedPartnerText)

        // 4. Own sealed memory is NEVER masked.
        let photoOwnSealed = TimelineItemSnapshot(
            id: "photo-own-sealed",
            date: now,
            memories: [
                TimelineMemorySnippet(
                    id: "photo-own-sealed-memory-0",
                    text: ownSealedText,
                    authorRaw: "me",
                    isOwn: true,
                    memoryID: "mem-own-sealed",
                    isSealedUntilBothWritten: true
                ),
            ]
        )
        let ownItems = PhoneWritingBlindBoxSupport.orderedMemories(
            for: photoOwnSealed,
            ownMemoryText: ownSealedText,
            savedOwnMemoryText: ownSealedText,
            unsentMemoryIDs: [],
            openedMemoryID: nil,
            ritualsEnabled: true
        )
        XCTAssertEqual(ownItems.count, 1)
        XCTAssertEqual(ownItems[0].isMasked, false)
        XCTAssertEqual(ownItems[0].text, ownSealedText)

        // 5. Flag OFF: byte-identical to main (sealed partner memory & comment visible and translated).
        let flagOffItems = PhoneWritingBlindBoxSupport.orderedMemories(
            for: photoSealedOnly,
            ownMemoryText: nil,
            savedOwnMemoryText: nil,
            unsentMemoryIDs: [],
            openedMemoryID: "mem-sealed-partner",
            ritualsEnabled: false
        )
        let partnerOff = flagOffItems.first(where: { !$0.isOwn })
        XCTAssertEqual(partnerOff?.isMasked, false)
        XCTAssertEqual(partnerOff?.text, secretText)
        XCTAssertEqual(partnerOff?.isOpened, true)

        let translationFlagOff = PhoneWritingTranslationSupport.partnerTranslationItems(
            memories: flagOffItems,
            commentsByMemoryID: { commentsByMemory[$0] ?? [] }
        )
        XCTAssertEqual(Set(translationFlagOff.map(\.id)), Set(["mem-sealed-partner", "c-sealed-partner"]))
    }

    // MARK: - Gap 2: Earlier Versions / Revision History

    func testMemoryVersionHistoryWithholdsSealedPartnerRevisionsUntilBothWrite() throws {
        let (_, context, store) = try makeInMemoryStore()
        let now = Date(timeIntervalSince1970: 1_732_100_000)

        // Photo A: sealed partner memory with an earlier conflict revision (no own memory).
        let photoSealed = MediaItem(id: "rev-photo-sealed", captureDate: now, kind: .photo)
        let sealedPartner = Memory(
            id: "rev-mem-sealed-partner",
            text: "Secret revised anniversary plan.",
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: now,
            updatedAt: now.addingTimeInterval(60),
            mediaItem: photoSealed,
            sealedUntilBothWritten: true
        )
        let sealedRevision = MemoryRevision(
            id: "rev-1",
            text: "Secret earlier draft of anniversary plan.",
            editedBy: "partner-account",
            editedAt: now.addingTimeInterval(10),
            baseRevision: 1,
            reason: "conflict",
            memory: sealedPartner
        )

        // Photo B: own sealed memory with an earlier revision (own memories never masked).
        let photoOwnSealed = MediaItem(id: "rev-photo-own", captureDate: now, kind: .photo)
        let ownSealed = Memory(
            id: "rev-mem-own-sealed",
            text: "My sealed current text.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: now,
            updatedAt: now.addingTimeInterval(60),
            mediaItem: photoOwnSealed,
            sealedUntilBothWritten: true
        )
        let ownRevision = MemoryRevision(
            id: "rev-own-1",
            text: "My sealed earlier text.",
            editedBy: MomentsAccount.localID,
            editedAt: now.addingTimeInterval(10),
            baseRevision: 1,
            reason: "conflict",
            memory: ownSealed
        )

        for item in [photoSealed, photoOwnSealed] { context.insert(item) }
        for memory in [sealedPartner, ownSealed] { context.insert(memory) }
        for rev in [sealedRevision, ownRevision] { context.insert(rev) }
        try context.save()

        let actions = PhoneActions(
            store: store,
            context: context,
            notes: PhotoNoteService(makeOrganizers: { [] })
        )

        // Flag ON: sealed partner memory's history and supplementary entry are withheld.
        XCTAssertNil(actions.memoryVersionHistory(for: sealedPartner.id, ritualsEnabled: true))
        XCTAssertNil(actions.writingSupplementary(for: photoSealed.id, ritualsEnabled: true).versionsByMemoryID[sealedPartner.id])

        // Flag ON: own sealed memory's earlier versions remain visible.
        let ownHistory = actions.memoryVersionHistory(for: ownSealed.id, ritualsEnabled: true)
        XCTAssertEqual(ownHistory?.currentText, "My sealed current text.")
        XCTAssertEqual(ownHistory?.earlier.map { $0.text }, ["My sealed earlier text."])

        // Flag OFF: sealed partner memory's earlier versions remain visible identically to main.
        let partnerHistoryOff = actions.memoryVersionHistory(for: sealedPartner.id, ritualsEnabled: false)
        XCTAssertEqual(partnerHistoryOff?.currentText, "Secret revised anniversary plan.")
        XCTAssertEqual(partnerHistoryOff?.earlier.map { $0.text }, ["Secret earlier draft of anniversary plan."])
        XCTAssertNotNil(actions.writingSupplementary(for: photoSealed.id, ritualsEnabled: false).versionsByMemoryID[sealedPartner.id])

        // Once this person saves a non-empty own memory on photoSealed, partner revisions unlock.
        let ownUnlock = Memory(
            id: "rev-mem-own-unlock",
            text: "Now I wrote mine too.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: now.addingTimeInterval(120),
            updatedAt: now.addingTimeInterval(120),
            mediaItem: photoSealed
        )
        context.insert(ownUnlock)
        try context.save()

        let partnerHistoryUnlocked = actions.memoryVersionHistory(for: sealedPartner.id, ritualsEnabled: true)
        XCTAssertEqual(partnerHistoryUnlocked?.currentText, "Secret revised anniversary plan.")
        XCTAssertEqual(partnerHistoryUnlocked?.earlier.map { $0.text }, ["Secret earlier draft of anniversary plan."])
    }

    // MARK: - Writer-Side AI Organize Guard (Mac PR #743 Must-Fix #4 Parity)

    func testFinishWritingAndRetryDoNotSendSealedOwnMemoryToAIWhileWaitingForPartner() async throws {
        let (container, context, store) = try makeInMemoryStore()
        let now = Date(timeIntervalSince1970: 1_732_200_000)

        let photoWaiting = MediaItem(id: "ai-photo-waiting", captureDate: now, kind: .photo)
        let ownSealedWaiting = Memory(
            id: "ai-mem-own-sealed",
            text: "First secret line.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: now,
            updatedAt: now,
            mediaItem: photoWaiting,
            sealedUntilBothWritten: true
        )

        let photoBothWrote = MediaItem(id: "ai-photo-both", captureDate: now, kind: .photo)
        let ownSealedOpened = Memory(
            id: "ai-mem-own-opened",
            text: "Opened line.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: now,
            updatedAt: now,
            mediaItem: photoBothWrote,
            sealedUntilBothWritten: true
        )
        let partnerOpened = Memory(
            id: "ai-mem-partner-opened",
            text: "Partner already wrote.",
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: now,
            updatedAt: now,
            mediaItem: photoBothWrote
        )

        context.insert(photoWaiting)
        context.insert(ownSealedWaiting)
        context.insert(photoBothWrote)
        context.insert(ownSealedOpened)
        context.insert(partnerOpened)
        try context.save()

        // Pure helper contract:
        XCTAssertFalse(PhoneActions.shouldOrganizeAddedWords(
            storedMemory: ownSealedWaiting,
            hasPartnerWrittenMemory: false,
            ritualsEnabled: true
        ))
        XCTAssertTrue(PhoneActions.shouldOrganizeAddedWords(
            storedMemory: ownSealedWaiting,
            hasPartnerWrittenMemory: true,
            ritualsEnabled: true
        ))
        XCTAssertTrue(PhoneActions.shouldOrganizeAddedWords(
            storedMemory: ownSealedWaiting,
            hasPartnerWrittenMemory: false,
            ritualsEnabled: false
        ))

        let spy = SpyNoteOrganizer()
        // Each pending task retains the service and its factory, so a late
        // completion can still use SwiftData even if the test times out.
        let notes = PhotoNoteService(makeOrganizers: { [container] in
            withExtendedLifetime(container) { [spy] }
        })
        let actions = PhoneActions(
            store: store,
            context: context,
            notes: notes
        )

        // Flag ON on sealed own memory waiting for partner: finishWriting saves locally
        // but must NOT create any PhotoNote or invoke AI organize, and retryOrganizing returns false.
        actions.beginWriting(for: photoWaiting.id)
        actions.updateDraft("First secret line. Hidden gift in Kyoto.", for: photoWaiting.id)
        XCTAssertTrue(actions.finishWriting(for: photoWaiting.id, ritualsEnabled: true))
        XCTAssertEqual(photoWaiting.ownMemory?.text, "First secret line. Hidden gift in Kyoto.")
        let notesWhileSealed = (try? context.fetch(FetchDescriptor<PhotoNote>())) ?? []
        XCTAssertTrue(notesWhileSealed.isEmpty, "Sealed own memory waiting for partner must not create PhotoNote")
        XCTAssertFalse(actions.retryOrganizing(for: photoWaiting.id, ritualsEnabled: true))

        // Flag ON once partner has also written (.openedTogether): AI organize runs normally.
        actions.beginWriting(for: photoBothWrote.id)
        actions.updateDraft("Opened line. Coffee by the river.", for: photoBothWrote.id)
        XCTAssertTrue(actions.finishWriting(for: photoBothWrote.id, ritualsEnabled: true))
        let notesAfterOpened = (try? context.fetch(FetchDescriptor<PhotoNote>())) ?? []
        XCTAssertEqual(notesAfterOpened.count, 1)
        XCTAssertEqual(notesAfterOpened.first?.mediaID, photoBothWrote.id)

        // Flag OFF: sealed own memory organizes normally (byte-identical to main).
        actions.beginWriting(for: photoWaiting.id)
        actions.updateDraft("First secret line. Hidden gift in Kyoto. More words.", for: photoWaiting.id)
        XCTAssertTrue(actions.finishWriting(for: photoWaiting.id, ritualsEnabled: false))
        let notesFlagOff = (try? context.fetch(FetchDescriptor<PhotoNote>())) ?? []
        XCTAssertTrue(notesFlagOff.contains(where: { $0.mediaID == photoWaiting.id }))

        // The service still fetches and saves after the spy returns.
        let deadline = ContinuousClock.now + .seconds(10)
        while !notes.runningNoteIDs.isEmpty {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for note IDs: \(notes.runningNoteIDs.sorted())")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(spy.calls.count, 2)
    }

    // MARK: - Gap 5: Recent Feed ("What's new"), "On This Day", and Read-State Persistence

    func testRecentPartnerActivitiesAndOnThisDayMaskSealedPartnerAndPreserveMaskAcrossReadState() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let captureDate = calendar.date(from: DateComponents(year: 2024, month: 12, day: 18, hour: 10))!
        let today = calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 10))!
        let writtenDate = Date(timeIntervalSince1970: 1_765_900_000)

        let secretText = "Secret birthday train tickets to Zermatt."
        let secretComment = "Secret reply under the sealed ticket memory."
        let unlockedPartnerText = "Opened together in the snow."

        let photoSealed = TimelineItemSnapshot(
            id: "recent-photo-sealed",
            date: captureDate,
            placeHint: "Zermatt",
            memories: [
                TimelineMemorySnippet(
                    id: "recent-photo-sealed-memory-0",
                    text: secretText,
                    authorRaw: "partner",
                    isOwn: false,
                    memoryID: "recent-mem-sealed",
                    isSealedUntilBothWritten: true
                ),
            ],
            dayKey: "2024-12-18"
        )

        let photoUnlocked = TimelineItemSnapshot(
            id: "recent-photo-unlocked",
            date: captureDate.addingTimeInterval(-365 * 86_400),
            placeHint: "Interlaken",
            memories: [
                TimelineMemorySnippet(
                    id: "recent-photo-unlocked-memory-0",
                    text: unlockedPartnerText,
                    authorRaw: "partner",
                    isOwn: false,
                    memoryID: "recent-mem-unlocked",
                    isSealedUntilBothWritten: true
                ),
                TimelineMemorySnippet(
                    id: "recent-photo-unlocked-memory-1",
                    text: "My snow memory.",
                    authorRaw: "me",
                    isOwn: true,
                    memoryID: "recent-mem-unlocked-own",
                    isSealedUntilBothWritten: false
                ),
            ],
            dayKey: "2023-12-18"
        )

        let commentsByMemory: [String: [PhoneComment]] = [
            "recent-mem-sealed": [
                PhoneComment(
                    id: "c-own-parent",
                    memoryID: "recent-mem-sealed",
                    parentCommentID: nil,
                    text: "My own earlier comment",
                    isOwn: true,
                    createdAt: writtenDate.addingTimeInterval(10),
                    updatedAt: writtenDate.addingTimeInterval(10)
                ),
                PhoneComment(
                    id: "c-partner-reply-under-sealed",
                    memoryID: "recent-mem-sealed",
                    parentCommentID: "c-own-parent",
                    text: secretComment,
                    isOwn: false,
                    createdAt: writtenDate.addingTimeInterval(20),
                    updatedAt: writtenDate.addingTimeInterval(20)
                ),
            ],
        ]

        // 1. Flag ON: partnerActivities masks sealed memory with approved placeholder & drops comments under it.
        let activitiesOn = PhoneRecentBlindBoxSupport.partnerActivities(
            for: photoSealed,
            chapterID: "trip-alps",
            chapterName: "Alps",
            chapterStartDate: captureDate,
            memoryDates: ["recent-mem-sealed": writtenDate],
            commentsByMemory: commentsByMemory,
            ritualsEnabled: true
        )
        XCTAssertEqual(activitiesOn.count, 1)
        XCTAssertEqual(activitiesOn[0].id, "recent-mem-sealed")
        XCTAssertTrue(activitiesOn[0].isMasked)
        XCTAssertEqual(activitiesOn[0].text, BlindBoxVisibility.sealedPartnerPlaceholder)
        XCTAssertFalse(activitiesOn.contains(where: { $0.id == "c-partner-reply-under-sealed" }))

        // Feed row keeps isMasked == true both unread and AFTER marking read (no Mac #743 Must-Fix #2 regression).
        let unreadFeed = RecentFeed.build(activities: activitiesOn, chapters: [], readIDs: [], readBefore: nil)
        let readFeed = RecentFeed.build(activities: activitiesOn, chapters: [], readIDs: ["recent-mem-sealed"], readBefore: nil)
        guard case .single(let unreadRow)? = unreadFeed.updates.first,
              case .single(let readRow)? = readFeed.updates.first else {
            return XCTFail("Expected single masked Recent update row")
        }
        XCTAssertTrue(unreadRow.isUnread)
        XCTAssertTrue(unreadRow.isMasked)
        XCTAssertEqual(unreadRow.preview, BlindBoxVisibility.sealedPartnerPlaceholder)
        XCTAssertFalse(readRow.isUnread)
        XCTAssertTrue(readRow.isMasked)
        XCTAssertEqual(readRow.preview, BlindBoxVisibility.sealedPartnerPlaceholder)

        // 2. Flag ON: On This Day masks sealed partner memory lines and leaves unlocked both-wrote visible.
        let otdSealedLines = PhoneRecentBlindBoxSupport.onThisDayMemoryLines(for: photoSealed, ritualsEnabled: true)
        let otdUnlockedLines = PhoneRecentBlindBoxSupport.onThisDayMemoryLines(for: photoUnlocked, ritualsEnabled: true)
        let highlightsOn = OnThisDayPicker.highlights(
            from: [
                OnThisDayPicker.Candidate(
                    photoID: photoSealed.id, chapterID: "trip-alps", chapterName: "Alps",
                    placeName: photoSealed.placeHint, captureDate: photoSealed.date,
                    localDayKey: photoSealed.dayKey, memoryLines: otdSealedLines
                ),
                OnThisDayPicker.Candidate(
                    photoID: photoUnlocked.id, chapterID: "trip-alps", chapterName: "Alps",
                    placeName: photoUnlocked.placeHint, captureDate: photoUnlocked.date,
                    localDayKey: photoUnlocked.dayKey, memoryLines: otdUnlockedLines
                ),
            ],
            now: today,
            calendar: calendar
        )
        let h2024 = highlightsOn.first(where: { $0.year == 2024 })
        let h2023 = highlightsOn.first(where: { $0.year == 2023 })
        XCTAssertEqual(h2024?.memoryLines.count, 1)
        XCTAssertEqual(h2024?.memoryLines.first?.isMasked, true)
        XCTAssertEqual(h2024?.memoryLines.first?.text, BlindBoxVisibility.sealedPartnerPlaceholder)
        XCTAssertFalse(h2024?.memoryLines.first?.text.contains(secretText) ?? true)
        XCTAssertEqual(h2023?.memoryLines.first(where: { !$0.isOwn })?.isMasked, false)
        XCTAssertEqual(h2023?.memoryLines.first(where: { !$0.isOwn })?.text, unlockedPartnerText)

        // 3. Flag OFF: plaintext & comments behave identically to main.
        let activitiesOff = PhoneRecentBlindBoxSupport.partnerActivities(
            for: photoSealed,
            chapterID: "trip-alps",
            chapterName: "Alps",
            chapterStartDate: captureDate,
            memoryDates: ["recent-mem-sealed": writtenDate],
            commentsByMemory: commentsByMemory,
            ritualsEnabled: false
        )
        XCTAssertEqual(activitiesOff.count, 2)
        XCTAssertEqual(activitiesOff.first(where: { $0.id == "recent-mem-sealed" })?.text, secretText)
        XCTAssertEqual(activitiesOff.first(where: { $0.id == "recent-mem-sealed" })?.isMasked, false)
        XCTAssertTrue(activitiesOff.contains(where: { $0.id == "c-partner-reply-under-sealed" && $0.text == secretComment }))

        let otdOffLines = PhoneRecentBlindBoxSupport.onThisDayMemoryLines(for: photoSealed, ritualsEnabled: false)
        XCTAssertEqual(otdOffLines.first?.isMasked, false)
        XCTAssertEqual(otdOffLines.first?.text, secretText)
    }

    // MARK: - Gap 5: PhoneRootView Partner Activity Tracker

    func testPhonePartnerActivityTrackerMasksSealedPartnerAndRoutesWithoutMemoryID() async throws {
        let (_, context, store) = try makeInMemoryStore()
        let now = Date(timeIntervalSince1970: 1_732_300_000)

        let trip = Trip(id: "tracker-trip", name: "Lisbon", startDate: now, endDate: now)
        let photoSealed = MediaItem(id: "tracker-photo-sealed", captureDate: now, kind: .photo, tripID: trip.id, trip: trip)
        let sealedPartner = Memory(
            id: "tracker-mem-sealed",
            text: "Secret fado dinner notes.",
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: now,
            updatedAt: now.addingTimeInterval(60),
            mediaItem: photoSealed,
            sealedUntilBothWritten: true
        )
        let ownParentComment = Comment(
            id: "tracker-c-own",
            memoryID: sealedPartner.id,
            text: "Own parent comment",
            authorAccountID: MomentsAccount.localID,
            createdAt: now.addingTimeInterval(70)
        )
        let partnerReplyUnderSealed = Comment(
            id: "tracker-c-partner-reply",
            memoryID: sealedPartner.id,
            parentCommentID: ownParentComment.id,
            text: "Secret reply under sealed partner memory.",
            authorAccountID: "partner-account",
            createdAt: now.addingTimeInterval(80)
        )

        context.insert(trip)
        context.insert(photoSealed)
        context.insert(sealedPartner)
        context.insert(ownParentComment)
        context.insert(partnerReplyUnderSealed)
        try context.save()

        let shelf = ChapterShelf(store: store)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if await shelf.refresh(), shelf.photo(id: photoSealed.id) != nil { break }
            try? await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertNotNil(shelf.photo(id: photoSealed.id))

        let actions = PhoneActions(
            store: store,
            context: context,
            notes: PhotoNoteService(makeOrganizers: { [] })
        )

        // Flag ON: partnerActivities carries placeholder + isMasked == true, excludes reply under sealed memory.
        let activitiesOn = PhonePartnerActivityTracker.partnerActivities(
            shelf: shelf,
            actions: actions,
            ritualsEnabled: true
        )
        XCTAssertEqual(activitiesOn.count, 1)
        XCTAssertEqual(activitiesOn[0].text, BlindBoxVisibility.sealedPartnerPlaceholder)
        XCTAssertTrue(activitiesOn[0].isMasked)
        XCTAssertFalse(activitiesOn.contains(where: { $0.id == partnerReplyUnderSealed.id }))

        let toastOn = PhonePartnerActivityTracker.detectNewPartnerActivity(previousIDs: [], current: activitiesOn)
        XCTAssertEqual(toastOn?.isMasked, true)

        let routerOn = PhoneRouter()
        if let toastOn {
            PhonePartnerActivityTracker.navigate(to: toastOn, on: routerOn)
        }
        XCTAssertEqual(routerOn.rootPath.last, .photo(photoSealed.id, memoryID: nil))

        // Flag OFF: plaintext & reply included, navigation keeps memoryID identically to main.
        let activitiesOff = PhonePartnerActivityTracker.partnerActivities(
            shelf: shelf,
            actions: actions,
            ritualsEnabled: false
        )
        XCTAssertEqual(activitiesOff.count, 2)
        XCTAssertEqual(activitiesOff.first(where: { $0.id == sealedPartner.id })?.text, "Secret fado dinner notes.")
        XCTAssertEqual(activitiesOff.first(where: { $0.id == sealedPartner.id })?.isMasked, false)

        let toastOff = PhonePartnerActivityTracker.detectNewPartnerActivity(previousIDs: [], current: activitiesOff)
        XCTAssertEqual(toastOff?.isMasked, false)
        let routerOff = PhoneRouter()
        if let toastOff {
            PhonePartnerActivityTracker.navigate(to: toastOff, on: routerOff)
        }
        XCTAssertEqual(routerOff.rootPath.last, .photo(photoSealed.id, memoryID: sealedPartner.id))
    }

    // MARK: - Widget Snapshot Blind-Box Sanitization

    func testWidgetSnapshotSanitizedDropsSealedPartnerProseAcrossPartnerAndOnThisDay() throws {
        let now = Date(timeIntervalSince1970: 1_766_000_000)
        let snapshot = WidgetSnapshot(
            generatedAt: now,
            calendarDayKey: "2026-12-18",
            onThisDay: [
                WidgetOnThisDayItem(
                    id: "otd-1",
                    photoID: "photo-1",
                    year: 2024,
                    yearsAgo: 2,
                    placeTitle: "Kyoto",
                    dateDisplay: "2024-12-18",
                    ownMemory: WidgetMemoryLine(authorInitial: "A", snippet: "Own visible memory.", isOwn: true, isBlindBoxMasked: false),
                    partnerMemory: WidgetMemoryLine(authorInitial: "B", snippet: "Secret sealed widget prose.", isOwn: false, isBlindBoxMasked: true)
                ),
            ],
            latestFromPartner: WidgetPartnerMomentItem(
                id: "partner-1",
                photoID: "photo-2",
                authorInitial: "B",
                partnerDisplayName: "Bo",
                memorySnippet: "Secret latest partner widget prose.",
                placeTitle: "Otaru",
                writtenAt: now,
                isBlindBoxMasked: true
            )
        )

        let clean = snapshot.sanitized()
        XCTAssertNil(clean.latestFromPartner?.memorySnippet)
        XCTAssertEqual(clean.latestFromPartner?.isBlindBoxMasked, true)
        XCTAssertNil(clean.onThisDay.first?.partnerMemory)
        XCTAssertEqual(clean.onThisDay.first?.ownMemory?.snippet, "Own visible memory.")

        let json = try XCTUnwrap(String(data: WidgetSnapshotStoreReader.makeEncoder().encode(clean), encoding: .utf8))
        XCTAssertFalse(json.contains("Secret sealed widget prose"))
        XCTAssertFalse(json.contains("Secret latest partner widget prose"))
    }

    // MARK: - P-iOS-Export (#740): Story Card Quotes & Postcard Prefill

    func testStoryCardInputAndPostcardPrefillExcludeSealedPartnerMemories() {
        let now = Date(timeIntervalSince1970: 1_732_500_000)
        let secretStoryQuote = "Secret sealed quote that must never appear on a Story Card."
        let unlockedPartnerQuote = "Shared sunrise over the bridge."
        let ownSealedQuote = "My own sealed quote stays eligible."

        let photoSealed = TimelineItemSnapshot(
            id: "export-photo-sealed",
            date: now,
            memories: [
                TimelineMemorySnippet(
                    id: "export-photo-sealed-0",
                    text: secretStoryQuote,
                    authorRaw: "partner",
                    isOwn: false,
                    memoryID: "mem-export-sealed",
                    isSealedUntilBothWritten: true
                ),
            ]
        )
        let photoUnlocked = TimelineItemSnapshot(
            id: "export-photo-unlocked",
            date: now.addingTimeInterval(60),
            memories: [
                TimelineMemorySnippet(
                    id: "export-photo-unlocked-0",
                    text: unlockedPartnerQuote,
                    authorRaw: "partner",
                    isOwn: false,
                    memoryID: "mem-export-unlocked-partner",
                    isSealedUntilBothWritten: true
                ),
                TimelineMemorySnippet(
                    id: "export-photo-unlocked-1",
                    text: "My bridge note.",
                    authorRaw: "me",
                    isOwn: true,
                    memoryID: "mem-export-unlocked-me",
                    isSealedUntilBothWritten: false
                ),
            ]
        )
        let photoOwnSealed = TimelineItemSnapshot(
            id: "export-photo-own-sealed",
            date: now.addingTimeInterval(120),
            memories: [
                TimelineMemorySnippet(
                    id: "export-photo-own-sealed-0",
                    text: ownSealedQuote,
                    authorRaw: "me",
                    isOwn: true,
                    memoryID: "mem-export-own-sealed",
                    isSealedUntilBothWritten: true
                ),
            ]
        )

        let place = TimelinePlace(
            id: "p1",
            date: now,
            name: "Bridge",
            cityName: "Lisbon",
            items: [photoSealed, photoUnlocked, photoOwnSealed]
        )
        let day = TimelineDay(id: "d1", date: now, events: [.place(place)], memoryKey: "2024-11-21")
        let chapter = TimelineTrip(id: "trip-export", name: "Lisbon", days: [day], startDate: now)

        // 1. Story Card: Flag ON excludes sealed partner quote (neither secret prose nor placeholder),
        // keeps unlocked both-wrote partner quote and own sealed quote.
        let cardOn = ChapterReadPage.makeStoryCardInput(
            for: chapter,
            tripMemories: [],
            placeName: "Lisbon",
            myName: "Ada",
            partnerName: "Bo",
            ritualsEnabled: true
        )
        XCTAssertFalse(cardOn.quotes.contains(where: { $0.text.contains(secretStoryQuote) }))
        XCTAssertFalse(cardOn.quotes.contains(where: { $0.text.contains(BlindBoxVisibility.sealedPartnerPlaceholder) }))
        XCTAssertTrue(cardOn.quotes.contains(where: { $0.text == unlockedPartnerQuote && !$0.isOwn }))
        XCTAssertTrue(cardOn.quotes.contains(where: { $0.text == ownSealedQuote && $0.isOwn }))

        // Story Card: Flag OFF includes sealed partner quote identically to main.
        let cardOff = ChapterReadPage.makeStoryCardInput(
            for: chapter,
            tripMemories: [],
            placeName: "Lisbon",
            myName: "Ada",
            partnerName: "Bo",
            ritualsEnabled: false
        )
        XCTAssertTrue(cardOff.quotes.contains(where: { $0.text == secretStoryQuote && !$0.isOwn }))

        // 2. Postcard prefill: Flag ON returns "" for partner-only sealed photo (never secret text or placeholder).
        let maskedMemories = PhoneWritingBlindBoxSupport.orderedMemories(
            for: photoSealed,
            ownMemoryText: nil,
            savedOwnMemoryText: nil,
            unsentMemoryIDs: [],
            openedMemoryID: nil,
            ritualsEnabled: true
        )
        let prefillSealedOn = PhoneWritingBlindBoxSupport.postcardInitialMessage(from: maskedMemories)
        XCTAssertEqual(prefillSealedOn, "")
        XCTAssertFalse(prefillSealedOn.contains(secretStoryQuote))
        XCTAssertFalse(prefillSealedOn.contains(BlindBoxVisibility.sealedPartnerPlaceholder))

        // Postcard prefill: Flag ON uses unlocked partner memory when both wrote, and own sealed memory.
        let unlockedMemories = PhoneWritingBlindBoxSupport.orderedMemories(
            for: photoUnlocked,
            ownMemoryText: "My bridge note.",
            savedOwnMemoryText: "My bridge note.",
            unsentMemoryIDs: [],
            openedMemoryID: nil,
            ritualsEnabled: true
        )
        XCTAssertEqual(PhoneWritingBlindBoxSupport.postcardInitialMessage(from: unlockedMemories), unlockedPartnerQuote)

        let ownSealedMemories = PhoneWritingBlindBoxSupport.orderedMemories(
            for: photoOwnSealed,
            ownMemoryText: ownSealedQuote,
            savedOwnMemoryText: ownSealedQuote,
            unsentMemoryIDs: [],
            openedMemoryID: nil,
            ritualsEnabled: true
        )
        XCTAssertEqual(PhoneWritingBlindBoxSupport.postcardInitialMessage(from: ownSealedMemories), ownSealedQuote)

        // Postcard prefill: Flag OFF keeps sealed partner prose identically to main.
        let flagOffMemories = PhoneWritingBlindBoxSupport.orderedMemories(
            for: photoSealed,
            ownMemoryText: nil,
            savedOwnMemoryText: nil,
            unsentMemoryIDs: [],
            openedMemoryID: nil,
            ritualsEnabled: false
        )
        XCTAssertEqual(PhoneWritingBlindBoxSupport.postcardInitialMessage(from: flagOffMemories), secretStoryQuote)
    }
}
