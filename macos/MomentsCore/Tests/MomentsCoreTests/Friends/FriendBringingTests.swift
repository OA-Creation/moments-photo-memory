import XCTest
@testable import MomentsCore

/// Anna brings what she wrote and took into a chapter that Ben shares.
@MainActor
final class FriendBringingTests: XCTestCase {
    private typealias Look = FriendPhotoMatcher.Look
    private static let zoneName = "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE"
    private let anna = "_anna", ben = "_ben"
    private let zone = FriendChapterZone(zoneName: zoneName, zoneOwnerName: "_ben", database: .sharedDatabase)!
    private let house = "00ff00ff00ff00ff", tree = "0f0f0f0f0f0f0f0f", lake = "3333333333333333"
    private var root: URL!
    private var server: FriendTestServer!
    private var cloud: FriendTestCloud!
    /// Ben's house, tree and lake.
    private var there: [FriendPhotoID] = []

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FriendBringingTests-\(UUID().uuidString)")
        server = FriendTestServer(owner: ben, members: [anna])
        there = FriendPhotoID.newGroup([time(10), time(20), time(30)], period: FriendRecordName.newRandom())
        server.send(.init(sender: ben, saves: there.map { .init(type: "PreviewAsset", name: $0.name, tag: nil, fields: [:]) } + [
            .init(type: "Trip", name: FriendRecordName.writer(account: anna, zoneName: Self.zoneName), tag: nil,
                  fields: ["name": .string(FriendWriting.admitted().stored)])
        ]))
        cloud = FriendTestCloud(server, me: anna)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func time(_ second: Int?) -> FriendPhotoTime { second.map { .taken("20261129T0800\($0)") } ?? .undated(added: nil) }

    private var looks: [FriendPhotoID: Look] {
        Dictionary(uniqueKeysWithValues: zip(there, [house, tree, lake]).map { ($0, Look(hash: $1, width: 4, height: 3)) })
    }

    private func own(_ id: String, _ second: Int?, _ hash: String?) -> FriendPhotoMatcher.Own {
        .init(libraryID: id, time: time(second), look: Look(hash: hash, width: 4, height: 3))
    }

    /// Her library has Ben's house and tree, and photos of her own.
    private var hers: [FriendPhotoMatcher.Own] {
        [own("house", 10, house), own("tree", 21, tree), own("mine", 40, "00000fffff00000f"), own("bens", 50, "f0000fffff0000f0")]
    }

    private func offer(
        _ texts: [String: String] = [:], isBringing: Bool = true, history: FriendChapterWords.AccountHistory = .yes
    ) throws -> FriendChapterWords {
        let photos = ["house", "tree", "mine", "bens"]
        func row(_ id: String, _ kind: FriendChapterWords.Kind) -> FriendChapterWords.Candidate {
            var row = FriendChapterWords.Candidate(id: "w-" + id, kind: kind)
            (row.text, row.createdAt) = (texts[id] ?? "About \(id)", Date(timeIntervalSince1970: 1))
            (row.authorAccountID, row.authorRaw) = ("local-me", "me")
            (row.isCurrent, row.isSealed, row.state, row.writing) = (true, false, .clear, .personal)
            return row
        }
        return try XCTUnwrap(FriendChapterWords(
            chapterID: "c", starterID: "local-me", onlyCurrentAccount: history,
            photos: photos.map { .init(id: $0, dayKey: nil, isOwn: $0 == "mine", recentlyDeleted: false) }, notePhotos: [:],
            candidates: photos.map { row($0, .memory($0)) } + [row("chapter", .chapter("c", sourceNoteID: nil))]
                + (texts["chapter2"] == nil ? [] : [row("chapter2", .chapter("c", sourceNoteID: nil))]), isBringing: isBringing
        ))
    }

    private func seen() async throws -> FriendWholeChapter {
        try await FriendChapterReader(zone: zone, account: anna, source: cloud).read()
    }

    private func start(_ offer: FriendChapterWords, _ own: [FriendPhotoMatcher.Own]) async throws -> FriendBringing {
        let chapter = try await seen().reading
        return try XCTUnwrap(FriendBringing(offer: offer, own: own, chapter: chapter, looks: looks))
    }

    private func send(_ step: FriendStep) async throws -> FriendPostOutcome {
        let sender = FriendSender(
            zone: zone, account: anna, journal: FriendJournal(root: root.appendingPathComponent("j"), accountID: anna),
            writing: MyWriting(root: root.appendingPathComponent("w"), accountID: anna), source: cloud, sink: cloud
        )
        return try await sender.send(step, seen: seen()) { _ in true }
    }

    private func photo(_ id: String, _ second: Int?) -> FriendStep.Photo {
        .init(libraryID: id, time: time(second), picture: SyncAssetRef(sha256: "h", byteCount: 1, pixelWidth: 4, pixelHeight: 3))
    }

    private func step(_ start: FriendBringing, _ offer: FriendChapterWords) -> FriendStep {
        FriendStep(photos: [photo("mine", 40)], offer: offer, ticked: start.ticked, places: start.places, notThere: start.notThere)
    }

    /// The partner's words under the partner's photos count only here.
    func testWordsUnderSomebodyElsesPhotoAreOnlyOfferedForBringing() throws {
        XCTAssertEqual(try offer().photos.map(\.words.count), [1, 1, 1, 1])
        let ordinary = try offer(isBringing: false)
        XCTAssertEqual(ordinary.photos.map(\.words.count), [0, 0, 1, 0])
        XCTAssertEqual(Set(ordinary.omissions.map(\.reason)), [.notOwnPhoto])
        // Unread or deleted photos count nowhere.
        for (isOwn, deleted, reason) in [
            (nil, false, .incomplete), (false, nil, .incomplete), (false, true, .recentlyDeleted)
        ] as [(Bool?, Bool?, FriendChapterWords.Reason)] {
            var row = FriendChapterWords.Candidate(id: "w", kind: .memory("p"))
            (row.text, row.createdAt, row.authorAccountID) = ("x", Date(), "local-me")
            (row.isCurrent, row.isSealed, row.state, row.writing) = (true, false, .clear, .personal)
            let words = FriendChapterWords(
                chapterID: "c", starterID: "local-me", onlyCurrentAccount: .yes,
                photos: [.init(id: "p", dayKey: nil, isOwn: isOwn, recentlyDeleted: deleted)], notePhotos: [:], candidates: [row],
                isBringing: true
            )
            XCTAssertEqual(words?.omissions.map(\.reason), [reason])
        }
    }

    func testOnlyWhatIsCertainIsFilledInAndGoesOut() async throws {
        let (offer, chapter) = (try offer(), try await seen().reading)
        let start = try XCTUnwrap(FriendBringing(offer: offer, own: hers, chapter: chapter, looks: looks))
        XCTAssertEqual(start.places, ["w-house": .photo(there[0])])
        XCTAssertEqual(start.ticked, ["w-house", "w-mine", "w-chapter"])
        XCTAssertEqual(start.newPhotos, ["mine"])
        XCTAssertEqual(start.asks, ["tree": [there[1]]], "It looks the same, but its time is another")
        XCTAssertEqual(start.withoutPlace, ["bens"])

        // The person says which photo it is, and puts the other text at the beginning.
        var step = step(start, offer)
        step.ticked = Set(["house", "tree", "mine", "bens", "chapter"].map { "w-" + $0 })
        step.places["w-tree"] = .photo(there[1])
        step.places["w-bens"] = .chapter
        let outcome = try await send(step)
        XCTAssertEqual(outcome, .added(notThereNow: []))
        XCTAssertEqual(cloud.sent.map(\.count), [7])
        let after = try await seen().reading
        XCTAssertEqual(after.photos.filter { $0.writer == anna }.map(\.id.time), [time(40)], "Only her own photo went along")
        let mine = try XCTUnwrap(after.photos.first { $0.writer == anna }?.id)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: after.entries.map { ($0.text, $0.place) }), [
            "About house": .photo(there[0]), "About tree": .photo(there[1]), "About mine": .photo(mine),
            "About bens": .chapter, "About chapter": .chapter
        ])
        // Nothing of her library leaves the device.
        for save in cloud.sent.joined() {
            let sent = save.name + save.fields.filter { $0.key != "text" }.map { "\($0.value)" }.joined()
            for id in ["house", "tree", "mine", "bens", "w-", house, tree] { XCTAssertFalse(sent.contains(id), "\(id) in \(save.name)") }
        }
    }

    func testBroughtAgainEverythingIsThereAlready() async throws {
        let offer = try offer()
        let first = try await start(offer, hers)
        _ = try await send(step(first, offer))
        let chapter = try await seen().reading
        var looks = looks
        looks[try XCTUnwrap(chapter.photos.first { $0.writer == anna }?.id)] = hers[2].look
        let again = try XCTUnwrap(FriendBringing(offer: offer, own: hers, chapter: chapter, looks: looks))
        XCTAssertEqual(again.alreadyThere, ["w-house", "w-mine", "w-chapter"])
        XCTAssertEqual(again.ticked, [])
        XCTAssertEqual(again.newPhotos, [], "Nor does her photo go twice")
    }

    /// Her photo was taken out again; the words stayed.
    func testWordsLeftWithoutTheirPhotoAreNotDoubledUnasked() async throws {
        let offer = try offer()
        let first = try await start(offer, hers)
        _ = try await send(step(first, offer))
        let chapter = try await seen().reading
        let photoName = try XCTUnwrap(chapter.photos.first { $0.writer == anna }?.id.name)
        server.send(.init(sender: anna, deletes: [photoName]))
        let again = try await start(offer, hers)
        XCTAssertEqual(again.newPhotos, ["mine"])
        XCTAssertEqual(again.maybeThere, ["w-mine"])
        XCTAssertEqual(again.ticked, [])
    }

    /// Her photo went and came back without its words. Those stand under the
    /// old one, and her library may say another time by now.
    func testWordsUnderAPhotoThatIsGoneAreAskedAboutWhateverTheTimes() async throws {
        let offer = try offer()
        _ = try await send(step(try await start(offer, hers), offer))
        let before = try await seen().reading
        server.send(.init(sender: anna, deletes: [try XCTUnwrap(before.photos.first { $0.writer == anna }?.id.name)]))
        var moved = hers
        moved[2].time = time(59)
        let corrected = try await start(offer, moved)
        XCTAssertFalse(corrected.ticked.contains("w-mine"))
        XCTAssertEqual(corrected.maybeThere, ["w-mine"])

        _ = try await send(FriendStep(photos: [photo("mine", 40)], offer: offer))
        let chapter = try await seen().reading
        var looks = looks
        looks[try XCTUnwrap(chapter.photos.first { $0.writer == anna }?.id)] = hers[2].look
        let again = try XCTUnwrap(FriendBringing(offer: offer, own: hers, chapter: chapter, looks: looks))
        XCTAssertFalse(again.ticked.contains("w-mine"))
        XCTAssertEqual(again.maybeThere, ["w-mine"])
        // The last gate says the same.
        do {
            _ = try await send(FriendStep(photos: [], offer: offer, ticked: ["w-mine"], places: again.places))
            XCTFail("sent")
        } catch { XCTAssertEqual(error as? FriendNotSent, .mayBeThere) }
    }

    /// Her photo is there, but nobody could look at it.
    func testAnUnseenPictureIsNeverCalledAnotherOne() async throws {
        let offer = try offer()
        _ = try await send(step(try await start(offer, hers), offer))
        var moved = hers
        moved[2].time = time(59)
        let start = try await start(offer, moved)
        XCTAssertEqual(start.newPhotos, [])
        XCTAssertNotNil(start.asks["mine"])
        XCTAssertFalse(start.ticked.contains("w-mine"))
    }

    /// The library keeps the look from before an edit.
    func testTwoUndatedPhotosAreAskedAboutHoweverTheyLook() async throws {
        let offer = try offer()
        var undated = hers
        undated[2].time = time(nil)
        var first = step(try await start(offer, undated), offer)
        first.photos = [photo("mine", nil)]
        _ = try await send(first)
        let chapter = try await seen().reading
        var looks = looks
        looks[try XCTUnwrap(chapter.photos.first { $0.writer == anna }?.id)] = Look(hash: lake, width: 4, height: 3)
        let again = try XCTUnwrap(FriendBringing(offer: offer, own: undated, chapter: chapter, looks: looks))
        XCTAssertEqual(again.newPhotos, [])
        XCTAssertFalse(again.ticked.contains("w-mine"))
        XCTAssertFalse(again.notThere.contains("w-mine"))
    }

    /// The same photo twice in her library, or a memory and its answer.
    func testTheSameWordsDontGoTwiceUnderOnePhoto() async throws {
        let offer = try offer(["house": "Nice", "tree": "Nice"])
        do {
            _ = try await send(FriendStep(
                photos: [], offer: offer, ticked: ["w-house", "w-tree"], places: ["w-house": .photo(there[0]), "w-tree": .photo(there[0])]
            ))
            XCTFail("sent")
        } catch { XCTAssertEqual(error as? FriendNotSent, .sameTwice) }
        let twice = try self.offer(["chapter": "Nice", "chapter2": "Nice"])
        let start = try await start(twice, hers)
        XCTAssertEqual(start.ticked.filter { $0.hasPrefix("w-chapter") }, ["w-chapter"])
    }

    /// Ben used this Mac before: his photos count as the library's own, too.
    func testInALibraryOfSomebodyElseNothingIsTicked() async throws {
        for history in [FriendChapterWords.AccountHistory.no, .unknown] {
            let start = try await start(try offer(history: history), hers)
            XCTAssertEqual(start.ticked, [])
            XCTAssertEqual(start.newPhotos, [])
            XCTAssertEqual(start.unsurePhotos, ["mine"])
        }
    }

    /// Her photo was compared with the one the words stand under.
    func testTheSameWordsUnderAnotherPhotoStillGo() async throws {
        let offer = try offer(["house": "Nice", "mine": "Nice"])
        let hers = [own("house", 10, house), own("mine", 40, "00000fffff00000f")]
        let start = try await start(offer, hers)
        var one = step(start, offer)
        (one.photos, one.ticked) = ([], ["w-house"])
        _ = try await send(one)
        let next = try await self.start(offer, hers)
        XCTAssertEqual(next.alreadyThere, ["w-house"])
        XCTAssertEqual(next.notThere, ["w-mine"])
        XCTAssertTrue(next.ticked.contains("w-mine"))
        var two = step(next, offer)
        (two.photos, two.ticked) = ([photo("mine", 40)], ["w-mine"])
        let outcome = try await send(two)
        XCTAssertEqual(outcome, .added(notThereNow: []))
    }

    func testSomebodyElsesPhotoAndWordsWithoutAPlaceNeverGo() async throws {
        let offer = try offer()
        for step in [
            FriendStep(photos: [photo("bens", 50)], offer: offer),
            FriendStep(photos: [photo("mine", 40)], offer: offer, ticked: ["w-bens"]),
            FriendStep(photos: [photo("mine", 40)], offer: offer, ticked: ["w-tree"])
        ] {
            do {
                _ = try await send(step)
                XCTFail("sent")
            } catch { XCTAssertEqual(error as? FriendNotSent, .notOffered) }
        }
        server.send(.init(sender: ben, deletes: [there[0].name]))
        do {
            _ = try await send(FriendStep(photos: [], offer: offer, ticked: ["w-house"], places: ["w-house": .photo(there[0])]))
            XCTFail("sent")
        } catch { XCTAssertEqual(error as? FriendNotSent, .photoGone) }
        XCTAssertEqual(cloud.sent.count, 0)
    }

    func testAPhotoNobodyComparedIsAskedAbout() async throws {
        let start = try await start(try offer(), [])
        XCTAssertEqual(start.asks, ["house": [], "tree": [], "mine": [], "bens": []])
        XCTAssertEqual(start.ticked, ["w-chapter"])
    }
}
