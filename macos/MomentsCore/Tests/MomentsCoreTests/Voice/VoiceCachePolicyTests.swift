import Foundation
import XCTest
@testable import MomentsCore

final class VoiceCachePolicyTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    func testDeterministicFileNameAndBackupRules() {
        let fileA = VoiceCachePolicy.fileName(for: "voice-123")
        let fileB = VoiceCachePolicy.fileName(for: "voice-123")
        let fileC = VoiceCachePolicy.fileName(for: "voice-456")

        XCTAssertEqual(fileA, fileB)
        XCTAssertNotEqual(fileA, fileC)
        XCTAssertTrue(fileA.hasSuffix(".m4a"))
        // 16 hex chars + ".m4a" = 20 chars.
        XCTAssertEqual(fileA.count, 20)
        XCTAssertFalse(fileA.contains("voice-123"))

        XCTAssertEqual(
            VoiceCachePolicy.relativePath(for: "voice-123", bucket: .own),
            "VoiceMemories/Own/\(fileA)"
        )
        XCTAssertEqual(
            VoiceCachePolicy.relativePath(for: "voice-123", bucket: .cache),
            "VoiceMemories/Cache/\(fileA)"
        )

        XCTAssertFalse(VoiceCachePolicy.shouldExcludeFromSystemBackup(bucket: .own, platform: .macOS))
        XCTAssertTrue(VoiceCachePolicy.shouldExcludeFromSystemBackup(bucket: .own, platform: .iOS))
        XCTAssertTrue(VoiceCachePolicy.shouldExcludeFromSystemBackup(bucket: .cache, platform: .macOS))
        XCTAssertTrue(VoiceCachePolicy.shouldExcludeFromSystemBackup(bucket: .cache, platform: .iOS))

        XCTAssertTrue(VoiceCachePolicy.shouldIncludeInLibraryBackup(bucket: .own))
        XCTAssertFalse(VoiceCachePolicy.shouldIncludeInLibraryBackup(bucket: .cache))
    }

    func testNeverEvictsOwnAudioNotYetUploadedEvenWhenOldestAndOverBudget() {
        let entries = [
            VoiceCachePolicy.Entry(
                voiceID: "own-unuploaded",
                bucket: .own,
                byteCount: 500_000,
                lastAccessedAt: t0,
                isConfirmedUploaded: false,
                hasPendingUpload: true
            ),
            VoiceCachePolicy.Entry(
                voiceID: "own-pending-edit",
                bucket: .own,
                byteCount: 500_000,
                lastAccessedAt: t0.addingTimeInterval(10),
                isConfirmedUploaded: true,
                hasPendingUpload: true
            ),
            VoiceCachePolicy.Entry(
                voiceID: "partner-cache-old",
                bucket: .cache,
                byteCount: 500_000,
                lastAccessedAt: t0.addingTimeInterval(20),
                isConfirmedUploaded: true
            ),
            VoiceCachePolicy.Entry(
                voiceID: "partner-cache-new",
                bucket: .cache,
                byteCount: 500_000,
                lastAccessedAt: t0.addingTimeInterval(30),
                isConfirmedUploaded: true
            ),
        ]

        // Total = 2_000_000 B, cap = 1_000_000 B. Both own recordings are pinned;
        // only the two partner cache entries may be evicted.
        let iosPlan = VoiceCachePolicy.evictionPlan(
            entries: entries,
            maxBytes: 1_000_000,
            platform: .iOS,
            ownZoneSyncEnabled: true
        )
        XCTAssertEqual(iosPlan.evictedIDs, ["partner-cache-old", "partner-cache-new"])
        XCTAssertEqual(iosPlan.reclaimedBytes, 1_000_000)
        XCTAssertEqual(iosPlan.remainingBytes, 1_000_000)

        // Even with a 0-byte cap, unuploaded / pending own audio is NEVER evicted.
        let extremePlan = VoiceCachePolicy.evictionPlan(
            entries: entries,
            maxBytes: 0,
            platform: .iOS,
            ownZoneSyncEnabled: true
        )
        XCTAssertFalse(extremePlan.evictedIDs.contains("own-unuploaded"))
        XCTAssertFalse(extremePlan.evictedIDs.contains("own-pending-edit"))
        XCTAssertEqual(extremePlan.evictedIDs, ["partner-cache-old", "partner-cache-new"])
    }

    func testOwnAudioPinnedOnMacAndWhenOwnZoneSyncDisabledOnIOS() {
        let confirmedOwn = VoiceCachePolicy.Entry(
            voiceID: "own-confirmed",
            bucket: .own,
            byteCount: 600_000,
            lastAccessedAt: t0,
            isConfirmedUploaded: true,
            hasPendingUpload: false
        )

        // Mac never evicts Own/ audio even when confirmed uploaded.
        XCTAssertTrue(VoiceCachePolicy.isPinned(confirmedOwn, platform: .macOS, ownZoneSyncEnabled: true))
        let macPlan = VoiceCachePolicy.evictionPlan(
            entries: [confirmedOwn],
            maxBytes: 100_000,
            platform: .macOS,
            ownZoneSyncEnabled: true
        )
        XCTAssertEqual(macPlan.evictedIDs, [])

        // iOS without own-zone sync enabled never evicts Own/ audio.
        XCTAssertTrue(VoiceCachePolicy.isPinned(confirmedOwn, platform: .iOS, ownZoneSyncEnabled: false))
        let iosLocalOnlyPlan = VoiceCachePolicy.evictionPlan(
            entries: [confirmedOwn],
            maxBytes: 100_000,
            platform: .iOS,
            ownZoneSyncEnabled: false
        )
        XCTAssertEqual(iosLocalOnlyPlan.evictedIDs, [])

        // iOS WITH own-zone sync enabled, confirmed uploaded, no pending upload,
        // and not active may evict when disk budget is exceeded.
        XCTAssertFalse(VoiceCachePolicy.isPinned(confirmedOwn, platform: .iOS, ownZoneSyncEnabled: true))
        let iosSyncedPlan = VoiceCachePolicy.evictionPlan(
            entries: [confirmedOwn],
            maxBytes: 100_000,
            platform: .iOS,
            ownZoneSyncEnabled: true
        )
        XCTAssertEqual(iosSyncedPlan.evictedIDs, ["own-confirmed"])
    }

    func testActiveAudioAndUnlimitedBudgetAreNeverEvicted() {
        let activeCache = VoiceCachePolicy.Entry(
            voiceID: "playing-now",
            bucket: .cache,
            byteCount: 700_000,
            lastAccessedAt: t0,
            isConfirmedUploaded: true,
            isActive: true
        )
        let idleCache = VoiceCachePolicy.Entry(
            voiceID: "idle-cache",
            bucket: .cache,
            byteCount: 700_000,
            lastAccessedAt: t0.addingTimeInterval(10),
            isConfirmedUploaded: true,
            isActive: false
        )

        let tightPlan = VoiceCachePolicy.evictionPlan(
            entries: [activeCache, idleCache],
            maxBytes: 700_000,
            platform: .iOS,
            ownZoneSyncEnabled: true
        )
        XCTAssertEqual(tightPlan.evictedIDs, ["idle-cache"])

        let unlimitedPlan = VoiceCachePolicy.evictionPlan(
            entries: [activeCache, idleCache],
            budget: .unlimited,
            platform: .iOS,
            ownZoneSyncEnabled: true
        )
        XCTAssertEqual(unlimitedPlan.evictedIDs, [])
    }
}
