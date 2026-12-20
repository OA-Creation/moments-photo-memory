import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import SwiftData
import UniformTypeIdentifiers
import XCTest
@testable import Moments

/// End-to-end SwiftData & disk tests for Own-Zone 3C: `PersonAvatarFiles`,
/// `Person`, `PeopleGroup`, `KnownPlaceBook`, `FaceObservation`, and
/// `SyncLibrarySnapshot` incremental tracking.
@MainActor
final class OwnZonePeopleCodingTests: XCTestCase {
    private let ownerAccount = "_owner0000000000000000000000000001"
    private let partnerAccount = "_partner00000000000000000000000002"
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private var containers: [ModelContainer] = []
    private var tempFolders: [URL] = []

    override func tearDown() {
        containers.removeAll()
        for folder in tempFolders { try? FileManager.default.removeItem(at: folder) }
        tempFolders.removeAll()
        super.tearDown()
    }

    private func makeContext() throws -> ModelContext {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        return container.mainContext
    }

    private func makeTempFolder(_ prefix: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "moments-\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
        tempFolders.append(url)
        return url
    }

    private func makeSyntheticJPEG(width: Int, height: Int, withEXIF: Bool) throws -> Data {
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 0.25, green: 0.55, blue: 0.75, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil))
        var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
        if withEXIF {
            props[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifUserComment: "Synthetic camera note"]
            props[kCGImagePropertyGPSDictionary] = [kCGImagePropertyGPSLatitude: 0.01, kCGImagePropertyGPSLongitude: 0.02]
        }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    // MARK: - PersonAvatarFiles

    func testKeyFaceChangeSurvivesRelaunchBeforeAvatarUpload() throws {
        let folder = makeTempFolder("avatar-relaunch")
        precondition(TestDataIsolationGuard.isTestProcess && folder.path.hasPrefix(FileManager.default.temporaryDirectory.path + "/"))
        let files = PersonAvatarFiles(folder: folder)
        let context = try makeContext()
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        func launch() -> SwiftDataSyncStore {
            SwiftDataSyncStore(context: ModelContext(context.container), accounts: accounts,
                               orphans: SyncOrphanLinks(file: nil), avatars: files)
        }
        let person = SyncRecordKey(.person, "p")
        context.insert(Person(id: "p", name: "Synthetic"))
        let a = try makeSyntheticJPEG(width: 80, height: 80, withEXIF: false)
        let b = try makeSyntheticJPEG(width: 120, height: 120, withEXIF: false)
        for (id, bytes) in [("a", a), ("b", b)] {
            context.insert(FaceObservation(id: id, mediaID: id, rect: (0, 0, 1, 1),
                                           embedding: Data(), cropData: bytes, quality: 1, personID: "p"))
        }
        let choice = LocalDecision(key: PeopleDecisionKeys.keyFaces,
                                   value: try XCTUnwrap(LibraryDecisions.encode(["p": "a"])), updatedAt: t0)
        context.insert(choice)
        try context.save()
        let old = try XCTUnwrap(PersonAvatarFiles.renderAvatar(fromCropData: a))
        let new = try XCTUnwrap(PersonAvatarFiles.renderAvatar(fromCropData: b))
        XCTAssertEqual(launch().record(for: person)?["avatar"], .asset(old.asset))

        choice.value = try XCTUnwrap(LibraryDecisions.encode(["p": "b"]))
        choice.updatedAt = t0.addingTimeInterval(1)
        try context.save()
        let store = launch()
        let server = InMemorySyncServer()
        let coordinator = SyncCoordinator(
            accounts: accounts, state: try SyncStateStore(folder: folder.appending(path: "state")),
            database: .privateDatabase, space: .own, local: store,
            recordNameBuilder: { OwnZoneRecordName.make(type: $0, wireID: $1, key: Data(repeating: 1, count: 32)) }
        )
        let records = try store.allRecords()
        coordinator.updateSharedKeys([person])
        coordinator.reconcile(localRecords: records)
        InMemorySyncDriver(coordinator: coordinator, server: server).send()
        let uploads = try XCTUnwrap(server.changes(since: 0)).changes.compactMap { change -> SyncRecord? in
            guard case let .saved(record, _, _) = change, record.type == .person else { return nil }
            return record
        }
        XCTAssertEqual(uploads.count, 1)
        for upload in uploads {
            XCTAssertEqual(upload.string("keyFaceID"), "b")
            XCTAssertNotEqual(upload["avatar"], .asset(old.asset))
            XCTAssertEqual(upload["avatar"], .asset(new.asset))
        }
        let outgoing = try XCTUnwrap(store.record(for: person))
        XCTAssertNil(files.assetFileURL(for: outgoing, asset: old.asset))
        let url = try XCTUnwrap(files.assetFileURL(for: outgoing, asset: new.asset))
        XCTAssertEqual(try Data(contentsOf: url), new.data)
    }

    func testMissingSelectedKeyFaceCropKeepsExistingAvatarAndMarker() throws {
        let folder = makeTempFolder("avatar-missing-crop")
        precondition(TestDataIsolationGuard.isTestProcess && folder.path.hasPrefix(FileManager.default.temporaryDirectory.path + "/"))
        let files = PersonAvatarFiles(folder: folder)
        let context = try makeContext()
        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let person = SyncRecordKey(.person, "p")
        context.insert(Person(id: "p", name: "Synthetic"))
        let a = try makeSyntheticJPEG(width: 80, height: 80, withEXIF: false)
        let c = try makeSyntheticJPEG(width: 120, height: 120, withEXIF: false)
        context.insert(FaceObservation(id: "a", mediaID: "a", rect: (0, 0, 1, 1), embedding: Data(), cropData: a, quality: 1, personID: "p"))
        context.insert(FaceObservation(id: "b", mediaID: "b", rect: (0, 0, 1, 1), embedding: Data(), cropData: Data(), quality: 1, personID: "p"))
        context.insert(FaceObservation(id: "c", mediaID: "c", rect: (0, 0, 1, 1), embedding: Data(), cropData: c, quality: 1, personID: "p"))
        let choice = LocalDecision(key: PeopleDecisionKeys.keyFaces,
                                   value: try XCTUnwrap(LibraryDecisions.encode(["p": "a"])), updatedAt: t0)
        context.insert(choice)
        try context.save()
        let old = try XCTUnwrap(PersonAvatarFiles.renderAvatar(fromCropData: a))
        let other = try XCTUnwrap(PersonAvatarFiles.renderAvatar(fromCropData: c))
        let firstStore = SwiftDataSyncStore(context: context, accounts: accounts, orphans: SyncOrphanLinks(file: nil), avatars: files)
        XCTAssertEqual(firstStore.record(for: person)?["avatar"], .asset(old.asset))
        XCTAssertEqual(files.sourceFaceID(personID: "p"), "a")

        choice.value = try XCTUnwrap(LibraryDecisions.encode(["p": "b"]))
        choice.updatedAt = t0.addingTimeInterval(1)
        try context.save()
        let store = SwiftDataSyncStore(context: ModelContext(context.container), accounts: accounts, orphans: SyncOrphanLinks(file: nil), avatars: files)
        let outgoing = try XCTUnwrap(store.record(for: person))
        XCTAssertEqual(outgoing["avatar"], .asset(old.asset))
        XCTAssertNotEqual(outgoing["avatar"], .asset(other.asset))
        XCTAssertEqual(files.sourceFaceID(personID: "p"), "a")
        XCTAssertEqual(files.data(personID: "p"), old.data)
    }

    func testAvatarRenderingCapsSizeStripsMetadataAndExcludesFromBackup() throws {
        let rawWithExif = try makeSyntheticJPEG(width: 512, height: 384, withEXIF: true)
        XCTAssertTrue(PersonAvatarFiles.hasSensitiveMetadata(rawWithExif))

        let rendered = try XCTUnwrap(PersonAvatarFiles.renderAvatar(fromCropData: rawWithExif))
        XCTAssertLessThanOrEqual(max(rendered.asset.pixelWidth, rendered.asset.pixelHeight), PersonAvatarFiles.maxPixelSize)
        XCTAssertEqual(rendered.asset.pixelWidth, 256)
        XCTAssertEqual(rendered.asset.pixelHeight, 192)
        XCTAssertFalse(PersonAvatarFiles.hasSensitiveMetadata(rendered.data))

        // Small crops are never upscaled.
        let smallCrop = try makeSyntheticJPEG(width: 120, height: 90, withEXIF: false)
        let smallRendered = try XCTUnwrap(PersonAvatarFiles.renderAvatar(fromCropData: smallCrop))
        XCTAssertEqual(smallRendered.asset.pixelWidth, 120)
        XCTAssertEqual(smallRendered.asset.pixelHeight, 90)

        let files = PersonAvatarFiles(folder: makeTempFolder("avatars"))
        let savedURL = try files.write(rendered.data, personID: "person-alpha")
        XCTAssertFalse(savedURL.lastPathComponent.contains("person-alpha"))
        let values = try savedURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)

        let personRecord = SyncRecord(type: .person, id: "person-alpha", fields: ["avatar": .asset(rendered.asset)])
        XCTAssertEqual(files.assetFileURL(for: personRecord, asset: rendered.asset), savedURL)
        XCTAssertNil(files.assetFileURL(for: SyncRecord(type: .trip, id: "person-alpha"), asset: rendered.asset))

        // Storing an already-clean <=256 px avatar preserves exact bytes & checksum (no upload churn).
        let receiverFiles = PersonAvatarFiles(folder: makeTempFolder("avatars-rx"))
        let storedClean = try XCTUnwrap(receiverFiles.storeAsset(at: savedURL, type: .person, recordID: "person-alpha"))
        XCTAssertEqual(storedClean, rendered.asset)
        XCTAssertNil(receiverFiles.storeAsset(at: savedURL, type: .mediaItem, recordID: "person-alpha"))

        // Storing an oversized EXIF image automatically downscales and strips EXIF.
        let dirtyURL = makeTempFolder("dirty").appending(path: "dirty.jpg")
        try FileManager.default.createDirectory(at: dirtyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try rawWithExif.write(to: dirtyURL)
        let storedSanitized = try XCTUnwrap(receiverFiles.storeAsset(at: dirtyURL, type: .person, recordID: "person-beta"))
        XCTAssertLessThanOrEqual(max(storedSanitized.pixelWidth, storedSanitized.pixelHeight), 256)
        let sanitizedBytes = try XCTUnwrap(receiverFiles.data(personID: "person-beta"))
        XCTAssertFalse(PersonAvatarFiles.hasSensitiveMetadata(sanitizedBytes))
    }

    // MARK: - PeopleGroups out-of-order & KnownPlaceBook round-trip

    func testPeopleGroupsPreserveOrderAndTimestampsOutOfOrderAndMarkSeeded() throws {
        let context = try makeContext()
        let store = SwiftDataSyncStore(
            context: context,
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            orphans: SyncOrphanLinks(file: nil)
        )
        let g1 = SyncRecord(type: .peopleGroup, id: "pg-1", fields: [
            "name": .string("Family"),
            "memberPersonIDs": .string("p1,p2"),
            "sortOrder": .int(0),
            "ownerAccountID": .string(SyncAccountMap.localAlias),
            "updatedAt": .date(t0)
        ])
        let g2 = SyncRecord(type: .peopleGroup, id: "pg-2", fields: [
            "name": .string("Friends"),
            "memberPersonIDs": .string("p3"),
            "sortOrder": .int(1),
            "ownerAccountID": .string(SyncAccountMap.localAlias),
            "updatedAt": .date(t0.addingTimeInterval(120))
        ])

        // Arrive out of order: sortOrder 1 before sortOrder 0.
        store.apply(g2)
        store.apply(g1)
        try store.save()

        let readBack = try store.allRecords().filter { $0.type == .peopleGroup }.sorted { $0.id < $1.id }
        XCTAssertEqual(readBack, [g1.normalized, g2.normalized])

        // Underlying LocalDecision stores groups in sortOrder and sets seeded=true.
        let groupsKey = PeopleDecisionKeys.groups
        let groupsRow = try XCTUnwrap(SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == groupsKey }, in: context))
        let groupsData = try XCTUnwrap(LibraryDecisions.decode(groupsRow.value) as? Data)
        let decodedGroups = try JSONDecoder().decode([PeopleGroup].self, from: groupsData)
        XCTAssertEqual(decodedGroups.map(\.id), ["pg-1", "pg-2"])

        let seededKey = PeopleDecisionKeys.groupsSeeded
        let seededRow = try XCTUnwrap(SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == seededKey }, in: context))
        XCTAssertEqual((LibraryDecisions.decode(seededRow.value) as? NSNumber)?.boolValue, true)

        // Delete one group leaves the other intact.
        XCTAssertEqual(store.applyDeletion(g1.key), [g1.key])
        try store.save()
        let remaining = try store.allRecords().filter { $0.type == .peopleGroup }
        XCTAssertEqual(remaining, [g2.normalized])
    }

    func testKnownPlaceBookRoundTripsAndDeletesCleanly() throws {
        let source = try makeContext()
        var book = KnownPlaceBook()
        book.add(KnownPlace(id: "home-1", name: "Synthetic Home", role: .home, centre: GeoPoint(latitude: 0.01, longitude: 0.02), addedAt: t0))
        book.setLivedThereDays(40)
        source.insert(LocalDecision(key: KnownPlaceStore.key, value: LibraryDecisions.encode(book.encoded())!, updatedAt: t0))
        try source.save()

        let sourceStore = SwiftDataSyncStore(
            context: source,
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            orphans: SyncOrphanLinks(file: nil)
        )
        let record = try XCTUnwrap(sourceStore.record(for: SyncRecordKey(.knownPlaceBook, OwnZonePeopleCodec.knownPlaceBookRecordID)))

        let target = try makeContext()
        let targetStore = SwiftDataSyncStore(
            context: target,
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            orphans: SyncOrphanLinks(file: nil)
        )
        targetStore.apply(record)
        try targetStore.save()

        let targetRecord = try XCTUnwrap(targetStore.record(for: record.key))
        XCTAssertEqual(targetRecord.normalized, record.normalized)
        XCTAssertEqual(OwnZonePeopleCodec.decodeKnownPlaceBook(targetRecord.data("payloadData")), book)

        XCTAssertEqual(targetStore.applyDeletion(record.key), [record.key])
        try targetStore.save()
        XCTAssertNil(targetStore.record(for: record.key))
    }

    // MARK: - FaceObservation preserves local embedding/cropData

    func testFaceObservationUpdatePreservesLocalEmbeddingAndCropData() throws {
        let context = try makeContext()
        let originalEmbedding = Data([0x11, 0x22, 0x33, 0x44])
        let originalCrop = try makeSyntheticJPEG(width: 128, height: 128, withEXIF: false)
        let face = FaceObservation(
            id: "f-local",
            mediaID: "m1",
            rect: (0.1, 0.2, 0.3, 0.4),
            embedding: originalEmbedding,
            cropData: originalCrop,
            quality: 0.9,
            personID: "p1",
            confirmed: false,
            assignmentSource: "auto",
            createdAt: t0,
            updatedAt: t0
        )
        context.insert(face)
        try context.save()

        let store = SwiftDataSyncStore(
            context: context,
            accounts: SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount),
            orphans: SyncOrphanLinks(file: nil)
        )
        var updated = try XCTUnwrap(store.record(for: SyncRecordKey(.faceObservation, "f-local")))
        XCTAssertNil(updated["embedding"])
        XCTAssertNil(updated["cropData"])
        updated["personID"] = .reference("p2")
        updated["confirmed"] = .bool(true)
        updated["assignmentSource"] = .string("user")
        updated["rejectedPersonIDs"] = .string("p1")
        updated["updatedAt"] = .date(t0.addingTimeInterval(60))

        store.apply(updated)
        try store.save()

        let storedFace = try XCTUnwrap(context.fetch(FetchDescriptor<FaceObservation>()).first)
        XCTAssertEqual(storedFace.personID, "p2")
        XCTAssertTrue(storedFace.confirmed)
        XCTAssertEqual(storedFace.rejectedPersonIDSet, ["p1"])
        XCTAssertEqual(storedFace.embedding, originalEmbedding, "local embedding must survive metadata sync")
        XCTAssertEqual(storedFace.cropData, originalCrop, "local cropData must survive metadata sync")
    }

    // MARK: - End-to-end two own devices (Mac -> iPhone) with avatar + partner face exclusion

    func testTwoOwnDevicesSyncPeopleAvatarsAndExcludePartnerPhotoFaces() throws {
        let macContext = try makeContext()
        let phoneContext = try makeContext()
        let macAvatars = PersonAvatarFiles(folder: makeTempFolder("mac-avatars"))
        let phoneAvatars = PersonAvatarFiles(folder: makeTempFolder("phone-avatars"))
        let syncFolder = makeTempFolder("own-sync")

        let ownPhoto = MediaItem(id: "m-own", captureDate: t0, width: 1000, height: 800, updatedAt: t0)
        ownPhoto.ownerAccountID = SyncAccountMap.localAlias
        let partnerPhoto = MediaItem(id: "m-partner", captureDate: t0, width: 1000, height: 800, updatedAt: t0)
        partnerPhoto.ownerAccountID = partnerAccount
        partnerPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        let person = Person(id: "p-me", name: "Synthetic Me", hidden: false, createdAt: t0, updatedAt: t0)
        let crop = try makeSyntheticJPEG(width: 400, height: 400, withEXIF: true)
        let ownFace = FaceObservation(
            id: "f-own",
            mediaID: "m-own",
            rect: (0.1, 0.1, 0.4, 0.4),
            embedding: Data([1, 2, 3]),
            cropData: crop,
            quality: 0.95,
            personID: "p-me",
            confirmed: true,
            createdAt: t0,
            updatedAt: t0
        )
        let partnerFace = FaceObservation(
            id: "f-partner",
            mediaID: "m-partner",
            rect: (0.2, 0.2, 0.3, 0.3),
            embedding: Data([4, 5, 6]),
            cropData: crop,
            quality: 0.9,
            personID: "p-me",
            confirmed: true,
            createdAt: t0,
            updatedAt: t0
        )
        macContext.insert(ownPhoto)
        macContext.insert(partnerPhoto)
        macContext.insert(person)
        macContext.insert(ownFace)
        macContext.insert(partnerFace)
        macContext.insert(LocalDecision(
            key: PeopleDecisionKeys.relations,
            value: LibraryDecisions.encode(["p-me": PersonRelation.kind(.me).storedValue])!,
            updatedAt: t0
        ))
        macContext.insert(LocalDecision(
            key: PeopleDecisionKeys.keyFaces,
            value: LibraryDecisions.encode(["p-me": "f-own"])!,
            updatedAt: t0
        ))
        try macContext.save()

        let accounts = SyncAccountMap(currentAccountID: ownerAccount, partnerAccountID: partnerAccount)
        let macStore = SwiftDataSyncStore(context: macContext, accounts: accounts, orphans: SyncOrphanLinks(file: nil), avatars: macAvatars)
        let phoneStore = SwiftDataSyncStore(context: phoneContext, accounts: accounts, orphans: SyncOrphanLinks(file: nil), avatars: phoneAvatars)

        let server = InMemorySyncServer()
        let key = Data(repeating: 0x5A, count: 32)
        let macCoord = SyncCoordinator(
            accounts: accounts,
            state: try SyncStateStore(folder: syncFolder.appending(path: "mac")),
            database: .privateDatabase,
            space: .own,
            local: macStore,
            recordNameBuilder: { OwnZoneRecordName.make(type: $0, wireID: $1, key: key) }
        )
        let phoneCoord = SyncCoordinator(
            accounts: accounts,
            state: try SyncStateStore(folder: syncFolder.appending(path: "phone")),
            database: .privateDatabase,
            space: .own,
            local: phoneStore,
            recordNameBuilder: { OwnZoneRecordName.make(type: $0, wireID: $1, key: key) }
        )

        // Simulate CloudKit CKAsset transfer for `.person.avatar` during fetch.
        let macDriver = InMemorySyncDriver(coordinator: macCoord, server: server)
        let phoneDriver = InMemorySyncDriver(coordinator: phoneCoord, server: server, receive: { record, _ in
            if record.type == .person,
               case .asset(let ref)? = record["avatar"],
               let sourceURL = macAvatars.assetFileURL(for: SyncRecord(type: .person, id: record.string(SyncSchema.idField) ?? record.id), asset: ref) {
                let realID = record.string(SyncSchema.idField) ?? record.id
                _ = phoneAvatars.storeAsset(at: sourceURL, type: .person, recordID: realID)
            }
            return record
        })

        let macRecords = try macStore.allRecords()
        let ownKeys = OwnZoneScope(accounts: accounts).includedKeys(records: macRecords)
        XCTAssertTrue(ownKeys.contains(SyncRecordKey(.person, "p-me")))
        XCTAssertTrue(ownKeys.contains(SyncRecordKey(.faceObservation, "f-own")))
        XCTAssertFalse(ownKeys.contains(SyncRecordKey(.faceObservation, "f-partner")), "face on partner photo must be excluded")

        macCoord.updateSharedKeys(ownKeys)
        macCoord.reconcile(localRecords: macRecords)
        macDriver.send()
        phoneDriver.fetch()
        try phoneStore.save()

        // Phone received person, relation, keyFaceID, clean <=256 px avatar, and ONLY own photo's face.
        let phonePeople = try phoneContext.fetch(FetchDescriptor<Person>())
        XCTAssertEqual(phonePeople.map(\.id), ["p-me"])
        XCTAssertEqual(phonePeople.first?.name, "Synthetic Me")
        XCTAssertEqual(try SyncModelCoding.relations(in: phoneContext).relation(of: "p-me"), .kind(.me))
        XCTAssertEqual(try SyncModelCoding.keyFaces(in: phoneContext)["p-me"], "f-own")
        let phoneAvatarBytes = try XCTUnwrap(phoneAvatars.data(personID: "p-me"))
        XCTAssertFalse(PersonAvatarFiles.hasSensitiveMetadata(phoneAvatarBytes))

        let phoneFaces = try phoneContext.fetch(FetchDescriptor<FaceObservation>())
        XCTAssertEqual(phoneFaces.map(\.id), ["f-own"])
        XCTAssertEqual(phoneFaces.first?.embedding, Data())
        XCTAssertEqual(phoneFaces.first?.cropData, Data())

        // Phone reconcile queues zero churn back.
        phoneCoord.reconcile(localRecords: try phoneStore.allRecords())
        XCTAssertTrue(phoneCoord.pending.isEmpty, "avatar and person round-trip cleanly without re-upload churn")

        // Deleting person removes local relations, keyFaceID and avatar file.
        XCTAssertEqual(phoneStore.applyDeletion(SyncRecordKey(.person, "p-me")), [SyncRecordKey(.person, "p-me")])
        try phoneStore.save()
        XCTAssertNil(phoneAvatars.data(personID: "p-me"))
        XCTAssertNil(try SyncModelCoding.relations(in: phoneContext).relation(of: "p-me"))
        XCTAssertNil(try SyncModelCoding.keyFaces(in: phoneContext)["p-me"])
    }

    // MARK: - SyncLibrarySnapshot incremental tracking for own-only models

    func testSyncLibrarySnapshotTracksPeopleFacesAndDecisionsIncrementally() throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let main = container.mainContext
        let syncContext = ModelContext(container)
        syncContext.autosaveEnabled = false

        let snapshot = SyncLibrarySnapshot()
        _ = try snapshot.read(in: syncContext)
        XCTAssertEqual(snapshot.wholeReads, 1)

        func saveWithOwnFilter(_ change: () -> Void) throws {
            let box = UserInfoBox()
            let observer = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: main, queue: nil) { note in
                box.userInfo = note.userInfo
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            change()
            try main.save()
            let changes = SyncSaveFilter.changes(in: box.userInfo, spaces: [.shared, .own])
            XCTAssertTrue(changes.isKnown)
            snapshot.note(changes)
        }

        func assertMatchesFresh() throws {
            let kept = try snapshot.read(in: syncContext).records.map(\.digest).sorted()
            let fresh = try SyncModelCoding.allRecords(in: ModelContext(container)).map(\.digest).sorted()
            XCTAssertEqual(kept, fresh)
        }

        let person = Person(id: "p1", name: "Alice", createdAt: t0, updatedAt: t0)
        try saveWithOwnFilter { main.insert(person) }
        try assertMatchesFresh()
        XCTAssertEqual(snapshot.wholeReads, 1)

        try saveWithOwnFilter {
            main.insert(FaceObservation(id: "f1", mediaID: "m1", rect: (0.1, 0.2, 0.3, 0.3), embedding: Data(), cropData: Data(), quality: 0.8, personID: "p1", createdAt: self.t0, updatedAt: self.t0))
        }
        try assertMatchesFresh()
        XCTAssertEqual(snapshot.wholeReads, 1)

        try saveWithOwnFilter {
            main.insert(LocalDecision(key: PeopleDecisionKeys.relations, value: LibraryDecisions.encode(["p1": "me"])!, updatedAt: self.t0))
            var book = KnownPlaceBook()
            book.add(KnownPlace(id: "kp1", name: "Home", role: .home, centre: GeoPoint(latitude: 0.01, longitude: 0.02), addedAt: self.t0))
            main.insert(LocalDecision(key: KnownPlaceStore.key, value: LibraryDecisions.encode(book.encoded())!, updatedAt: self.t0))
        }
        try assertMatchesFresh()
        XCTAssertEqual(snapshot.wholeReads, 1, "LocalDecision updates refresh incrementally without a whole read")
    }
}

private final class UserInfoBox: @unchecked Sendable {
    var userInfo: [AnyHashable: Any]?
}
