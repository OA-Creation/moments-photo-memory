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
}
