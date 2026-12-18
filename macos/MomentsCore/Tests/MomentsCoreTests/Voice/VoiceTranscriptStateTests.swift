import Foundation
import XCTest
@testable import MomentsCore

final class VoiceTranscriptStateTests: XCTestCase {
    func testRawValuesAndUnknownFallback() {
        XCTAssertEqual(VoiceTranscriptState.from(rawValue: "pending"), .pending)
        XCTAssertEqual(VoiceTranscriptState.from(rawValue: "ready"), .ready)
        XCTAssertEqual(VoiceTranscriptState.from(rawValue: "edited"), .edited)
        XCTAssertEqual(VoiceTranscriptState.from(rawValue: "ambient"), .ambient)
        XCTAssertEqual(VoiceTranscriptState.from(rawValue: "unavailable"), .unavailable)
        XCTAssertEqual(VoiceTranscriptState.from(rawValue: "future-state"), .unavailable)
    }

    func testAutomaticTranscriptionDistinguishesSpeechAndAmbientSound() {
        let ready = VoiceTranscriptState.applyAutomaticTranscription(
            text: "  Waves on the rocks at dusk  ",
            locale: "en-US",
            currentState: .pending,
            currentTranscript: nil,
            currentLocale: nil
        )
        XCTAssertEqual(ready, .init(transcript: "Waves on the rocks at dusk", locale: "en-US", state: .ready))

        let ambient = VoiceTranscriptState.applyAutomaticTranscription(
            text: "   \n ",
            locale: "en-US",
            currentState: .pending,
            currentTranscript: nil,
            currentLocale: nil
        )
        XCTAssertEqual(ambient, .init(transcript: nil, locale: "en-US", state: .ambient))
    }

    func testEditedTranscriptIsProtectedUnlessForceOverwritten() {
        let edited = VoiceTranscriptState.applyUserEdit(text: "Hand-edited note", currentLocale: "zh-Hans")
        XCTAssertEqual(edited, .init(transcript: "Hand-edited note", locale: "zh-Hans", state: .edited))
        XCTAssertTrue(edited.state.isProtectedFromAutoOverwrite)

        let ignoredAuto = VoiceTranscriptState.applyAutomaticTranscription(
            text: "Auto text",
            locale: "en-US",
            currentState: edited.state,
            currentTranscript: edited.transcript,
            currentLocale: edited.locale
        )
        XCTAssertEqual(ignoredAuto, edited)

        let forcedRetranscribe = VoiceTranscriptState.applyAutomaticTranscription(
            text: "Re-transcribed text",
            locale: "de-DE",
            currentState: edited.state,
            currentTranscript: edited.transcript,
            currentLocale: edited.locale,
            forceOverwrite: true
        )
        XCTAssertEqual(
            forcedRetranscribe,
            .init(transcript: "Re-transcribed text", locale: "de-DE", state: .ready)
        )

        // Clearing text sets transcript to nil while keeping .edited.
        let cleared = VoiceTranscriptState.applyUserEdit(text: "   ", currentLocale: "zh-Hans")
        XCTAssertEqual(cleared, .init(transcript: nil, locale: "zh-Hans", state: .edited))
    }

    func testUnavailableAndProgressRevealDelay() {
        let fromPending = VoiceTranscriptState.applyUnavailable(
            currentState: .pending,
            currentTranscript: nil,
            currentLocale: nil
        )
        XCTAssertEqual(fromPending, .init(transcript: nil, locale: nil, state: .unavailable))

        let preserveEdited = VoiceTranscriptState.applyUnavailable(
            currentState: .edited,
            currentTranscript: "Keep my words",
            currentLocale: "en-US"
        )
        XCTAssertEqual(preserveEdited, .init(transcript: "Keep my words", locale: "en-US", state: .edited))

        XCTAssertFalse(VoiceTranscriptState.shouldShowProgressIndicator(state: .pending, elapsedSeconds: 0.39))
        XCTAssertTrue(VoiceTranscriptState.shouldShowProgressIndicator(state: .pending, elapsedSeconds: 0.4))
        XCTAssertFalse(VoiceTranscriptState.shouldShowProgressIndicator(state: .ready, elapsedSeconds: 2.0))
        XCTAssertFalse(VoiceTranscriptState.shouldShowProgressIndicator(state: .pending, elapsedSeconds: .nan))
    }

    func testUnavailableFromPendingWithExistingTranscriptSettlesToReady() {
        // Re-transcribing an existing transcript enters .pending; if unavailable, it must
        // settle back to .ready rather than staying stuck in .pending forever.
        let settled = VoiceTranscriptState.applyUnavailable(
            currentState: .pending,
            currentTranscript: "  Waves on the rocks  ",
            currentLocale: "en-US"
        )
        XCTAssertEqual(settled, .init(transcript: "Waves on the rocks", locale: "en-US", state: .ready))
        XCTAssertFalse(settled.state.isInProgress)
        XCTAssertFalse(VoiceTranscriptState.shouldShowProgressIndicator(state: settled.state, elapsedSeconds: 999))

        // Cleared .edited state stays .edited even when unavailable.
        let clearedEdited = VoiceTranscriptState.applyUnavailable(
            currentState: .edited,
            currentTranscript: nil,
            currentLocale: "zh-Hans"
        )
        XCTAssertEqual(clearedEdited, .init(transcript: nil, locale: "zh-Hans", state: .edited))
    }

    func testBeginTranscriptionTransitionsIntoPendingWhileProtectingReadyAndEdited() {
        let fromUnavailable = VoiceTranscriptState.beginTranscription(
            currentState: .unavailable,
            currentTranscript: nil,
            currentLocale: nil
        )
        XCTAssertEqual(fromUnavailable, .init(transcript: nil, locale: nil, state: .pending))

        let fromAmbient = VoiceTranscriptState.beginTranscription(
            currentState: .ambient,
            currentTranscript: nil,
            currentLocale: "en-US"
        )
        XCTAssertEqual(fromAmbient, .init(transcript: nil, locale: "en-US", state: .pending))

        let protectedReady = VoiceTranscriptState.beginTranscription(
            currentState: .ready,
            currentTranscript: "Sunset breeze",
            currentLocale: "en-US"
        )
        XCTAssertEqual(protectedReady, .init(transcript: "Sunset breeze", locale: "en-US", state: .ready))

        let protectedEdited = VoiceTranscriptState.beginTranscription(
            currentState: .edited,
            currentTranscript: "Manual words",
            currentLocale: "zh-Hans"
        )
        XCTAssertEqual(protectedEdited, .init(transcript: "Manual words", locale: "zh-Hans", state: .edited))

        let forcedFromEdited = VoiceTranscriptState.beginTranscription(
            currentState: .edited,
            currentTranscript: "Manual words",
            currentLocale: "zh-Hans",
            forceOverwrite: true
        )
        XCTAssertEqual(forcedFromEdited, .init(transcript: "Manual words", locale: "zh-Hans", state: .pending))
    }

    func testNonForcedEmptyAutoTranscriptionNeverWipesExistingReadyTranscript() {
        let preserved = VoiceTranscriptState.applyAutomaticTranscription(
            text: nil,
            locale: "en-US",
            currentState: .ready,
            currentTranscript: "好美的海浪",
            currentLocale: "zh-Hans",
            forceOverwrite: false
        )
        XCTAssertEqual(preserved, .init(transcript: "好美的海浪", locale: "zh-Hans", state: .ready))

        let preservedBlank = VoiceTranscriptState.applyAutomaticTranscription(
            text: "   \n",
            locale: "en-US",
            currentState: .pending,
            currentTranscript: "好美的海浪",
            currentLocale: "zh-Hans",
            forceOverwrite: false
        )
        XCTAssertEqual(preservedBlank, .init(transcript: "好美的海浪", locale: "zh-Hans", state: .ready))

        // Explicit forced re-transcription may transition an existing transcript to .ambient.
        let forcedAmbient = VoiceTranscriptState.applyAutomaticTranscription(
            text: nil,
            locale: "en-US",
            currentState: .ready,
            currentTranscript: "好美的海浪",
            currentLocale: "zh-Hans",
            forceOverwrite: true
        )
        XCTAssertEqual(forcedAmbient, .init(transcript: nil, locale: "en-US", state: .ambient))
    }
}
