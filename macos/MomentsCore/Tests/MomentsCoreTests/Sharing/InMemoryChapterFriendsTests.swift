import Foundation
import XCTest
@testable import MomentsCore

/// The stand-in must behave as the interface says, or pages are built on it wrongly.
@MainActor
final class InMemoryChapterFriendsTests: XCTestCase {
    private func thrown(_ body: () async throws -> Void) async -> ChapterFriendsError? {
        do { try await body(); return nil } catch { return error as? ChapterFriendsError }
    }

    func testOfflineKeepsActsAndRefusesDirectOnes() async throws {
        let friends = InMemoryChapterFriends()
        let mine = InMemoryChapterFriends.mine.id
        friends.isOffline = true
        let taken = try await friends.takeOut(photoIDs: ["hike-1"], from: mine)
        let written = try await friends.write("Hello", on: nil, in: mine)
        XCTAssertEqual([taken, written], [.waiting, .waiting])
        XCTAssertEqual(friends.chapters[0].photos[0].delivery, .notRemovedYet)
        let error = await thrown { try await friends.remove(personID: "ben", from: mine) }
        XCTAssertEqual(error, .offline)
        XCTAssertTrue(friends.chapters[0].people.contains { $0.id == "ben" })
        friends.isOffline = false
        try await friends.refresh()
        XCTAssertFalse(friends.chapters[0].photos.contains { $0.id == "hike-1" })
        XCTAssertEqual(friends.chapters[0].words.last?.delivery, .confirmed)
    }

    func testOnlyOnesOwnWordsAndChapters() async throws {
        let friends = InMemoryChapterFriends()
        let theirs = InMemoryChapterFriends.fromAFriend.id
        let edit = await thrown { _ = try await friends.edit(wordsID: "cake-a", to: "x", in: theirs) }
        let stop = await thrown { _ = try await friends.stop(theirs) }
        let leave = await thrown { try await friends.leave(InMemoryChapterFriends.mine.id) }
        XCTAssertEqual([edit, stop, leave], [.notAllowed, .notAllowed, .notAllowed])
        let onNothing = await thrown { _ = try await friends.write("x", on: "taken-out", in: theirs) }
        let deleted = await thrown { _ = try await friends.edit(wordsID: "deleted", to: "x", in: theirs) }
        XCTAssertEqual([onNothing, deleted], [.gone, .gone])
        try await friends.leave(theirs)
        let gone = await thrown { _ = try await friends.write("x", on: nil, in: theirs) }
        XCTAssertEqual(gone, .ended)
    }

    func testSharingWhatTheOfferShows() async throws {
        let friends = InMemoryChapterFriends(chapters: [])
        let chapter = InMemoryChapterFriends.offeredChapterID
        let offer = try await friends.offer(chapterID: chapter)
        let shared = try await friends.share(chapterID: chapter, name: offer.name, photoIDs: offer.photoIDs, chapterWordIDs: offer.chapterWords.map(\.id))
        XCTAssertEqual(friends.chapters[0].photos.compactMap(\.libraryID), offer.photoIDs)
        XCTAssertEqual(friends.chapters[0].words.map(\.text), offer.chapterWords.map(\.text))
        let again = await thrown { _ = try await friends.share(chapterID: chapter, name: "x", photoIDs: [], chapterWordIDs: []) }
        XCTAssertEqual(again, .alreadyShared)
        let link = try await friends.invite(to: shared.id)
        let joined = try await friends.join(link)
        XCTAssertEqual(joined, InMemoryChapterFriends.fromAFriend.id)
    }
}
