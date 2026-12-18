import Foundation
import XCTest
@testable import MomentsCore

// Every sync format keeps a fixed sample (SyncFormatSamples.swift): records
// as a build of that format put them in a zone, and what each person's
// device made of them. The samples are frozen when their format is current
// and never edited, so these tests hold the current code to what devices
// already in use write and read:
//
// - it reads every sample record exactly as that format's devices did;
// - it writes every sample record of a format it can still write exactly
//   as they did, field for field, also from how the writing device held it
//   (an account field left empty means the writer);
// - it still lists every field those devices know, with the same kind;
// - two devices fetching a zone written in that format take every record
//   and send nothing back, and an edit they send keeps every other field of
//   the record as that format wrote it.
//
// When SyncFormat.current goes up, the sample of the format below is frozen
// first: run testWriteTheCurrentFormatSample with
// MOMENTS_WRITE_SYNC_FORMAT_SAMPLE set to a file path, paste the JSON into
// SyncFormatSamples.swift as a new constant and list it in `all`.

final class SyncFormatSampleTests: XCTestCase {
    func testEverySampleIsAFormatThisBuildReads() throws {
        XCTAssertFalse(SyncFormatSamples.all.isEmpty)
        for text in SyncFormatSamples.all {
            let sample: SyncFormatSample = try SyncFormatSample.decode(text)
            XCTAssertLessThanOrEqual(sample.format, SyncFormat.current)
            XCTAssertFalse(sample.records.isEmpty)
        }
        let formats: [Int] = try SyncFormatSamples.all.map { try SyncFormatSample.decode($0).format }
        XCTAssertTrue(formats.contains(SyncFormat.current) || formats.contains(SyncFormat.current - 1),
                      "freeze the format below the current one when raising it")
    }

    func testTheFrozenSamplesAreAsFrozen() {
        // A failure means a frozen sample was edited. Never edit one: what
        // devices of that format wrote is already in zones. Add the next
        // format's sample instead.
        let frozen: [String: UInt64] = ["format1": 0xe8b0_e001_0f62_86e6]
        XCTAssertEqual(Self.fingerprint(SyncFormatSamples.format1), frozen["format1"])
        XCTAssertEqual(SyncFormatSamples.all.count, frozen.count, "fingerprint each new sample here when it is frozen")
    }

    /// FNV-1a over the sample's UTF-8 bytes.
    private static func fingerprint(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }

    func testEveryRecordTypeIsInTheFirstSample() throws {
        let baseSample: SyncFormatSample = try SyncFormatSample.decode(SyncFormatSamples.format1)
        let dailySample: SyncFormatSample = try SyncFormatSample.decode(SyncFormatSamples.dailyCircleFormat1)
        let coupleRitualsSample: SyncFormatSample = try SyncFormatSample.decode(SyncFormatSamples.coupleRitualsFormat1)
        let voiceMemorySample: SyncFormatSample = try SyncFormatSample.decode(SyncFormatSamples.voiceMemoryFormat1)
        let baseline16: Set<String> = [
            "Place", "Tag", "Trip", "MediaItem", "PreviewAsset",
            "Memory", "MemoryRevision", "MediaTag", "Favorite", "PlaceOverride",
            "UserGroup", "UserGroupItem", "PhotoNote", "PlaceNote", "CollectionMemory", "Comment"
        ]
        XCTAssertEqual(Set(baseSample.records.map(\.type)), baseline16, "frozen format1 keeps the exact 16 baseline shared types")

        let sharedAndCircleTypes: Set<String> = Set(
            SyncRecordType.allCases
                .filter { $0.spaces.contains(.shared) || $0.spaces.contains(.circle) }
                .map(\.rawValue)
        )
        let combined = Set(baseSample.records.map(\.type))
            .union(dailySample.records.map(\.type))
            .union(coupleRitualsSample.records.map(\.type))
            .union(voiceMemorySample.records.map(\.type))
        XCTAssertEqual(combined, sharedAndCircleTypes, "format1 + dailyCircleFormat1 + coupleRitualsFormat1 + voiceMemoryFormat1 cover every .shared and .circle type")
    }

    func testVoiceMemorySampleRoundTripsOnlyInSharedAndOwn() throws {
        let sample: SyncFormatSample = try SyncFormatSample.decode(SyncFormatSamples.voiceMemoryFormat1)
        let voiceTypes: Set<String> = Set(SyncRecordType.allCases.filter(\.isVoiceMemoryType).map(\.rawValue))
        XCTAssertEqual(Set(sample.records.map(\.type)), voiceTypes)
        XCTAssertEqual(Set(sample.fields.keys), voiceTypes)
        for (typeName, fields) in sample.fields {
            let type: SyncRecordType = try XCTUnwrap(SyncRecordType(rawValue: typeName), typeName)
            XCTAssertEqual(type.spaces, [.shared, .own], "\(typeName) must stay strictly in [.shared, .own]")
            XCTAssertEqual(
                Dictionary(uniqueKeysWithValues: type.spec.fields.map { ($0.name, $0.kind.rawValue) }),
                fields,
                typeName
            )
        }

        let sharedFolder = SyncFixtures.temporaryFolder()
        let ownFolder = SyncFixtures.temporaryFolder()
        let circleFolder = SyncFixtures.temporaryFolder()
        defer {
            try? FileManager.default.removeItem(at: sharedFolder)
            try? FileManager.default.removeItem(at: ownFolder)
            try? FileManager.default.removeItem(at: circleFolder)
        }
        let sharedLocal = InMemorySyncLocalStore()
        let sharedCoordinator = SyncCoordinator(
            accounts: sample.ownerAccounts,
            state: try SyncStateStore(folder: sharedFolder),
            database: .privateDatabase,
            space: .shared,
            local: sharedLocal
        )
        let ownLocal = InMemorySyncLocalStore()
        let ownCoordinator = SyncCoordinator(
            accounts: sample.ownerAccounts,
            state: try SyncStateStore(folder: ownFolder),
            database: .privateDatabase,
            space: .own,
            local: ownLocal
        )
        let circleLocal = InMemorySyncLocalStore()
        let circleCoordinator = SyncCoordinator(
            accounts: sample.ownerAccounts,
            state: try SyncStateStore(folder: circleFolder),
            database: .privateDatabase,
            space: .circle,
            local: circleLocal
        )
        sharedCoordinator.voiceMemoriesEnabled = { true }
        ownCoordinator.voiceMemoriesEnabled = { true }
        circleCoordinator.voiceMemoriesEnabled = { true }

        for entry in sample.records {
            let wire = try entry.wireRecord()
            let ownerExpected = try entry.ownerRecord()
            let partnerExpected = try entry.partnerRecord()

            _ = sharedCoordinator.fetched(wire, recordName: entry.recordName, systemFields: nil)
            XCTAssertTrue(sharedCoordinator.isInZone(ownerExpected.key), entry.recordName)
            XCTAssertEqual(sharedLocal.record(for: ownerExpected.key), ownerExpected, entry.recordName)

            _ = ownCoordinator.fetched(wire, recordName: entry.recordName, systemFields: nil)
            XCTAssertTrue(ownCoordinator.isInZone(ownerExpected.key), entry.recordName)
            XCTAssertEqual(ownLocal.record(for: ownerExpected.key), ownerExpected, entry.recordName)

            XCTAssertNil(circleCoordinator.fetched(wire, recordName: entry.recordName, systemFields: nil), entry.recordName)
            XCTAssertFalse(circleCoordinator.isInZone(ownerExpected.key), entry.recordName)
            XCTAssertNil(circleLocal.record(for: ownerExpected.key), entry.recordName)

            var ownerWritten = sample.ownerAccounts.toWire(ownerExpected)
            ownerWritten.fields[SyncSchema.idField] = .string(ownerWritten.id)
            XCTAssertEqual(sample.knownFields(of: ownerWritten).fields, sample.knownFields(of: wire).fields, entry.recordName)

            var partnerWritten = sample.partnerAccounts.toWire(partnerExpected)
            partnerWritten.fields[SyncSchema.idField] = .string(partnerWritten.id)
            XCTAssertEqual(sample.knownFields(of: partnerWritten).fields, sample.knownFields(of: wire).fields, entry.recordName)
        }
    }

    func testEveryCoupleRitualRecordTypeIsInTheCoupleRitualsSampleAndRoundTripsOnlyInSharedAndOwn() throws {
        let sample: SyncFormatSample = try SyncFormatSample.decode(SyncFormatSamples.coupleRitualsFormat1)
        let coupleTypes: Set<String> = Set(SyncRecordType.allCases.filter(\.isCoupleRitualType).map(\.rawValue))
        XCTAssertEqual(Set(sample.records.map(\.type)), coupleTypes)
        XCTAssertEqual(Set(sample.fields.keys), coupleTypes)
        for (typeName, fields) in sample.fields {
            let type: SyncRecordType = try XCTUnwrap(SyncRecordType(rawValue: typeName), typeName)
            XCTAssertEqual(type.spaces, [.shared, .own], "\(typeName) must stay strictly in [.shared, .own]")
            XCTAssertEqual(
                Dictionary(uniqueKeysWithValues: type.spec.fields.map { ($0.name, $0.kind.rawValue) }),
                fields,
                typeName
            )
        }

        let sharedFolder = SyncFixtures.temporaryFolder()
        let ownFolder = SyncFixtures.temporaryFolder()
        let circleFolder = SyncFixtures.temporaryFolder()
        defer {
            try? FileManager.default.removeItem(at: sharedFolder)
            try? FileManager.default.removeItem(at: ownFolder)
            try? FileManager.default.removeItem(at: circleFolder)
        }
        let sharedLocal = InMemorySyncLocalStore()
        let sharedCoordinator = SyncCoordinator(
            accounts: sample.ownerAccounts,
            state: try SyncStateStore(folder: sharedFolder),
            database: .privateDatabase,
            space: .shared,
            local: sharedLocal
        )
        let ownLocal = InMemorySyncLocalStore()
        let ownCoordinator = SyncCoordinator(
            accounts: sample.ownerAccounts,
            state: try SyncStateStore(folder: ownFolder),
            database: .privateDatabase,
            space: .own,
            local: ownLocal
        )
        let circleLocal = InMemorySyncLocalStore()
        let circleCoordinator = SyncCoordinator(
            accounts: sample.ownerAccounts,
            state: try SyncStateStore(folder: circleFolder),
            database: .privateDatabase,
            space: .circle,
            local: circleLocal
        )
        sharedCoordinator.coupleRitualsEnabled = { true }
        ownCoordinator.coupleRitualsEnabled = { true }
        circleCoordinator.coupleRitualsEnabled = { true }

        for entry in sample.records {
            let wire = try entry.wireRecord()
            let ownerExpected = try entry.ownerRecord()
            let partnerExpected = try entry.partnerRecord()

            // Round-trips in `.shared` and `.own`, and is strictly rejected in `.circle`.
            _ = sharedCoordinator.fetched(wire, recordName: entry.recordName, systemFields: nil)
            XCTAssertTrue(sharedCoordinator.isInZone(ownerExpected.key), entry.recordName)
            XCTAssertEqual(sharedLocal.record(for: ownerExpected.key), ownerExpected, entry.recordName)

            _ = ownCoordinator.fetched(wire, recordName: entry.recordName, systemFields: nil)
            XCTAssertTrue(ownCoordinator.isInZone(ownerExpected.key), entry.recordName)
            XCTAssertEqual(ownLocal.record(for: ownerExpected.key), ownerExpected, entry.recordName)

            XCTAssertNil(circleCoordinator.fetched(wire, recordName: entry.recordName, systemFields: nil), entry.recordName)
            XCTAssertFalse(circleCoordinator.isInZone(ownerExpected.key), entry.recordName)
            XCTAssertNil(circleLocal.record(for: ownerExpected.key), entry.recordName)

            // Round-trip `toWire` matches frozen wire payload for both owner and partner.
            var ownerWritten = sample.ownerAccounts.toWire(ownerExpected)
            ownerWritten.fields[SyncSchema.idField] = .string(ownerWritten.id)
            XCTAssertEqual(sample.knownFields(of: ownerWritten).fields, sample.knownFields(of: wire).fields, entry.recordName)

            var partnerWritten = sample.partnerAccounts.toWire(partnerExpected)
            partnerWritten.fields[SyncSchema.idField] = .string(partnerWritten.id)
            XCTAssertEqual(sample.knownFields(of: partnerWritten).fields, sample.knownFields(of: wire).fields, entry.recordName)
        }
    }

    func testEveryDailyCircleRecordTypeIsInTheDailyCircleSampleAndRoundTripsInAllowedSpaces() throws {
        let sample: SyncFormatSample = try SyncFormatSample.decode(SyncFormatSamples.dailyCircleFormat1)
        let circleTypes: Set<String> = Set(SyncRecordType.allCases.filter { $0.spaces.contains(.circle) }.map(\.rawValue))
        XCTAssertEqual(Set(sample.records.map(\.type)), circleTypes)
        XCTAssertEqual(Set(sample.fields.keys), circleTypes)
        for (typeName, fields) in sample.fields {
            let type: SyncRecordType = try XCTUnwrap(SyncRecordType(rawValue: typeName), typeName)
            XCTAssertEqual(
                Dictionary(uniqueKeysWithValues: type.spec.fields.map { ($0.name, $0.kind.rawValue) }),
                fields,
                typeName
            )
        }

        let circleFolder = SyncFixtures.temporaryFolder()
        let sharedFolder = SyncFixtures.temporaryFolder()
        let ownFolder = SyncFixtures.temporaryFolder()
        defer {
            try? FileManager.default.removeItem(at: circleFolder)
            try? FileManager.default.removeItem(at: sharedFolder)
            try? FileManager.default.removeItem(at: ownFolder)
        }
        let circleLocal = InMemorySyncLocalStore()
        let circleCoordinator = SyncCoordinator(
            accounts: sample.ownerAccounts,
            state: try SyncStateStore(folder: circleFolder),
            database: .privateDatabase,
            space: .circle,
            local: circleLocal
        )
        let sharedLocal = InMemorySyncLocalStore()
        let sharedCoordinator = SyncCoordinator(
            accounts: sample.ownerAccounts,
            state: try SyncStateStore(folder: sharedFolder),
            database: .privateDatabase,
            space: .shared,
            local: sharedLocal
        )
        let ownLocal = InMemorySyncLocalStore()
        let ownCoordinator = SyncCoordinator(
            accounts: sample.ownerAccounts,
            state: try SyncStateStore(folder: ownFolder),
            database: .privateDatabase,
            space: .own,
            local: ownLocal
        )

        for entry in sample.records {
            let wire = try entry.wireRecord()
            let ownerExpected = try entry.ownerRecord()
            let partnerExpected = try entry.partnerRecord()

            // Every daily/circle record round-trips in `.circle` and is rejected by `.own`.
            _ = circleCoordinator.fetched(wire, recordName: entry.recordName, systemFields: nil)
            XCTAssertTrue(circleCoordinator.isInZone(ownerExpected.key), entry.recordName)
            XCTAssertEqual(circleLocal.record(for: ownerExpected.key), ownerExpected, entry.recordName)

            XCTAssertNil(ownCoordinator.fetched(wire, recordName: entry.recordName, systemFields: nil), entry.recordName)
            XCTAssertFalse(ownCoordinator.isInZone(ownerExpected.key), entry.recordName)
            XCTAssertNil(ownLocal.record(for: ownerExpected.key), entry.recordName)

            // `.shared` accepts DailyMoment/DailyReply/DailyReaction and rejects CircleMeta.
            if wire.type.spaces.contains(.shared) {
                _ = sharedCoordinator.fetched(wire, recordName: entry.recordName, systemFields: nil)
                XCTAssertTrue(sharedCoordinator.isInZone(ownerExpected.key), entry.recordName)
                XCTAssertEqual(sharedLocal.record(for: ownerExpected.key), ownerExpected, entry.recordName)
            } else {
                XCTAssertNil(sharedCoordinator.fetched(wire, recordName: entry.recordName, systemFields: nil), entry.recordName)
                XCTAssertFalse(sharedCoordinator.isInZone(ownerExpected.key), entry.recordName)
                XCTAssertNil(sharedLocal.record(for: ownerExpected.key), entry.recordName)
            }

            // Round-trip `toWire` matches the frozen wire payload for both owner and partner.
            var ownerWritten = sample.ownerAccounts.toWire(ownerExpected)
            ownerWritten.fields[SyncSchema.idField] = .string(ownerWritten.id)
            XCTAssertEqual(sample.knownFields(of: ownerWritten).fields, sample.knownFields(of: wire).fields, entry.recordName)

            var partnerWritten = sample.partnerAccounts.toWire(partnerExpected)
            partnerWritten.fields[SyncSchema.idField] = .string(partnerWritten.id)
            XCTAssertEqual(sample.knownFields(of: partnerWritten).fields, sample.knownFields(of: wire).fields, entry.recordName)
        }
    }

    func testEveryOwnOnlyRecordTypeIsInTheOwnPeopleSampleAndRoundTripsOnlyInOwnZone() throws {
        let sample: SyncFormatSample = try SyncFormatSample.decode(SyncFormatSamples.ownPeopleFormat1)
        let ownOnlyTypes: Set<String> = Set(SyncRecordType.allCases.filter { $0.spaces == [.own] }.map(\.rawValue))
        XCTAssertEqual(Set(sample.records.map(\.type)), ownOnlyTypes)
        XCTAssertEqual(Set(sample.fields.keys), ownOnlyTypes)
        for (typeName, fields) in sample.fields {
            let type: SyncRecordType = try XCTUnwrap(SyncRecordType(rawValue: typeName), typeName)
            XCTAssertEqual(
                Dictionary(uniqueKeysWithValues: type.spec.fields.map { ($0.name, $0.kind.rawValue) }),
                fields,
                typeName
            )
        }
        let ownFolder = SyncFixtures.temporaryFolder()
        let sharedFolder = SyncFixtures.temporaryFolder()
        defer {
            try? FileManager.default.removeItem(at: ownFolder)
            try? FileManager.default.removeItem(at: sharedFolder)
        }
        let ownLocal = InMemorySyncLocalStore()
        let ownCoordinator = SyncCoordinator(
            accounts: sample.ownerAccounts,
            state: try SyncStateStore(folder: ownFolder),
            database: .privateDatabase,
            space: .own,
            local: ownLocal
        )
        let sharedCoordinator = SyncCoordinator(
            accounts: sample.ownerAccounts,
            state: try SyncStateStore(folder: sharedFolder),
            database: .privateDatabase,
            space: .shared,
            local: InMemorySyncLocalStore()
        )
        for entry in sample.records {
            let wire: SyncRecord = try entry.wireRecord()
            let ownerExpected: SyncRecord = try entry.ownerRecord()
            // Shared coordinator refuses every own-only record.
            XCTAssertNil(sharedCoordinator.fetched(wire, recordName: entry.recordName, systemFields: nil))
            // Own coordinator round-trips every field identically.
            _ = ownCoordinator.fetched(wire, recordName: entry.recordName, systemFields: nil)
            XCTAssertTrue(ownCoordinator.isInZone(ownerExpected.key), entry.recordName)
            XCTAssertEqual(ownLocal.record(for: ownerExpected.key), ownerExpected, entry.recordName)

            var written: SyncRecord = sample.ownerAccounts.toWire(ownerExpected)
            written.fields[SyncSchema.idField] = .string(written.id)
            XCTAssertEqual(sample.knownFields(of: written).fields, sample.knownFields(of: wire).fields, entry.recordName)
        }
    }

    func testTheSchemaStillListsEveryFieldOfEveryFormatWithTheSameKind() throws {
        for text in SyncFormatSamples.all {
            let sample: SyncFormatSample = try SyncFormatSample.decode(text)
            for (typeName, fields) in sample.fields {
                let type: SyncRecordType = try XCTUnwrap(SyncRecordType(rawValue: typeName), typeName)
                for (name, kind) in fields {
                    XCTAssertEqual(type.spec.field(name)?.kind.rawValue, kind, "format \(sample.format): \(typeName).\(name)")
                }
            }
        }
    }

    func testThisBuildReadsEverySampleRecordAsItsFormatDid() throws {
        for text in SyncFormatSamples.all {
            let sample: SyncFormatSample = try SyncFormatSample.decode(text)
            for entry in sample.records {
                let wire: SyncRecord = try entry.wireRecord()
                for (accounts, expected) in [(sample.ownerAccounts, try entry.ownerRecord()), (sample.partnerAccounts, try entry.partnerRecord())] {
                    let coordinator = SyncCoordinator(
                        accounts: accounts, state: try SyncStateStore(folder: SyncFixtures.temporaryFolder()),
                        database: .privateDatabase, local: InMemorySyncLocalStore()
                    )
                    XCTAssertTrue(SyncFormat.format(of: wire) <= SyncFormat.current)
                    let read: SyncRecord = accounts.fromWire(coordinator.decodeID(wire))
                    XCTAssertEqual(read, expected, "format \(sample.format): \(entry.type) \(entry.recordName)")
                    try? FileManager.default.removeItem(at: coordinator.state.folder)
                }
            }
        }
    }

    func testThisBuildWritesEverySampleRecordAsItsFormatDid() throws {
        for text in SyncFormatSamples.all {
            let sample: SyncFormatSample = try SyncFormatSample.decode(text)
            guard sample.format >= SyncFormat.oldestWritable else { continue }
            for entry in sample.records {
                let wire: SyncRecord = try entry.wireRecord()
                var writers: [(SyncAccountMap, SyncRecord)] = [
                    (sample.ownerAccounts, try entry.ownerRecord()), (sample.partnerAccounts, try entry.partnerRecord())
                ]
                if let held = try entry.heldRecord() { writers.append((sample.ownerAccounts, held)) }
                for (accounts, local) in writers {
                    var written: SyncRecord = accounts.toWire(local)
                    XCTAssertEqual(SyncRecordName.make(type: written.type, id: written.id), entry.recordName)
                    written.fields[SyncSchema.idField] = .string(written.id)
                    XCTAssertEqual(
                        sample.knownFields(of: written).fields, sample.knownFields(of: wire).fields,
                        "format \(sample.format): \(entry.type) \(entry.recordName)"
                    )
                }
            }
        }
    }

    func testTwoDevicesTakeAZoneOfEachFormatAsItIsAndSendNothingBack() throws {
        for text in SyncFormatSamples.all {
            let sample: SyncFormatSample = try SyncFormatSample.decode(text)
            let zone = InMemorySyncServer()
            for entry in sample.records {
                let saved = zone.save(try entry.wireRecord(), recordName: entry.recordName, systemFields: nil)
                guard case .saved? = saved else { return XCTFail("could not seed \(entry.recordName)") }
            }
            let his: SampleDevice = try SampleDevice(accounts: sample.ownerAccounts, database: .privateDatabase, zone: zone)
            let hers: SampleDevice = try SampleDevice(accounts: sample.partnerAccounts, database: .sharedDatabase, zone: zone)
            defer { his.remove(); hers.remove() }
            for (device, expected) in [(his, try sample.records.map { try $0.ownerRecord() }), (hers, try sample.records.map { try $0.partnerRecord() })] {
                device.driver.fetch()
                XCTAssertEqual(device.local.records.count, expected.count, "format \(sample.format)")
                for record in expected {
                    XCTAssertEqual(device.local.record(for: record.key), record, "format \(sample.format): \(record.key)")
                }
                device.coordinator.reconcile(localRecords: Array(device.local.records.values))
                XCTAssertTrue(device.coordinator.pending.isEmpty, "format \(sample.format): nothing goes back")
            }

            // She edits her memory; the zone keeps every other field of it as
            // the sample's format wrote it, and his device takes the edit.
            let memoryEntry: SyncFormatSample.Entry = try XCTUnwrap(sample.records.first { entry in
                entry.type == SyncRecordType.memory.rawValue
                    && (try? entry.partnerRecord())?.fields["authorAccountID"] == .string(SyncAccountMap.localAlias)
            })
            var edited: SyncRecord = try memoryEntry.partnerRecord()
            edited["text"] = .string("Synthetic words, edited")
            edited["revision"] = .int((edited.int("revision") ?? 1) + 1)
            edited["updatedAt"] = .date(SyncFixtures.at(9_000))
            edited["updatedBy"] = .string(SyncAccountMap.localAlias)
            hers.local.write(edited)
            hers.coordinator.localRecordChanged(edited.key)
            hers.driver.send()
            XCTAssertTrue(hers.coordinator.pending.isEmpty)

            let onServer: SyncRecord = try XCTUnwrap(zone.record(type: .memory, recordName: memoryEntry.recordName))
            let before: SyncRecord = try memoryEntry.wireRecord()
            let changed: Set<String> = ["text", "revision", "updatedAt", "updatedBy"]
            for (name, value) in sample.knownFields(of: before).fields where !changed.contains(name) {
                XCTAssertEqual(onServer[name], value, "format \(sample.format): \(name) kept")
            }
            XCTAssertEqual(onServer["text"], .string("Synthetic words, edited"))
            his.driver.fetch()
            let onHisMac: SyncRecord? = his.local.record(for: try memoryEntry.ownerRecord().key)
            XCTAssertEqual(onHisMac?["text"], .string("Synthetic words, edited"))
            XCTAssertEqual(onHisMac?["authorAccountID"], .string(sample.partner))
        }
    }

    /// Freezes the current format's sample. Runs only when asked.
    func testWriteTheCurrentFormatSample() throws {
        guard let path = ProcessInfo.processInfo.environment["MOMENTS_WRITE_SYNC_FORMAT_SAMPLE"] else {
            throw XCTSkip("set MOMENTS_WRITE_SYNC_FORMAT_SAMPLE to a file path to freeze the current format's sample")
        }
        let text: String = try SyncFormatSampleMaker.make()
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        XCTAssertEqual(try SyncFormatSample.decode(text).format, SyncFormat.current)
    }
}

/// One device in a sample test: a local store, its sync state and a
/// connection to the zone.
private final class SampleDevice {
    let local = InMemorySyncLocalStore()
    let coordinator: SyncCoordinator
    let driver: InMemorySyncDriver

    init(accounts: SyncAccountMap, database: SyncDatabaseScope, zone: InMemorySyncServer) throws {
        let state: SyncStateStore = try SyncStateStore(folder: SyncFixtures.temporaryFolder())
        coordinator = SyncCoordinator(accounts: accounts, state: state, database: database, local: local)
        driver = InMemorySyncDriver(coordinator: coordinator, server: zone)
    }

    func remove() {
        try? FileManager.default.removeItem(at: coordinator.state.folder)
    }
}

// MARK: The sample's shape

/// A frozen sample of one sync format (see SyncFormatSampleTests).
struct SyncFormatSample: Codable {
    struct Entry: Codable {
        var type: String
        var recordName: String
        /// The record as the zone holds it: its fields, the Moments ID
        /// field, and (from format 2 on) the format stamp.
        var wire: [String: SampleValue]
        /// What his device (the share's owner) makes of it.
        var owner: Local
        /// What her device (the participant) makes of it.
        var partner: Local
        /// How his device held the record when it wrote it, where that is
        /// not how it reads it back: an account field left empty, which
        /// means him and goes out as his account.
        var held: Local?

        func wireRecord() throws -> SyncRecord {
            SyncRecord(type: try recordType(), id: recordName, fields: wire.mapValues(\.value))
        }

        func ownerRecord() throws -> SyncRecord { try owner.record(type: recordType()) }
        func partnerRecord() throws -> SyncRecord { try partner.record(type: recordType()) }
        func heldRecord() throws -> SyncRecord? { try held.map { try $0.record(type: recordType()) } }

        private func recordType() throws -> SyncRecordType {
            guard let type = SyncRecordType(rawValue: type) else { throw SampleError.unknownType(type) }
            return type
        }
    }

    struct Local: Codable {
        var id: String
        var fields: [String: SampleValue]

        func record(type: SyncRecordType) -> SyncRecord {
            SyncRecord(type: type, id: id, fields: fields.mapValues(\.value))
        }
    }

    var format: Int
    /// The owner's and the partner's account IDs (synthetic).
    var owner: String
    var partner: String
    /// Every field the format's devices know, by record type: name to kind.
    var fields: [String: [String: String]]
    var records: [Entry]

    var ownerAccounts: SyncAccountMap { SyncAccountMap(currentAccountID: owner, partnerAccountID: partner) }
    var partnerAccounts: SyncAccountMap { SyncAccountMap(currentAccountID: partner, partnerAccountID: owner) }

    /// The fields of a wire record that this format's devices know, with the
    /// Moments ID field (which every format writes).
    func knownFields(of record: SyncRecord) -> SyncRecord {
        let known: [String: String] = fields[record.type.rawValue] ?? [:]
        var copy = record
        copy.fields = record.fields.filter { known[$0.key] != nil || $0.key == SyncSchema.idField }
        return copy
    }

    static func decode(_ text: String) throws -> SyncFormatSample {
        try JSONDecoder().decode(SyncFormatSample.self, from: Data(text.utf8))
    }

    enum SampleError: Error { case unknownType(String) }
}

/// A field value in a sample, spelled out on one line so the JSON reads
/// plainly and round-trips exactly: `<kind> <value>`, with dates in whole
/// milliseconds since 1970, data in base64, and an asset as its checksum,
/// size and pixel size.
struct SampleValue: Codable, Equatable {
    var value: SyncValue

    init(_ value: SyncValue) { self.value = value }

    init(from decoder: Decoder) throws {
        let box = try decoder.singleValueContainer()
        let text: String = try box.decode(String.self)
        guard let parsed = Self.parse(text) else {
            throw DecodingError.dataCorruptedError(in: box, debugDescription: "not a sample value: \(text)")
        }
        value = parsed
    }

    func encode(to encoder: Encoder) throws {
        var box = encoder.singleValueContainer()
        try box.encode(text)
    }

    var text: String {
        let payload: String
        switch value {
        case .string(let text), .reference(let text): payload = text
        case .int(let number): payload = String(number)
        case .double(let number): payload = String(number)
        case .bool(let flag): payload = flag ? "true" : "false"
        case .date(let date): payload = String(Int64((date.timeIntervalSince1970 * 1000).rounded()))
        case .data(let data): payload = data.base64EncodedString()
        case .asset(let asset): payload = "\(asset.sha256) \(asset.byteCount) \(asset.pixelWidth) \(asset.pixelHeight)"
        }
        return value.kind.rawValue + " " + payload
    }

    private static func parse(_ text: String) -> SyncValue? {
        guard let space = text.firstIndex(of: " "), let kind = SyncFieldKind(rawValue: String(text[..<space])) else { return nil }
        let payload = String(text[text.index(after: space)...])
        switch kind {
        case .string: return .string(payload)
        case .reference: return .reference(payload)
        case .int: return Int(payload).map(SyncValue.int)
        case .double: return Double(payload).map(SyncValue.double)
        case .bool: return payload == "true" ? .bool(true) : payload == "false" ? .bool(false) : nil
        case .date: return Int64(payload).map { SyncValue.date(Date(timeIntervalSince1970: Double($0) / 1000)) }
        case .data: return Data(base64Encoded: payload).map(SyncValue.data)
        case .asset:
            let parts = payload.split(separator: " ")
            guard parts.count == 4, let size = Int(parts[1]), let width = Int(parts[2]), let height = Int(parts[3]) else { return nil }
            return .asset(SyncAssetRef(sha256: String(parts[0]), byteCount: size, pixelWidth: width, pixelHeight: height))
        }
    }
}

// MARK: Freezing a sample

/// Builds the current format's sample: synthetic records of every type, with
/// every field set, written by either person, as the owner's device holds
/// them; then what goes on the wire and what each device reads back.
enum SyncFormatSampleMaker {
    static func make() throws -> String {
        let owner: String = SyncFixtures.ownerAccount
        let partner: String = SyncFixtures.partnerAccount
        let his = SyncAccountMap(currentAccountID: owner, partnerAccountID: partner)
        let hers = SyncAccountMap(currentAccountID: partner, partnerAccountID: owner)
        var entries: [SyncFormatSample.Entry] = []
        for local in records(partner: partner) {
            var wire: SyncRecord = his.toWire(local)
            wire.fields[SyncSchema.idField] = .string(wire.id)
            if SyncFormat.current > 1 { wire = SyncFormat.stamped(wire, format: SyncFormat.current) }
            let recordName: String = SyncRecordName.make(type: wire.type, id: wire.id)
            var named = wire
            named.id = recordName
            let decoder = SyncCoordinator(
                accounts: his, state: try SyncStateStore(folder: SyncFixtures.temporaryFolder()),
                database: .privateDatabase, local: InMemorySyncLocalStore()
            )
            defer { try? FileManager.default.removeItem(at: decoder.state.folder) }
            let onHisMac: SyncRecord = his.fromWire(decoder.decodeID(named))
            let onHerMac: SyncRecord = hers.fromWire(decoder.decodeID(named))
            let held: SyncFormatSample.Local? = local == onHisMac
                ? nil : SyncFormatSample.Local(id: local.id, fields: local.fields.mapValues(SampleValue.init))
            entries.append(SyncFormatSample.Entry(
                type: wire.type.rawValue,
                recordName: recordName,
                wire: wire.fields.mapValues(SampleValue.init),
                owner: SyncFormatSample.Local(id: onHisMac.id, fields: onHisMac.fields.mapValues(SampleValue.init)),
                partner: SyncFormatSample.Local(id: onHerMac.id, fields: onHerMac.fields.mapValues(SampleValue.init)),
                held: held
            ))
        }
        var fields: [String: [String: String]] = [:]
        for type in SyncRecordType.allCases {
            fields[type.rawValue] = Dictionary(uniqueKeysWithValues: type.spec.fields.map { ($0.name, $0.kind.rawValue) })
        }
        return try layout(SyncFormatSample(format: SyncFormat.current, owner: owner, partner: partner, fields: fields, records: entries))
    }

    /// One line per record type and per view of a record, so a sample
    /// stays short and readable.
    private static func layout(_ sample: SyncFormatSample) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        func json<T: Encodable>(_ value: T) throws -> String { String(decoding: try encoder.encode(value), as: UTF8.self) }
        var lines: [String] = ["{"]
        lines.append("  \"format\": \(sample.format),")
        lines.append("  \"owner\": \(try json(sample.owner)),")
        lines.append("  \"partner\": \(try json(sample.partner)),")
        lines.append("  \"fields\": {")
        let types: [String] = sample.fields.keys.sorted()
        for (index, type) in types.enumerated() {
            lines.append("    \(try json(type)): \(try json(sample.fields[type]))" + (index < types.count - 1 ? "," : ""))
        }
        lines.append("  },")
        lines.append("  \"records\": [")
        for (index, entry) in sample.records.enumerated() {
            lines.append("    {\"type\": \(try json(entry.type)), \"recordName\": \(try json(entry.recordName)),")
            lines.append("     \"wire\": \(try json(entry.wire)),")
            lines.append("     \"owner\": \(try json(entry.owner)),")
            if let held = entry.held {
                lines.append("     \"partner\": \(try json(entry.partner)),")
                lines.append("     \"held\": \(try json(held))}" + (index < sample.records.count - 1 ? "," : ""))
            } else {
                lines.append("     \"partner\": \(try json(entry.partner))}" + (index < sample.records.count - 1 ? "," : ""))
            }
        }
        lines.append("  ]")
        lines.append("}")
        return lines.joined(separator: "\n")
    }

    private static func date(_ seconds: Double) -> SyncValue { .date(SyncFixtures.at(seconds)) }

    /// Every type, every field, as the owner's device holds them. `local-me`
    /// is him; `partner` is her account.
    private static func records(partner: String) -> [SyncRecord] {
        let me: String = SyncAccountMap.localAlias
        return [
            SyncRecord(type: .place, id: "place-city", fields: [
                "name": .string("Synthetic City"), "kindRaw": .string("city"),
                "latitude": .double(0.015625), "longitude": .double(-0.03125),
                "mapLink": .string("maps://synthetic/city"),
                "updatedAt": date(10), "updatedBy": .string(me)
            ]),
            SyncRecord(type: .place, id: "place-spot", fields: [
                "name": .string("Synthetic Spot"), "kindRaw": .string("spot"),
                "latitude": .double(0.0078125), "longitude": .double(-0.0234375),
                "parentID": .reference("place-city"),
                "updatedAt": date(11), "updatedBy": .string(partner)
            ]),
            SyncRecord(type: .tag, id: "tag-sea", fields: [
                "normalizedName": .string("sea"), "displayName": .string("Sea"),
                "updatedAt": date(12), "updatedBy": .string(me)
            ]),
            SyncRecord(type: .trip, id: "trip-1", fields: [
                "name": .string("Synthetic trip"), "startDate": date(0), "endDate": date(86_400),
                "overrideName": .string("A synthetic name"), "mergeOverrideID": .string("trip-0"),
                "splitOverrideDayKeys": .string("2023-11-14,2023-11-15"),
                "suggestionStatusRaw": .string("confirmed"), "confirmedAt": date(20),
                "updatedAt": date(21), "updatedBy": .string(partner)
            ]),
            // An ID that is not a valid record name: hashed, and carried in
            // the Moments ID field.
            SyncRecord(type: .trip, id: "Synthetic trip / two", fields: [
                "name": .string("Synthetic trip two"), "startDate": date(200_000),
                "updatedAt": date(22), "updatedBy": .string(me)
            ]),
            SyncRecord(type: .mediaItem, id: "media-his", fields: [
                "captureDate": date(100), "latitude": .double(0.0078125), "longitude": .double(-0.0234375),
                "kindRaw": .string("photo"), "width": .int(4000), "height": .int(3000), "isScreenshot": .bool(false),
                "tripID": .reference("trip-1"), "placeID": .reference("place-spot"),
                "originalContentHash": .string("sha256-synthetic-his"), "perceptualHash": .string("00ff00ff00ff00ff"),
                "localTimeZoneOffsetMinutes": .int(60), "localDayKey": .string("2023-11-14"),
                "timeZoneIdentifier": .string("Etc/GMT-1"), "timeConfidenceRaw": .string("exif"),
                "userCorrectedCaptureDateUTC": date(90), "duration": .double(0),
                "ownerAccountID": .string(me), "updatedAt": date(30), "updatedBy": .string(me)
            ]),
            SyncRecord(type: .mediaItem, id: "media-hers", fields: [
                "captureDate": date(200), "kindRaw": .string("video"), "width": .int(1920), "height": .int(1080),
                "isScreenshot": .bool(false), "tripID": .reference("trip-1"),
                "originalContentHash": .string("sha256-synthetic-hers"), "duration": .double(12.5),
                "localDayKey": .string("2023-11-14"),
                "deletedAt": date(300), "deletedBy": .string(partner),
                "ownerAccountID": .string(partner), "updatedAt": date(31), "updatedBy": .string(partner)
            ]),
            // Imported before sharing: no owner yet, which means him.
            SyncRecord(type: .mediaItem, id: "media-before-sharing", fields: [
                "captureDate": date(150), "kindRaw": .string("photo"), "width": .int(3000), "height": .int(2000),
                "isScreenshot": .bool(false), "tripID": .reference("trip-1"),
                "originalContentHash": .string("sha256-synthetic-early"), "localDayKey": .string("2023-11-14"),
                "updatedAt": date(33), "updatedBy": .string(me)
            ]),
            SyncRecord(type: .previewAsset, id: "preview:media-his", fields: [
                "mediaID": .reference("media-his"),
                "preview": .asset(SyncAssetRef(sha256: "5a5a5a5a", byteCount: 400_000, pixelWidth: 2048, pixelHeight: 1536)),
                "updatedAt": date(32), "updatedBy": .string(me)
            ]),
            SyncRecord(type: .memory, id: "memory-his", fields: [
                "mediaID": .reference("media-his"), "text": .string("Synthetic words of his"),
                "authorAccountID": .string(me), "createdAt": date(40), "revision": .int(3),
                "updatedAt": date(41), "updatedBy": .string(me)
            ]),
            SyncRecord(type: .memory, id: "memory-hers", fields: [
                "mediaID": .reference("media-his"), "text": .string("Synthetic words of hers"),
                "authorAccountID": .string(partner), "createdAt": date(42), "revision": .int(1),
                "updatedAt": date(43), "updatedBy": .string(partner)
            ]),
            // Written before sharing: no author yet, which means him.
            SyncRecord(type: .memory, id: "memory-before-sharing", fields: [
                "mediaID": .reference("media-before-sharing"), "text": .string("Synthetic words from before"),
                "createdAt": date(34), "revision": .int(1), "updatedAt": date(35), "updatedBy": .string(me)
            ]),
            SyncRecord(type: .memoryRevision, id: "revision-1", fields: [
                "memoryID": .reference("memory-his"), "text": .string("Earlier synthetic words"),
                "editedBy": .string(partner), "editedAt": date(44), "baseRevision": .int(2),
                "reason": .string("conflict")
            ]),
            SyncRecord(type: .mediaTag, id: "media-his:tag-sea", fields: [
                "mediaID": .reference("media-his"), "tagID": .reference("tag-sea"),
                "updatedAt": date(45), "updatedBy": .string(partner)
            ]),
            SyncRecord(type: .favorite, id: "media-his:" + me, fields: [
                "mediaID": .reference("media-his"), "accountID": .string(me),
                "isFavorite": .bool(true), "changedAt": date(46)
            ]),
            SyncRecord(type: .favorite, id: "media-his:" + partner, fields: [
                "mediaID": .reference("media-his"), "accountID": .string(partner),
                "isFavorite": .bool(false), "changedAt": date(47)
            ]),
            SyncRecord(type: .placeOverride, id: "media-his:" + me, fields: [
                "placeID": .reference("place-spot"), "mediaID": .reference("media-his"),
                "accountID": .string(me), "nameOverride": .string("A synthetic corner"),
                "mapLinkOverride": .string("maps://synthetic/corner"),
                "latitude": .double(0.00390625), "longitude": .double(-0.01171875),
                "updatedAt": date(48), "updatedBy": .string(me)
            ]),
            SyncRecord(type: .userGroup, id: "group-1", fields: [
                "name": .string("Synthetic collection"), "kindRaw": .string("smart"),
                "rulesData": .data(Data("{\"rules\":[]}".utf8)), "ownerAccountID": .string(me),
                "createdAt": date(50), "updatedAt": date(51)
            ]),
            SyncRecord(type: .userGroupItem, id: "group-1:media-his", fields: [
                "groupID": .reference("group-1"), "mediaID": .reference("media-his"),
                "addedBy": .string(partner), "excluded": .bool(false), "addedAt": date(52)
            ]),
            SyncRecord(type: .photoNote, id: "note-his", fields: [
                "mediaID": .reference("media-his"), "authorAccountID": .string(me),
                "text": .string("A synthetic note"), "createdAt": date(53), "updatedAt": date(54)
            ]),
            SyncRecord(type: .placeNote, id: "place-note-hers", fields: [
                "placeKey": .string("place-spot"), "placeName": .string("Synthetic Spot"),
                "text": .string("Her synthetic words about the spot"), "authorAccountID": .string(partner),
                "sourceNoteID": .reference("note-his"), "updatedAt": date(55)
            ]),
            SyncRecord(type: .collectionMemory, id: "day-his", fields: [
                "scopeRaw": .string("day"), "scopeKey": .string("2023-11-14"),
                "text": .string("His synthetic words about the day"), "authorAccountID": .string(me),
                "createdAt": date(56), "sourceNoteID": .reference("note-his"), "updatedAt": date(57)
            ]),
            SyncRecord(type: .comment, id: "comment-hers", fields: [
                "memoryID": .reference("memory-his"), "text": .string("Her synthetic comment"),
                "authorAccountID": .string(partner), "createdAt": date(58), "updatedAt": date(58)
            ]),
            SyncRecord(type: .comment, id: "reply-his", fields: [
                "memoryID": .reference("memory-his"), "parentCommentID": .reference("comment-hers"),
                "text": .string("His synthetic reply"), "authorAccountID": .string(me),
                "createdAt": date(59), "updatedAt": date(59)
            ]),
            // A comment kept without its author, which means him.
            SyncRecord(type: .comment, id: "comment-unsigned", fields: [
                "memoryID": .reference("memory-before-sharing"), "text": .string("His unsigned synthetic comment"),
                "createdAt": date(60), "updatedAt": date(60)
            ])
        ]
    }
}
