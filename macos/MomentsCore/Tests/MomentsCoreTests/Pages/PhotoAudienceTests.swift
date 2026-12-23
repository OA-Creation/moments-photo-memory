import Foundation
import XCTest
@testable import MomentsCore

/// The line under a photo never says "only you" while the other person may
/// see it, and says nothing when nothing is shared. All data is synthetic.
final class PhotoAudienceTests: XCTestCase {
    private func line(
        _ sharing: SyncStatusFacts.Sharing, _ words: WordsAudience, inZone: Bool?,
        chapterShared: Bool = false, sealed: Bool = false, mayBeInDaily: Bool = false
    ) -> PhotoAudience? {
        PhotoAudience.resolve(
            sharing: sharing, words: words, isPhotoInSharedZone: inZone,
            isChapterShared: chapterShared, areOwnWordsSealed: sealed, mayBeInDaily: mayBeInDaily,
            saysOnlyMe: true
        )
    }

    /// What the apps ask, without the switch the other tests turn on.
    func testTheAppsNeverSayOnlyYou() {
        for sharing in [SyncStatusFacts.Sharing.joined, .invited] {
            XCTAssertNil(PhotoAudience.resolve(
                sharing: sharing, words: .onlyMe, isPhotoInSharedZone: false,
                isChapterShared: false, areOwnWordsSealed: false, mayBeInDaily: false
            ))
            XCTAssertNil(PhotoAudience.whileWriting(
                sharing: sharing, words: .onlyMe, isPhotoInSharedZone: false, sendingTo: [], areOwnWordsSealed: false
            ))
        }
        func shared(_ sharing: SyncStatusFacts.Sharing, _ words: WordsAudience, sealed: Bool = false) -> PhotoAudience? {
            PhotoAudience.resolve(
                sharing: sharing, words: words, isPhotoInSharedZone: true,
                isChapterShared: true, areOwnWordsSealed: sealed, mayBeInDaily: false
            )
        }
        XCTAssertEqual(shared(.joined, .bothOfUs), .bothOfUs)
        XCTAssertEqual(shared(.joined, .bothOfUs, sealed: true), .wordsSealed)
        XCTAssertEqual(shared(.invited, .unsure), .afterJoining)
        XCTAssertEqual(PhotoAudience.whileWriting(
            sharing: .joined, words: .bothOfUs, isPhotoInSharedZone: true, sendingTo: [.couple], areOwnWordsSealed: false
        ), .bothOfUs)
    }

    func testASettledPhotoSaysWhoSeesIt() {
        XCTAssertEqual(line(.joined, .bothOfUs, inZone: true), .bothOfUs)
        XCTAssertEqual(line(.joined, .onlyMe, inZone: false), .onlyMe)
        XCTAssertEqual(line(.joined, .bothOfUs, inZone: true, sealed: true), .wordsSealed)
        XCTAssertEqual(line(.invited, .unsure, inZone: false, chapterShared: true), .afterJoining)
        XCTAssertEqual(line(.invited, .onlyMe, inZone: false), .onlyMe)
    }

    func testAPhotoOnItsWayInOrOutSaysNothing() {
        XCTAssertNil(line(.joined, .onlyMe, inZone: true), "taken out here, the other person may still see it")
        XCTAssertNil(line(.joined, .bothOfUs, inZone: false), "not sent yet")
        XCTAssertNil(line(.invited, .unsure, inZone: true), "its chapter is no longer chosen")
    }

    func testAPhotoThatMayBeInDailyIsNotOnlyYours() {
        XCTAssertNil(line(.joined, .onlyMe, inZone: false, mayBeInDaily: true))
        XCTAssertNil(line(.invited, .onlyMe, inZone: false, mayBeInDaily: true))
        XCTAssertEqual(line(.joined, .bothOfUs, inZone: true, mayBeInDaily: true), .bothOfUs)
    }

    func testNotKnowingSaysNothing() {
        for words in [WordsAudience.bothOfUs, .onlyMe, .unsure] {
            XCTAssertNil(line(.joined, words, inZone: nil, chapterShared: true))
            XCTAssertNil(line(.joining, words, inZone: false, chapterShared: true))
        }
        XCTAssertNil(line(.joined, .unsure, inZone: false, chapterShared: true))
    }

    func testWithoutSharingThereIsNoLine() {
        for words in [WordsAudience.bothOfUs, .onlyMe, .unsure] {
            XCTAssertNil(line(.none, words, inZone: false))
            XCTAssertNil(PhotoAudience.whileWriting(sharing: .none, words: words, isPhotoInSharedZone: false, sendingTo: [], areOwnWordsSealed: false, saysOnlyMe: true))
        }
    }

    func testWhileWritingItAgreesWithWhereTheWordsGo() {
        func writing(_ words: WordsAudience, _ to: [DailyRecipient], sealed: Bool = false, inZone: Bool? = nil) -> PhotoAudience? {
            PhotoAudience.whileWriting(
                sharing: .joined, words: words, isPhotoInSharedZone: inZone ?? (words == .bothOfUs),
                sendingTo: to, areOwnWordsSealed: sealed, saysOnlyMe: true
            )
        }
        XCTAssertNil(writing(.onlyMe, [], inZone: true), "the photo is still on its way out")
        XCTAssertEqual(writing(.onlyMe, []), .onlyMe)
        XCTAssertEqual(writing(.onlyMe, [.onlyMe]), .onlyMe)
        XCTAssertNil(writing(.onlyMe, [.couple]), "the send button would show the other person the words")
        XCTAssertEqual(writing(.bothOfUs, [.couple]), .bothOfUs)
        XCTAssertNil(writing(.bothOfUs, [.circle(id: "friends")]))
        XCTAssertNil(writing(.unsure, []))
        XCTAssertNil(writing(.bothOfUs, [], sealed: true))
    }
}
