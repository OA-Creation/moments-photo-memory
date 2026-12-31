import XCTest
@testable import MomentsCore

/// A read is whole or it is an error; it never makes something look gone.
@MainActor
final class FriendChapterReaderTests: XCTestCase {
    private typealias Reader = FriendChapterReader<Source>
    private let zoneName = "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE"
    private let starter = "_starter", anna = "_anna"

    /// The test server as `me` sees it, a few records a page.
    @MainActor
    private final class Source: FriendChapterSource {
        let server: FriendTestServer
        var me: String
        var limit = 2
        /// Records that iCloud names but doesn't give.
        var unread: Set<String> = []
        /// Runs before each page is asked for, with its number.
        var before: (Int) async throws -> Void = { _ in }
        /// Runs after a page came, before it is handed on.
        var after: (Int) -> Void = { _ in }
        var asked = 0
        var askedFromStart = 0
        /// Pages that got as far as keeping pictures.
        var kept = 0

        init(_ server: FriendTestServer, me: String) {
            self.server = server
            self.me = me
        }

        func account() async throws -> String { me }

        func page(after token: Int?, withPictures: Bool, check: () throws -> Void) async throws -> FriendReadPage<Int> {
            asked += 1
            let number = asked
            if token == nil { askedFromStart += 1 }
            try await before(number)
            let page: FriendTestServer.Page
            do { page = try server.page(for: me, after: token ?? 0, limit: limit) } catch {
                throw error as? FriendTestServer.ReadFailure == .offline ? FriendReadFailure.wait(seconds: 0) : .notThere
            }
            after(number)
            try check()
            kept += 1
            var members: Set<String>?
            let items = page.records.map { version in
                if version.record.name == FriendTestServer.shareName {
                    members = Set((version.record.fields["members"]?.stringValue ?? "").split(separator: " ").map(String.init))
                }
                var record = version.record
                record.isRead = !unread.contains(record.name)
                return FriendReadPage<Int>.Item(record: record, systemFields: Data("\(version.tag)".utf8))
            }
            return FriendReadPage(items: items, deleted: page.deleted, members: members, token: page.token, moreComing: page.moreComing)
        }
    }

    private var photos: [FriendPhotoID] = []
    private let writing = FriendWriting.admitted()
    private var annasRecord: String { FriendRecordName.writer(account: anna, zoneName: zoneName) }

    /// Anna with four photos and words under the first.
    private func makeServer() -> FriendTestServer {
        let server = FriendTestServer(owner: starter, members: [anna])
        server.send(.init(sender: starter, saves: [
            .init(type: "Trip", name: FriendRecordName.heading, tag: nil, fields: ["name": .string("Porto")]),
            .init(type: "Trip", name: annasRecord, tag: nil, fields: ["name": .string(writing.stored)])
        ]))
        photos = FriendPhotoID.newGroup((1...4).map { .taken("2026112\($0)T080000") }, period: writing.period)
        server.send(.init(sender: anna, saves: photos.map { .init(type: "PreviewAsset", name: $0.name, tag: nil, fields: [:]) }))
        server.send(.init(sender: anna, saves: [entry("One", tag: nil)]))
        return server
    }

    private func entry(_ text: String, tag: Int?) -> FriendTestServer.Request.Save {
        .init(type: "Memory", name: "entry1_a", tag: tag, fields: ["text": .string(text), "mediaID": .reference(photos[0].name)])
    }

    private func makeReader(_ source: Source) throws -> Reader {
        let isStarter = source.me == starter
        let zone = try XCTUnwrap(FriendChapterZone(
            zoneName: zoneName, zoneOwnerName: isStarter ? FriendWriting.currentUser : starter,
            database: isStarter ? .privateDatabase : .sharedDatabase
        ))
        return Reader(zone: zone, account: source.me, source: source)
    }

    private func assertFails(
        _ reader: Reader, _ expected: FriendReadFailure, line: UInt = #line
    ) async {
        do {
            _ = try await reader.read()
            XCTFail("read", line: line)
        } catch { XCTAssertEqual(error as? FriendReadFailure, expected, line: line) }
    }

    func testBothSidesReadEveryPage() async throws {
        let server = makeServer()
        for me in [anna, starter] {
            for limit in [1, 2, 3, 100] {
                let source = Source(server, me: me)
                source.limit = limit
                let whole = try await makeReader(source).read()
                XCTAssertEqual(whole.reading.title, "Porto")
                XCTAssertEqual(whole.reading.photos.map(\.id), photos)
                XCTAssertEqual(whole.reading.photos.map(\.writer), [anna, anna, anna, anna])
                XCTAssertEqual(whole.reading.entries.map(\.text), ["One"])
                XCTAssertEqual(whole.reading.writers, [anna: writing])
                XCTAssertEqual(whole.reading.starter, starter)
                XCTAssertTrue(whole.reading.unavailable.isEmpty)
                XCTAssertEqual(whole.systemFields, server.contents.mapValues { Data("\($0.tag)".utf8) })
            }
        }
    }

    /// Known only from the share: nobody posted, and the starter wrote the record.
    func testThePeopleInTheShareNameTheWriters() async throws {
        let server = FriendTestServer(owner: starter, members: [anna])
        server.send(.init(sender: starter, saves: [
            .init(type: "Trip", name: annasRecord, tag: nil, fields: ["name": .string(writing.stored)])
        ]))
        let inside = try await makeReader(Source(server, me: starter)).read()
        XCTAssertEqual(inside.reading.writers, [anna: writing])

        server.remove(anna)
        let outside = try await makeReader(Source(server, me: starter)).read()
        XCTAssertEqual(outside.reading.unavailable.map(\.reason), [.unknownAuthor])
        let remembered = try await makeReader(Source(server, me: starter)).read(others: [anna])
        XCTAssertEqual(remembered.reading.writers, [anna: writing])
    }

    func testWhatChangesBetweenThePagesIsInTheResult() async throws {
        let server = makeServer()
        let source = Source(server, me: starter)
        source.limit = 1
        let last = server.contents.count
        source.before = { [photos, anna] number in
            guard number == last else { return }
            // Every one of them was on an earlier page.
            server.send(.init(sender: anna, deletes: [photos[1].name]))
            server.send(.init(sender: anna, saves: [self.entry("Two", tag: server.contents["entry1_a"]?.tag)]))
        }
        let whole = try await makeReader(source).read()
        XCTAssertEqual(whole.reading.photos.map(\.id), [photos[0], photos[2], photos[3]])
        XCTAssertEqual(whole.reading.state(of: photos[1]), .removed)
        XCTAssertEqual(whole.reading.entries.map(\.text), ["Two"])
        XCTAssertEqual(whole.systemFields, server.contents.mapValues { Data("\($0.tag)".utf8) })
    }

    func testOneUnreadRecordIsUnavailableAndTheRestIsThere() async throws {
        let source = Source(makeServer(), me: starter)
        source.unread = [photos[1].name, "entry1_a", annasRecord]
        let reading = try await makeReader(source).read().reading
        XCTAssertEqual(reading.photos.map(\.id), [photos[0], photos[2], photos[3]])
        XCTAssertEqual(reading.state(of: photos[1]), .unavailable)
        XCTAssertTrue(reading.entries.isEmpty)
        XCTAssertNil(reading.writers[anna])
        XCTAssertEqual(Set(reading.unavailable.map(\.name)), source.unread)
        XCTAssertEqual(Set(reading.unavailable.map(\.reason)), [.notRead])
        for kind in [FriendChapterReading.Unavailable.Kind.writer, .entry, .photo(photos[1])] {
            XCTAssertTrue(reading.unavailable.contains { $0.kind == kind }, "\(kind)")
        }
        let again = try await makeReader(source).read()
        XCTAssertNil(again.systemFields[annasRecord])
    }

    /// The older version isn't shown when the newer one couldn't be had.
    func testAnUnreadNewVersionReplacesTheOldOne() async throws {
        let server = makeServer()
        let source = Source(server, me: starter)
        source.limit = 1
        let last = server.contents.count
        source.before = { number in
            guard number == last else { return }
            server.send(.init(sender: self.anna, saves: [self.entry("Two", tag: server.contents["entry1_a"]?.tag)]))
            source.unread = ["entry1_a"]
        }
        let whole = try await makeReader(source).read()
        XCTAssertTrue(whole.reading.entries.isEmpty)
        XCTAssertEqual(whole.reading.unavailable.map(\.kind), [.entry])
        XCTAssertNil(whole.systemFields["entry1_a"])
    }

    /// While anything unread may be one of the photos, nobody hears "all gone".
    func testAnUnreadRecordKeepsATakeOutOpen() {
        func unread(_ name: String, by creator: String? = nil) -> FriendStoredRecord {
            FriendStoredRecord(type: "", name: name, creator: creator, modifier: creator, created: nil, fields: [:], isRead: false)
        }
        let ids = FriendPhotoID.newGroup([.undated(added: nil), .undated(added: nil)], period: writing.period)
        let other = FriendPhotoID.newGroup([.undated(added: nil)], period: FriendRecordName.newRandom())[0]
        let reading = FriendChapterReading(
            records: [unread(ids[0].name), unread(ids[1].name, by: anna), unread(other.name), unread("odd"), unread("entry1_b")],
            zoneName: zoneName, me: starter, starter: starter
        )
        let out = reading.photosToTakeOut(of: anna, period: writing.period)
        XCTAssertEqual(out.names, [ids[1].name])
        XCTAssertEqual(Set(out.unclear), [ids[0].name, "odd"])
    }

    func testAFailedPageIsNeverAnEmptyOrHalfChapter() async throws {
        let server = makeServer()
        for page in 1...3 {
            let source = Source(server, me: anna)
            source.before = { if $0 == page { server.isReachable = false } }
            await assertFails(try makeReader(source), .wait(seconds: 0))
            XCTAssertEqual(source.asked, page, "tried again by itself")
            server.isReachable = true
        }
        let source = Source(server, me: anna)
        source.before = { if $0 == 2 { server.remove(self.anna) } }
        await assertFails(try makeReader(source), .notThere)
        server.stop()
        await assertFails(try makeReader(Source(server, me: starter)), .notThere)
    }

    func testAnExpiredTokenStartsAgainOnceFromNothing() async throws {
        let server = makeServer()
        let source = Source(server, me: starter)
        source.before = { number in
            guard number == 3 else { return }
            server.send(.init(sender: self.anna, deletes: [self.photos[0].name]))
            throw FriendReadFailure.tokenExpired
        }
        let whole = try await makeReader(source).read()
        XCTAssertEqual(whole.reading.photos.map(\.id), Array(photos.dropFirst()))
        XCTAssertEqual(source.askedFromStart, 2)

        let always = Source(server, me: starter)
        always.before = { if $0 > 1 { throw FriendReadFailure.tokenExpired } }
        await assertFails(try makeReader(always), .tokenExpired)
        XCTAssertEqual(always.askedFromStart, 2)
    }

    func testMorePromisedWithoutAnythingNewIsAnError() async throws {
        let source = Source(makeServer(), me: starter)
        source.limit = 0
        await assertFails(try makeReader(source), .stuck)
    }

    @MainActor
    private struct Nothing: FriendChapterSource {
        func account() async throws -> String { "_anna" }
        func page(after token: Int?, withPictures: Bool, check: () throws -> Void) async throws -> FriendReadPage<Int> {
            FriendReadPage(items: [], deleted: ["gone"], members: nil, token: 1, moreComing: false)
        }
    }

    func testNotOneRecordIsNotAnEmptyChapter() async throws {
        let zone = try XCTUnwrap(FriendChapterZone(zoneName: zoneName, zoneOwnerName: starter, database: .sharedDatabase))
        do {
            _ = try await FriendChapterReader(zone: zone, account: anna, source: Nothing()).read()
            XCTFail("read")
        } catch { XCTAssertEqual(error as? FriendReadFailure, .nothingThere) }
    }

    func testAnotherAccountGetsNothing() async throws {
        let server = makeServer()
        // Before the read, and between its last page and the end.
        let source = Source(server, me: anna)
        let reader = try makeReader(source)
        source.me = starter
        await assertFails(reader, .wrongAccount)
        XCTAssertEqual(source.asked, 0)
        source.me = anna
        source.limit = 100
        source.after = { _ in source.me = self.starter }
        await assertFails(reader, .wrongAccount)

        // One's own chapter in the shared database, somebody else's in one's
        // own, and an account that isn't a real one.
        let me = FriendWriting.currentUser
        for (owner, database, account) in [
            (anna, SyncDatabaseScope.sharedDatabase, anna), (me, .sharedDatabase, anna), (starter, .privateDatabase, anna),
            (me, .privateDatabase, me), (starter, .sharedDatabase, "")
        ] {
            let zone = try XCTUnwrap(FriendChapterZone(zoneName: zoneName, zoneOwnerName: owner, database: database))
            let source = Source(server, me: account)
            await assertFails(Reader(zone: zone, account: account, source: source), .wrongAccount)
            XCTAssertEqual(source.asked, 0)
        }
    }

    func testALateResultOrErrorIsDroppedBeforeAnythingIsKept() async throws {
        let server = makeServer()
        for fails in [false, true] {
            let source = Source(server, me: anna)
            let reader = try makeReader(source)
            source.before = { _ in if fails { reader.close(); throw FriendReadFailure.notThere } }
            source.after = { _ in reader.close() }
            await assertFails(reader, .outdated)
            XCTAssertEqual(source.kept, 0)
            await assertFails(reader, .outdated)
            XCTAssertEqual(source.asked, 1)
        }
    }

    func testOnlyTheNewestReadCounts() async throws {
        let source = Source(makeServer(), me: anna)
        source.limit = 100
        let reader = try makeReader(source)
        var newer: FriendWholeChapter?
        source.before = { number in
            if number == 1 { newer = try await reader.read() }
        }
        await assertFails(reader, .outdated)
        XCTAssertEqual(newer?.reading.photos.count, 4)
    }

    func testACancelledReadSaysNothingAboutTheChapter() async throws {
        let source = Source(makeServer(), me: anna)
        let reader = try makeReader(source)
        source.before = { _ in withUnsafeCurrentTask { $0?.cancel() } }
        let result = await Task { try await reader.read() }.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertEqual(source.kept, 0)
    }
}
