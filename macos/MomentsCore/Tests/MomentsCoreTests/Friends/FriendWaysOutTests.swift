import XCTest
@testable import MomentsCore

/// Made-up content with marks in it goes through the real code, and then the
/// marks are looked for: on the whole disk, and in all that friends get.
@MainActor
final class FriendWaysOutTests: FriendPeopleTestCase {
    /// What others put into the chapter, and what iCloud says of them.
    private let theirs = ["MARKtitle", "MARKtheirwords", "MARKtheirname", "MARKlinktoken"]
    private let mine = "MARKmywords"
    private var guest: FriendTestCloud!
    /// As the app's own folder, with the library in it.
    private var library: URL { root.appendingPathComponent("Application Support/Moments") }
    private var notes: FriendJournal!
    private var words: MyWriting!
    private var requests: FriendRequestNotes!
    private var stay: FriendStayModel!
    private var page: FriendReadingModel!

    override func setUp() async throws {
        try await super.setUp()
        guest = FriendTestCloud(server, me: anna)
        server.send(.init(sender: starter, saves: [
            .init(type: "Trip", name: "chapter1", tag: nil, fields: ["name": .string("MARKtitle")]),
            .init(type: "Memory", name: FriendRecordName.newEntry(), tag: nil, fields: ["text": .string("MARKtheirwords")])
        ]))
        try await post(starter, photos: 2)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        start(as: anna)
    }

    /// The app starts with this account, with the folders of the real one.
    private func start(as account: String) {
        notes = FriendJournal(root: FriendJournal.root(besideLibrary: library), accountID: account)
        words = MyWriting(root: MyWriting.root(besideLibrary: library), accountID: account, memory: MyWritingMemory())
        requests = FriendRequestNotes(root: FriendRequestNotes.root(besideLibrary: library), accountID: account)
    }

    private func signOut() {
        page?.close(forgetting: true)
        stay?.close()
        notes.close()
        words.close()
        requests.close()
    }

    private func sender() -> FriendSender<FriendTestCloud, FriendTestCloud> {
        FriendSender(zone: zone(anna), account: anna, journal: notes, writing: words, source: guest, sink: guest)
    }

    private func openPage() async throws {
        let zone = zone(anna), guest = guest!, anna = anna
        stay = FriendStayModel(door: FriendDeparture(zone: zone, account: anna, journal: notes, source: guest, sink: guest), words: sender())
        page = FriendReadingModel(
            card: FriendShelfCard(
                zone: zone, title: "MARKtitle", photos: 2, cover: nil, people: [.init(name: "MARKtheirname", isMe: false)], isMine: false, someoneAsks: false
            ),
            tools: FriendReadingTools(
                read: { [stay] in
                    let chapter = try await FriendChapterReader(zone: zone, account: anna, source: guest).read()
                    stay?.saw(chapter)
                    return chapter.reading
                },
                names: { [starter] in [starter: "MARKtheirname"] }, picture: { _ in nil }, keepOnly: { _ in }, close: {}, sender: sender(), stay: stay,
                list: { FriendList(starter: "MARKtheirname", members: []) }
            )
        )
        await page.refresh()
        await page.loadList()
        try await wait(until: "the chapter is shown with its names") { self.page.title == "MARKtitle" && self.page.list?.isEmpty == false }
    }

    private func write(_ text: String, photos: [FriendPhotoID] = []) async throws -> FriendPostOutcome {
        let sender = sender(), picture = SyncAssetRef(sha256: "h", byteCount: 1, pixelWidth: 1, pixelHeight: 1)
        return try await sender.post(
            FriendPost(photos: photos.map { .init(id: $0, picture: picture) }, words: [.init(writingID: UUID().uuidString, text: text, target: .newInChapter)]),
            seen: try await sender.read()
        )
    }

    private func newPhoto() async throws -> [FriendPhotoID] {
        let period = try await sender().read().reading.writers[anna]?.period
        return FriendPhotoID.newGroup([.taken("20261129T142031")], period: try XCTUnwrap(period))
    }

    // MARK: Looking for marks

    /// Every file under the app's folder, by its path from there.
    private func files() throws -> [String: Data] {
        let top = library.deletingLastPathComponent().resolvingSymlinksInPath()
        var found: [String: Data] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: top.path) {
            var isFolder: ObjCBool = false
            let file = top.appendingPathComponent(path)
            guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isFolder), !isFolder.boolValue else { continue }
            found[path] = try Data(contentsOf: file)
        }
        return found
    }

    private func places(of mark: String) throws -> Set<String> {
        Set(try files().filter { $0.key.contains(mark) || $0.value.range(of: Data(mark.utf8)) != nil }.keys)
    }

    private func assertOnlyMyWordsAreKept(line: UInt = #line) throws {
        for mark in theirs { XCTAssertEqual(try places(of: mark), [], mark, line: line) }
        for place in try places(of: mine) { XCTAssertTrue(place.hasPrefix("Moments My Writing/"), place, line: line) }
        // The library and all that travels with its backup.
        XCTAssertEqual(try files().keys.filter { $0.hasPrefix("Moments/") }, [], line: line)
        for name in try files().keys { XCTAssertFalse(name.contains(anna) || name.contains(starter), name, line: line) }
    }

    // MARK: What friends put there

    func testWhatFriendsPutThereIsNowhereOnThisDevice() async throws {
        let link = try XCTUnwrap(FriendChapterLink(pasted: "https://www.icloud.com/share/MARKlinktoken"))
        try requests.save(FriendRequestNote(id: link.fingerprint, askedAt: Date(), isConfirmed: true))
        try await openPage()
        try assertOnlyMyWordsAreKept()

        guard case .added = try await write("MARKmywords one") else { return XCTFail() }
        // One whose end nobody knows, and photos that didn't get there.
        guest.deliveries = [.held, .never]
        guard case .notKnown = try await write("MARKmywords two", photos: try await newPhoto()) else { return XCTFail() }
        try assertOnlyMyWordsAreKept()
        XCTAssertFalse(try places(of: mine).isEmpty, "The search finds what is there")
        await page.refresh()
        for note in try notes.contents().actions { _ = await sender().finish(note) }
        XCTAssertEqual(notes.chaptersWithNotAdded(), [zone.zoneName])
        try assertOnlyMyWordsAreKept()

        // The app ends in the middle of it, and starts again.
        signOut()
        try assertOnlyMyWordsAreKept()
        start(as: anna)
        try await openPage()
        try assertOnlyMyWordsAreKept()
    }

    /// Nor in what may be printed or put into a report.
    func testErrorsAndLinksTellNothing() throws {
        let link = try XCTUnwrap(FriendChapterLink(pasted: "https://www.icloud.com/share/MARKlinktoken"))
        XCTAssertFalse("\(link) \(String(reflecting: link)) \(link.fingerprint)".contains("MARK"))
    }

    // MARK: Leaving, signing out, another account

    func testLeavingLeavesOnlyMyOwnWords() async throws {
        try notes.begin(FriendAction(.enter, in: zone(anna), person: anna))
        _ = try await write("MARKmywords one")
        guest.deliveries = [.never]
        _ = try await write("MARKmywords two", photos: try await newPhoto())
        for note in try notes.contents().actions where note.kind == .post { _ = await sender().finish(note) }
        XCTAssertEqual(notes.chaptersWithNotAdded(), [zone.zoneName])
        try await openPage()
        await stay.askToLeave()
        await stay.leave(try XCTUnwrap(stay.question), withWords: false)?.value
        XCTAssertTrue(stay.hasLeft)
        try assertOnlyMyWordsAreKept()
        XCTAssertEqual(try files().keys.filter { !$0.hasPrefix("Moments My Writing/") }, [], "The names say when photos were taken")
        XCTAssertFalse(try places(of: mine).isEmpty)
    }

    /// The starter put them out, or stopped it: only a look at the list tells.
    func testAChapterThatIsGoneTakesTheNamesOfItsPhotosAlong() async throws {
        guest.deliveries = [.never]
        _ = try await write("MARKmywords", photos: try await newPhoto())
        for note in try notes.contents().actions { _ = await sender().finish(note) }
        XCTAssertFalse(try places(of: "20261129T142031").isEmpty)
        notes.forgetNotAdded(inChapters: ["another"])
        XCTAssertFalse(try places(of: "20261129T142031").isEmpty)
        notes.forgetNotAdded(inChapters: notes.chaptersWithNotAdded())
        XCTAssertEqual(try places(of: "20261129T142031"), [])
    }

    func testAnotherAccountFindsNothing() async throws {
        try requests.save(FriendRequestNote(id: "f", askedAt: Date(), isConfirmed: true))
        guest.deliveries = [.held, .never]
        _ = try await write("MARKmywords", photos: try await newPhoto())
        signOut()
        XCTAssertThrowsError(try words.contents())
        XCTAssertThrowsError(try notes.contents())
        XCTAssertThrowsError(try requests.all())
        start(as: ben)
        XCTAssertEqual(try words.contents().entries, [])
        XCTAssertEqual(try notes.contents(), .init(actions: [], unreadable: 0))
        XCTAssertEqual(try requests.all(), [])
        XCTAssertFalse(words.hasAnything)
    }

    // MARK: What friends get

    /// A library full of marks, of which the person ticked two texts.
    private func offer() throws -> FriendChapterWords {
        func row(_ id: String, _ kind: FriendChapterWords.Kind, _ change: (inout FriendChapterWords.Candidate) -> Void = { _ in }) -> FriendChapterWords.Candidate {
            var row = FriendChapterWords.Candidate(id: "MARKid-\(id)", kind: kind)
            row.text = "MARKtext-\(id)"
            row.createdAt = Date(timeIntervalSince1970: 1)
            (row.authorAccountID, row.authorRaw) = (anna, "me")
            (row.isCurrent, row.isSealed, row.state, row.writing) = (true, false, .clear, .personal)
            change(&row)
            return row
        }
        let photo = "MARKid-photo", chapter = "MARKid-chapter"
        return try XCTUnwrap(FriendChapterWords(
            chapterID: chapter, starterID: anna, onlyCurrentAccount: .yes,
            photos: [.init(id: photo, dayKey: "MARKday", isOwn: true, recentlyDeleted: false)], notePhotos: ["MARKid-note": photo],
            candidates: [
                row("ticked", .memory(photo)) { $0.text = "Ticked" },
                row("chapter", .chapter(chapter, sourceNoteID: nil)) { $0.text = "Ticked too" },
                row("unticked", .chapter(chapter, sourceNoteID: nil)),
                row("day", .day("MARKday", sourceNoteID: "MARKid-note")),
                row("partner", .memory(photo)) { ($0.authorAccountID, $0.authorRaw) = ("MARKid-partner", "partner") },
                row("sealed", .memory(photo)) { $0.isSealed = true },
                row("private", .privateText),
                row("unsent", .memory(photo)) { $0.state = .unresolved },
                row("ai", .memory(photo)) { $0.writing = .generated }
            ]
        ))
    }

    func testFriendsGetOnlyWhatWasTicked() async throws {
        let offer = try offer()
        let all = offer.photos.flatMap(\.words) + offer.chapter
        let ticked = Set(all.filter { $0.text.hasPrefix("Ticked") }.map(\.id))
        XCTAssertEqual(ticked.count, 2)
        for reason in ["partner", "sealed", "private", "unsent", "ai"] { XCTAssertFalse(all.contains { $0.text == "MARKtext-\(reason)" }, reason) }
        let picture = SyncAssetRef(sha256: "copy", byteCount: 1, pixelWidth: 1, pixelHeight: 1)
        let step = FriendStep(photos: [.init(libraryID: "MARKid-photo", time: .taken("20261129T142031"), picture: picture)], offer: offer, ticked: ticked)
        let sender = sender()
        let outcome = try await sender.send(step, seen: try await sender.read()) { _ in true }
        XCTAssertEqual(outcome, .added(notThereNow: []))
        let sent = String(reflecting: guest.sent.joined().map { save in (save.type, save.name, save.fields) })
        XCTAssertTrue(sent.contains("Ticked too"))
        XCTAssertFalse(sent.contains("MARK"), sent)
        XCTAssertFalse(sent.contains(anna), "Not even the account")
        // Nor on the device, but for the person's own two texts.
        XCTAssertEqual(try places(of: "MARK"), [])
    }

    /// The check every friend test runs with does notice.
    func testTheCheckOfRequestsNotices() {
        let photo = "photo1_\(String(repeating: "a", count: 32))_\(String(repeating: "b", count: 32))_1_20261129T142031"
        let entry = "entry1_" + String(repeating: "c", count: 32)
        XCTAssertNil(FriendRequestCheck.trouble(.init(type: "Memory", name: entry, fields: ["text": .string("a"), "mediaID": .reference(photo)])))
        XCTAssertNil(FriendRequestCheck.trouble(.init(type: "PreviewAsset", name: photo, fields: [:])))
        for (type, name, fields) in [
            ("Memory", entry, ["text": .string("a"), "place": .string("x")]),
            ("Memory", entry, ["mediaID": .reference("IMG_0001")]),
            ("Memory", "entry1_IMG", [:]),
            ("PreviewAsset", photo + "+0100", [:]),
            ("Trip", "writer1_" + String(repeating: "d", count: 64), ["name": .string("Anna")]),
            ("Person", "chapter1", [:])
        ] as [(String, String, [String: SyncValue])] {
            XCTAssertNotNil(FriendRequestCheck.trouble(.init(type: type, name: name, fields: fields)), "\(type) \(name) \(fields)")
        }
    }
}
