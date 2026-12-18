import Foundation
import XCTest
@testable import MomentsCore

final class VoiceMemoryRulesTests: XCTestCase {
    func testConstantsMatchV14PlanDecisions() {
        XCTAssertEqual(VoiceMemoryRules.minimumDurationSeconds, 0.5)
        XCTAssertEqual(VoiceMemoryRules.maximumDurationSeconds, 180.0)
        XCTAssertEqual(VoiceMemoryRules.warningThresholdSeconds, 15.0)
        XCTAssertEqual(VoiceMemoryRules.maximumByteCount, 2_097_152)
        XCTAssertEqual(VoiceMemoryRules.maxPerPhotoPerAuthor, 3)
        XCTAssertEqual(VoiceMemoryRules.defaultCodecRaw, "aac_m4a")
        XCTAssertEqual(VoiceMemoryRules.sampleRateHz, 24_000)
        XCTAssertEqual(VoiceMemoryRules.channelCount, 1)
        XCTAssertEqual(VoiceMemoryRules.targetBitRateBps, 32_000)
    }

    func testMinimumDurationTrimRejectsAccidentalTapsBelowHalfSecond() {
        XCTAssertEqual(VoiceMemoryRules.evaluateRecording(durationSeconds: 0.0), .tooShort)
        XCTAssertEqual(VoiceMemoryRules.evaluateRecording(durationSeconds: -2.0), .tooShort)
        XCTAssertEqual(VoiceMemoryRules.evaluateRecording(durationSeconds: 0.499), .tooShort)
        XCTAssertEqual(VoiceMemoryRules.evaluateRecording(durationSeconds: .nan), .tooShort)
        XCTAssertEqual(VoiceMemoryRules.evaluateRecording(durationSeconds: .infinity), .tooShort)

        XCTAssertEqual(
            VoiceMemoryRules.evaluateRecording(durationSeconds: 0.5),
            .valid(durationSeconds: 0.5, hitMaximumCap: false)
        )
        XCTAssertEqual(
            VoiceMemoryRules.evaluateRecording(durationSeconds: 42.25),
            .valid(durationSeconds: 42.25, hitMaximumCap: false)
        )
    }

    func testMaximumDurationCapClampsAt180Seconds() {
        XCTAssertEqual(
            VoiceMemoryRules.evaluateRecording(durationSeconds: 179.9),
            .valid(durationSeconds: 179.9, hitMaximumCap: false)
        )
        XCTAssertEqual(
            VoiceMemoryRules.evaluateRecording(durationSeconds: 180.0),
            .valid(durationSeconds: 180.0, hitMaximumCap: true)
        )
        XCTAssertEqual(
            VoiceMemoryRules.evaluateRecording(durationSeconds: 215.5),
            .valid(durationSeconds: 180.0, hitMaximumCap: true)
        )
    }

    func testPayloadValidationEnforcesDurationByteCodecAndSHA256Limits() {
        let validSHA = VoiceMemoryRules.sha256Hex(of: Data("abc".utf8))
        XCTAssertEqual(
            validSHA,
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
        XCTAssertEqual(
            VoiceMemoryRules.sha256Hex(of: Data()),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )

        XCTAssertNil(
            VoiceMemoryRules.validatePayload(
                durationSeconds: 12.0,
                byteCount: 48_000,
                codecRaw: "aac_m4a",
                audioSHA256: validSHA
            )
        )
        XCTAssertNil(
            VoiceMemoryRules.validatePayload(
                durationSeconds: 180.0,
                byteCount: VoiceMemoryRules.maximumByteCount,
                codecRaw: "aac_m4a",
                audioSHA256: validSHA
            )
        )

        XCTAssertEqual(
            VoiceMemoryRules.validatePayload(durationSeconds: 0.4, byteCount: 1_024),
            .durationTooShort(actual: 0.4, minimum: 0.5)
        )
        XCTAssertEqual(
            VoiceMemoryRules.validatePayload(durationSeconds: 180.1, byteCount: 1_024),
            .durationExceedsLimit(actual: 180.1, maximum: 180.0)
        )
        XCTAssertEqual(
            VoiceMemoryRules.validatePayload(durationSeconds: 5.0, byteCount: 0),
            .emptyPayload
        )
        XCTAssertEqual(
            VoiceMemoryRules.validatePayload(durationSeconds: 5.0, byteCount: -10),
            .emptyPayload
        )
        XCTAssertEqual(
            VoiceMemoryRules.validatePayload(durationSeconds: 5.0, byteCount: VoiceMemoryRules.maximumByteCount + 1),
            .exceedsByteLimit(actual: 2_097_153, limit: 2_097_152)
        )
        XCTAssertEqual(
            VoiceMemoryRules.validatePayload(durationSeconds: 5.0, byteCount: 4_096, codecRaw: "wav"),
            .unsupportedCodec("wav")
        )
        XCTAssertEqual(
            VoiceMemoryRules.validatePayload(durationSeconds: 5.0, byteCount: 4_096, audioSHA256: validSHA.uppercased()),
            .invalidSHA256
        )
        XCTAssertEqual(
            VoiceMemoryRules.validatePayload(durationSeconds: 5.0, byteCount: 4_096, audioSHA256: "short"),
            .invalidSHA256
        )

        XCTAssertFalse(VoiceMemoryRules.isValidByteCount(0))
        XCTAssertTrue(VoiceMemoryRules.isValidByteCount(1))
        XCTAssertTrue(VoiceMemoryRules.isValidByteCount(2_097_152))
        XCTAssertFalse(VoiceMemoryRules.isValidByteCount(2_097_153))
    }

    func testMaxThreeVoiceMemoriesPerPhotoPerAuthor() {
        XCTAssertTrue(VoiceMemoryRules.canRecordMore(existingCountForAuthor: 0))
        XCTAssertEqual(VoiceMemoryRules.remainingSlots(existingCountForAuthor: 0), 3)
        XCTAssertTrue(VoiceMemoryRules.canRecordMore(existingCountForAuthor: 2))
        XCTAssertEqual(VoiceMemoryRules.remainingSlots(existingCountForAuthor: 2), 1)
        XCTAssertFalse(VoiceMemoryRules.canRecordMore(existingCountForAuthor: 3))
        XCTAssertEqual(VoiceMemoryRules.remainingSlots(existingCountForAuthor: 3), 0)
        XCTAssertFalse(VoiceMemoryRules.canRecordMore(existingCountForAuthor: 5))
        XCTAssertEqual(VoiceMemoryRules.remainingSlots(existingCountForAuthor: 5), 0)
    }

    func testCountdownWarningWindowAndDurationFormatting() {
        XCTAssertFalse(VoiceMemoryRules.isInWarningWindow(elapsed: 0))
        XCTAssertFalse(VoiceMemoryRules.isInWarningWindow(elapsed: 164.9))
        XCTAssertTrue(VoiceMemoryRules.isInWarningWindow(elapsed: 165.0))
        XCTAssertTrue(VoiceMemoryRules.isInWarningWindow(elapsed: 180.0))
        XCTAssertFalse(VoiceMemoryRules.isInWarningWindow(elapsed: .nan))

        XCTAssertEqual(VoiceMemoryRules.remainingSeconds(elapsed: 0), 180.0)
        XCTAssertEqual(VoiceMemoryRules.remainingSeconds(elapsed: 165.0), 15.0)
        XCTAssertEqual(VoiceMemoryRules.remainingSeconds(elapsed: 200.0), 0.0)

        XCTAssertEqual(VoiceMemoryRules.formatDuration(0), "0:00")
        XCTAssertEqual(VoiceMemoryRules.formatDuration(-5), "0:00")
        XCTAssertEqual(VoiceMemoryRules.formatDuration(.nan), "0:00")
        XCTAssertEqual(VoiceMemoryRules.formatDuration(4.4), "0:04")
        XCTAssertEqual(VoiceMemoryRules.formatDuration(38.0), "0:38")
        XCTAssertEqual(VoiceMemoryRules.formatDuration(180.0), "3:00")
    }

    func testFormatDurationClampsHugeAndNonFiniteDoublesWithoutOverflow() {
        XCTAssertEqual(VoiceMemoryRules.formatDuration(.infinity), "0:00")
        XCTAssertEqual(VoiceMemoryRules.formatDuration(-.infinity), "0:00")
        XCTAssertEqual(VoiceMemoryRules.formatDuration(200.0), "3:20")

        let expectedMax = "35791394:07"
        XCTAssertEqual(VoiceMemoryRules.formatDuration(Double(Int32.max)), expectedMax)
        XCTAssertEqual(VoiceMemoryRules.formatDuration(Double(Int.max)), expectedMax)
        XCTAssertEqual(VoiceMemoryRules.formatDuration(1e20), expectedMax)
        XCTAssertEqual(VoiceMemoryRules.formatDuration(.greatestFiniteMagnitude), expectedMax)
    }

    func testSHA256HexMatchesFilmHashOnMaximumTwoMiBPayload() {
        let payload = Data(repeating: 0xAB, count: VoiceMemoryRules.maximumByteCount)
        XCTAssertEqual(VoiceMemoryRules.sha256Hex(of: payload), FilmHash.sha256Hex(payload))
    }
}
