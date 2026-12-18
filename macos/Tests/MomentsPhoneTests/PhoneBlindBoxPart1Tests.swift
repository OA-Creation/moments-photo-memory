import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

/// Falsifiable unit tests for CA1d-iOS-1 (iPhone blind-box masking, part 1):
/// - Gap 1: Chapter Read (`ChapterReadTranslationSupport.partnerTranslationItems`
///   and `ChapterReadMemoryDisplay.resolve` rendering/translation/copy/comments)
/// - Gap 3: Comments (`CommentsArrivalResolver.notificationArrival`)
/// - Gap 4: Moments Calendar (`PhoneCalendarBuilder.dayMemoryEntries` day drawer)
/// - Gap 6: Settings Text Archive Export (`PhoneMemoryArchiveBuilder.buildInput` & `renderMarkdown`)
///
/// All tests run on in-memory SwiftData containers or pure value snapshots —
/// zero real app data, Photos library, or Keychain access.
@MainActor
final class PhoneBlindBoxPart1Tests: XCTestCase {
    private var wasReplicaEnabled = false

    override func setUp() async throws {
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasReplicaEnabled
    }

    // MARK: - Gap 1: Chapter Read Translation Items & Display Rules

    func testChapterReadPartnerTranslationItemsExcludesSealedPartnerMemoryAndItsComments() {
        let now = Date(timeIntervalSince1970: 1_730_000_000)

        // Photo A: partner-only sealed memory + partner comments -> MUST be excluded when flag ON.
        let photoSealedOnly = TimelineItemSnapshot(
            id: "photo-sealed-only",
            date: now,
            memories: [
                TimelineMemorySnippet(
                    id: "photo-sealed-only-memory-0",
                    text: "Secret surprise dinner on the rooftop.",
                    authorRaw: "partner",
                    isOwn: false,
                    memoryID: "mem-sealed-only",
                    isSealedUntilBothWritten: true
                ),
            ]
        )

        // Photo B: partner sealed memory + own whitespace-only memory -> STILL masked.
        let photoWhitespaceOwn = TimelineItemSnapshot(
            id: "photo-whitespace-own",
            date: now.addingTimeInterval(60),
            memories: [
                TimelineMemorySnippet(
                    id: "photo-whitespace-own-memory-0",
                    text: "Secret letter tucked in your coat.",
                    authorRaw: "partner",
                    isOwn: false,
                    memoryID: "mem-whitespace-own-partner",
                    isSealedUntilBothWritten: true
                ),
                TimelineMemorySnippet(
                    id: "photo-whitespace-own-memory-1",
                    text: "   \n\t ",
                    authorRaw: "me",
                    isOwn: true,
                    memoryID: "mem-whitespace-own-me",
                    isSealedUntilBothWritten: false
                ),
            ]
        )

        // Photo C: partner sealed memory + saved non-empty own memory -> opened together (included).
        let photoUnlocked = TimelineItemSnapshot(
            id: "photo-unlocked",
            date: now.addingTimeInterval(120),
            memories: [
                TimelineMemorySnippet(
                    id: "photo-unlocked-memory-0",
                    text: "Both of us wrote about the ferry.",
                    authorRaw: "partner",
                    isOwn: false,
                    memoryID: "mem-unlocked-partner",
                    isSealedUntilBothWritten: true
                ),
                TimelineMemorySnippet(
                    id: "photo-unlocked-memory-1",
                    text: "Sea spray on the upper deck.",
                    authorRaw: "me",
                    isOwn: true,
                    memoryID: "mem-unlocked-me",
                    isSealedUntilBothWritten: false
                ),
            ]
        )

        // Photo D: unsealed partner memory -> always included.
        let photoUnsealed = TimelineItemSnapshot(
            id: "photo-unsealed",
            date: now.addingTimeInterval(180),
            memories: [
                TimelineMemorySnippet(
                    id: "photo-unsealed-memory-0",
                    text: "Warm croissants near the station.",
                    authorRaw: "partner",
                    isOwn: false,
                    memoryID: "mem-unsealed-partner",
                    isSealedUntilBothWritten: false
                ),
            ]
        )

        // Photo E: own sealed memory + partner comment -> own memory never masked, comment included.
        let photoOwnSealed = TimelineItemSnapshot(
            id: "photo-own-sealed",
            date: now.addingTimeInterval(240),
            memories: [
                TimelineMemorySnippet(
                    id: "photo-own-sealed-memory-0",
                    text: "My own sealed reflection.",
                    authorRaw: "me",
                    isOwn: true,
                    memoryID: "mem-own-sealed",
                    isSealedUntilBothWritten: true
                ),
            ]
        )

        let place = TimelinePlace(
            id: "place-1",
            date: now,
            name: "Harbor",
            cityName: nil,
            items: [photoSealedOnly, photoWhitespaceOwn, photoUnlocked, photoUnsealed, photoOwnSealed]
        )
        let day = TimelineDay(id: "day-1", date: now, events: [.place(place)], memoryKey: "2026-10-14")

        let comments: [String: [PhoneComment]] = [
            "mem-sealed-only": [
                PhoneComment(id: "c-sealed-root", memoryID: "mem-sealed-only", parentCommentID: nil, text: "Hidden root comment", isOwn: false, createdAt: now, updatedAt: now),
                PhoneComment(id: "c-sealed-reply", memoryID: "mem-sealed-only", parentCommentID: "c-sealed-root", text: "Hidden partner reply", isOwn: false, createdAt: now.addingTimeInterval(10), updatedAt: now.addingTimeInterval(10)),
            ],
            "mem-whitespace-own-partner": [
                PhoneComment(id: "c-ws-root", memoryID: "mem-whitespace-own-partner", parentCommentID: nil, text: "Hidden comment under whitespace-own", isOwn: false, createdAt: now, updatedAt: now),
            ],
            "mem-unlocked-partner": [
                PhoneComment(id: "c-unlocked-root", memoryID: "mem-unlocked-partner", parentCommentID: nil, text: "Visible unlocked comment", isOwn: false, createdAt: now, updatedAt: now),
            ],
            "mem-unsealed-partner": [
                PhoneComment(id: "c-unsealed-root", memoryID: "mem-unsealed-partner", parentCommentID: nil, text: "Visible unsealed comment", isOwn: false, createdAt: now, updatedAt: now),
            ],
            "mem-own-sealed": [
                PhoneComment(id: "c-own-sealed-root", memoryID: "mem-own-sealed", parentCommentID: nil, text: "Partner reply on my sealed memory", isOwn: false, createdAt: now, updatedAt: now),
            ],
        ]

        // Flag ON: sealed partner memories (and whitespace-only own) + their comments are excluded.
        let maskedItems = ChapterReadTranslationSupport.partnerTranslationItems(
            tripMemories: [],
            days: [day],
            dayMemoriesByKey: [:],
            commentsByMemoryID: { comments[$0] ?? [] },
            ritualsEnabled: true
        )
        let maskedIDs = Set(maskedItems.map(\.id))
        let maskedTexts = maskedItems.map(\.text).joined(separator: "\n")

        XCTAssertFalse(maskedIDs.contains("mem-sealed-only"))
        XCTAssertFalse(maskedIDs.contains("c-sealed-root"))
        XCTAssertFalse(maskedIDs.contains("c-sealed-reply"))
        XCTAssertFalse(maskedIDs.contains("mem-whitespace-own-partner"))
        XCTAssertFalse(maskedIDs.contains("c-ws-root"))
        XCTAssertFalse(maskedTexts.contains("Secret surprise dinner"))
        XCTAssertFalse(maskedTexts.contains("Secret letter tucked"))
        XCTAssertFalse(maskedTexts.contains("Hidden root comment"))

        XCTAssertTrue(maskedIDs.contains("mem-unlocked-partner"))
        XCTAssertTrue(maskedIDs.contains("c-unlocked-root"))
        XCTAssertTrue(maskedIDs.contains("mem-unsealed-partner"))
        XCTAssertTrue(maskedIDs.contains("c-unsealed-root"))
        XCTAssertTrue(maskedIDs.contains("c-own-sealed-root"))

        // Flag OFF: byte-identical to main — all partner memories and comments are queued.
        let flagOffItems = ChapterReadTranslationSupport.partnerTranslationItems(
            tripMemories: [],
            days: [day],
            dayMemoriesByKey: [:],
            commentsByMemoryID: { comments[$0] ?? [] },
            ritualsEnabled: false
        )
        let flagOffIDs = Set(flagOffItems.map(\.id))
        XCTAssertTrue(flagOffIDs.contains("mem-sealed-only"))
        XCTAssertTrue(flagOffIDs.contains("c-sealed-root"))
        XCTAssertTrue(flagOffIDs.contains("c-sealed-reply"))
        XCTAssertTrue(flagOffIDs.contains("mem-whitespace-own-partner"))
        XCTAssertTrue(flagOffIDs.contains("c-ws-root"))
    }

    func testChapterReadMemoryDisplayMasksSealedPartnerDisablesCommentsTranslationCopyAndRespectsFlag() {
        let sealedPartner = TimelineMemorySnippet(
            id: "p1-memory-0",
            text: "Secret anniversary gift inside the blue box.",
            authorRaw: "partner",
            isOwn: false,
            memoryID: "mem-partner-sealed",
            isSealedUntilBothWritten: true
        )
        let whitespaceOwn = TimelineMemorySnippet(
            id: "p1-memory-1",
            text: "  \n ",
            authorRaw: "me",
            isOwn: true,
            memoryID: "mem-own-ws",
            isSealedUntilBothWritten: false
        )
        let savedOwn = TimelineMemorySnippet(
            id: "p1-memory-2",
            text: "I loved that quiet afternoon too.",
            authorRaw: "me",
            isOwn: true,
            memoryID: "mem-own-saved",
            isSealedUntilBothWritten: true
        )
        let unsealedPartner = TimelineMemorySnippet(
            id: "p2-memory-0",
            text: "Sunny terrace overlooking the bay.",
            authorRaw: "partner",
            isOwn: false,
            memoryID: "mem-partner-open",
            isSealedUntilBothWritten: false
        )

        let sealedPhoto = TimelineItemSnapshot(id: "p1", memories: [sealedPartner])
        let whitespacePhoto = TimelineItemSnapshot(id: "p1-ws", memories: [sealedPartner, whitespaceOwn])
        let unlockedPhoto = TimelineItemSnapshot(id: "p1-open", memories: [sealedPartner, savedOwn])
        let openPhoto = TimelineItemSnapshot(id: "p2", memories: [unsealedPartner])
        let ownSealedPhoto = TimelineItemSnapshot(id: "p3", memories: [savedOwn])

        // 1. Sealed partner without own memory + flag ON -> masked placeholder, no comments/translation/copy.
        let masked = ChapterReadMemoryDisplay.resolve(sealedPartner, on: sealedPhoto, ritualsEnabled: true)
        XCTAssertTrue(masked.isMasked)
        XCTAssertEqual(masked.text, BlindBoxVisibility.sealedPartnerPlaceholder)
        XCTAssertFalse(masked.text.contains("blue box"))
        XCTAssertFalse(masked.showsComments)
        XCTAssertFalse(masked.allowsTranslation)
        XCTAssertFalse(masked.allowsCopy)

        // 2. Whitespace-only own memory does NOT unseal partner's blind box.
        let stillMasked = ChapterReadMemoryDisplay.resolve(sealedPartner, on: whitespacePhoto, ritualsEnabled: true)
        XCTAssertTrue(stillMasked.isMasked)
        XCTAssertEqual(stillMasked.text, BlindBoxVisibility.sealedPartnerPlaceholder)
        XCTAssertFalse(stillMasked.showsComments)
        XCTAssertFalse(stillMasked.allowsTranslation)
        XCTAssertFalse(stillMasked.allowsCopy)

        // 3. Saved non-empty own memory unseals partner memory.
        let revealed = ChapterReadMemoryDisplay.resolve(sealedPartner, on: unlockedPhoto, ritualsEnabled: true)
        XCTAssertFalse(revealed.isMasked)
        XCTAssertEqual(revealed.text, sealedPartner.text)
        XCTAssertTrue(revealed.showsComments)
        XCTAssertTrue(revealed.allowsTranslation)
        XCTAssertTrue(revealed.allowsCopy)

        // 4. Unsealed partner memory is never masked.
        let open = ChapterReadMemoryDisplay.resolve(unsealedPartner, on: openPhoto, ritualsEnabled: true)
        XCTAssertFalse(open.isMasked)
        XCTAssertEqual(open.text, unsealedPartner.text)
        XCTAssertTrue(open.showsComments)
        XCTAssertTrue(open.allowsTranslation)
        XCTAssertTrue(open.allowsCopy)

        // 5. Own sealed memory is never masked.
        let own = ChapterReadMemoryDisplay.resolve(savedOwn, on: ownSealedPhoto, ritualsEnabled: true)
        XCTAssertFalse(own.isMasked)
        XCTAssertEqual(own.text, savedOwn.text)
        XCTAssertTrue(own.showsComments)
        XCTAssertFalse(own.allowsTranslation)
        XCTAssertTrue(own.allowsCopy)

        // 6. Flag OFF -> identical to main (plaintext, comments, translation, copy enabled).
        let flagOff = ChapterReadMemoryDisplay.resolve(sealedPartner, on: sealedPhoto, ritualsEnabled: false)
        XCTAssertFalse(flagOff.isMasked)
        XCTAssertEqual(flagOff.text, sealedPartner.text)
        XCTAssertTrue(flagOff.showsComments)
        XCTAssertTrue(flagOff.allowsTranslation)
        XCTAssertTrue(flagOff.allowsCopy)
    }

    // MARK: - Gap 3: Comments Notification Arrival

    func testCommentsArrivalResolverWithholdsSealedPartnerMemoryAndRespectsFlag() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let store = LibraryStore()
        store.start(context: context)

        let now = Date(timeIntervalSince1970: 1_730_000_000)
        let sealedComment = Comment(
            id: "c-partner-on-sealed",
            memoryID: "mem-sealed",
            text: "Can't wait for you to read this!",
            authorAccountID: "partner-account",
            createdAt: now
        )
        let ownSealedComment = Comment(
            id: "c-partner-on-own-sealed",
            memoryID: "mem-own-sealed",
            text: "Loved reading your note!",
            authorAccountID: "partner-account",
            createdAt: now
        )
        context.insert(sealedComment)
        context.insert(ownSealedComment)
        try context.save()

        let actions = PhoneActions(
            store: store,
            context: context,
            notes: PhotoNoteService(makeOrganizers: { [] })
        )
        let router = PhoneRouter()
        router.tab = .chapters
        router.chaptersPath = [.photo("photo-1", memoryID: "mem-sealed")]

        let sealedPartnerSnippet = TimelineMemorySnippet(
            id: "photo-1-memory-0",
            text: "Secret rooftop note.",
            authorRaw: "partner",
            isOwn: false,
            memoryID: "mem-sealed",
            isSealedUntilBothWritten: true
        )
        let ownSnippet = TimelineMemorySnippet(
            id: "photo-1-memory-1",
            text: "My saved memory on the same photo.",
            authorRaw: "me",
            isOwn: true,
            memoryID: "mem-own-sealed",
            isSealedUntilBothWritten: true
        )

        let sealedOnlyPhoto = TimelineItemSnapshot(id: "photo-1", memories: [sealedPartnerSnippet])
        let unlockedPhoto = TimelineItemSnapshot(id: "photo-1", memories: [sealedPartnerSnippet, ownSnippet])
        let ownOnlyPhoto = TimelineItemSnapshot(id: "photo-2", memories: [ownSnippet])

        // 1. Flag ON + sealed partner memory (explicit ID or route-resolved) -> nil (never exposes text or comments).
        XCTAssertNil(
            CommentsArrivalResolver.notificationArrival(
                photo: sealedOnlyPhoto,
                openedMemoryID: "mem-sealed",
                router: router,
                actions: actions,
                ritualsEnabled: true
            )
        )
        XCTAssertNil(
            CommentsArrivalResolver.notificationArrival(
                photo: sealedOnlyPhoto,
                openedMemoryID: nil,
                router: router,
                actions: actions,
                ritualsEnabled: true
            )
        )

        // 2. Flag OFF -> resolves normally (byte-identical to main).
        let flagOffArrival = try XCTUnwrap(
            CommentsArrivalResolver.notificationArrival(
                photo: sealedOnlyPhoto,
                openedMemoryID: "mem-sealed",
                router: router,
                actions: actions,
                ritualsEnabled: false
            )
        )
        XCTAssertEqual(flagOffArrival.memoryID, "mem-sealed")
        XCTAssertEqual(flagOffArrival.highlight, .comment("c-partner-on-sealed"))

        // 3. Flag ON + saved own memory on same photo -> unsealed, resolves normally.
        let unlockedArrival = try XCTUnwrap(
            CommentsArrivalResolver.notificationArrival(
                photo: unlockedPhoto,
                openedMemoryID: "mem-sealed",
                router: router,
                actions: actions,
                ritualsEnabled: true
            )
        )
        XCTAssertEqual(unlockedArrival.memoryID, "mem-sealed")
        XCTAssertEqual(unlockedArrival.highlight, .comment("c-partner-on-sealed"))

        // 4. Flag ON + own sealed memory -> never masked, resolves normally.
        let ownArrival = try XCTUnwrap(
            CommentsArrivalResolver.notificationArrival(
                photo: ownOnlyPhoto,
                openedMemoryID: "mem-own-sealed",
                router: router,
                actions: actions,
                ritualsEnabled: true
            )
        )
        XCTAssertEqual(ownArrival.memoryID, "mem-own-sealed")
        XCTAssertEqual(ownArrival.highlight, .comment("c-partner-on-own-sealed"))
    }

    // MARK: - Gap 4: Moments Calendar Day Drawer

    func testMomentsCalendarDayMemoryEntriesMasksSealedPartnerPerPhotoAndRespectsFlag() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let store = LibraryStore()
        store.start(context: context)

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let dayDate = try XCTUnwrap(utc.date(from: DateComponents(year: 2026, month: 10, day: 14, hour: 12)))

        let trip = Trip(id: "cal-trip", name: "Autumn", startDate: dayDate, endDate: dayDate)
        let pSealedOnly = MediaItem(id: "cal-p-sealed", captureDate: dayDate, kind: .photo, tripID: trip.id, trip: trip)
        let pOtherOwn = MediaItem(id: "cal-p-other-own", captureDate: dayDate.addingTimeInterval(60), kind: .photo, tripID: trip.id, trip: trip)
        let pUnlocked = MediaItem(id: "cal-p-unlocked", captureDate: dayDate.addingTimeInterval(120), kind: .photo, tripID: trip.id, trip: trip)
        let pOwnSealed = MediaItem(id: "cal-p-own-sealed", captureDate: dayDate.addingTimeInterval(180), kind: .photo, tripID: trip.id, trip: trip)

        let mSealedPartner = Memory(
            id: "cal-m-sealed",
            text: "Secret sunset vow on the bridge.",
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: dayDate,
            mediaItem: pSealedOnly,
            sealedUntilBothWritten: true
        )
        // Own memory on a DIFFERENT photo on the same day must NOT unseal pSealedOnly.
        let mOtherOwn = Memory(
            id: "cal-m-other-own",
            text: "Warm tea by the river.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: dayDate.addingTimeInterval(60),
            mediaItem: pOtherOwn
        )
        let mUnlockedPartner = Memory(
            id: "cal-m-unlocked-partner",
            text: "Unlocked cliff walk surprise.",
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: dayDate.addingTimeInterval(120),
            mediaItem: pUnlocked,
            sealedUntilBothWritten: true
        )
        let mUnlockedOwn = Memory(
            id: "cal-m-unlocked-own",
            text: "Windy cliff walk.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: dayDate.addingTimeInterval(130),
            mediaItem: pUnlocked
        )
        let mOwnSealed = Memory(
            id: "cal-m-own-sealed",
            text: "My own sealed reflection.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: dayDate.addingTimeInterval(180),
            mediaItem: pOwnSealed,
            sealedUntilBothWritten: true
        )

        context.insert(trip)
        for photo in [pSealedOnly, pOtherOwn, pUnlocked, pOwnSealed] { context.insert(photo) }
        for memory in [mSealedPartner, mOtherOwn, mUnlockedPartner, mUnlockedOwn, mOwnSealed] { context.insert(memory) }
        try context.save()

        let shelf = ChapterShelf(store: store)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if await shelf.refresh(), shelf.photo(id: pSealedOnly.id) != nil { break }
            try? await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertNotNil(shelf.photo(id: pSealedOnly.id), "expected seeded photos on shelf")

        let section = MomentsGridSection(
            id: trip.id,
            chapterID: trip.id,
            title: trip.name,
            startDate: dayDate,
            endDate: dayDate,
            isShared: true,
            photos: [pSealedOnly, pOtherOwn, pUnlocked, pOwnSealed].map { photo in
                MomentsPhotoEntry(
                    id: photo.id,
                    chapterID: trip.id,
                    chapterName: trip.name,
                    title: photo.id,
                    date: photo.captureDate,
                    dayKey: "2026-10-14",
                    isVideo: false,
                    isFavorite: false,
                    writers: .both,
                    placeNames: [],
                    memoryTexts: [],
                    commentTexts: []
                )
            }
        )
        let index = PhoneCalendarBuilder.build(sections: [section], dayMemories: [], calendar: utc)
        let day = try XCTUnwrap(index.monthSummary(year: 2026, month: 10)?.day(number: 14))

        // Flag ON: pSealedOnly shows placeholder (even though pOtherOwn has an own memory on the same day).
        let maskedEntries = PhoneCalendarBuilder.dayMemoryEntries(
            for: day,
            shelf: shelf,
            dayMemories: [],
            myName: "Ada",
            partnerName: "Bo",
            limit: 10,
            ritualsEnabled: true
        )
        let maskedTexts = maskedEntries.map(\.text)
        XCTAssertFalse(maskedTexts.contains(where: { $0.contains("Secret sunset vow") }))
        let maskedEntry = try XCTUnwrap(maskedEntries.first(where: { $0.isMasked }))
        XCTAssertFalse(maskedEntry.isOwn)
        XCTAssertEqual(maskedEntry.authorName, "Bo")
        XCTAssertEqual(maskedEntry.text, BlindBoxVisibility.sealedPartnerPlaceholder)

        // Same-day other own memory, unlocked partner memory, and own sealed memory all stay visible.
        XCTAssertTrue(maskedEntries.contains(where: { !$0.isMasked && $0.text == "Warm tea by the river." }))
        XCTAssertTrue(maskedEntries.contains(where: { !$0.isMasked && $0.text == "Unlocked cliff walk surprise." }))
        XCTAssertTrue(maskedEntries.contains(where: { !$0.isMasked && $0.text == "Windy cliff walk." }))
        XCTAssertTrue(maskedEntries.contains(where: { !$0.isMasked && $0.text == "My own sealed reflection." }))

        // Flag OFF: plaintext returned, zero masked entries (identical to main).
        let flagOffEntries = PhoneCalendarBuilder.dayMemoryEntries(
            for: day,
            shelf: shelf,
            dayMemories: [],
            myName: "Ada",
            partnerName: "Bo",
            limit: 10,
            ritualsEnabled: false
        )
        XCTAssertTrue(flagOffEntries.allSatisfy { !$0.isMasked })
        XCTAssertTrue(flagOffEntries.contains(where: { $0.text == "Secret sunset vow on the bridge." }))
    }

    // MARK: - Gap 6: Settings Text Archive Export

    func testPhoneMemoryArchiveExportExcludesSealedPartnerMemoriesAndComments() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let store = LibraryStore()
        store.start(context: context)

        let captureDate = try XCTUnwrap(PhoneMemoryArchiveBuilder.parseDayKey("2026-06-14"))
        let trip = Trip(id: "export-trip", name: "Lisbon", startDate: captureDate, endDate: captureDate)
        let pSealed = MediaItem(id: "export-p-sealed", captureDate: captureDate, kind: .photo, tripID: trip.id, trip: trip)
        let pUnlocked = MediaItem(id: "export-p-unlocked", captureDate: captureDate.addingTimeInterval(60), kind: .photo, tripID: trip.id, trip: trip)
        let pOpen = MediaItem(id: "export-p-open", captureDate: captureDate.addingTimeInterval(120), kind: .photo, tripID: trip.id, trip: trip)
        let pOwnSealed = MediaItem(id: "export-p-own-sealed", captureDate: captureDate.addingTimeInterval(180), kind: .photo, tripID: trip.id, trip: trip)

        let mSealed = Memory(
            id: "export-m-sealed",
            text: "Secret proposal ring in my luggage.",
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: captureDate,
            mediaItem: pSealed,
            sealedUntilBothWritten: true
        )
        let cSealedPartner = Comment(
            id: "export-c-sealed-partner",
            memoryID: mSealed.id,
            text: "Don't peek before dinner!",
            authorAccountID: "partner-account",
            createdAt: captureDate.addingTimeInterval(10)
        )
        let cSealedOwnReply = Comment(
            id: "export-c-sealed-own",
            memoryID: mSealed.id,
            parentCommentID: cSealedPartner.id,
            text: "Should never export under sealed memory.",
            authorAccountID: MomentsAccount.localID,
            createdAt: captureDate.addingTimeInterval(20)
        )

        let mUnlockedPartner = Memory(
            id: "export-m-unlocked-partner",
            text: "Opened together by the tram stop.",
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: captureDate.addingTimeInterval(60),
            mediaItem: pUnlocked,
            sealedUntilBothWritten: true
        )
        let mUnlockedOwn = Memory(
            id: "export-m-unlocked-own",
            text: "My tram stop memory.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: captureDate.addingTimeInterval(65),
            mediaItem: pUnlocked
        )
        let cUnlocked = Comment(
            id: "export-c-unlocked",
            memoryID: mUnlockedPartner.id,
            text: "Still laughing about the bell.",
            authorAccountID: "partner-account",
            createdAt: captureDate.addingTimeInterval(70)
        )

        let mOpenPartner = Memory(
            id: "export-m-open",
            text: "Pastel de nata at sunrise.",
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: captureDate.addingTimeInterval(120),
            mediaItem: pOpen,
            sealedUntilBothWritten: false
        )
        let mOwnSealed = Memory(
            id: "export-m-own-sealed",
            text: "My own sealed ocean note.",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            createdAt: captureDate.addingTimeInterval(180),
            mediaItem: pOwnSealed,
            sealedUntilBothWritten: true
        )
        let cOwnSealed = Comment(
            id: "export-c-own-sealed",
            memoryID: mOwnSealed.id,
            text: "Partner note on my sealed memory.",
            authorAccountID: "partner-account",
            createdAt: captureDate.addingTimeInterval(190)
        )

        context.insert(trip)
        for photo in [pSealed, pUnlocked, pOpen, pOwnSealed] { context.insert(photo) }
        for memory in [mSealed, mUnlockedPartner, mUnlockedOwn, mOpenPartner, mOwnSealed] { context.insert(memory) }
        for comment in [cSealedPartner, cSealedOwnReply, cUnlocked, cOwnSealed] { context.insert(comment) }
        try context.save()

        let shelf = ChapterShelf(store: store)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if await shelf.refresh(), shelf.photo(id: pSealed.id) != nil { break }
            try? await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertNotNil(shelf.photo(id: pSealed.id))

        let actions = PhoneActions(
            store: store,
            context: context,
            notes: PhotoNoteService(makeOrganizers: { [] })
        )

        // Flag ON: sealed partner memory and ALL its comments are excluded completely (no placeholder either).
        let inputOn = PhoneMemoryArchiveBuilder.buildInput(shelf: shelf, actions: actions, ritualsEnabled: true)
        XCTAssertFalse(inputOn.photos.contains(where: { $0.photo.id == pSealed.id }))

        let markdownOn = PhoneMemoryArchiveBuilder.renderMarkdown(
            shelf: shelf,
            actions: actions,
            people: nil,
            myName: "Ada",
            partnerName: "Bo",
            now: captureDate,
            ritualsEnabled: true
        )
        XCTAssertFalse(markdownOn.contains("Secret proposal ring"))
        XCTAssertFalse(markdownOn.contains("Don't peek before dinner"))
        XCTAssertFalse(markdownOn.contains("Should never export under sealed memory"))
        XCTAssertFalse(markdownOn.contains(BlindBoxVisibility.sealedPartnerPlaceholder))

        XCTAssertTrue(markdownOn.contains("Opened together by the tram stop."))
        XCTAssertTrue(markdownOn.contains("My tram stop memory."))
        XCTAssertTrue(markdownOn.contains("Still laughing about the bell."))
        XCTAssertTrue(markdownOn.contains("Pastel de nata at sunrise."))
        XCTAssertTrue(markdownOn.contains("My own sealed ocean note."))
        XCTAssertTrue(markdownOn.contains("Partner note on my sealed memory."))

        // Flag OFF: exact main behavior — sealed partner memory and its comments ARE exported.
        let markdownOff = PhoneMemoryArchiveBuilder.renderMarkdown(
            shelf: shelf,
            actions: actions,
            people: nil,
            myName: "Ada",
            partnerName: "Bo",
            now: captureDate,
            ritualsEnabled: false
        )
        XCTAssertTrue(markdownOff.contains("Secret proposal ring in my luggage."))
        XCTAssertTrue(markdownOff.contains("Don't peek before dinner!"))
        XCTAssertTrue(markdownOff.contains("Should never export under sealed memory."))
    }
}
