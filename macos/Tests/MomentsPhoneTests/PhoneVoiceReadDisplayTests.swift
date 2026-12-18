import Foundation
import MomentsCore
import XCTest
@testable import MomentsPhone

final class PhoneVoiceReadDisplayTests: XCTestCase {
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
}
