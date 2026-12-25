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

    /// The person's Mac sends a finished version of the memory that was on the
    /// photo before; on a photo without one, the Mac's memory is its own record.
    @discardableResult
    private func arrive(_ text: String, on photoID: String) throws -> Memory {
        let photo: MediaItem = try item(photoID)
        if photoID == written, let own = photo.ownMemory {
            own.text = text
            own.updatedAt = .now
            own.revision += 1
            try context.save()
            return own
        }
        let memory = Memory(text: text, author: .me, authorAccountID: MomentsAccount.localID,
                            updatedBy: MomentsAccount.localID, mediaItem: photo)
        memory.updatedAt = Date.now.addingTimeInterval(1)
        context.insert(memory)
        try context.save()
        return memory
    }

    /// Every memory on the photo that is the person's own, and the number of
    /// earlier versions kept.
    private func expect(_ texts: [String], revisions: Int = 0, on photoID: String, line: UInt = #line) throws {
        let own: [Memory] = try item(photoID).memories.filter { AuthorNames.isLocal($0.authorAccountID) }
        XCTAssertEqual(own.map(\.text), texts, line: line)
        XCTAssertEqual(own.reduce(0) { $0 + $1.revisions.count }, revisions, line: line)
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

    /// The Mac's memory is a second record. The remark's own record goes, with
    /// or without another pause that wrote over the Mac's.
    func testTheRemarksOwnRecordGoesWhenTheMacsMemoryArrives() throws {
        for pausesAgain in [false, true] {
            pause(with: "Remar", on: blank)
            let arrived: Memory = try arrive("Finished on the Mac", on: blank)
            if pausesAgain { pause(with: "Remark for Daily", on: blank) }
            sendToDaily(blank)
            try expect(["Finished on the Mac"], on: blank)
            context.delete(arrived)
            try context.save()
        }
    }

    /// Sync writes the phone's own words back with another time and revision.
    /// They are not a version from elsewhere.
    func testAnEchoOfTheRemarkIsNotPutBack() throws {
        let own: Memory = try XCTUnwrap(item(written).ownMemory)
        let before: String = own.text
        let kept: Int = own.revisions.count
        pause(with: "Remar", on: written)
        own.updatedAt = own.updatedAt.addingTimeInterval(0.001)
        own.revision += 1
        try context.save()
        pause(with: "Remark for Daily", on: written)
        sendToDaily(written)
        try expect([before], revisions: kept, on: written)
    }

    /// Two versions arrive around the pauses: the newest stays, and no part of
    /// the remark is left among the earlier versions.
    func testNoPartOfTheRemarkStaysAmongEarlierVersions() throws {
        let kept: Int = try XCTUnwrap(item(written).ownMemory).revisions.count
        session.actions.beginWriting(for: written)
        try arrive("First from the Mac", on: written)
        pause(with: "Remar", on: written)
        pause(with: "Remark for", on: written)
        try arrive("Second from the Mac", on: written)
        sendToDaily(written)
        try expect(["Second from the Mac"], revisions: kept, on: written)
    }

    /// The person clears the box and switches to another app. iOS may end
    /// Moments there, so the memory must be whole in the library by then.
    func testAnotherAppWithAClearedBoxKeepsTheMemory() throws {
        let own: Memory = try XCTUnwrap(item(written).ownMemory)
        let before: String = own.text
        let kept: Int = own.revisions.count
        pause(with: "Remar", on: written)
        session.actions.updateDraft("", for: written)
        XCTAssertTrue(session.actions.commitForBackground(for: written))
        XCTAssertTrue(session.actions.isWriting(photoID: written))
        try expect([before], revisions: kept, on: written)
        pause(with: "Remark for Daily", on: written)
        sendToDaily(written)
        try expect([before], revisions: kept, on: written)
        // Without a send, leaving the empty box deletes the memory as before.
        pause(with: "", on: written)
        XCTAssertTrue(session.actions.commitForBackground(for: written))
        XCTAssertTrue(session.actions.leaveWriting(for: written))
        try expect([], on: written)
    }

    /// "Reveal together" on a memory that has just arrived does not make it
    /// the sitting's own.
    func testSealingAnArrivedMemoryDoesNotLoseIt() throws {
        session.actions.beginWriting(for: blank)
        try arrive("Finished on the Mac", on: blank)
        session.actions.setOwnMemorySealed(true, for: blank)
        pause(with: "Remark for Daily", on: blank)
        sendToDaily(blank)
        try expect(["Finished on the Mac"], on: blank)
    }

    /// Words that arrived after the box was cleared were never seen.
    func testLeavingAClearedBoxKeepsWordsThatCameLater() throws {
        pause(with: "", on: written)
        try arrive("Finished on the Mac", on: written)
        XCTAssertTrue(session.actions.leaveWriting(for: written))
        XCTAssertEqual(try item(written).ownMemory?.text, "Finished on the Mac")
    }
}
