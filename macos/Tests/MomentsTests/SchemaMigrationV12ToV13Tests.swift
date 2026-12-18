import Foundation
import MomentsCore
import SQLite3
import SwiftData
import XCTest
@testable import Moments

/// Verifies the lightweight `SchemaV12 -> SchemaV13` migration (plus the
/// chained `V11 -> V12 -> V13` and `V10 -> V11 -> V12 -> V13` paths) that adds
/// `MediaItem.dailySourceJSON`, `Memory.sealedUntilBothWritten`, and the four
/// couple-ritual tables (`MemoryStamp`, `MilestoneDate`, `TimeCapsule`,
/// `WishlistPlace`) while preserving every existing row, relationship, and
/// index. Temp folders and synthetic IDs only.
@MainActor
final class SchemaMigrationV12ToV13Tests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        let tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL
        folder = tempRoot
            .appending(path: "moments-v12-v13-\(UUID().uuidString)", directoryHint: .isDirectory)
            .standardizedFileURL
        XCTAssertTrue(
            folder.path.hasPrefix(tempRoot.path),
            "Test store folder must live under the temporary directory"
        )
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private var storeURL: URL { folder.appending(path: "Moments.store") }

    private static let ritualTables: Set<String> = [
        "ZMEMORYSTAMP",
        "ZMILESTONEDATE",
        "ZTIMECAPSULE",
        "ZWISHLISTPLACE"
    ]

    private static let expectedRitualIndexes: [String: [String]] = [
        "ZMEMORYSTAMP": ["ZID", "ZMEMORYID"],
        "ZMILESTONEDATE": ["ZID", "ZKINDRAW", "ZDAYKEY"],
        "ZTIMECAPSULE": ["ZID", "ZUNLOCKDAYKEY", "ZMEDIAID"],
        "ZWISHLISTPLACE": ["ZID", "ZVISITEDAT"]
    ]

    private static let expectedV11Indexes: [String: [String]] = [
        "ZMEDIAITEM": ["ZID", "ZDELETEDAT", "ZTRIPID", "ZLOCALDAYKEY"],
        "ZMEMORY": ["ZID", "ZMEDIAID"],
        "ZMEMORYREVISION": ["ZID"],
        "ZPLACE": ["ZID"],
        "ZPLACEOVERRIDE": ["ZID", "ZMEDIAID"],
        "ZTRIP": ["ZID"],
        "ZTAG": ["ZID"],
        "ZMEDIATAG": ["ZID", "ZMEDIAID"],
        "ZFAVORITE": ["ZID", "ZMEDIAID"],
        "ZUSERGROUP": ["ZID", "ZKINDRAW"],
        "ZUSERGROUPITEM": ["ZID", "ZGROUPID", "ZMEDIAID"],
        "ZFACEOBSERVATION": ["ZID", "ZMEDIAID", "ZPERSONID"]
    ]

    func testSchemaV13EntityCountAndMigrationPlan() {
        XCTAssertEqual(SchemaV12.models.count, 24)
        XCTAssertEqual(SchemaV13.models.count, 28)
        let versions = MomentsMigrationPlan.schemas.map { $0.versionIdentifier }
        guard let v12Index = versions.firstIndex(of: Schema.Version(12, 0, 0)) else {
            return XCTFail("MomentsMigrationPlan.schemas is missing SchemaV12")
        }
        XCTAssertEqual(versions.dropFirst(v12Index + 1).first, Schema.Version(13, 0, 0))
    }

    func testFrozenSchemaV12StoreMigratesToV13PreservingDataAndAddingRitualTables() throws {
        let createdDate = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. Seed a real on-disk V12 store populated across all 24 V12 entities.
        do {
            let v12 = try MomentsPersistence.makeV12Container(url: storeURL)
            let context = v12.mainContext

            let place = SchemaV11.Place(id: "v12-place", name: "Synthetic Cove", latitude: 0.03, longitude: 0.04)
            let trip = SchemaV11.Trip(id: "v12-trip", name: "Synthetic V12 Trip")
            let item = SchemaV11.MediaItem(
                id: "v12-photo-1",
                captureDate: createdDate,
                title: "Synthetic V12 Photo",
                tripID: "v12-trip",
                place: place,
                trip: trip,
                localDayKey: "2026-12-16"
            )
            let memory = SchemaV11.Memory(id: "v12-memory-1", text: "Synthetic V12 memory", mediaItem: item)
            let revision = SchemaV11.MemoryRevision(id: "v12-rev-1", text: "Draft text", baseRevision: 1, memory: memory)
            let override = SchemaV11.PlaceOverride(mediaID: "v12-photo-1", nameOverride: "Synthetic Cove Pier", mediaItem: item)
            let tag = SchemaV11.Tag(id: "v12-tag-1", displayName: "Synthetic Tag")
            let mediaTag = SchemaV11.MediaTag(id: "v12-photo-1:v12-tag-1", mediaItem: item, tag: tag)
            let favorite = SchemaV11.Favorite(isFavorite: true, mediaItem: item)
            let group = UserGroup(id: "v12-group-1", name: "Synthetic Chapter", kind: .chapter)
            let groupItem = UserGroupItem(id: "v12-group-item-1", groupID: "v12-group-1", mediaID: "v12-photo-1")
            let person = Person(id: "v12-person-1", name: "Synthetic Person")
            let face = FaceObservation(
                id: "v12-face-1",
                mediaID: "v12-photo-1",
                rect: (0.1, 0.2, 0.3, 0.3),
                embedding: Data([1, 2, 3, 4]),
                cropData: Data([5, 6]),
                quality: 0.92,
                personID: "v12-person-1",
                confirmed: true
            )
            let scan = FaceScanRecord(id: "v12-photo-1")
            let photoNote = PhotoNote(id: "v12-photo-note-1", mediaID: "v12-photo-1", text: "Synthetic photo note")
            let placeNote = PlaceNote(id: "v12-place-note-1", placeName: "Synthetic Cove", text: "Quiet pier")
            let collectionMemory = CollectionMemory(id: "v12-col-mem-1", scope: .trip, scopeKey: "v12-trip", text: "Synthetic trip memory")
            let importSource = ImportSource(id: "v12-source-1", kind: .folder, name: "Synthetic Folder")
            let decision = LocalDecision(key: "synthetic.v12.decision", value: Data([7]))
            let comment = Comment(id: "v12-comment-1", memoryID: "v12-memory-1", text: "Synthetic comment")
            let circle = DailyCircle(id: "v12-circle-1", zoneName: "moments-circle-v12-circle-1", name: "Synthetic Circle")
            let moment = DailyMoment(id: "v12-moment-1", circleID: "v12-circle-1", createdAt: createdDate, updatedAt: createdDate, remarkText: "Synthetic daily")
            let reply = DailyReply(id: "v12-reply-1", dailyMomentID: "v12-moment-1", text: "Synthetic reply", createdAt: createdDate, updatedAt: createdDate)
            let reaction = DailyReaction(dailyMomentID: "v12-moment-1", accountID: "acct-friend", isLiked: true, changedAt: createdDate)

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
            context.insert(circle)
            context.insert(moment)
            context.insert(reply)
            context.insert(reaction)
            try context.save()
        }

        // Confirm V12 on-disk SQLite has none of the V13 tables yet.
        let tablesBefore = try Self.tableNames(in: storeURL)
        for table in Self.ritualTables {
            XCTAssertFalse(tablesBefore.contains(table), "V12 store should not contain \(table)")
        }

        // 2. Open with the current V13 container + MomentsMigrationPlan.
        do {
            let v13 = try MomentsPersistence.makeContainer(url: storeURL)
            let context = v13.mainContext

            // Existing V12 records & relationships remain intact and new optional fields default to nil.
            let items = try context.fetch(FetchDescriptor<MediaItem>())
            XCTAssertEqual(items.map(\.id), ["v12-photo-1"])
            let migratedItem = try XCTUnwrap(items.first)
            XCTAssertEqual(migratedItem.title, "Synthetic V12 Photo")
            XCTAssertNil(migratedItem.dailySourceJSON)
            XCTAssertEqual(migratedItem.place?.id, "v12-place")
            XCTAssertEqual(migratedItem.trip?.id, "v12-trip")
            XCTAssertEqual(migratedItem.memories.map(\.text), ["Synthetic V12 memory"])
            let migratedMemory = try XCTUnwrap(migratedItem.memories.first)
            XCTAssertNil(migratedMemory.sealedUntilBothWritten)
            XCTAssertFalse(migratedMemory.isSealedUntilBothWritten)
            XCTAssertEqual(migratedMemory.revisions.map(\.text), ["Draft text"])
            XCTAssertEqual(migratedItem.tags.map(\.displayName), ["Synthetic Tag"])
            XCTAssertTrue(migratedItem.isFavorite)
            XCTAssertEqual(migratedItem.placeOverrideName, "Synthetic Cove Pier")

            XCTAssertEqual(try context.fetch(FetchDescriptor<UserGroup>()).map(\.id), ["v12-group-1"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<UserGroupItem>()).map(\.id), ["v12-group-item-1"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<Person>()).map(\.name), ["Synthetic Person"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<FaceObservation>()).map(\.personID), ["v12-person-1"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<FaceScanRecord>()).map(\.id), ["v12-photo-1"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<PhotoNote>()).map(\.text), ["Synthetic photo note"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<PlaceNote>()).map(\.placeName), ["Synthetic Cove"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<CollectionMemory>()).map(\.text), ["Synthetic trip memory"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<ImportSource>()).map(\.name), ["Synthetic Folder"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<LocalDecision>()).map(\.key), ["synthetic.v12.decision"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<Comment>()).map(\.text), ["Synthetic comment"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<DailyCircle>()).map(\.id), ["v12-circle-1"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<DailyMoment>()).map(\.remarkText), ["Synthetic daily"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<DailyReply>()).map(\.text), ["Synthetic reply"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<DailyReaction>()).map(\.id), ["v12-moment-1:acct-friend"])

            // New V13 tables start empty.
            XCTAssertTrue(try context.fetch(FetchDescriptor<MemoryStamp>()).isEmpty)
            XCTAssertTrue(try context.fetch(FetchDescriptor<MilestoneDate>()).isEmpty)
            XCTAssertTrue(try context.fetch(FetchDescriptor<TimeCapsule>()).isEmpty)
            XCTAssertTrue(try context.fetch(FetchDescriptor<WishlistPlace>()).isEmpty)

            // Exercise the two new optional columns on migrated rows.
            migratedItem.dailySourceJSON = "{\"schemaVersion\":1}"
            migratedMemory.sealedUntilBothWritten = true
            XCTAssertTrue(migratedMemory.isSealedUntilBothWritten)

            // Insert synthetic rows into all four V13 tables.
            let stamp = MemoryStamp(
                memoryID: migratedMemory.id,
                accountID: "acct-partner",
                stampKindRaw: MemoryStampKind.love.rawValue,
                changedAt: createdDate
            )
            let milestone = MilestoneDate(
                id: MilestoneDate.togetherStartID,
                title: "Together since",
                kind: .togetherStart,
                dayKey: "2024-06-01",
                repeatsYearly: true,
                note: "Synthetic milestone note",
                linkedTripID: "v12-trip",
                createdByAccountID: "acct-me",
                createdAt: createdDate,
                updatedAt: createdDate,
                updatedBy: "acct-me"
            )
            let capsule = TimeCapsule(
                id: "v13-capsule-1",
                groupID: "v13-capsule-group-1",
                mediaID: "v12-photo-1",
                tripID: "v12-trip",
                authorAccountID: "acct-me",
                title: "Next year",
                text: "Synthetic sealed letter",
                unlockDayKey: "2027-12-17",
                sealedAt: createdDate,
                createdAt: createdDate,
                updatedAt: createdDate
            )
            let wishlist = WishlistPlace(
                id: "v13-wish-1",
                displayName: "Synthetic Harbor Town",
                cityName: "Synthetic Harbor",
                countryCode: "JP",
                latitude: 0.05,
                longitude: 0.06,
                proposedByAccountID: "acct-partner",
                reason: "For the autumn light",
                visitedAt: nil,
                visitedTripID: nil,
                createdAt: createdDate,
                updatedAt: createdDate,
                updatedBy: "acct-partner"
            )

            context.insert(stamp)
            context.insert(milestone)
            context.insert(capsule)
            context.insert(wishlist)
            try context.save()
        }

        // 3. Reopen the upgraded V13 store, verify readback, update, and delete on all 4 new tables.
        do {
            let reopened = try MomentsPersistence.makeContainer(url: storeURL)
            let context = reopened.mainContext

            let item = try XCTUnwrap(try context.fetch(FetchDescriptor<MediaItem>()).first)
            XCTAssertEqual(item.dailySourceJSON, "{\"schemaVersion\":1}")
            let memory = try XCTUnwrap(item.memories.first)
            XCTAssertEqual(memory.sealedUntilBothWritten, true)
            XCTAssertTrue(memory.isSealedUntilBothWritten)

            let stamp = try XCTUnwrap(MemoryStamp.lookup(memoryID: "v12-memory-1", accountID: "acct-partner", in: context))
            XCTAssertEqual(stamp.id, "v12-memory-1:acct-partner")
            XCTAssertEqual(stamp.stampKind, .love)
            stamp.stampKind = nil
            XCTAssertNil(stamp.stampKindRaw)

            let milestones = try context.fetch(FetchDescriptor<MilestoneDate>())
            XCTAssertEqual(milestones.count, 1)
            let milestone = try XCTUnwrap(milestones.first)
            XCTAssertEqual(milestone.id, MilestoneDate.togetherStartID)
            XCTAssertEqual(milestone.kind, .togetherStart)
            XCTAssertEqual(milestone.dayKey, "2024-06-01")
            XCTAssertEqual(milestone.linkedTripID, "v12-trip")

            let capsules = try context.fetch(FetchDescriptor<TimeCapsule>())
            XCTAssertEqual(capsules.count, 1)
            let capsule = try XCTUnwrap(capsules.first)
            XCTAssertEqual(capsule.groupID, "v13-capsule-group-1")
            XCTAssertEqual(capsule.mediaID, "v12-photo-1")
            XCTAssertEqual(capsule.unlockDayKey, "2027-12-17")
            XCTAssertEqual(capsule.text, "Synthetic sealed letter")

            let wishes = try context.fetch(FetchDescriptor<WishlistPlace>())
            XCTAssertEqual(wishes.count, 1)
            let wish = try XCTUnwrap(wishes.first)
            XCTAssertEqual(wish.displayName, "Synthetic Harbor Town")
            XCTAssertEqual(wish.proposedByAccountID, "acct-partner")
            XCTAssertEqual(wish.reason, "For the autumn light")
            XCTAssertFalse(wish.isVisited)

            // Delete all four rows and verify they are removed.
            context.delete(stamp)
            context.delete(milestone)
            context.delete(capsule)
            context.delete(wish)
            try context.save()

            XCTAssertTrue(try context.fetch(FetchDescriptor<MemoryStamp>()).isEmpty)
            XCTAssertTrue(try context.fetch(FetchDescriptor<MilestoneDate>()).isEmpty)
            XCTAssertTrue(try context.fetch(FetchDescriptor<TimeCapsule>()).isEmpty)
            XCTAssertTrue(try context.fetch(FetchDescriptor<WishlistPlace>()).isEmpty)
        }

        // 4. Verify the 4 new tables, their indexes, and all V11 indexes exist on disk.
        let tablesAfter = try Self.tableNames(in: storeURL)
        for table in Self.ritualTables {
            XCTAssertTrue(tablesAfter.contains(table), "V13 store is missing \(table)")
        }
        let indexed = try Self.indexedColumns(in: storeURL)
        for (table, columns) in Self.expectedRitualIndexes {
            for column in columns {
                XCTAssertTrue(
                    indexed[table, default: []].contains(column),
                    "\(table).\(column) has no index after V12 -> V13 migration"
                )
            }
        }
        for (table, columns) in Self.expectedV11Indexes {
            for column in columns {
                XCTAssertTrue(
                    indexed[table, default: []].contains(column),
                    "\(table).\(column) lost its V11 index after V12 -> V13 migration"
                )
            }
        }
    }

    func testChainedV11ThroughV12ToV13MigrationSucceeds() throws {
        do {
            let v11 = try MomentsPersistence.makeV11Container(url: storeURL)
            let context = v11.mainContext
            let trip = SchemaV11.Trip(id: "v11-chain-trip", name: "Chained V11 Trip")
            let item = SchemaV11.MediaItem(id: "v11-chain-photo", title: "Chained V11 Photo", trip: trip)
            let memory = SchemaV11.Memory(id: "v11-chain-memory", text: "Chained V11 memory", mediaItem: item)
            context.insert(trip)
            context.insert(item)
            context.insert(memory)
            context.insert(Comment(id: "v11-chain-comment", memoryID: "v11-chain-memory", text: "Chained comment"))
            try context.save()
        }

        do {
            let v13 = try MomentsPersistence.makeContainer(url: storeURL)
            let context = v13.mainContext

            let item = try XCTUnwrap(try context.fetch(FetchDescriptor<MediaItem>()).first)
            XCTAssertEqual(item.id, "v11-chain-photo")
            XCTAssertEqual(item.trip?.id, "v11-chain-trip")
            XCTAssertNil(item.dailySourceJSON)
            let memory = try XCTUnwrap(item.memories.first)
            XCTAssertEqual(memory.id, "v11-chain-memory")
            XCTAssertNil(memory.sealedUntilBothWritten)
            XCTAssertFalse(memory.isSealedUntilBothWritten)
            XCTAssertEqual(try context.fetch(FetchDescriptor<Comment>()).map(\.id), ["v11-chain-comment"])

            context.insert(TimeCapsule(id: "v11-chain-capsule", text: "Future note", unlockDayKey: "2028-01-01"))
            try context.save()
            XCTAssertEqual(try context.fetch(FetchDescriptor<TimeCapsule>()).map(\.id), ["v11-chain-capsule"])
        }

        let tables = try Self.tableNames(in: storeURL)
        for table in Self.ritualTables {
            XCTAssertTrue(tables.contains(table), "V11 -> V12 -> V13 store is missing \(table)")
        }
        let indexed = try Self.indexedColumns(in: storeURL)
        for (table, columns) in Self.expectedRitualIndexes {
            for column in columns {
                XCTAssertTrue(indexed[table, default: []].contains(column), "\(table).\(column) missing index after V11 -> V13")
            }
        }
        for (table, columns) in Self.expectedV11Indexes {
            for column in columns {
                XCTAssertTrue(indexed[table, default: []].contains(column), "\(table).\(column) missing V11 index after V11 -> V13")
            }
        }
    }

    func testChainedV10ThroughV11AndV12ToV13MigrationSucceeds() throws {
        do {
            let v10 = try MomentsPersistence.makeV10Container(url: storeURL)
            let context = v10.mainContext
            let place = SchemaV10.Place(id: "v10-chain-place", name: "Synthetic V10 Place")
            let item = SchemaV10.MediaItem(id: "v10-chain-photo", title: "Chained V10 Photo", place: place, localDayKey: "2025-05-01")
            let memory = SchemaV10.Memory(id: "v10-chain-memory", text: "Chained V10 memory", mediaItem: item)
            context.insert(place)
            context.insert(item)
            context.insert(memory)
            context.insert(LocalDecision(key: "synthetic.v10.chain", value: Data([9])))
            try context.save()
        }

        let beforeIndexes = try Self.indexedColumns(in: storeURL)
        XCTAssertFalse(beforeIndexes["ZMEDIAITEM", default: []].contains("ZID"))

        do {
            let v13 = try MomentsPersistence.makeContainer(url: storeURL)
            let context = v13.mainContext

            let item = try XCTUnwrap(try context.fetch(FetchDescriptor<MediaItem>()).first)
            XCTAssertEqual(item.id, "v10-chain-photo")
            XCTAssertEqual(item.place?.id, "v10-chain-place")
            XCTAssertNil(item.dailySourceJSON)
            let memory = try XCTUnwrap(item.memories.first)
            XCTAssertEqual(memory.id, "v10-chain-memory")
            XCTAssertNil(memory.sealedUntilBothWritten)
            XCTAssertFalse(memory.isSealedUntilBothWritten)
            XCTAssertEqual(try context.fetch(FetchDescriptor<LocalDecision>()).map(\.key), ["synthetic.v10.chain"])

            context.insert(WishlistPlace(id: "v10-chain-wish", displayName: "Synthetic Ridge"))
            try context.save()
            XCTAssertEqual(try context.fetch(FetchDescriptor<WishlistPlace>()).map(\.id), ["v10-chain-wish"])
        }

        let tables = try Self.tableNames(in: storeURL)
        for table in Self.ritualTables {
            XCTAssertTrue(tables.contains(table), "V10 -> V13 store is missing \(table)")
        }
        let indexed = try Self.indexedColumns(in: storeURL)
        for (table, columns) in Self.expectedRitualIndexes {
            for column in columns {
                XCTAssertTrue(indexed[table, default: []].contains(column), "\(table).\(column) missing index after V10 -> V13")
            }
        }
        for (table, columns) in Self.expectedV11Indexes {
            for column in columns {
                XCTAssertTrue(indexed[table, default: []].contains(column), "\(table).\(column) missing V11 index after V10 -> V13")
            }
        }
    }

    func testFreshV13StoreSupportsRitualTablesCRUDAndIndexes() throws {
        let now = Date(timeIntervalSince1970: 1_700_100_000)
        do {
            let container = try MomentsPersistence.makeContainer(url: storeURL)
            let context = container.mainContext

            let stamp = MemoryStamp(memoryID: "m-fresh", accountID: "acct-me", stampKindRaw: MemoryStampKind.hug.rawValue, changedAt: now)
            let milestone = MilestoneDate(id: "ms-fresh", title: "Synthetic Birthday", kind: .birthday, dayKey: "2026-08-14", createdAt: now, updatedAt: now)
            let capsule = TimeCapsule(id: "tc-fresh", text: "Open in autumn", unlockDayKey: "2027-10-01", sealedAt: now, createdAt: now, updatedAt: now)
            let wish = WishlistPlace(id: "wp-fresh", displayName: "Synthetic Coast", visitedAt: now, visitedTripID: "trip-1", createdAt: now, updatedAt: now)

            context.insert(stamp)
            context.insert(milestone)
            context.insert(capsule)
            context.insert(wish)
            try context.save()

            XCTAssertEqual(try MemoryStamp.lookup(memoryID: "m-fresh", accountID: "acct-me", in: context)?.stampKind, .hug)
            XCTAssertEqual(try context.fetch(FetchDescriptor<MilestoneDate>()).first?.kind, .birthday)
            XCTAssertEqual(try context.fetch(FetchDescriptor<TimeCapsule>()).first?.unlockDayKey, "2027-10-01")
            XCTAssertEqual(try context.fetch(FetchDescriptor<WishlistPlace>()).first?.isVisited, true)

            context.delete(stamp)
            context.delete(milestone)
            context.delete(capsule)
            context.delete(wish)
            try context.save()

            XCTAssertTrue(try context.fetch(FetchDescriptor<MemoryStamp>()).isEmpty)
            XCTAssertTrue(try context.fetch(FetchDescriptor<MilestoneDate>()).isEmpty)
            XCTAssertTrue(try context.fetch(FetchDescriptor<TimeCapsule>()).isEmpty)
            XCTAssertTrue(try context.fetch(FetchDescriptor<WishlistPlace>()).isEmpty)
        }

        let tables = try Self.tableNames(in: storeURL)
        for table in Self.ritualTables {
            XCTAssertTrue(tables.contains(table), "Fresh V13 store is missing \(table)")
        }
        let indexed = try Self.indexedColumns(in: storeURL)
        for (table, columns) in Self.expectedRitualIndexes {
            for column in columns {
                XCTAssertTrue(indexed[table, default: []].contains(column), "\(table).\(column) missing index in fresh V13 store")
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
            throw NSError(domain: "SchemaMigrationV12ToV13Tests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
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
