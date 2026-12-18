import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

@MainActor
final class PhoneVoiceReadDisplayTests: XCTestCase {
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

    private func makeVoiceRecord(
        id: String,
        mediaID: String,
        isOwn: Bool,
        durationSeconds: Double,
        transcript: String?,
        createdAt: Date = Date(timeIntervalSince1970: 1_760_000_000)
    ) -> PhoneActions.PhoneVoiceRecord {
        PhoneActions.PhoneVoiceRecord(
            id: id,
            mediaID: mediaID,
            authorAccountID: isOwn ? MomentsAccount.localID : "partner-account",
            audioSHA256: String(repeating: "a", count: 64),
            isOwn: isOwn,
            durationSeconds: durationSeconds,
            waveformBins: WaveformBins.silent,
            transcript: transcript,
            transcriptLocale: "en-US",
            transcriptStatus: transcript == nil ? .ambient : .ready,
            createdAt: createdAt,
            updatedAt: createdAt
        )
    }

    func testRecentVoiceActivitiesRespectFlagAmbientAndBlindBoxMasking() {
        let now = Date(timeIntervalSince1970: 1_760_000_100)
        let unsealedPhoto = TimelineItemSnapshot(
            id: "P1", date: now, placeHint: "Harbor",
            memories: [TimelineMemorySnippet(id: "m1", text: "Partner text", authorRaw: "partner", isOwn: false, memoryID: "m1")],
            dayKey: "2026-10-10"
        )
        let sealedPhoto = TimelineItemSnapshot(
            id: "P2", date: now, placeHint: "Bridge",
            memories: [TimelineMemorySnippet(id: "m2", text: "Sealed text", authorRaw: "partner", isOwn: false, memoryID: "m2", isSealedUntilBothWritten: true)],
            dayKey: "2026-10-10"
        )
        let voicesByPhoto: [String: [PhoneActions.PhoneVoiceRecord]] = [
            "P1": [
                makeVoiceRecord(id: "v-own", mediaID: "P1", isOwn: true, durationSeconds: 20, transcript: "Own clip", createdAt: now),
                makeVoiceRecord(id: "v-partner-tx", mediaID: "P1", isOwn: false, durationSeconds: 27, transcript: "Waves along the harbor.", createdAt: now.addingTimeInterval(10)),
                makeVoiceRecord(id: "v-partner-ambient", mediaID: "P1", isOwn: false, durationSeconds: 16, transcript: nil, createdAt: now.addingTimeInterval(20)),
            ],
            "P2": [
                makeVoiceRecord(id: "v-partner-sealed", mediaID: "P2", isOwn: false, durationSeconds: 21, transcript: "Secret voice transcript!", createdAt: now.addingTimeInterval(30)),
            ],
        ]

        // 1. Flag OFF emits zero voice activities.
        let offActivities = PhoneRecentBlindBoxSupport.partnerActivities(
            for: unsealedPhoto, chapterID: "C1", chapterName: "Kyoto", chapterStartDate: now,
            memoryDates: [:], commentsByMemory: [:], voicesByPhotoID: voicesByPhoto,
            ritualsEnabled: true, voiceMemoriesEnabled: false
        )
        XCTAssertFalse(offActivities.contains { $0.kind == .voiceMemory })

        // 2. Flag ON emits partner transcript + ambient voice (never own voice) and RecentFeed preserves both!
        let onActivities = PhoneRecentBlindBoxSupport.partnerActivities(
            for: unsealedPhoto, chapterID: "C1", chapterName: "Kyoto", chapterStartDate: now,
            memoryDates: [:], commentsByMemory: [:], voicesByPhotoID: voicesByPhoto,
            ritualsEnabled: true, voiceMemoriesEnabled: true
        )
        let voiceInputs = onActivities.filter { $0.kind == .voiceMemory }
        XCTAssertEqual(voiceInputs.count, 2)
        XCTAssertTrue(voiceInputs.allSatisfy { !$0.isOwn && !$0.isMasked })

        let feed = RecentFeed.build(activities: onActivities, chapters: [], maxUpdateRows: 6, individualLead: 6)
        let voiceRows = feed.updates.compactMap { row -> RecentUpdateRow.Single? in
            if case .single(let item) = row, item.kind == .voiceMemory { return item }
            return nil
        }
        XCTAssertEqual(voiceRows.count, 2, "Both transcript and ambient voice clips must appear in Recent updates")
        let ambientRow = voiceRows.first { $0.id == "voice-v-partner-ambient" }
        XCTAssertEqual(ambientRow?.preview, "")
        XCTAssertEqual(ambientRow?.voiceDurationSeconds, 16)
        let txRow = voiceRows.first { $0.id == "voice-v-partner-tx" }
        XCTAssertEqual(txRow?.preview, "Waves along the harbor.")
        XCTAssertEqual(txRow?.voiceDurationSeconds, 27)

        // 3. Sealed blind box masks partner voice completely (no transcript, no duration).
        let sealedActivities = PhoneRecentBlindBoxSupport.partnerActivities(
            for: sealedPhoto, chapterID: "C1", chapterName: "Kyoto", chapterStartDate: now,
            memoryDates: [:], commentsByMemory: [:], voicesByPhotoID: voicesByPhoto,
            ritualsEnabled: true, voiceMemoriesEnabled: true
        )
        let sealedVoice = sealedActivities.first { $0.kind == .voiceMemory }
        XCTAssertNotNil(sealedVoice)
        XCTAssertEqual(sealedVoice?.isMasked, true)
        XCTAssertNil(sealedVoice?.voiceDurationSeconds, "Masked blind-box voice must not leak duration")
        XCTAssertEqual(sealedVoice?.text, BlindBoxVisibility.sealedPartnerPlaceholder)
        XCTAssertFalse(sealedVoice?.text.contains("Secret voice") ?? true)
    }

    func testCompactVoiceStripHidesMoreMenuWhileFullStripShowsOwnMoreMenu() {
        let own = VoiceStripItem(
            id: "v-own", mediaID: "P1", isOwn: true, authorDisplayName: "Me", durationSeconds: 18,
            waveformBins: WaveformBins.silent, transcript: "Own note", transcriptLocale: "en-US", transcriptStatus: .ready
        )
        let partner = VoiceStripItem(
            id: "v-partner", mediaID: "P1", isOwn: false, authorDisplayName: "Alex", durationSeconds: 22,
            waveformBins: WaveformBins.silent, transcript: "Partner note", transcriptLocale: "en-US", transcriptStatus: .ready
        )

        let compactOwn = VoiceStripDisplayModel.make(item: own, playbackState: .idle, audioAvailability: .localReady, compact: true)
        let compactPartner = VoiceStripDisplayModel.make(item: partner, playbackState: .idle, audioAvailability: .localReady, compact: true)
        let fullOwn = VoiceStripDisplayModel.make(item: own, playbackState: .idle, audioAvailability: .localReady, compact: false)
        let fullPartner = VoiceStripDisplayModel.make(item: partner, playbackState: .idle, audioAvailability: .localReady, compact: false)

        XCTAssertFalse(compactOwn.showsMoreMenu, "Compact own strip in ChapterReadDayView must hide ··· menu (mockup S2)")
        XCTAssertFalse(compactPartner.showsMoreMenu, "Compact partner strip must hide ··· menu")
        XCTAssertTrue(fullOwn.showsMoreMenu, "Full own strip in WritingPage must keep ··· menu")
        XCTAssertFalse(fullPartner.showsMoreMenu, "Full partner strip must hide ··· menu")
    }

    @MainActor
    func testPartnerActivityTrackerDetectsVoiceArrivalAndRespectsFlagAndBlindBox() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        activeContainers.append(container)
        let context = container.mainContext
        let store = LibraryStore(); store.start(context: context)
        let now = Date(timeIntervalSince1970: 1_760_000_200)
        let trip = Trip(id: "T1", name: "Kyoto", startDate: now, endDate: now)
        let openPhoto = MediaItem(id: "P1", captureDate: now, kind: .photo, width: 600, height: 450, source: .demo, title: "Harbor", tripID: "T1", trip: trip)
        let sealedPhoto = MediaItem(id: "P2", captureDate: now.addingTimeInterval(60), kind: .photo, width: 600, height: 450, source: .demo, title: "Bridge", tripID: "T1", trip: trip)
        let sealedPartnerMemory = Memory(
            id: "M-sealed", text: "Secret partner memory.", author: .partner,
            authorAccountID: "partner-account", mediaItem: sealedPhoto, sealedUntilBothWritten: true
        )
        trip.items = [openPhoto, sealedPhoto]
        context.insert(trip); context.insert(openPhoto); context.insert(sealedPhoto); context.insert(sealedPartnerMemory)
        try context.save()

        let shelf = ChapterShelf(store: store)
        for _ in 0..<80 {
            if await shelf.refresh(), shelf.photo(id: "P1") != nil, shelf.photo(id: "P2") != nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNotNil(shelf.photo(id: "P1"))
        XCTAssertNotNil(shelf.photo(id: "P2"))

        final class FlagBox: @unchecked Sendable { var enabled = true }
        let flagBox = FlagBox()
        let tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let tempDir = tempRoot.appendingPathComponent("PhoneVoiceReadDisplayTests-\(UUID().uuidString)", isDirectory: true)
        TestDataIsolationGuard.assertSafeFileURL(tempDir, purpose: "PhoneVoiceReadDisplayTests")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let actions = PhoneActions(
            store: store,
            context: context,
            notes: PhotoNoteService(makeOrganizers: { [] }),
            voiceAudioStore: VoiceAudioStore(storeFolder: tempDir, platform: .iOS, isEnabled: { flagBox.enabled }),
            voiceMemoriesEnabled: { flagBox.enabled }
        )

        let baselineActivities = PhonePartnerActivityTracker.partnerActivities(shelf: shelf, actions: actions, ritualsEnabled: true)
        var knownIDs = PhonePartnerActivityTracker.partnerActivityIDs(in: baselineActivities)

        // 1. Incoming ambient partner VoiceMemory (empty transcript) bumps voiceRevision (NOT shelf/comments) and triggers arrival toast.
        let shelfRevBefore = shelf.revision
        let commentsRevBefore = actions.commentsRevision
        let voiceRevBefore = actions.voiceRevision
        let incomingAmbient = VoiceMemory(
            id: "v-sync-ambient", mediaID: "P1", authorAccountID: "partner-account",
            durationSeconds: 14, byteCount: 512, audioSHA256: String(repeating: "e", count: 64),
            transcript: nil, transcriptStatusRaw: VoiceTranscriptState.ambient.rawValue,
            createdAt: now.addingTimeInterval(120), updatedAt: now.addingTimeInterval(120)
        )
        context.insert(incomingAmbient)
        try context.save()

        XCTAssertNotEqual(actions.voiceRevision, voiceRevBefore, "Synced VoiceMemory must bump voiceRevision so PhoneRootView observes arrival")
        XCTAssertEqual(shelf.revision, shelfRevBefore)
        XCTAssertEqual(actions.commentsRevision, commentsRevBefore)

        // Flag OFF detects zero voice arrival.
        flagBox.enabled = false
        let offActivities = PhonePartnerActivityTracker.partnerActivities(shelf: shelf, actions: actions, ritualsEnabled: true)
        XCTAssertNil(PhonePartnerActivityTracker.detectNewPartnerActivity(previousIDs: knownIDs, current: offActivities))

        // Flag ON detects the ambient voice arrival toast.
        flagBox.enabled = true
        let afterAmbient = PhonePartnerActivityTracker.partnerActivities(shelf: shelf, actions: actions, ritualsEnabled: true)
        let ambientToast = PhonePartnerActivityTracker.detectNewPartnerActivity(previousIDs: knownIDs, current: afterAmbient)
        XCTAssertEqual(ambientToast?.kind, .voiceMemory)
        XCTAssertEqual(ambientToast?.arrival.photoID, "P1")
        XCTAssertEqual(ambientToast?.isMasked, false)
        knownIDs.formUnion(PhonePartnerActivityTracker.partnerActivityIDs(in: afterAmbient))

        // 2. Incoming partner VoiceMemory on a sealed CA3 blind-box photo triggers a masked arrival toast routing with memoryID == nil.
        let incomingSealed = VoiceMemory(
            id: "v-sync-sealed", mediaID: "P2", authorAccountID: "partner-account",
            durationSeconds: 19, byteCount: 512, audioSHA256: String(repeating: "f", count: 64),
            transcript: "Secret waterfall whisper", transcriptStatusRaw: VoiceTranscriptState.ready.rawValue,
            createdAt: now.addingTimeInterval(180), updatedAt: now.addingTimeInterval(180)
        )
        context.insert(incomingSealed)
        try context.save()

        let afterSealed = PhonePartnerActivityTracker.partnerActivities(shelf: shelf, actions: actions, ritualsEnabled: true)
        let sealedToast = try XCTUnwrap(PhonePartnerActivityTracker.detectNewPartnerActivity(previousIDs: knownIDs, current: afterSealed))
        XCTAssertEqual(sealedToast.kind, .voiceMemory)
        XCTAssertEqual(sealedToast.arrival.photoID, "P2")
        XCTAssertTrue(sealedToast.isMasked, "Sealed blind-box partner voice arrival toast must stay masked")

        let router = PhoneRouter()
        PhonePartnerActivityTracker.navigate(to: sealedToast, on: router)
        XCTAssertEqual(router.rootPath.last, .photo("P2", memoryID: nil))
    }
}
