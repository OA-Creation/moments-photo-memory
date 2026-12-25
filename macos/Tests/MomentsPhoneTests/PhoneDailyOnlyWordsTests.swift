import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

/// A remark sent only to Daily leaves the photo's memory as it was, also when
/// a pause in typing saved it, and when a newer version came meanwhile.
@MainActor
final class PhoneDailyOnlyWordsTests: XCTestCase {
    private var session: PhoneSession!
    /// A photo with a memory, and one without.
    private let written = "D0031"
    private let blank = "D0028"

    override func setUp() async throws {
        session = try PhoneSession.openInMemory(scenario: .threeChapters, autosaveDelay: .seconds(60))
    }

    override func tearDown() async throws {
        session = nil
    }

    private var context: ModelContext { session.container.mainContext }

    private func item(_ photoID: String) throws -> MediaItem {
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == photoID })
        return try XCTUnwrap(context.fetch(descriptor).first)
    }

    /// The person types and pauses, which saves.
    private func pause(with text: String, on photoID: String) {
        session.actions.updateDraft(text, for: photoID)
        XCTAssertTrue(session.actions.saveDraft(for: photoID))
    }

    /// The person's Mac sends a finished version of the memory.
    private func arrive(_ text: String, on photoID: String) throws {
        let photo: MediaItem = try item(photoID)
        if let own = photo.ownMemory {
            own.text = text
            own.updatedAt = .now
            own.revision += 1
        } else {
            context.insert(Memory(text: text, author: .me, authorAccountID: MomentsAccount.localID,
                                  updatedBy: MomentsAccount.localID, mediaItem: photo))
        }
        try context.save()
    }

    private func sendToDaily(_ photoID: String) {
        session.actions.discardWritingForDailyQuickSend(for: photoID)
    }

    /// It came between two pauses, so the second one wrote over it.
    func testANewerVersionThatAPauseWroteOverComesBack() throws {
        for photoID in [written, blank] {
            session.actions.beginWriting(for: photoID)
            session.actions.updateDraft("Remar", for: photoID)
            try arrive("Finished on the Mac", on: photoID)
            pause(with: "Remark for Daily", on: photoID)
            XCTAssertEqual(try item(photoID).ownMemory?.text, "Remark for Daily")
            sendToDaily(photoID)
            XCTAssertEqual(try item(photoID).ownMemory?.text, "Finished on the Mac")
        }
    }

    /// It came after the last pause, so it is in the library already.
    func testANewerVersionAfterTheLastPauseStays() throws {
        for photoID in [written, blank] {
            pause(with: "Remark for Daily", on: photoID)
            try arrive("Finished on the Mac", on: photoID)
            sendToDaily(photoID)
            XCTAssertEqual(try item(photoID).ownMemory?.text, "Finished on the Mac")
        }
    }

    /// The box holds the memory's words. The person clears it, thinks for a
    /// moment, and sends the photo with other words or with none.
    func testClearingTheBoxForARemarkKeepsTheMemory() throws {
        let own: Memory = try XCTUnwrap(item(written).ownMemory)
        let id: String = own.id
        let before: String = own.text
        for remark in ["Remark for Daily", ""] {
            pause(with: "", on: written)
            if !remark.isEmpty { pause(with: remark, on: written) }
            sendToDaily(written)
            XCTAssertEqual(try item(written).ownMemory?.id, id)
            XCTAssertEqual(try item(written).ownMemory?.text, before)
        }
    }

    /// The memory was deleted on the Mac while the remark was typed: the
    /// remark must not become a new one.
    func testARemarkDoesNotReplaceAMemoryDeletedElsewhere() throws {
        pause(with: "Remar", on: written)
        context.delete(try XCTUnwrap(item(written).ownMemory))
        try context.save()
        pause(with: "Remark for Daily", on: written)
        sendToDaily(written)
        XCTAssertNil(try item(written).ownMemory)
    }

    /// Clearing a memory and leaving still deletes it.
    func testLeavingAClearedBoxStillDeletesTheMemory() throws {
        pause(with: "", on: written)
        XCTAssertNotNil(try item(written).ownMemory)
        XCTAssertTrue(session.actions.leaveWriting(for: written))
        XCTAssertNil(try item(written).ownMemory)
    }
}
