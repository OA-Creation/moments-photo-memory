import XCTest
@testable import MomentsCore

/// Photos and their words go into a chapter together or not at all, and words
/// only while the offer the person saw is still the same.
@MainActor
final class FriendStepTests: XCTestCase {
    private static let zoneName = "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE"
    private let anna = "_anna"
    private let zone = FriendChapterZone(zoneName: zoneName, zoneOwnerName: "_anna", database: .privateDatabase)!
    private var record: String { FriendRecordName.writer(account: anna, zoneName: Self.zoneName) }
    private var root: URL!
    private var server: FriendTestServer!
    private var cloud: FriendTestCloud!
    private var journal: FriendJournal!
    private var writing: MyWriting!
    private var checks = 0

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FriendStepTests-\(UUID().uuidString)")
        server = FriendTestServer(owner: anna, members: [])
        server.send(.init(sender: anna, saves: [
            .init(type: "Trip", name: record, tag: nil, fields: ["name": .string(FriendWriting.admitted().stored)])
        ]))
        cloud = FriendTestCloud(server, me: anna)
        open()
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    /// Also again, as after the app was killed.
    private func open() {
        journal = FriendJournal(root: root.appendingPathComponent("journal"), accountID: anna)
        writing = MyWriting(root: root.appendingPathComponent("words"), accountID: anna)
    }

    private func sender() -> FriendSender<FriendTestCloud, FriendTestCloud> {
        FriendSender(zone: zone, account: anna, journal: journal, writing: writing, source: cloud, sink: cloud)
    }

    private func seen() async throws -> FriendWholeChapter {
        try await FriendChapterReader(zone: zone, account: anna, source: cloud).read()
    }

    /// Two photos with words of their own, one of them with an answer, and a
    /// text about the chapter.
    private func offer(_ texts: [String: String] = [:]) throws -> FriendChapterWords {
        func row(_ id: String, _ kind: FriendChapterWords.Kind, at time: Double) -> FriendChapterWords.Candidate {
            var row = FriendChapterWords.Candidate(id: id, kind: kind)
            row.text = texts[id] ?? "Text \(id)"
            row.createdAt = Date(timeIntervalSince1970: time)
            row.authorAccountID = "me"
            row.authorRaw = "me"
            (row.isCurrent, row.isSealed, row.state, row.writing) = (true, false, .clear, .personal)
            return row
        }
        return try XCTUnwrap(FriendChapterWords(
            chapterID: "c", starterID: "me", onlyCurrentAccount: .yes,
            photos: ["p1", "p2"].map { .init(id: $0, dayKey: nil, isOwn: true, recentlyDeleted: false) }, notePhotos: [:],
            candidates: [
                row("m1", .memory("p1"), at: 1), row("a1", .comment(memoryID: "m1", parentID: nil), at: 2),
                row("m2", .memory("p2"), at: 3), row("c1", .chapter("c", sourceNoteID: nil), at: 4)
            ]
        ))
    }

    private func photo(_ id: String?, _ time: String?, bytes: Int = 1) -> FriendStep.Photo {
        .init(
            libraryID: id, time: time.map { .taken("20261129T0\($0)0000") } ?? .undated(added: "20261230T100000"),
            picture: SyncAssetRef(sha256: id ?? "none", byteCount: bytes, pixelWidth: 1, pixelHeight: 1)
        )
    }

    private var both: [FriendStep.Photo] { [photo("p1", "8"), photo("p2", "9")] }

    private func step(_ ticked: Set<String> = ["m1", "a1", "m2", "c1"], texts: [String: String] = [:]) throws -> FriendStep {
        FriendStep(photos: both, offer: try offer(texts), ticked: ticked)
    }

    private func send(_ step: FriendStep, isStill: Bool = true) async throws -> FriendPostOutcome {
        try await sender().send(step, seen: seen()) { _ in
            self.checks += 1
            return isStill
        }
    }

    private func assertNotSent(_ step: FriendStep, _ expected: FriendNotSent, isStill: Bool = true, line: UInt = #line) async throws {
        let before = cloud.sent.count
        do {
            _ = try await send(step, isStill: isStill)
            XCTFail("sent", line: line)
        } catch { XCTAssertEqual(error as? FriendNotSent, expected, line: line) }
        XCTAssertEqual(cloud.sent.count, before, line: line)
        XCTAssertEqual(try journal.contents().actions, [], line: line)
    }

    private func texts() async throws -> [String] { try await seen().reading.entries.map(\.text).sorted() }

    func testPhotosAndTickedWordsLandInOneRequestAtTheirPlaces() async throws {
        let outcome = try await send(step(["m1", "a1", "c1"]))
        XCTAssertEqual(outcome, .added(notThereNow: []))
        XCTAssertEqual(cloud.sent.map(\.count), [6])
        let chapter = try await seen().reading
        XCTAssertEqual(chapter.photos.map(\.id.time), [.taken("20261129T080000"), .taken("20261129T090000")])
        let first = try XCTUnwrap(chapter.photos.first?.id)
        let places = Dictionary(uniqueKeysWithValues: chapter.entries.map { ($0.text, $0.place) })
        XCTAssertEqual(places, ["Text m1": .photo(first), "Text a1": .photo(first), "Text c1": .chapter], "m2 wasn't ticked")
        // No ID of the library leaves the device.
        let sent = cloud.sent.joined().map { "\($0.name) \($0.fields.filter { $0.key != "text" && $0.key != "preview" })" }.joined()
        for id in ["p1", "p2", "m1", "a1", "c1"] { XCTAssertFalse(sent.contains("\"\(id)\""), id) }
    }

    func testAnOfferThatChangedSendsNothingAndPhotosAloneNeedNone() async throws {
        try await assertNotSent(step(), .wordsChanged, isStill: false)
        XCTAssertEqual(try writing.contents().entries, [])
        checks = 0
        let outcome = try await send(step([]), isStill: false)
        XCTAssertEqual(outcome, .added(notThereNow: []))
        XCTAssertEqual(checks, 0)
    }

    /// Whatever the library says a moment later is too late: so nothing else
    /// gets a turn between the yes and the request.
    func testNothingWaitsBetweenTheYesAndTheRequest() async throws {
        let (step, seen) = (try step(), try await seen())
        var sentByNextTurn: Int?
        var turn: Task<Void, Never>?
        _ = try await sender().send(step, seen: seen) { _ in
            turn = Task { @MainActor in sentByNextTurn = self.cloud.sent.count }
            return true
        }
        await turn?.value
        XCTAssertEqual(sentByNextTurn, 1)
    }

    func testCallingOffDuringTheCheckSendsNothing() async throws {
        let (step, seen, sender) = (try step(), try await seen(), sender())
        for answer in [true, false] {
            do {
                _ = try await Task {
                    try await sender.send(step, seen: seen) { _ in
                        withUnsafeCurrentTask { $0?.cancel() }
                        return answer
                    }
                }.value
                XCTFail("sent")
            } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        }
        XCTAssertEqual(cloud.sent.count, 0)
        XCTAssertEqual(try journal.contents().actions, [])
    }

    func testAnAccountThatChangesDuringTheCheckSendsNothing() async throws {
        let (step, seen) = (try step(), try await seen())
        do {
            _ = try await sender().send(step, seen: seen) { _ in
                self.journal.close()
                return true
            }
            XCTFail("sent")
        } catch { XCTAssertEqual(error as? FriendJournal.Trouble, .closed) }
        XCTAssertEqual(cloud.sent.count, 0)
    }

    func testAfterAKillTheStepIsFoundWholeOrNeverLands() async throws {
        for landed in [true, false] {
            // No answer, and then no answer to the settling either.
            cloud.deliveries = [landed ? .answerLost : .held, .never]
            let outcome = try await send(step(texts: ["m1": "\(landed)", "a1": "a\(landed)", "m2": "b\(landed)", "c1": "c\(landed)"]))
            XCTAssertEqual(outcome, .notKnown(mayStillAppear: true, why: .wait(seconds: 0)))
            open()
            // Nothing new goes out before that one is finished.
            do {
                _ = try await send(step([]))
                XCTFail("sent")
            } catch { XCTAssertEqual(error as? FriendJournal.Trouble, .busy) }
            let action = try XCTUnwrap(journal.contents().actions.first)
            let later = await sender().finish(action)
            XCTAssertEqual(later, landed ? .added(notThereNow: []) : .notThere(wasNever: true, why: nil))
            for ticket in cloud.tickets { server.arrive(ticket) }
        }
        let chapter = try await seen().reading
        XCTAssertEqual(chapter.photos.count, 2)
        XCTAssertEqual(Set(chapter.entries.map(\.text)), ["true", "atrue", "btrue", "ctrue"])
    }

    func testAnotherTryHasNewPhotoNamesAndKeepsTheWordsOnce() async throws {
        cloud.deliveries = [.never]
        let first = try await send(step())
        XCTAssertEqual(first, .notThere(wasNever: true, why: .wait(seconds: 0)))
        let second = try await send(step())
        XCTAssertEqual(second, .added(notThereNow: []))
        let photos = cloud.sent.joined().filter { $0.type == "PreviewAsset" }.map(\.name)
        XCTAssertEqual(Set(photos).count, 4)
        let kept = try writing.contents().entries
        XCTAssertEqual(kept.count, 4)
        XCTAssertEqual(Set(kept.map { $0.submissions.map(\.outcome) }), [[.notAdded, .added]])
    }

    // MARK: Words that are there already

    func testOnesOwnSameWordsAreShownAsThereAndNotDoubled() async throws {
        _ = try await send(step(["m1", "c1"]))
        let chapter = try await seen().reading
        // Its photo may be the same one, by whatever time: only the person knows.
        XCTAssertEqual(try step().standing(in: chapter), .init(already: ["c1"], maybe: ["m1"]))
        try await assertNotSent(step(["m1"]), .mayBeThere)
        var placed = try step(["m1"])
        placed.photos = []
        placed.places = ["m1": .photo(try XCTUnwrap(chapter.photos.first?.id))]
        XCTAssertEqual(placed.standing(in: chapter), .init(already: ["m1", "c1"], maybe: []))
        try await assertNotSent(placed, .alreadyThere)
        try await assertNotSent(step(["m2", "c1"]), .alreadyThere)
        _ = try await send(step(["m2"]))
        let texts = try await texts()
        XCTAssertEqual(texts, ["Text c1", "Text m1", "Text m2"])
    }

    func testTheSameWordsUnderAnotherPhotoOrBySomebodyElseAreNotThere() async throws {
        let same = ["m1": "Nice", "m2": "Nice", "c1": "Nice"]
        _ = try await send(FriendStep(photos: [both[0]], offer: offer(same), ticked: ["m1"]))
        server.add("_bert")
        server.send(.init(sender: "_bert", saves: [
            .init(type: "Memory", name: FriendRecordName.newEntry(), tag: nil, fields: ["text": .string("Text c1")])
        ]))
        let chapter = try await seen().reading
        XCTAssertEqual(try step(texts: same).standing(in: chapter), .init(already: [], maybe: ["m1", "m2", "c1"]))
        XCTAssertEqual(try step().standing(in: chapter), .init())
        // The person says that it is another one.
        var other = FriendStep(photos: [both[1]], offer: try offer(same), ticked: ["m2"])
        try await assertNotSent(other, .mayBeThere)
        other.notThere = ["m2"]
        let outcome = try await send(other)
        XCTAssertEqual(outcome, .added(notThereNow: []))
    }

    func testWhatCouldNotBeReadStopsTheWordsOnly() async throws {
        _ = try await send(step(["c1"]))
        cloud.unread = [try XCTUnwrap(cloud.sent[0].first { $0.type == "Memory" }?.name)]
        cloud.unreadHaveNoCreator = true
        let chapter = try await seen().reading
        XCTAssertNil(try step().standing(in: chapter))
        try await assertNotSent(step(["m2"]), .unread)
        let outcome = try await send(step([]))
        XCTAssertEqual(outcome, .added(notThereNow: []))
    }

    // MARK: What doesn't go

    func testWordsGoOnlyWithTheirPhotoAndOnlyIfOffered() async throws {
        let offer = try offer()
        try await assertNotSent(FriendStep(photos: [both[0]], offer: offer, ticked: ["m1", "m2"]), .notOffered)
        try await assertNotSent(FriendStep(photos: both, offer: offer, ticked: ["m1", "other"]), .notOffered)
        try await assertNotSent(FriendStep(photos: both, ticked: ["m1"]), .notOffered)
        try await assertNotSent(FriendStep(photos: [photo(nil, "8")], offer: offer, ticked: ["m1"]), .notOffered)
        try await assertNotSent(FriendStep(photos: [both[0], both[0]], offer: offer), .sameTwice)
        try await assertNotSent(FriendStep(photos: [], offer: offer), .empty)
        XCTAssertEqual(checks, 0, "Nothing is read again for what can't go")
    }

    func testMoreThanWasMeasuredDoesNotGo() async throws {
        let most = FriendPostLimit.measured
        let many = (0..<most.photos).map { _ in photo(nil, "8") }
        try await assertNotSent(FriendStep(photos: many + [photo(nil, "9")]), .tooMany)
        try await assertNotSent(FriendStep(photos: [photo(nil, "8", bytes: most.bytes), photo(nil, "9")]), .tooMany)
        XCTAssertTrue(most.allows([photo(nil, "8", bytes: most.bytes).picture]))
        let outcome = try await send(FriendStep(photos: many))
        XCTAssertEqual(outcome, .added(notThereNow: []))
    }

    func testTooLargeForICloudNeverLands() async throws {
        let (step, seen) = (try step(), try await seen())
        cloud.deliveries = [.never]
        cloud.answering = { _ in FriendAnswer(records: [:], whole: .tooLarge) }
        let outcome = try await sender().send(step, seen: seen) { _ in true }
        XCTAssertEqual(outcome, .notThere(wasNever: true, why: .tooLarge))
        let texts = try await texts()
        XCTAssertEqual(texts, [])
        XCTAssertFalse(outcome.isStorageFull)
    }

    /// Whether iCloud still lets the small settling through, or not.
    func testAFullStorageIsOnePlainAnswer() async throws {
        server.isStorageFull = true
        let stuck = try await send(step())
        XCTAssertTrue(stuck.isStorageFull, "\(stuck)")
        let again = await sender().finish(try XCTUnwrap(journal.contents().actions.first))
        XCTAssertTrue(again.isStorageFull, "\(again)")
        XCTAssertEqual(cloud.sent.map(\.count), [7, 1, 1], "The contents went out once")

        server.isStorageFull = false
        let cleared = await sender().finish(try XCTUnwrap(journal.contents().actions.first))
        XCTAssertEqual(cleared, .notThere(wasNever: true, why: nil))
        server.isStorageFull = true
        cloud.meanwhile = { [server] in server?.isStorageFull = false }
        let settled = try await send(step())
        XCTAssertEqual(settled, .notThere(wasNever: true, why: .storageFull))
        XCTAssertTrue(settled.isStorageFull)
        XCTAssertFalse(FriendPostOutcome.added(notThereNow: []).isStorageFull)
    }
}
