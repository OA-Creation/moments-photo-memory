import XCTest
@testable import MomentsCore

/// Certain only if the second and the look agree and nothing else fits;
/// everything between that and "not there" is the person's to say.
final class FriendPhotoMatcherTests: XCTestCase {
    private typealias Look = FriendPhotoMatcher.Look
    private static let period = FriendRecordName.newRandom()
    private let house = "00ff00ff00ff00ff", houseAgain = "00ff00ff00ff00fe", tree = "0f0f0f0f0f0f0f0f"

    private func look(_ hash: String?, _ width: Int = 4000, _ height: Int = 3000) -> Look { Look(hash: hash, width: width, height: height) }

    private func own(_ id: String, _ second: Int?, _ look: Look) -> FriendPhotoMatcher.Own {
        .init(libraryID: id, time: Self.time(second), look: look)
    }

    private static func time(_ second: Int?) -> FriendPhotoTime { second.map { .taken("20261129T0800\($0)") } ?? .undated(added: nil) }

    /// The photos of a chapter; nil for one whose picture can't be opened.
    private func matches(
        _ own: [FriendPhotoMatcher.Own], _ there: [(second: Int?, look: Look?)], unread: Set<Int> = []
    ) -> (found: [String: FriendPhotoMatch], ids: [FriendPhotoID]) {
        let ids = FriendPhotoID.newGroup(there.map { Self.time($0.second) }, period: Self.period)
        let chapter = FriendChapterReading(
            records: ids.enumerated().map { index, id in
                .init(type: "PreviewAsset", name: id.name, creator: "_ben", modifier: "_ben", created: nil, fields: [:], isRead: !unread.contains(index))
            }, zoneName: "z", me: "_anna", starter: "_ben"
        )
        let looks = Dictionary(uniqueKeysWithValues: zip(ids, there).compactMap { id, item in item.look.map { (id, $0) } })
        return (FriendPhotoMatcher.matches(own, in: chapter, looks: looks), ids)
    }

    func testTheSameSecondAndTheSameLookAreSure() {
        // The copy in the chapter is smaller and was packed again.
        let (found, ids) = matches([own("a", 10, look(house))], [(10, look(houseAgain, 2048, 1536)), (11, look(house)), (12, nil)])
        XCTAssertEqual(found, ["a": .sure(ids[0])])
    }

    func testNeitherTheSecondNorTheLookIsEnoughAlone() {
        let second = matches([own("a", 10, look(house))], [(10, look(tree))])
        XCTAssertEqual(second.found, ["a": .ask([second.ids[0]])])
        // For example a corrected time, or another zone.
        let alike = matches([own("a", 10, look(house))], [(40, look(house)), (41, look(tree))])
        XCTAssertEqual(alike.found, ["a": .ask([alike.ids[0]])])
        // Cropped, or a plain picture.
        for (mine, there) in [(look(house), look(house, 1000, 1000)), (look("0000000000000001"), look("0000000000000001"))] {
            let other = matches([own("a", 10, mine)], [(10, there)])
            XCTAssertEqual(other.found, ["a": .ask([other.ids[0]])])
        }
    }

    func testTwoThatFitAreNeverGuessed() {
        // A burst in the chapter, and one in the library.
        let there = matches([own("a", 10, look(house))], [(10, look(tree)), (10, look(houseAgain)), (10, nil)])
        XCTAssertEqual(there.found, ["a": .ask([there.ids[1], there.ids[0], there.ids[2]])], "Best first")
        let mine = matches([own("a", 10, look(house)), own("b", 10, look(houseAgain))], [(10, look(house))])
        XCTAssertEqual(mine.found, ["a": .ask([mine.ids[0]]), "b": .ask([mine.ids[0]])])
        let twice = matches([own("a", 10, look(house)), own("a", 20, look(tree))], [(10, look(house))])
        XCTAssertEqual(twice.found, ["a": .ask([])])
    }

    func testWithoutADateTheLookOnlyAsks() {
        for (mine, there) in [(nil, 10), (10, nil), (nil, nil)] as [(Int?, Int?)] {
            let same = matches([own("a", mine, look(house))], [(there, look(house))])
            XCTAssertEqual(same.found, ["a": .ask([same.ids[0]])])
        }
        XCTAssertEqual(matches([own("a", nil, look(house))], [(10, look(tree))]).found, ["a": FriendPhotoMatch.none])
        XCTAssertEqual(matches([own("a", 10, look(house))], [(nil, look(tree))]).found, ["a": FriendPhotoMatch.none])
        // The library keeps the look from before an edit.
        let neither = matches([own("a", nil, look(house))], [(nil, look(tree))])
        XCTAssertEqual(neither.found, ["a": .ask([neither.ids[0]])])
        // An undated double beside the one that fits.
        let double = matches([own("a", 10, look(house))], [(10, look(house)), (nil, look(house))])
        XCTAssertEqual(double.found, ["a": .ask(double.ids)])
    }

    func testWhatCouldNotBeSeenIsNotCalledMissing() {
        let hidden = matches([own("a", 10, look(house))], [(10, nil)], unread: [0])
        XCTAssertEqual(hidden.found, ["a": .ask([])], "It can't be shown for choosing")
        let beside = matches([own("a", 10, look(house))], [(10, look(house)), (10, nil)], unread: [1])
        XCTAssertEqual(beside.found, ["a": .ask([beside.ids[0]])])
        for mine in [look(nil), look("no hash")] {
            let blind = matches([own("a", 10, mine)], [(20, look(house))])
            XCTAssertEqual(blind.found, ["a": .ask([blind.ids[0]])])
        }
        // Its time may have been corrected in the library since.
        let unopened = matches([own("a", 10, look(house))], [(20, look(tree)), (30, nil)])
        XCTAssertEqual(unopened.found, ["a": .ask([unopened.ids[1]])])
        XCTAssertEqual(matches([own("a", 10, look(house))], [(30, nil)], unread: [0]).found, ["a": .ask([])])
    }

    /// A photo whose name nobody can read may be any. It doesn't take away
    /// what is certain about another one.
    func testAPhotoWithADamagedNameIsNotOverlooked() {
        let id = FriendPhotoID.newGroup([Self.time(10)], period: Self.period)[0]
        func chapter(_ names: [String]) -> FriendChapterReading {
            .init(records: names.map {
                .init(type: "PreviewAsset", name: $0, creator: "_ben", modifier: "_ben", created: nil, fields: [:])
            }, zoneName: "z", me: "_anna", starter: "_ben")
        }
        let mine = [own("a", 10, look(house))]
        XCTAssertEqual(FriendPhotoMatcher.matches(mine, in: chapter(["odd"]), looks: [:]), ["a": .ask([])])
        XCTAssertEqual(FriendPhotoMatcher.matches(mine, in: chapter(["odd", id.name]), looks: [id: look(house)]), ["a": .sure(id)])
    }

    func testAnotherPhotoIsNotThere() {
        XCTAssertEqual(matches([own("a", 10, look(house))], [(20, look(tree))]).found, ["a": FriendPhotoMatch.none])
        XCTAssertEqual(matches([own("a", 10, look(nil))], []).found, ["a": FriendPhotoMatch.none])
    }
}
