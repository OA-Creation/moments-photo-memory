import Foundation
import MomentsCore
import os
import XCTest
@testable import Moments

final class VoiceAudioStoreTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = try SyntheticAudioFixture.makeVerifiedTempDirectory(name: "VoiceAudioStoreTests")
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    func testFlagOffIsFailClosedZeroIO() async throws {
        let source = tempDir.appendingPathComponent("src.m4a")
        try SyntheticAudioFixture.writeM4A(to: source)
        let store = VoiceAudioStore(storeFolder: tempDir, platform: .macOS, isEnabled: { false })

        do {
            _ = try await store.storeAudio(from: source, voiceID: "v-off", bucket: .own, durationSeconds: 2.0)
            XCTFail("Expected featureDisabled")
        } catch let error as VoiceAudioStoreError {
            XCTAssertEqual(error, .featureDisabled)
        }
        let existing = await store.existingAudio(for: "v-off")
        XCTAssertNil(existing)
        let plan = await store.enforceBudget(.gb1, maxBytesOverride: 0)
        XCTAssertEqual(plan.evictedIDs, [])
    }

    func testStoresValidM4AWithSHA256AndPlatformBackupExclusion() async throws {
        let source = tempDir.appendingPathComponent("src.m4a")
        let bytes = try SyntheticAudioFixture.writeM4A(to: source, durationSeconds: 1.0)
        let expectedSHA = VoiceMemoryRules.sha256Hex(of: bytes)

        let macStore = VoiceAudioStore(storeFolder: tempDir.appendingPathComponent("mac"), platform: .macOS, isEnabled: { true })
        let macOwn = try await macStore.storeAudio(from: source, voiceID: "v-own", bucket: .own, durationSeconds: 1.0, expectedSHA256: expectedSHA)
        let macCache = try await macStore.storeAudio(from: source, voiceID: "v-cache", bucket: .cache, durationSeconds: 1.0, expectedSHA256: expectedSHA)

        XCTAssertEqual(macOwn.sha256, expectedSHA)
        XCTAssertEqual(macOwn.byteCount, bytes.count)
        XCTAssertEqual(try macOwn.fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, false)
        XCTAssertEqual(try macCache.fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        let iosStore = VoiceAudioStore(storeFolder: tempDir.appendingPathComponent("ios"), platform: .iOS, isEnabled: { true })
        let iosOwn = try await iosStore.storeAudio(from: source, voiceID: "v-own", bucket: .own, durationSeconds: 1.0, expectedSHA256: expectedSHA)
        XCTAssertEqual(try iosOwn.fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        let verified = await macStore.verifyStoredAudio(voiceID: "v-own", expectedSHA256: expectedSHA)
        XCTAssertEqual(verified, macOwn.fileURL)
    }

    func testRejectsBadFilesOversizeCorruptHeaderAndSHAMismatch() async throws {
        let store = VoiceAudioStore(storeFolder: tempDir, platform: .macOS, isEnabled: { true })

        let corruptURL = tempDir.appendingPathComponent("corrupt.m4a")
        try Data("not-an-mp4-container-payload".utf8).write(to: corruptURL)
        do {
            _ = try await store.storeAudio(from: corruptURL, voiceID: "v-bad", bucket: .cache, durationSeconds: 2.0)
            XCTFail("Expected corruptAudioHeader")
        } catch let error as VoiceAudioStoreError {
            XCTAssertEqual(error, .corruptAudioHeader)
        }

        let validURL = tempDir.appendingPathComponent("valid.m4a")
        try SyntheticAudioFixture.writeM4A(to: validURL)
        let wrongSHA = String(repeating: "0", count: 64)
        do {
            _ = try await store.storeAudio(from: validURL, voiceID: "v-sha", bucket: .cache, durationSeconds: 2.0, expectedSHA256: wrongSHA)
            XCTFail("Expected sha256Mismatch")
        } catch let error as VoiceAudioStoreError {
            if case .sha256Mismatch(let expected, _) = error { XCTAssertEqual(expected, wrongSHA) }
            else { XCTFail("Unexpected error: \(error)") }
        }

        do {
            _ = try await store.storeAudio(from: validURL, voiceID: "v-short", bucket: .own, durationSeconds: 0.2)
            XCTFail("Expected validationFailed")
        } catch let error as VoiceAudioStoreError {
            XCTAssertEqual(error, .validationFailed(.durationTooShort(actual: 0.2, minimum: 0.5)))
        }

        let oversizeURL = tempDir.appendingPathComponent("huge.m4a")
        try Data(repeating: 0x41, count: VoiceMemoryRules.maximumByteCount + 1).write(to: oversizeURL)
        do {
            _ = try await store.storeAudio(from: oversizeURL, voiceID: "v-huge", bucket: .cache, durationSeconds: 10.0)
            XCTFail("Expected exceedsByteLimit")
        } catch let error as VoiceAudioStoreError {
            XCTAssertEqual(error, .validationFailed(.exceedsByteLimit(actual: VoiceMemoryRules.maximumByteCount + 1, limit: VoiceMemoryRules.maximumByteCount)))
        }

        // Corrupt cache file is deleted on verify, while corrupt Own file is never silently deleted.
        let storedOwn = try await store.storeAudio(from: validURL, voiceID: "v-own-corrupt", bucket: .own, durationSeconds: 2.0)
        let storedCache = try await store.storeAudio(from: validURL, voiceID: "v-cache-corrupt", bucket: .cache, durationSeconds: 2.0)
        try Data("tampered-bytes-12345".utf8).write(to: storedOwn.fileURL)
        try Data("tampered-bytes-12345".utf8).write(to: storedCache.fileURL)

        let ownVerify = await store.verifyStoredAudio(voiceID: "v-own-corrupt", expectedSHA256: storedOwn.sha256)
        let cacheVerify = await store.verifyStoredAudio(voiceID: "v-cache-corrupt", expectedSHA256: storedCache.sha256)
        XCTAssertNil(ownVerify)
        XCTAssertNil(cacheVerify)
        XCTAssertTrue(FileManager.default.fileExists(atPath: storedOwn.fileURL.path), "Own audio must never be silently deleted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: storedCache.fileURL.path), "Corrupt cache audio is purged for redownload")
    }

    func testPinnedOwnAudioNeverEvictedWhileOldestUnpinnedCacheIsEvicted() async throws {
        let store = VoiceAudioStore(storeFolder: tempDir, platform: .iOS, isEnabled: { true })
        let sample = tempDir.appendingPathComponent("sample.m4a")
        let bytes = try SyntheticAudioFixture.writeM4A(to: sample, durationSeconds: 1.0)
        let t0 = Date(timeIntervalSince1970: 1_780_000_000)

        _ = try await store.storeAudio(from: sample, voiceID: "own-unuploaded", bucket: .own, durationSeconds: 1.0)
        _ = try await store.storeAudio(from: sample, voiceID: "own-pending", bucket: .own, durationSeconds: 1.0)
        _ = try await store.storeAudio(from: sample, voiceID: "cache-pinned", bucket: .cache, durationSeconds: 1.0)
        _ = try await store.storeAudio(from: sample, voiceID: "cache-oldest", bucket: .cache, durationSeconds: 1.0)
        _ = try await store.storeAudio(from: sample, voiceID: "cache-newer", bucket: .cache, durationSeconds: 1.0)

        await store.touchAccessDate(for: "own-unuploaded", now: t0)
        await store.touchAccessDate(for: "own-pending", now: t0.addingTimeInterval(10))
        await store.touchAccessDate(for: "cache-pinned", now: t0.addingTimeInterval(20))
        await store.touchAccessDate(for: "cache-oldest", now: t0.addingTimeInterval(30))
        await store.touchAccessDate(for: "cache-newer", now: t0.addingTimeInterval(40))
        await store.pin(voiceID: "cache-pinned")

        // Cap of 0 bytes forces maximum eviction: only unpinned cache items may go.
        let plan = await store.enforceBudget(
            .gb1,
            context: .init(confirmedUploadedIDs: ["own-pending"], pendingUploadIDs: ["own-pending"], ownZoneSyncEnabled: true),
            maxBytesOverride: 0
        )
        XCTAssertEqual(plan.evictedIDs, ["cache-oldest", "cache-newer"])
        XCTAssertEqual(plan.reclaimedBytes, Int64(bytes.count * 2))

        let ownUnuploaded = await store.existingAudio(for: "own-unuploaded")
        let ownPending = await store.existingAudio(for: "own-pending")
        let cachePinned = await store.existingAudio(for: "cache-pinned")
        let cacheOldest = await store.existingAudio(for: "cache-oldest")
        XCTAssertNotNil(ownUnuploaded)
        XCTAssertNotNil(ownPending)
        XCTAssertNotNil(cachePinned)
        XCTAssertNil(cacheOldest)
    }

    func testRejectsTruncatedM4AContainersFakeHEICAndNonAudioISOBMFF() async throws {
        let store = VoiceAudioStore(storeFolder: tempDir, platform: .macOS, isEnabled: { true })
        let validURL = tempDir.appendingPathComponent("valid-box.m4a")
        let validBytes = try SyntheticAudioFixture.writeM4A(to: validURL, durationSeconds: 1.0)
        XCTAssertTrue(VoiceAudioStore.isValidM4AContainer(validBytes))

        let truncations: [(String, Data)] = [
            ("trunc-12B", validBytes.prefix(12)),
            ("trunc-32B", validBytes.prefix(32)),
            ("trunc-50pct", validBytes.prefix(validBytes.count / 2)),
            ("trunc-minus-16B", validBytes.prefix(max(0, validBytes.count - 16))),
            ("trailing-garbage", validBytes + Data([0x00, 0x01, 0x02, 0x03])),
        ]
        for (name, slice) in truncations {
            XCTAssertFalse(VoiceAudioStore.isValidM4AContainer(slice), "\(name) must fail ISO-BMFF box walk")
            let url = tempDir.appendingPathComponent("\(name).m4a")
            try slice.write(to: url)
            do {
                _ = try await store.storeAudio(from: url, voiceID: "v-\(name)", bucket: .own, durationSeconds: 1.0)
                XCTFail("Expected corruptAudioHeader for \(name)")
            } catch let error as VoiceAudioStoreError {
                XCTAssertEqual(error, .corruptAudioHeader, "Wrong error for \(name)")
            }
        }

        // Fake HEIC container (even with synthetic moov + mdat boxes) must be rejected by brand check AND AVAudioFile.
        let fakeHeic = Self.makeFakeISOBMFF(brand: "heic")
        XCTAssertFalse(VoiceAudioStore.isValidM4AContainer(fakeHeic))
        let heicURL = tempDir.appendingPathComponent("fake.heic")
        try fakeHeic.write(to: heicURL)
        do {
            _ = try await store.storeAudio(from: heicURL, voiceID: "v-heic", bucket: .cache, durationSeconds: 1.0)
            XCTFail("Expected corruptAudioHeader for fake HEIC")
        } catch let error as VoiceAudioStoreError {
            XCTAssertEqual(error, .corruptAudioHeader)
        }

        // Syntactically valid M4A brand/box wrapper around non-audio junk is still caught by AVAudioFile decode check.
        let fakeNonAudioM4A = Self.makeFakeISOBMFF(brand: "M4A ")
        let fakeURL = tempDir.appendingPathComponent("fake-nonaudio.m4a")
        try fakeNonAudioM4A.write(to: fakeURL)
        do {
            _ = try await store.storeAudio(from: fakeURL, voiceID: "v-nonaudio", bucket: .own, durationSeconds: 1.0)
            XCTFail("Expected corruptAudioHeader for non-audio M4A")
        } catch let error as VoiceAudioStoreError {
            XCTAssertEqual(error, .corruptAudioHeader)
        }
    }

    func testVoiceIDNormalizationRemoveAudioFlagGateTraversalAndPlatformPinning() async throws {
        let sample = tempDir.appendingPathComponent("sample-norm.m4a")
        try SyntheticAudioFixture.writeM4A(to: sample, durationSeconds: 1.0)

        let flagEnabled = OSAllocatedUnfairLock(initialState: true)
        let iosStore = VoiceAudioStore(
            storeFolder: tempDir.appendingPathComponent("ios-norm"),
            platform: .iOS,
            isEnabled: { flagEnabled.withLock { $0 } }
        )

        // Empty / whitespace-only IDs throw .invalidVoiceID.
        for badID in ["", "   \n\t "] {
            do {
                _ = try await iosStore.storeAudio(from: sample, voiceID: badID, bucket: .own, durationSeconds: 1.0)
                XCTFail("Expected invalidVoiceID for '\(badID)'")
            } catch let error as VoiceAudioStoreError {
                XCTAssertEqual(error, .invalidVoiceID)
            }
        }

        // Whitespace-padded voiceID stays consistently hashed across store, pin, pendingUploadIDs, and removeAudio.
        let storedPadded = try await iosStore.storeAudio(from: sample, voiceID: "  padded-cache  ", bucket: .cache, durationSeconds: 1.0)
        let storedPending = try await iosStore.storeAudio(from: sample, voiceID: "padded-own", bucket: .own, durationSeconds: 1.0)
        let storedEvictableOwn = try await iosStore.storeAudio(from: sample, voiceID: "ios-confirmed-own", bucket: .own, durationSeconds: 1.0)
        await iosStore.pin(voiceID: " padded-cache ")

        let iosPlan = await iosStore.enforceBudget(
            .gb1,
            context: .init(
                confirmedUploadedIDs: [" padded-own ", "ios-confirmed-own"],
                pendingUploadIDs: ["  padded-own  "],
                ownZoneSyncEnabled: true
            ),
            maxBytesOverride: 0
        )
        XCTAssertEqual(iosPlan.evictedIDs, ["ios-confirmed-own"], "Confirmed non-pending iOS Own/ is evictable while padded pinned/pending files stay protected")
        XCTAssertTrue(FileManager.default.fileExists(atPath: storedPadded.fileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: storedPending.fileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: storedEvictableOwn.fileURL.path))

        // removeAudio is fail-closed when VoiceMemoriesFlag is off, and trims whitespace when on.
        flagEnabled.withLock { $0 = false }
        await iosStore.removeAudio(voiceID: "  padded-cache  ")
        XCTAssertTrue(FileManager.default.fileExists(atPath: storedPadded.fileURL.path), "removeAudio must do zero I/O when flag is off")
        flagEnabled.withLock { $0 = true }
        await iosStore.removeAudio(voiceID: "  padded-cache  ")
        XCTAssertFalse(FileManager.default.fileExists(atPath: storedPadded.fileURL.path))

        // Path-traversal voice IDs always stay strictly inside Own/ folder.
        let macStore = VoiceAudioStore(storeFolder: tempDir.appendingPathComponent("mac-norm"), platform: .macOS, isEnabled: { true })
        let ownDirPath = await macStore.folderURL(for: .own).standardizedFileURL.resolvingSymlinksInPath().path
        for traversalID in ["../../../etc/passwd", "/tmp/escape", "a/b/c"] {
            let stored = try await macStore.storeAudio(from: sample, voiceID: traversalID, bucket: .own, durationSeconds: 1.0)
            let resolvedPath = stored.fileURL.standardizedFileURL.resolvingSymlinksInPath().path
            XCTAssertTrue(resolvedPath.hasPrefix(ownDirPath + "/"), "Stored file escaped Own/: \(resolvedPath)")
        }

        // macOS Own/ is permanently pinned even when confirmed uploaded and ownZoneSyncEnabled == true.
        let macOwn = try await macStore.storeAudio(from: sample, voiceID: "mac-confirmed-own", bucket: .own, durationSeconds: 1.0)
        let macPlan = await macStore.enforceBudget(
            .gb1,
            context: .init(confirmedUploadedIDs: ["mac-confirmed-own"], pendingUploadIDs: [], ownZoneSyncEnabled: true),
            maxBytesOverride: 0
        )
        XCTAssertEqual(macPlan.evictedIDs, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: macOwn.fileURL.path))
    }

    private static func makeFakeISOBMFF(brand: String) -> Data {
        func box(_ type: String, payload: Data) -> Data {
            var size = UInt32(8 + payload.count).bigEndian
            var out = Data(bytes: &size, count: 4)
            out.append(contentsOf: type.utf8)
            out.append(payload)
            return out
        }
        var ftypPayload = Data(brand.utf8)
        ftypPayload.append(contentsOf: [0, 0, 0, 0])
        return box("ftyp", payload: ftypPayload)
            + box("moov", payload: Data(repeating: 0x01, count: 16))
            + box("mdat", payload: Data(repeating: 0x02, count: 32))
    }
}
