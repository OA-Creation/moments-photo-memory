import CloudKit
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

/// What the person deletes by hand on the iPhone is noted in the same save
/// and handed to each zone by a later pass, also in a later launch. What may
/// be deleted is the package's (`PhoneDeletionTests`). All data is synthetic.
@MainActor
final class PhoneDeletionsTests: XCTestCase {
    private var folders: [URL] = []
    private let t0 = Date(timeIntervalSince1970: 1_720_000_000)
    private let ownKey = Data(repeating: 0x3A, count: 32)
    private let me = "_synthetic-me"
    private let other = "_synthetic-other"
    private let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private let wordsKey = SyncRecordKey(.memory, "words")

    override func tearDown() async throws {
        SaveProblems.guard.injectFailure = nil
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders.removeAll()
    }

    private func temporaryFolder(_ label: String) -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "PhoneDeletionsTests-\(label)-\(UUID().uuidString)", directoryHint: .isDirectory)
        folders.append(folder)
        return folder
    }

    private func notedKeys(_ container: ModelContainer) -> Set<SyncRecordKey> {
        Set(PhoneDeletions.open(in: container).map(\.key))
    }

    // MARK: The save that deletes also notes it

    func testEachDeletionByHandIsNotedInItsOwnSave() throws {
        let session: PhoneSession = try PhoneSession.openInMemory(
            scenario: .threeChapters, autosaveDelay: .seconds(60), onLocalSave: { _, _ in }
        )
        let photoID = "D0028"
        XCTAssertTrue(session.actions.finishWriting("Some words.", for: photoID))
        XCTAssertTrue(session.actions.finishWriting("Other words.", for: photoID))
        let context = ModelContext(session.container)
        let memory: Memory = try XCTUnwrap(try context.fetch(FetchDescriptor<Memory>()).first { $0.text == "Other words." })
        let written: Set<SyncRecordKey> = memory.handDeletionKeys
        XCTAssertEqual(written.count, 2, "the words and their earlier version")
        let comment: PhoneComment = try XCTUnwrap(session.actions.addComment("A comment.", to: memory.id))
        XCTAssertEqual(notedKeys(session.container), [])

        XCTAssertTrue(session.actions.deleteComment(id: comment.id))
        XCTAssertEqual(notedKeys(session.container), [SyncRecordKey(.comment, comment.id)])
        XCTAssertTrue(session.actions.finishWriting(" ", for: photoID))
        XCTAssertEqual(notedKeys(session.container), written.union([SyncRecordKey(.comment, comment.id)]))
    }

    func testASaveThatFailsNotesNothing() throws {
        let session: PhoneSession = try PhoneSession.openInMemory(
            scenario: .threeChapters, autosaveDelay: .seconds(60), onLocalSave: { _, _ in }
        )
        XCTAssertTrue(session.actions.finishWriting("Some words.", for: "D0028"))
        SaveProblems.guard.injectFailure = { _ in CocoaError(.fileWriteOutOfSpace) }
        _ = session.actions.finishWriting(" ", for: "D0028")
        let context = ModelContext(session.container)
        XCTAssertTrue(try context.fetch(FetchDescriptor<Memory>()).contains { $0.text == "Some words." })
        XCTAssertEqual(notedKeys(session.container), [])
    }

    func testANoteIsNotASyncedChangeAndALaterOneStays() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(Memory(id: "words", text: "Words", author: .me, authorAccountID: MomentsAccount.localID))
        try context.save()
        var heard = SyncLocalChanges.unknown
        let observer = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: context, queue: nil) { note in
            heard = SyncSaveFilter.changes(in: note.userInfo, spaces: [.shared, .own]).withoutPhoneDeletions(in: context)
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        context.deleteByHand(try XCTUnwrap(try context.fetch(FetchDescriptor<Memory>()).first), now: t0)
        try context.save()
        XCTAssertTrue(heard.isKnown)
        XCTAssertEqual(heard.deleted.count, 1)
        XCTAssertEqual(heard.saved, [], "all synced decisions would go out with it")

        let first = PhoneDeletions.open(in: container)
        PhoneDeletions.note([wordsKey], at: t0.addingTimeInterval(5), in: context)
        try context.save()
        PhoneDeletions.remove(first, in: container)
        XCTAssertEqual(PhoneDeletions.open(in: container), [PhoneDeletion(wordsKey, at: t0.addingTimeInterval(5))])
        PhoneDeletions.remove(PhoneDeletions.open(in: container), in: container)
        XCTAssertEqual(notedKeys(container), [])
    }

    // MARK: A later launch

    /// One launch of the app on the same library and sync files.
    private struct Launch {
        let controller: SharingController
        let shared: CloudSyncEngine
        let own: CloudSyncEngine
    }

    private struct Library {
        let container: ModelContainer
        let isOwner: Bool
        let sharedZoneID: CKRecordZone.ID
        let sharedFolder: URL
        let ownFolder: URL
        let previews: URL
        let settings: SyncStateStore
    }

    private func library(isOwner: Bool) throws -> Library {
        Library(
            container: try MomentsPersistence.makeContainer(inMemory: true), isOwner: isOwner,
            sharedZoneID: CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: isOwner ? CKCurrentUserDefaultName : other),
            sharedFolder: temporaryFolder("shared"), ownFolder: temporaryFolder("own"), previews: temporaryFolder("previews"),
            settings: try SyncStateStore(folder: temporaryFolder("settings"))
        )
    }

    private func launch(_ library: Library) throws -> Launch {
        let accounts = SyncAccountMap(currentAccountID: me, partnerAccountID: other)
        let previews = SharedPreviewFiles(folder: library.previews)
        let isPartner = !library.isOwner
        let sharedZone = CloudSyncEngine.ZoneRegistration(
            space: .shared, zoneID: library.sharedZoneID, stateFolder: library.sharedFolder, phonePushOnly: true,
            isPartner: isPartner, isOwner: library.isOwner
        )
        let ownZone = CloudSyncEngine.ZoneRegistration(
            space: .own, zoneID: ownZoneID, stateFolder: library.ownFolder, phonePushOnly: true,
            isPartner: isPartner, isOwner: library.isOwner, recordNameKey: ownKey
        )
        let priv = try CloudSyncEngine.makeForTesting(
            container: library.container, scope: .privateDatabase, zones: library.isOwner ? [sharedZone, ownZone] : [ownZone],
            accounts: accounts, previews: previews
        )
        let shared: CloudSyncEngine? = library.isOwner ? nil : try CloudSyncEngine.makeForTesting(
            container: library.container, scope: .sharedDatabase, zones: [sharedZone], accounts: accounts, previews: previews
        )
        let settings = SyncStateStore.Settings(
            scope: .selectedTrips(["t1"]), partnerAccountID: other, role: library.isOwner ? .owner : .participant,
            zoneOwnerName: library.isOwner ? me : other, sharingSince: t0
        )
        let controller = SharingController(phonePushOnly: true)
        controller.testConfigureAccountSwitchState(
            container: library.container, accountID: me, settingsStore: library.settings, settings: settings,
            ownZoneKey: ownKey, privateEngine: priv, sharedEngine: shared
        )
        return Launch(controller: controller, shared: shared ?? priv, own: priv)
    }

    /// Both zones hold a chapter, a photo and this person's words on it.
    private func fetch(_ library: Library, _ launch: Launch, shared: Bool = true, own: Bool = true) async throws {
        let records: [SyncRecord] = [
            SyncRecord(type: .trip, id: "t1", fields: ["name": .string("Synthetic"), "updatedAt": .date(t0)]),
            SyncRecord(type: .mediaItem, id: "m1", fields: [
                "tripID": .reference("t1"), "kindRaw": .string("photo"), "ownerAccountID": .string(me),
                "updatedAt": .date(t0), "updatedBy": .string(me),
            ]),
            SyncRecord(type: .memory, id: "words", fields: [
                "mediaID": .reference("m1"), "text": .string("Words"), "authorAccountID": .string(me),
                "createdAt": .date(t0), "revision": .int(1), "updatedAt": .date(t0), "updatedBy": .string(me),
            ]),
        ]
        func wire(_ space: SyncSpace, _ zoneID: CKRecordZone.ID) throws -> [CKRecord] {
            try records.map { (record: SyncRecord) -> CKRecord in
                var record = record
                record.fields[SyncSchema.idField] = .string(record.id)
                record.fields[SyncSchema.formatField] = .int(SyncFormat.current)
                let name: String = space == .own
                    ? OwnZoneRecordName.make(type: record.type, wireID: record.id, key: ownKey)
                    : SyncRecordName.make(type: record.type, id: record.id)
                return try XCTUnwrap(CloudKitRecordCoding.ckRecord(
                    from: record, space: space, recordName: name, zoneID: zoneID, systemFields: nil, assetFile: { _ in nil }
                ))
            }
        }
        if shared {
            await launch.shared.testApplyFetched(modifications: try wire(.shared, library.sharedZoneID), finishFetch: false)
            await launch.shared.testCompleteFetchPass(forZoneID: library.sharedZoneID)
        }
        if own {
            await launch.own.testApplyFetched(modifications: try wire(.own, ownZoneID), finishFetch: false)
            await launch.own.testCompleteFetchPass(forZoneID: ownZoneID)
        }
    }

    /// The person clears the words, and the app ends before anything else runs.
    private func clearWordsAndQuit(_ library: Library) throws {
        let context = ModelContext(library.container)
        let words: Memory = try XCTUnwrap(try context.fetch(FetchDescriptor<Memory>()).first { $0.id == "words" })
        context.deleteByHand(words, now: t0.addingTimeInterval(60))
        try context.save()
    }

    private func pass(_ launch: Launch) async {
        _ = launch.controller.scheduleSync(after: 0)
        await launch.controller.testWaitForPendingSync()
    }

    func testTheNextLaunchHandsOverWhatWasDeleted() async throws {
        let library = try library(isOwner: true)
        try await fetch(library, try launch(library))
        try clearWordsAndQuit(library)
        XCTAssertEqual(notedKeys(library.container), [wordsKey])

        let second = try launch(library)
        await pass(second)
        let shared = await second.shared.testPendingKeys(for: library.sharedZoneID)
        let own = await second.own.testPendingKeys(for: ownZoneID)
        XCTAssertEqual(shared.deletes, [wordsKey])
        XCTAssertEqual(own.deletes, [wordsKey])
        XCTAssertEqual(notedKeys(library.container), [], "both queues are on disk")
    }

    /// The invited person's own zone waits until the shared one was read. No
    /// quit is needed for that.
    func testTheInvitedPersonsOwnZoneGetsItOnceItMay() async throws {
        let library = try library(isOwner: false)
        let phone = try launch(library)
        try await fetch(library, phone, shared: false)
        try clearWordsAndQuit(library)
        phone.controller.notePhoneSave(saved: [], deleted: [wordsKey])
        await pass(phone)
        let early = await phone.own.testPendingKeys(for: ownZoneID)
        XCTAssertEqual(early.deletes, [])
        XCTAssertEqual(notedKeys(library.container), [wordsKey])

        try await fetch(library, phone, own: false)
        // The shared zone's first copy brought the words back: they were
        // never there on this device. Cleared again, both zones hear of it.
        try clearWordsAndQuit(library)
        await pass(phone)
        let shared = await phone.shared.testPendingKeys(for: library.sharedZoneID)
        let own = await phone.own.testPendingKeys(for: ownZoneID)
        XCTAssertEqual(shared.deletes, [wordsKey])
        XCTAssertEqual(own.deletes, [wordsKey])
        XCTAssertEqual(notedKeys(library.container), [])
    }

    // MARK: No account

    func testOnlyALibraryThatNeverHadAnAccountDropsItsNotes() async throws {
        let name = "PhoneDeletionsTests-\(UUID().uuidString)"
        let defaults: UserDefaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        for owner in [nil, "account-a"] as [String?] {
            let library = PhoneLibrary(folder: temporaryFolder("library"))
            let session: PhoneSession = try await PhoneSession.openOwn(library: library, defaults: defaults, lookUp: { .unknown })
            if let owner { try library.mark(owner: owner) }
            let context = ModelContext(session.container)
            PhoneDeletions.note([wordsKey], at: t0, in: context)
            try context.save()
            session.settle(.signedOut)
            XCTAssertEqual(notedKeys(session.container), owner == nil ? [] : [wordsKey], "the notes of \(owner ?? "nobody")")
        }
    }
}
