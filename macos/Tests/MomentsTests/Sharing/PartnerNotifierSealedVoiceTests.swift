import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// A voice memory says the words out loud: its notification must not show
/// them while the memories of that photo still wait to open together.
@MainActor
final class PartnerNotifierSealedVoiceTests: XCTestCase {
    private let partner = "_partner"
    private let voice = SyncArrival(kind: .voiceMemory, recordID: "voice", memoryID: nil, text: "What I said")

    private func library(partnerSealed: Bool, ownText: String? = nil, withPhoto: Bool = true) throws -> ModelContainer {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = ModelContext(container)
        if withPhoto {
            let item = MediaItem(id: "photo", captureDate: Date(timeIntervalSince1970: 1_700_000_000), kind: .photo, width: 4, height: 3, source: .file)
            context.insert(item)
            context.insert(Memory(
                id: "theirs", text: "What I wrote", author: .partner, authorAccountID: partner,
                mediaItem: item, sealedUntilBothWritten: partnerSealed
            ))
            if let ownText {
                context.insert(Memory(id: "mine", text: ownText, author: .me, authorAccountID: MomentsAccount.localID, mediaItem: item))
            }
        }
        context.insert(VoiceMemory(
            id: "voice", mediaID: "photo", authorAccountID: partner, durationSeconds: 3,
            byteCount: 10, audioSHA256: "synthetic", transcript: "What I said"
        ))
        try context.save()
        return container
    }

    private func body(_ arrival: SyncArrival) -> String {
        PartnerNotifier.content(for: .single(arrival), partner: "Sam", coupleRitualsEnabled: true).body
    }

    func testVoiceOnASealedPhotoShowsNoWords() throws {
        let container = try library(partnerSealed: true)
        let sealed = try XCTUnwrap(PartnerNotifier.sealingVoices([voice], in: container, coupleRitualsEnabled: true).first)
        XCTAssertTrue(sealed.isSealed)
        XCTAssertFalse(body(sealed).contains("What I said"))
        XCTAssertFalse(body(sealed).isEmpty)
    }

    func testVoiceKeepsItsWordsOnceBothWroteOrNothingIsSealed() throws {
        for container in [try library(partnerSealed: true, ownText: "Mine"), try library(partnerSealed: false)] {
            let shown = PartnerNotifier.sealingVoices([voice], in: container, coupleRitualsEnabled: true)
            XCTAssertEqual(shown, [voice])
        }
    }

    func testVoiceOfAPhotoNotHereYetShowsNoWords() throws {
        let container = try library(partnerSealed: false, withPhoto: false)
        XCTAssertEqual(PartnerNotifier.sealingVoices([voice], in: container, coupleRitualsEnabled: true), [voice.sealed])
    }

    func testOtherArrivalsAndTurnedOffRitualsStayAsTheyAre() throws {
        let container = try library(partnerSealed: true)
        let comment = SyncArrival(kind: .comment, recordID: "comment", memoryID: "mine", text: "Nice")
        XCTAssertEqual(PartnerNotifier.sealingVoices([comment], in: container, coupleRitualsEnabled: true), [comment])
        XCTAssertEqual(PartnerNotifier.sealingVoices([voice], in: container, coupleRitualsEnabled: false), [voice])
    }
}
