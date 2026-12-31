import XCTest
@testable import MomentsCore

/// The rules of a friend chapter against a server that is late, forgetful or
/// different from what the design counts on. Each promise is also shown to
/// break when the server lacks what it rests on.
final class FriendTestServerTests: XCTestCase {
    private typealias Server = FriendTestServer
    private let zone = "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE"
    private let starter = "_starter", anna = "_anna"
    private var annasRecord: String { FriendRecordName.writer(account: anna, zoneName: zone) }

    /// What Anna's device last read about her.
    private struct Seen {
        var writing: FriendWriting
        var tag: Int
    }

    private func makeServer(_ change: (inout Server.Facts) -> Void = { _ in }) -> Server {
        let server = Server(owner: starter, members: [anna])
        change(&server.facts)
        server.send(.init(sender: starter, saves: [
            .init(type: "Trip", name: annasRecord, tag: nil, fields: ["name": .string(FriendWriting.admitted().stored)])
        ]))
        return server
    }

    private func reading(_ server: Server, for account: String) throws -> FriendChapterReading {
        let all = try server.read(for: account)
        // Anna by name: once out of the share, somebody who posted nothing is
        // known only to whoever still remembers the account.
        return FriendChapterReading(records: all.values.map(\.record), zoneName: zone, me: account, starter: starter, others: [anna])
    }

    private func seen(_ server: Server, by account: String? = nil) throws -> Seen {
        let account = account ?? anna
        let writing = try XCTUnwrap(reading(server, for: account).writers[anna])
        return Seen(writing: writing, tag: try XCTUnwrap(server.read(for: account)[annasRecord]?.tag))
    }

    private func change(_ step: FriendWriting.Step, _ seen: Seen, by actor: String? = nil) throws -> Server.Request {
        let actor = actor ?? anna
        let next = try XCTUnwrap(seen.writing.after(step, by: actor, writer: anna, starter: starter))
        return .init(sender: actor, saves: [
            .init(type: "Trip", name: annasRecord, tag: seen.tag, fields: ["name": .string(next.stored)])
        ])
    }

    /// Two photos and the writer's record in one request.
    private func post(_ seen: Seen) throws -> Server.Request {
        var request = try change(.post, seen)
        let time = FriendPhotoTime.taken("20261129T080000")
        request.saves += FriendPhotoID.newGroup([time, time], period: seen.writing.period)
            .map { .init(type: "PreviewAsset", name: $0.name, tag: nil, fields: [:]) }
        return request
    }

    private func photos(_ server: Server) throws -> Int { try reading(server, for: starter).photos.count }

    // MARK: Posting

    func testEveryDeliveryGivesOneWholeGroupOrNone() throws {
        for (delivery, landed) in [(Server.Delivery.now, 2), (.answerLost, 2), (.held, 0), (.never, 0)] {
            let server = makeServer()
            let (answer, ticket) = server.send(try post(seen(server)), delivery)
            if case .now = delivery {
                guard case .done(let tags) = answer else { return XCTFail("\(answer)") }
                XCTAssertEqual(tags.count, 3)
            } else {
                XCTAssertEqual(answer, .unknown, "The sender can't tell these apart")
            }
            XCTAssertEqual(try photos(server), landed)
            // Late, or a second time.
            for _ in 0..<2 { server.arrive(ticket) }
            if case .never = delivery { XCTAssertEqual(try photos(server), 0) } else { XCTAssertEqual(try photos(server), 2) }
        }
    }

    func testOfTwoDevicesOnOneVersionOneWins() throws {
        let server = makeServer()
        let both = try seen(server)
        server.send(try post(both))
        XCTAssertEqual(server.send(try post(both)).answer, .refused([annasRecord: .conflict]))
        XCTAssertEqual(try photos(server), 2)
    }

    func testAfterSettlingALateRequestCantLand() throws {
        func photosAfterSettling(_ facts: (inout Server.Facts) -> Void = { _ in }) throws -> Int {
            let server = makeServer(facts)
            let before = try seen(server)
            let ticket = server.send(try post(before), .held).ticket
            guard case .done = server.send(try change(.settle, before)).answer else { XCTFail("not settled"); return -1 }
            server.arrive(ticket)
            return try photos(server)
        }
        XCTAssertEqual(try photosAfterSettling(), 0)
        XCTAssertEqual(try photosAfterSettling { $0.checksTags = false }, 2, "The promise rests on change tags")
        XCTAssertEqual(try photosAfterSettling { $0.isAtomic = false }, 2, "and on all or nothing")
    }

    // MARK: Leaving and being removed

    func testAPhotoLandsBeforeTheStayClosesOrNever() throws {
        func photosAfterClosing(_ facts: (inout Server.Facts) -> Void = { _ in }) throws -> Int {
            let server = makeServer(facts)
            let before = try seen(server)
            let ticket = server.send(try post(before), .held).ticket
            server.send(try change(.leave, before))
            server.arrive(ticket)
            return try photos(server)
        }
        XCTAssertEqual(try photosAfterClosing(), 0)
        XCTAssertEqual(try photosAfterClosing { $0.checksTags = false }, 2)

        // The other way round: closing is refused, and looking again finds
        // the photos to take out.
        let server = makeServer()
        let before = try seen(server)
        server.send(try post(before))
        XCTAssertEqual(server.send(try change(.leave, before)).answer, .refused([annasRecord: .conflict]))
        server.send(try change(.leave, seen(server)))
        let out = try reading(server, for: anna).photosToTakeOut(of: anna, period: before.writing.period)
        XCTAssertEqual(out.names.count, 2)
        for _ in 0..<2 {
            XCTAssertEqual(server.send(.init(sender: anna, deletes: out.names)).answer, .done([:]), "Also a second time")
        }
        XCTAssertEqual(try photos(server), 0)
    }

    func testRemovingAndClosingGoTogetherOrNotAtAll() throws {
        for together in [true, false] {
            let server = makeServer { $0.shareGoesWithRecords = together }
            var request = try change(.remove, seen(server, by: starter), by: starter)
            let shareTag = try XCTUnwrap(server.contents[Server.shareName]?.tag)
            request.saves.append(Server.share([], tag: shareTag))
            // The first answer is lost; the second time finds it done.
            let ticket = server.send(request, .held).ticket
            XCTAssertEqual(server.members, [anna])
            let answer = server.arrive(ticket)
            XCTAssertEqual(server.members, together ? [] : [anna])
            if together { XCTAssertEqual(server.arrive(ticket), .refused([annasRecord: .conflict, Server.shareName: .conflict])) }
            let state = try seen(server, by: starter).writing.state
            if together {
                guard case .done = answer else { return XCTFail("\(answer)") }
                XCTAssertEqual(state, .closing(.removed))
            } else {
                XCTAssertEqual(answer, .refused([annasRecord: .notTogether, Server.shareName: .notTogether]))
                XCTAssertEqual(state, .open)
            }
        }
    }

    func testAWriterCantTouchTheShareAndAStrangerNothing() throws {
        let server = makeServer()
        let shareTag = try XCTUnwrap(server.contents[Server.shareName]?.tag)
        let share = Server.share(["_ben"], tag: shareTag)
        XCTAssertEqual(server.send(.init(sender: anna, saves: [share])).answer, .refused([Server.shareName: .notAllowed]))
        XCTAssertEqual(server.send(.init(sender: "_ben", deletes: [annasRecord])).answer, .refused([annasRecord: .notAllowed]))
        assertRead(server, "_ben", fails: .notAllowed)
        // Somebody came in meanwhile: an old view of the share changes nothing.
        server.add("_ben")
        XCTAssertEqual(server.send(.init(sender: starter, saves: [Server.share([], tag: shareTag)])).answer,
                       .refused([Server.shareName: .conflict]))
        XCTAssertEqual(server.members, [anna, "_ben"])
        XCTAssertEqual(server.send(.init(sender: anna, deletes: [Server.shareName])).answer, .done([:]))
        XCTAssertEqual(server.members, ["_ben"], "A guest who deletes the share leaves; it stays for the others")
    }

    func testARequestSentBeforeTheRemoval() throws {
        for (checked, landed) in [(true, 0), (false, 2)] {
            let server = makeServer { $0.accessIsCheckedOnArrival = checked }
            let ticket = server.send(try post(seen(server)), .held).ticket
            server.remove(anna)
            assertRead(server, anna, fails: .notAllowed)
            server.arrive(ticket)
            XCTAssertEqual(try photos(server), landed, "So the stay must be closed too, not only the access")
        }
    }

    // MARK: Words, storage and the end

    func testAnOldEditAndADeletedText() throws {
        for revives in [false, true] {
            let server = makeServer { $0.oldEditRevivesDeleted = revives }
            let name = FriendRecordName.newEntry()
            guard case .done(let tags) = server.send(.init(sender: anna, saves: [
                .init(type: "Memory", name: name, tag: nil, fields: ["text": .string("First")])
            ])).answer else { return XCTFail("not saved") }
            let edit = server.send(.init(sender: anna, saves: [
                .init(type: "Memory", name: name, tag: tags[name], fields: ["text": .string("Second")])
            ]), .held).ticket
            server.send(.init(sender: starter, deletes: [name]))
            let answer = server.arrive(edit)
            XCTAssertEqual(try reading(server, for: anna).entries.count, revives ? 1 : 0)
            if !revives { XCTAssertEqual(answer, .refused([name: .gone])) }
        }
    }

    func testDeletedNamesAndDeletingTwice() {
        for (free, twice) in [(true, true), (false, false)] {
            let server = makeServer { $0.deletedNameIsFree = free; $0.deletingTwiceIsFine = twice }
            let new = Server.Request(sender: anna, saves: [.init(type: "Memory", name: "entry1_x", tag: nil, fields: [:])])
            let delete = Server.Request(sender: anna, deletes: ["entry1_x"])
            server.send(new)
            XCTAssertEqual(server.send(delete).answer, .done([:]))
            XCTAssertEqual(server.send(delete).answer, twice ? .done([:]) : .refused(["entry1_x": .gone]))
            server.send(new)
            XCTAssertEqual(server.contents["entry1_x"] != nil, free)
        }
    }

    func testFullStorageRefusesPostsAndStillLetsPhotosGo() throws {
        let server = makeServer()
        server.send(try post(seen(server)))
        server.isStorageFull = true
        guard case .refused(let why) = server.send(try post(seen(server))).answer else { return XCTFail("posted") }
        XCTAssertEqual(Set(why.values), [.storageFull])
        let names = try reading(server, for: anna).photos.map(\.id.name)
        XCTAssertEqual(server.send(.init(sender: anna, deletes: names)).answer, .done([:]))
        XCTAssertEqual(try photos(server), 0)
    }

    func testNothingLandsAfterTheChapterWasStopped() throws {
        let server = makeServer()
        let ticket = server.send(try post(seen(server)), .held).ticket
        server.stop()
        guard case .refused(let why) = server.arrive(ticket) else { return XCTFail("landed") }
        XCTAssertEqual(Set(why.values), [.zoneGone])
        assertRead(server, starter, fails: .zoneGone)
    }

    func testWithoutANetworkNothingIsSentAndNothingIsKnown() throws {
        let server = makeServer()
        let request = try post(seen(server))
        server.isReachable = false
        let (answer, ticket) = server.send(request)
        XCTAssertEqual(answer, .unknown)
        assertRead(server, anna, fails: .offline)
        server.isReachable = true
        server.arrive(ticket)
        XCTAssertEqual(try photos(server), 0)
    }

    func testARequestThatIsTooBigOrNamesARecordTwiceIsRefusedWhole() {
        let server = makeServer()
        let names = (0...400).map { "entry1_\($0)" }
        guard case .refused(let why) = server.send(.init(sender: anna, deletes: names)).answer else { return XCTFail("done") }
        XCTAssertEqual(Set(why.values), [.tooMany])
        XCTAssertEqual(server.send(.init(sender: anna, deletes: Array(names.dropLast()))).answer, .done([:]))
        XCTAssertEqual(server.send(.init(sender: anna, deletes: ["a", "a"])).answer, .refused(["a": .sameRecordTwice]))
    }

    private func assertRead(_ server: Server, _ account: String, fails failure: Server.ReadFailure, line: UInt = #line) {
        XCTAssertThrowsError(try server.read(for: account), line: line) { XCTAssertEqual($0 as? Server.ReadFailure, failure, line: line) }
    }

    // MARK: Reading

    func testAReadInPagesFindsTheSameWhileTheChapterChanges() throws {
        let server = makeServer()
        for _ in 0..<4 { server.send(try post(seen(server))) }
        let first = try reading(server, for: starter).photos[0].id.name
        for limit in 1...4 {
            var isFirst = true
            let paged = try server.read(for: starter, limit: limit) {
                if isFirst { server.send(.init(sender: self.anna, deletes: [first])) }
                isFirst = false
            }
            XCTAssertEqual(paged.mapValues(\.tag), server.contents.mapValues(\.tag), "\(limit)")
        }
    }

    /// The design needs reads that miss nothing. Without it "all gone" is said
    /// too early.
    func testAReadThatLagsMissesTheNewestPhotos() throws {
        let server = makeServer()
        server.send(try post(seen(server)))
        XCTAssertEqual(try photos(server), 2)
        server.facts.readsMissLatest = 2
        XCTAssertLessThan(try photos(server), 2)

        // It shows an old state of what changed, and what is gone already.
        server.facts.readsMissLatest = 0
        let old = try seen(server)
        let photo = try reading(server, for: anna).photos[0].id
        server.send(try change(.leave, old))
        server.send(.init(sender: anna, deletes: [photo.name]))
        server.facts.readsMissLatest = 2
        XCTAssertEqual(try seen(server).writing, old.writing)
        XCTAssertEqual(try seen(server).tag, old.tag)
        XCTAssertEqual(try reading(server, for: anna).state(of: photo), .live)
    }
}
