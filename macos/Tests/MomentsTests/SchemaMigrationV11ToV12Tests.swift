import Foundation
import SQLite3
import SwiftData
import XCTest
@testable import Moments

/// Verifies the lightweight `SchemaV11 -> SchemaV12` migration (plus the
/// chained `V10 -> V11 -> V12` path) that adds `DailyCircle`, `DailyMoment`,
/// `DailyReply`, and `DailyReaction` while preserving every existing V11 row,
/// relationship, and index. Temp folders and synthetic IDs only.
@MainActor
final class SchemaMigrationV11ToV12Tests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "moments-v11-v12-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private var storeURL: URL { folder.appending(path: "Moments.store") }

    private static let dailyTables: Set<String> = [
        "ZDAILYCIRCLE",
        "ZDAILYMOMENT",
        "ZDAILYREPLY",
        "ZDAILYREACTION"
    ]

    private static let expectedDailyIndexes: [String: [String]] = [
        "ZDAILYCIRCLE": ["ZID", "ZZONENAME"],
        "ZDAILYMOMENT": ["ZID", "ZCIRCLEID", "ZCREATEDAT", "ZDELETEDAT"],
        "ZDAILYREPLY": ["ZID", "ZDAILYMOMENTID"],
        "ZDAILYREACTION": ["ZID", "ZDAILYMOMENTID"]
    ]

    func testFrozenSchemaV11StoreMigratesToV12PreservingDataAndAddingDailyTables() throws {
        let createdDate = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. Seed a real on-disk V11 store populated with representative V11 records.
        do {
            let v11 = try MomentsPersistence.makeV11Container(url: storeURL)
            let context = v11.mainContext

            let place = Place(id: "v11-place", name: "Synthetic Harbor", latitude: 0.01, longitude: 0.02)
            let trip = Trip(id: "v11-trip", name: "Synthetic V11 Trip")
            let item = MediaItem(
                id: "v11-photo-1",
                captureDate: createdDate,
                title: "Synthetic V11 Photo",
                tripID: "v11-trip",
                place: place,
                trip: trip,
                localDayKey: "2026-12-15"
            )
            let memory = Memory(id: "v11-memory-1", text: "Synthetic V11 memory", mediaItem: item)
            let revision = MemoryRevision(id: "v11-rev-1", text: "Earlier text", baseRevision: 1, memory: memory)
            let override = PlaceOverride(mediaID: "v11-photo-1", nameOverride: "Synthetic Harbor Pier", mediaItem: item)
            let tag = Tag(id: "v11-tag-1", displayName: "Synthetic Tag")
            let mediaTag = MediaTag(id: "v11-photo-1:v11-tag-1", mediaItem: item, tag: tag)
            let favorite = Favorite(isFavorite: true, mediaItem: item)
            let group = UserGroup(id: "v11-group-1", name: "Synthetic Chapter", kind: .chapter)
            let groupItem = UserGroupItem(id: "v11-group-item-1", groupID: "v11-group-1", mediaID: "v11-photo-1")
            let person = Person(id: "v11-person-1", name: "Synthetic Person")
            let face = FaceObservation(
                id: "v11-face-1",
                mediaID: "v11-photo-1",
                rect: (0.1, 0.2, 0.3, 0.3),
                embedding: Data([1, 2, 3, 4]),
                cropData: Data([9, 8]),
                quality: 0.91,
                personID: "v11-person-1",
                confirmed: true
            )
            let scan = FaceScanRecord(id: "v11-photo-1")
            let photoNote = PhotoNote(id: "v11-photo-note-1", mediaID: "v11-photo-1", text: "Synthetic note")
            let placeNote = PlaceNote(id: "v11-place-note-1", placeName: "Synthetic Harbor", text: "Calm water")
            let collectionMemory = CollectionMemory(id: "v11-col-mem-1", scope: .trip, scopeKey: "v11-trip", text: "Synthetic trip memory")
            let importSource = ImportSource(id: "v11-source-1", kind: .folder, name: "Synthetic Folder")
            let decision = LocalDecision(key: "synthetic.v11.decision", value: Data([42]))
            let comment = Comment(id: "v11-comment-1", memoryID: "v11-memory-1", text: "Synthetic comment")

            context.insert(place)
            context.insert(trip)
            context.insert(item)
            context.insert(memory)
            context.insert(revision)
            context.insert(override)
            context.insert(tag)
            context.insert(mediaTag)
            context.insert(favorite)
            context.insert(group)
            context.insert(groupItem)
            context.insert(person)
            context.insert(face)
            context.insert(scan)
            context.insert(photoNote)
            context.insert(placeNote)
            context.insert(collectionMemory)
            context.insert(importSource)
            context.insert(decision)
            context.insert(comment)
            try context.save()
        }

        // Confirm V11 on-disk SQLite has none of the V12 daily tables yet.
        let tablesBefore = try Self.tableNames(in: storeURL)
        for table in Self.dailyTables {
            XCTAssertFalse(tablesBefore.contains(table), "V11 store should not contain \(table)")
        }

        // 2. Open with the current V12 container + MomentsMigrationPlan.
        do {
            let v12 = try MomentsPersistence.makeContainer(url: storeURL)
            let context = v12.mainContext

            // Existing V11 records & relationships remain intact.
            let items = try context.fetch(FetchDescriptor<MediaItem>())
            XCTAssertEqual(items.map(\.id), ["v11-photo-1"])
            let migrated = try XCTUnwrap(items.first)
            XCTAssertEqual(migrated.title, "Synthetic V11 Photo")
            XCTAssertEqual(migrated.place?.id, "v11-place")
            XCTAssertEqual(migrated.trip?.id, "v11-trip")
            XCTAssertEqual(migrated.memories.map(\.text), ["Synthetic V11 memory"])
            XCTAssertEqual(migrated.memories.first?.revisions.map(\.text), ["Earlier text"])
            XCTAssertEqual(migrated.tags.map(\.displayName), ["Synthetic Tag"])
            XCTAssertTrue(migrated.isFavorite)
            XCTAssertEqual(migrated.placeOverrideName, "Synthetic Harbor Pier")
            XCTAssertEqual(try context.fetch(FetchDescriptor<UserGroup>()).map(\.id), ["v11-group-1"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<UserGroupItem>()).map(\.id), ["v11-group-item-1"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<Person>()).map(\.name), ["Synthetic Person"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<FaceObservation>()).map(\.personID), ["v11-person-1"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<FaceScanRecord>()).map(\.id), ["v11-photo-1"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<PhotoNote>()).map(\.text), ["Synthetic note"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<PlaceNote>()).map(\.placeName), ["Synthetic Harbor"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<CollectionMemory>()).map(\.text), ["Synthetic trip memory"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<ImportSource>()).map(\.name), ["Synthetic Folder"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<LocalDecision>()).map(\.key), ["synthetic.v11.decision"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<Comment>()).map(\.text), ["Synthetic comment"])

            // New V12 tables start empty.
            XCTAssertTrue(try context.fetch(FetchDescriptor<DailyCircle>()).isEmpty)
            XCTAssertTrue(try context.fetch(FetchDescriptor<DailyMoment>()).isEmpty)
            XCTAssertTrue(try context.fetch(FetchDescriptor<DailyReply>()).isEmpty)
            XCTAssertTrue(try context.fetch(FetchDescriptor<DailyReaction>()).isEmpty)

            // Write and save synthetic rows into all four V12 tables.
            let circle = DailyCircle(
                id: "circle-friends-1",
                zoneName: "moments-circle-circle-friends-1",
                zoneOwnerName: "__defaultOwner__",
                isSharedDatabase: false,
                name: "Coffee Friends",
                kind: .group,
                iconGlyph: "cup.and.saucer",
                ownerAccountID: "acct-me",
                memberNamesJSON: "{\"acct-me\":\"Me\",\"acct-friend\":\"Friend\"}",
                createdAt: createdDate,
                updatedAt: createdDate
            )
            let moment = DailyMoment(
                id: "daily-moment-1",
                circleID: circle.id,
                authorAccountID: "acct-me",
                authorDisplayName: "Me",
                captureDate: createdDate,
                createdAt: createdDate,
                updatedAt: createdDate,
                mediaKind: .photo,
                originalContentHash: "sha256-synthetic",
                placeName: "Synthetic Roastery",
                remarkText: "Morning pour-over",
                aiPlaceName: "Synthetic Roastery",
                aiPlaceNote: "Quiet corner cafe"
            )
            let reply = DailyReply(
                id: "daily-reply-1",
                dailyMomentID: moment.id,
                parentReplyID: nil,
                authorAccountID: "acct-friend",
                authorDisplayName: "Friend",
                text: "Save me a cup!",
                createdAt: createdDate,
                updatedAt: createdDate
            )
            let reaction = DailyReaction(
                dailyMomentID: moment.id,
                accountID: "acct-friend",
                isLiked: true,
                changedAt: createdDate
            )

            context.insert(circle)
            context.insert(moment)
            context.insert(reply)
            context.insert(reaction)
            try context.save()
        }

        // 3. Reopen the upgraded V12 store and read back all four new tables.
        do {
            let reopened = try MomentsPersistence.makeContainer(url: storeURL)
            let context = reopened.mainContext

            let circles = try context.fetch(FetchDescriptor<DailyCircle>())
            XCTAssertEqual(circles.count, 1)
            XCTAssertEqual(circles.first?.zoneName, "moments-circle-circle-friends-1")
            XCTAssertEqual(circles.first?.kind, .group)

            let moments = try context.fetch(FetchDescriptor<DailyMoment>())
            XCTAssertEqual(moments.count, 1)
            XCTAssertEqual(moments.first?.circleID, "circle-friends-1")
            XCTAssertEqual(moments.first?.remarkText, "Morning pour-over")
            XCTAssertEqual(moments.first?.placeName, "Synthetic Roastery")
            XCTAssertEqual(moments.first?.mediaKind, .photo)

            let replies = try context.fetch(FetchDescriptor<DailyReply>())
            XCTAssertEqual(replies.count, 1)
            XCTAssertEqual(replies.first?.dailyMomentID, "daily-moment-1")
            XCTAssertEqual(replies.first?.text, "Save me a cup!")

            let lookedUpReaction = try DailyReaction.lookup(
                dailyMomentID: "daily-moment-1",
                accountID: "acct-friend",
                in: context
            )
            XCTAssertEqual(lookedUpReaction?.id, "daily-moment-1:acct-friend")
            XCTAssertEqual(lookedUpReaction?.isLiked, true)
        }

        // 4. Verify the four new tables and their indexes exist on disk.
        let tablesAfter = try Self.tableNames(in: storeURL)
        for table in Self.dailyTables {
            XCTAssertTrue(tablesAfter.contains(table), "V12 store is missing \(table)")
        }
        let indexed = try Self.indexedColumns(in: storeURL)
        for (table, columns) in Self.expectedDailyIndexes {
            for column in columns {
                XCTAssertTrue(
                    indexed[table, default: []].contains(column),
                    "\(table).\(column) has no index after V11 -> V12 migration"
                )
            }
        }
    }

    func testChainedV10ThroughV11ToV12MigrationSucceeds() throws {
        do {
            let v10 = try MomentsPersistence.makeV10Container(url: storeURL)
            v10.mainContext.insert(SchemaV10.MediaItem(id: "v10-chained-photo", title: "Chained"))
            v10.mainContext.insert(Comment(id: "v10-chained-comment", memoryID: "m1", text: "Chained comment"))
            try v10.mainContext.save()
        }

        let v12 = try MomentsPersistence.makeContainer(url: storeURL)
        let context = v12.mainContext
        XCTAssertEqual(try context.fetch(FetchDescriptor<MediaItem>()).map(\.id), ["v10-chained-photo"])
        XCTAssertEqual(try context.fetch(FetchDescriptor<Comment>()).map(\.id), ["v10-chained-comment"])

        context.insert(DailyCircle(id: "c-chained", zoneName: "moments-circle-c-chained", name: "Chained"))
        XCTAssertNoThrow(try context.save())
    }

    func testNewV12StoreHasDailyModelIndexes() throws {
        do {
            let container = try MomentsPersistence.makeContainer(url: storeURL)
            container.mainContext.insert(DailyCircle(id: "c-new", zoneName: "moments-circle-c-new", name: "New"))
            try container.mainContext.save()
        }
        let indexed = try Self.indexedColumns(in: storeURL)
        for (table, columns) in Self.expectedDailyIndexes {
            for column in columns {
                XCTAssertTrue(
                    indexed[table, default: []].contains(column),
                    "\(table).\(column) has no index in a fresh V12 store"
                )
            }
        }
    }

    private static func tableNames(in url: URL) throws -> Set<String> {
        let database = try open(url)
        defer { sqlite3_close(database) }
        let rows = try Self.rows("SELECT name FROM sqlite_master WHERE type = 'table'", in: database)
        return Set(rows.compactMap { $0.first?.uppercased() })
    }

    private static func indexedColumns(in url: URL) throws -> [String: Set<String>] {
        let database = try open(url)
        defer { sqlite3_close(database) }
        let indexes = try rows("SELECT tbl_name, name FROM sqlite_master WHERE type = 'index'", in: database)
        var result: [String: Set<String>] = [:]
        for index in indexes {
            let table = index[0]
            let name = index[1].replacingOccurrences(of: "\"", with: "\"\"")
            let columns = try rows("PRAGMA index_info(\"\(name)\")", in: database)
            if let leading = columns.first(where: { $0[0] == "0" }) {
                result[table.uppercased(), default: []].insert(leading[2].uppercased())
            }
        }
        return result
    }

    private static func open(_ url: URL) throws -> OpaquePointer {
        var database: OpaquePointer?
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database else {
            sqlite3_close(database)
            throw CocoaError(.fileReadUnknown)
        }
        sqlite3_busy_timeout(database, 2_000)
        return database
    }

    private static func rows(_ sql: String, in database: OpaquePointer) throws -> [[String]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            let message = String(cString: sqlite3_errmsg(database))
            sqlite3_finalize(statement)
            throw NSError(domain: "SchemaMigrationV11ToV12Tests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        defer { sqlite3_finalize(statement) }
        var result: [[String]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let count = sqlite3_column_count(statement)
            var row: [String] = []
            for column in 0..<count {
                let text = sqlite3_column_text(statement, column)
                row.append(text.map { String(cString: $0) } ?? "")
            }
            result.append(row)
        }
        return result
    }
}
