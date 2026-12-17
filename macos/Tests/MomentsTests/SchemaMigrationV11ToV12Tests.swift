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

            let place = SchemaV11.Place(id: "v11-place", name: "Synthetic Harbor", latitude: 0.01, longitude: 0.02)
            let trip = SchemaV11.Trip(id: "v11-trip", name: "Synthetic V11 Trip")
            let item = SchemaV11.MediaItem(
                id: "v11-photo-1",
                captureDate: createdDate,
                title: "Synthetic V11 Photo",
                tripID: "v11-trip",
                place: place,
                trip: trip,
                localDayKey: "2026-12-15"
            )
            let memory = SchemaV11.Memory(id: "v11-memory-1", text: "Synthetic V11 memory", mediaItem: item)
            let revision = SchemaV11.MemoryRevision(id: "v11-rev-1", text: "Earlier text", baseRevision: 1, memory: memory)
            let override = SchemaV11.PlaceOverride(mediaID: "v11-photo-1", nameOverride: "Synthetic Harbor Pier", mediaItem: item)
            let tag = SchemaV11.Tag(id: "v11-tag-1", displayName: "Synthetic Tag")
            let mediaTag = SchemaV11.MediaTag(id: "v11-photo-1:v11-tag-1", mediaItem: item, tag: tag)
            let favorite = SchemaV11.Favorite(isFavorite: true, mediaItem: item)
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

    /// Pinned Core Data `NSStoreModelVersionChecksumKey` and per-entity
    /// `NSStoreModelVersionHashes` recorded from shipped `origin/main` before
    /// freezing the 9 relationship-graph models in `SchemaV11Frozen.swift`.
    /// Any drift here means existing on-disk V11 or V12 stores would no longer
    /// match their schema version checksum.
    private static let shippedV11Checksum = "xb6i/7DESfpYHFCwN5UkSARxLcFzdJScBiTF7/eR6wE="
    private static let shippedV12Checksum = "P0ekwc0jtY7gSCR5V6B6IOiIjlHOJ2+lG2yTf3RRLwM="

    private static let shippedV11EntityHashes: [String: String] = [
        "CollectionMemory": "KZ1+bEW4SKTdv5zy2d0Wpku3CUwRIZeY/hw4OKOSQ4g=",
        "Comment": "HFxzimhVuNWMIJ+6r5T+cnYQHDWV6zxjyegKXvfGReY=",
        "FaceObservation": "jar2tW9AfOYXm42Olm7+IVj4VVMSnjC2rUVteweDc1I=",
        "FaceScanRecord": "BcHuQbFKScZUWRHmqLhqqdOhIFTETT15qBorhuaOZTg=",
        "Favorite": "kpkywR29v9fJjbD0UdRQgNIlNkkjygvCBQ7bXyIxsWI=",
        "ImportSource": "LEDnw8nGUm17DmelC7UZ49A7VnjD/peW0IgA7RH1WtQ=",
        "LocalDecision": "/YI1rPEumxcgc8ql7HzdvE5SegZSyV/1cQZ4hh6nHSA=",
        "MediaItem": "SL5QZdrzG4l2pHaBPRYVDgXkG6zdZ68qt+rO3Uiw+eM=",
        "MediaTag": "Q1GVuGVsOImynTlv0TPfVYTpbtynis4NoqgMfhQ/4sg=",
        "Memory": "ZcqRnv+myISZrlaPYOqGwwSvBCs9PCgLpt4wSlwa63I=",
        "MemoryRevision": "y8BHXfMr4CWjQbB69DeK6gWMR+R8ODEtrvqAZ7DQDBQ=",
        "Person": "3uHReFvefjxDkLAqpptaiBB+SG4IPBhvv6eN7thDYcQ=",
        "PhotoNote": "gj8Z0vl00NIz1pDGvisLo9vjuGzo2DL3ms7nIPoS6vA=",
        "Place": "SxYF0txZrOgdliaz1+BH2xs9h+vXssdsO/ocrwWyTig=",
        "PlaceNote": "ml7yTiOFiFxv7zl+d52apGmv8f2K3Ex2JpNLI2T4ghE=",
        "PlaceOverride": "gceS2mEIiVPc1Qjn/jgc/mZPGEL2Jg0W9SwGM/k04AQ=",
        "Tag": "UHD6/B/3Saz1SrQMuGjH2b963n5xiOFCupXHv9oJTAE=",
        "Trip": "mQTqVXMXUDpCeIKIgozL461M7ycEE/MxEJJirQ/vnSQ=",
        "UserGroup": "tLjQsngHa3AE/GCTki1G/6BpU8Pa4ewCl3Dik5jsRTU=",
        "UserGroupItem": "+KP2ohQyCxdG7kngJIZ8F9uPUnAl/0ncrmScfbBezTI="
    ]

    private static let shippedV12DailyEntityHashes: [String: String] = [
        "DailyCircle": "SjleQh4tZS7ofLmOKzYh0UAEfWkhgFlMAST0AVSjvaQ=",
        "DailyMoment": "OpCBcxhXnLsD4Rffyt7vua9NGYig4WmCp0CIAPGM5sw=",
        "DailyReaction": "JTm8jcaFVaBCvm8QbLmrzlDi/QzEET/AWz0ACbAsu80=",
        "DailyReply": "hJ/HGzVEeRoAPNoNgk4aun1K7Nuib/lB0EJYb9pzdUg="
    ]

    private static let expectedFrozenV11Indexes: [String: [String]] = [
        "ZMEDIAITEM": ["ZID", "ZDELETEDAT", "ZTRIPID", "ZLOCALDAYKEY"],
        "ZMEMORY": ["ZID", "ZMEDIAID"],
        "ZMEMORYREVISION": ["ZID"],
        "ZPLACE": ["ZID"],
        "ZPLACEOVERRIDE": ["ZID", "ZMEDIAID"],
        "ZTRIP": ["ZID"],
        "ZTAG": ["ZID"],
        "ZMEDIATAG": ["ZID", "ZMEDIAID"],
        "ZFAVORITE": ["ZID", "ZMEDIAID"]
    ]

    func testFrozenSchemaV11AndSchemaV12ChecksumsMatchShippedBaseline() throws {
        let v11URL = folder.appending(path: "v11-checksum/Moments.store")
        let v12URL = folder.appending(path: "v12-checksum/Moments.store")

        do {
            let v11 = try MomentsPersistence.makeV11Container(url: v11URL)
            v11.mainContext.insert(SchemaV11.MediaItem(id: "v11-checksum-probe"))
            try v11.mainContext.save()
        }
        do {
            try FileManager.default.createDirectory(
                at: v12URL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let v12Schema = Schema(versionedSchema: SchemaV12.self)
            let v12Config = ModelConfiguration(
                "Moments-v12",
                schema: v12Schema,
                url: v12URL,
                cloudKitDatabase: .none
            )
            let v12 = try ModelContainer(for: v12Schema, configurations: v12Config)
            v12.mainContext.insert(DailyCircle(id: "v12-checksum-probe", name: "Probe"))
            try v12.mainContext.save()
        }

        let v11Meta = try Self.readStoreMetadata(in: v11URL)
        let v12Meta = try Self.readStoreMetadata(in: v12URL)

        let v11Checksum = try XCTUnwrap(v11Meta["NSStoreModelVersionChecksumKey"] as? String)
        let v12Checksum = try XCTUnwrap(v12Meta["NSStoreModelVersionChecksumKey"] as? String)
        XCTAssertEqual(v11Checksum, Self.shippedV11Checksum, "SchemaV11 version checksum drifted from shipped baseline")
        XCTAssertEqual(v12Checksum, Self.shippedV12Checksum, "SchemaV12 version checksum drifted from shipped baseline")

        let v11RawHashes = try XCTUnwrap(v11Meta["NSStoreModelVersionHashes"] as? [String: Data])
        let v12RawHashes = try XCTUnwrap(v12Meta["NSStoreModelVersionHashes"] as? [String: Data])
        let v11Hashes = v11RawHashes.mapValues { $0.base64EncodedString() }
        let v12Hashes = v12RawHashes.mapValues { $0.base64EncodedString() }

        XCTAssertEqual(v11Hashes, Self.shippedV11EntityHashes, "SchemaV11 entity hashes drifted from shipped baseline")
        let expectedV12Hashes = Self.shippedV11EntityHashes.merging(Self.shippedV12DailyEntityHashes) { _, new in new }
        XCTAssertEqual(v12Hashes, expectedV12Hashes, "SchemaV12 entity hashes drifted from shipped baseline")

        // Every V11 entity (including the 9 frozen relationship-graph models)
        // must match its live V12 entity hash byte-for-byte.
        for (entity, v11Hash) in v11Hashes {
            XCTAssertEqual(v11Hash, v12Hashes[entity], "Entity \(entity) hash mismatch between frozen SchemaV11 and SchemaV12")
        }

        // Verify all 9 frozen V11 entities create their expected SQLite indexes on disk.
        let v11Indexed = try Self.indexedColumns(in: v11URL)
        for (table, columns) in Self.expectedFrozenV11Indexes {
            for column in columns {
                XCTAssertTrue(
                    v11Indexed[table, default: []].contains(column),
                    "Frozen SchemaV11 store is missing index \(table).\(column)"
                )
            }
        }
    }

    private static func readStoreMetadata(in url: URL) throws -> [String: Any] {
        let database = try open(url)
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT Z_PLIST FROM Z_METADATA LIMIT 1", -1, &statement, nil) == SQLITE_OK else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let bytes = sqlite3_column_blob(statement, 0) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let length = Int(sqlite3_column_bytes(statement, 0))
        let data = Data(bytes: bytes, count: length)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try XCTUnwrap(plist as? [String: Any])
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
