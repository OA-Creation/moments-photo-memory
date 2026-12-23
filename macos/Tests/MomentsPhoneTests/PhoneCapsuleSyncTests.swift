import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

@MainActor
final class PhoneCapsuleSyncTests: XCTestCase {
    private let accounts = SyncAccountMap(currentAccountID: "_alice", partnerAccountID: "_bob")
    private let tomorrow = CalendarDay(date: .now, in: .current).addingDays(1)

    func testSeedRequiresUITestingAndAnInMemoryLibrary() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = try MomentsPersistence.makeContainer(url: folder.appending(path: "seed.store"))
        let seedOnly = ["app", "-MomentsUITestCoupleRitualsSeed"]
        XCTAssertEqual(PhoneLaunch.reading(arguments: seedOnly, environment: [:]).library, .own)

        // Exercise each guard independently as well as the original on-disk launch.
        for (container, arguments) in [
            (disk, seedOnly),
            (disk, seedOnly + ["-MomentsUITesting"]),
            (try MomentsPersistence.makeContainer(inMemory: true), seedOnly)
        ] {
            let capsules = TimeCapsuleStore(container: container) { _, _ in XCTFail("Unexpected seed write") }
            _ = PhoneCoupleRitualsStore.makeStore(capsules: capsules, arguments: arguments)
            XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<TimeCapsule>()), 0)
            let source = SwiftDataSyncStore(
                context: ModelContext(container), accounts: accounts,
                orphans: SyncOrphanLinks(file: nil), coupleRitualsEnabled: { true }
            )
            let sender = SyncCoordinator(
                accounts: accounts, state: try SyncStateStore(folder: folder.appending(path: UUID().uuidString)),
                database: .privateDatabase, space: .shared, local: source
            )
            let writer = PhoneSyncWriter(coordinator: sender, zone: .shared, coupleRitualsEnabled: true)
            writer.catchUp(localRecords: try source.allRecordsWithoutPreviews())
            XCTAssertTrue(sender.pending.isEmpty)
        }
    }

    func testPhoneLetterEntersBothQueuesAndPhoneReadsMacAndPartnerLetters() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let decisions = LibraryDecisions()
        decisions.configure(container: container, importingFrom: nil)
        let phone = LocalDecisionCoupleRitualsStore(store: decisions, capsules: TimeCapsuleStore(container: container, onLocalSave: { _, _ in }))
        let letter = try XCTUnwrap(phone.sealCapsule(
            editingID: nil, title: nil, text: "From phone", unlockDay: tomorrow
        ))
        await decisions.flush()
        let context = container.mainContext
        let mac = TimeCapsule(id: "mac-letter", text: "From Mac", unlockDayKey: tomorrow.isoString)
        context.insert(mac)
        context.insert(TimeCapsule(id: "partner-letter", authorAccountID: "_bob", text: "From partner", unlockDayKey: tomorrow.isoString))
        try context.save()

        let sync = SwiftDataSyncStore(context: context, accounts: accounts, orphans: SyncOrphanLinks(file: nil), coupleRitualsEnabled: { true })
        let records = try sync.allRecordsWithoutPreviews()
        let own = OwnZoneScope(accounts: accounts, coupleRitualsEnabled: true).includedKeys(records: records)
        let macSync = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: folder.appending(path: "mac")),
                                      database: .privateDatabase, local: sync)
        macSync.coupleRitualsEnabled = { true }
        macSync.reconcile(localRecords: records)
        XCTAssertTrue(macSync.pending.hasPendingSave(.init(.timeCapsule, mac.id)))
        for zone in [PhoneWriteRule.Zone.shared, .own(belongs: { own.contains($0.key) })] {
            let state = try SyncStateStore(folder: folder.appending(path: UUID().uuidString))
            let coordinator = SyncCoordinator(accounts: accounts, state: state, database: .privateDatabase, space: zone.syncSpace, local: sync)
            let writer = PhoneSyncWriter(coordinator: coordinator, zone: zone, coupleRitualsEnabled: true)
            writer.catchUp(localRecords: records)
            XCTAssertTrue(coordinator.pending.hasPendingSave(.init(.timeCapsule, mac.id)), "Mac control \(zone.syncSpace)")
            XCTAssertTrue(coordinator.pending.hasPendingSave(.init(.timeCapsule, letter.id)), "Phone \(zone.syncSpace)")
            XCTAssertFalse(coordinator.pending.hasPendingSave(.init(.timeCapsule, "partner-letter")))
        }
        let ids = Set(phone.loadCapsules().map(\.id))
        XCTAssertTrue(ids.contains(mac.id), "Missing Mac letter")
        XCTAssertTrue(ids.contains("partner-letter"), "Missing partner letter")
    }

    func testSessionWritesThroughPhoneWriterToMacAndPartnerAndOnlyWithdrawsByHand() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let calendar = CalendarDay.utcGregorianCalendar
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let due = CalendarDay(date: now, in: calendar).addingDays(7)
        for space in [SyncSpace.shared, .own] {
            let phone = try MomentsPersistence.makeContainer(inMemory: true)
            let receiver = try MomentsPersistence.makeContainer(inMemory: true)
            let recipient = space == .own ? accounts : SyncAccountMap(currentAccountID: "_bob", partnerAccountID: "_alice")
            let source = SwiftDataSyncStore(context: ModelContext(phone), accounts: accounts, orphans: SyncOrphanLinks(file: nil), coupleRitualsEnabled: { true })
            let destination = SwiftDataSyncStore(context: ModelContext(receiver), accounts: recipient, orphans: SyncOrphanLinks(file: nil), coupleRitualsEnabled: { true })
            let server = InMemorySyncServer()
            let sender = SyncCoordinator(
                accounts: accounts, state: try SyncStateStore(folder: folder.appending(path: UUID().uuidString)),
                database: .privateDatabase, space: space, local: source
            )
            let target = SyncCoordinator(
                accounts: recipient, state: try SyncStateStore(folder: folder.appending(path: UUID().uuidString)),
                database: space == .own ? .privateDatabase : .sharedDatabase, space: space, local: destination
            )
            target.coupleRitualsEnabled = { true }
            let own = OwnZoneScope(accounts: accounts, coupleRitualsEnabled: true)
            let zone: PhoneWriteRule.Zone = space == .shared ? .shared : .own(belongs: {
                own.verdict(for: $0, lookup: source.record(for:)) == .belongs
            })
            let writer = PhoneSyncWriter(coordinator: sender, zone: zone, coupleRitualsEnabled: true)
            let outgoing = InMemorySyncDriver(coordinator: sender, server: server)
            let incoming = InMemorySyncDriver(coordinator: target, server: server)
            let actions = PhoneActions(
                store: LibraryStore(), context: phone.mainContext, notes: PhotoNoteService(makeOrganizers: { [] }),
                onLocalSave: { writer.saved($0, deleted: $1) }
            )
            let letters = actions.rituals
            let letter = try XCTUnwrap(letters.sealCapsule(editingID: nil, title: "Title", text: "Sealed", tripID: "walk",
                unlockDay: due, now: now, calendar: calendar, policy: .default))
            let key = SyncRecordKey(.timeCapsule, letter.id)
            XCTAssertTrue(sender.pending.hasPendingSave(key))
            XCTAssertNil(try ModelContext(phone).fetch(FetchDescriptor<LocalDecision>()).first { $0.key == TimeCapsuleStore.legacyKey })
            outgoing.send()
            incoming.fetch()
            try destination.save()
            let row = try XCTUnwrap(try ModelContext(receiver).fetch(FetchDescriptor<TimeCapsule>()).first)
            XCTAssertEqual(row.id, letter.id)
            XCTAssertEqual(row.authorAccountID, space == .shared ? "_alice" : MomentsAccount.localID)
            XCTAssertEqual(row.text, letter.text)
            XCTAssertEqual(row.sealedAt, now)
            XCTAssertEqual(row.unlockDayKey, due.isoString)
            let reader = TimeCapsuleStore(container: receiver, onLocalSave: { _, _ in XCTFail("Reading should not write") })
            if space == .shared {
                let sealed = try XCTUnwrap(reader.load(now: now, calendar: calendar).first)
                XCTAssertTrue(sealed.text.isEmpty)
                XCTAssertNil(sealed.tripID, "The chapter stays hidden until the letter opens")
                XCTAssertTrue(PhoneCoupleRitualsStore.unlockedLettersToOpen(
                    for: sealed, in: [sealed], openedIDs: [letter.id], now: now, calendar: calendar
                ).isEmpty)
                XCTAssertFalse(reader.withdraw(id: letter.id, now: now, calendar: calendar, policy: .default))
                XCTAssertNil(reader.seal(editingID: letter.id, title: nil, text: "Replace", tripID: nil, unlockDay: due,
                                         now: now, calendar: calendar, policy: .default))
            }
            let opened = try XCTUnwrap(reader.load(now: due.startOfDay(in: calendar), calendar: calendar).first)
            XCTAssertEqual(opened.text, "Sealed")
            XCTAssertEqual(opened.tripID, "walk")
            writer.catchUp(localRecords: [])
            outgoing.send()
            XCTAssertEqual(server.records(of: .timeCapsule).count, 1, "Missing locally is not a withdrawal")
            let edited = try XCTUnwrap(letters.sealCapsule(editingID: letter.id, title: nil, text: "Revised", tripID: nil,
                unlockDay: due, now: now.addingTimeInterval(60), calendar: calendar, policy: .default))
            outgoing.send()
            incoming.fetch()
            try destination.save()
            let revised = try XCTUnwrap(reader.load(now: due.startOfDay(in: calendar), calendar: calendar).first)
            XCTAssertEqual(revised.text, "Revised")
            XCTAssertNil(revised.tripID, "Taking the chapter back must reach the other device")
            let expired = edited.sealedAt.addingTimeInterval(86_401)
            XCTAssertFalse(letters.deleteRetractableCapsule(id: letter.id, now: expired, calendar: calendar, policy: .default))
            XCTAssertNil(letters.sealCapsule(editingID: letter.id, title: nil, text: "Late", tripID: nil, unlockDay: due,
                                             now: expired, calendar: calendar, policy: .default))
            XCTAssertTrue(letters.deleteRetractableCapsule(id: letter.id, now: edited.sealedAt.addingTimeInterval(60),
                                                          calendar: calendar, policy: .default))
            XCTAssertEqual(sender.pending.keys(for: .delete), [key])
            outgoing.send()
            incoming.fetch()
            try destination.save()
            XCTAssertTrue(reader.load(now: now, calendar: calendar).isEmpty)
        }
    }

    func testLegacyTransactionRetriesPreservesMetadataAndDoesNotResurrectWithdrawnLetters() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let decisions = LibraryDecisions()
        decisions.configure(container: container, importingFrom: nil)
        let raw = """
        [{"id":"first","authorAccountID":"local-me","groupID":"pair","mediaID":"private","tripID":"trip",
        "title":"冬日","text":"  Letter\\n💌  ","unlockDayKey":"2030-01-01","createdAt":10,"sealedAt":20,"updatedAt":21},
        {"id":"second","authorAccountID":"local-me","text":"Two","unlockDayKey":"2020-01-01",
        "createdAt":1,"sealedAt":2,"updatedAt":3}]
        """
        let key = TimeCapsuleStore.legacyKey
        decisions.set(raw, forKey: key)
        decisions.set(#"["second"]"#, forKey: SyncMerger.capsuleOpenedIDsDecisionKey)
        await decisions.flush()
        var saves = [Set<SyncRecordKey>]()
        var withdrawals = [SyncRecordKey]()
        let capsules = TimeCapsuleStore(container: container) { saved, deleted in
            if !saved.isEmpty { saves.append(saved) }
            withdrawals.append(contentsOf: deleted)
        }
        capsules.migrateLegacyLetters(decisions: decisions, save: { _ in false })
        let reopened = LibraryDecisions()
        reopened.configure(container: container, importingFrom: nil)
        XCTAssertEqual(reopened.string(forKey: key), raw)
        XCTAssertTrue(saves.isEmpty)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<TimeCapsule>()), 0)
        let phone = LocalDecisionCoupleRitualsStore(store: reopened, capsules: capsules)
        let expected = try JSONDecoder().decode([PhoneTimeCapsuleItem].self, from: Data(raw.utf8))
        XCTAssertEqual(phone.loadCapsules(), [expected[1], expected[0]])
        XCTAssertEqual(phone.openedCapsuleIDs(), ["second"])
        XCTAssertEqual(saves, [[.init(.timeCapsule, "first"), .init(.timeCapsule, "second")]])
        let coldStart = LibraryDecisions()
        coldStart.configure(container: container, importingFrom: nil)
        XCTAssertNil(coldStart.object(forKey: key))
        capsules.migrateLegacyLetters(decisions: coldStart)
        XCTAssertEqual(phone.loadCapsules().count, 2)
        XCTAssertEqual(saves.count, 1)
        XCTAssertTrue(withdrawals.isEmpty)
        XCTAssertFalse(phone.deleteRetractableCapsule(id: "first", now: expected[0].sealedAt.addingTimeInterval(86_401)))
        XCTAssertTrue(phone.deleteRetractableCapsule(id: "first", now: expected[0].sealedAt.addingTimeInterval(60)))
        capsules.migrateLegacyLetters(decisions: coldStart)
        XCTAssertEqual(phone.loadCapsules().map(\.id), ["second"])
        XCTAssertEqual(withdrawals, [.init(.timeCapsule, "first")])
    }

    func testSessionStartupMigratesBeforeRecentAppearsAndNeverReportsPartnerWrites() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let legacy = LibraryDecisions()
        legacy.configure(container: container, importingFrom: nil)
        let raw = """
        [{"id":"mine","authorAccountID":"local-me","text":"Mine","unlockDayKey":"2030-01-01",
        "createdAt":10,"sealedAt":20,"updatedAt":21},
        {"id":"theirs","authorAccountID":"_bob","text":"Theirs","unlockDayKey":"2030-01-01",
        "createdAt":1,"sealedAt":2,"updatedAt":3}]
        """
        legacy.set(raw, forKey: TimeCapsuleStore.legacyKey)
        await legacy.flush()
        var reported = [Set<SyncRecordKey>]()
        let actions = PhoneActions(
            store: LibraryStore(), context: container.mainContext, notes: PhotoNoteService(makeOrganizers: { [] }),
            onLocalSave: { saved, deleted in
                XCTAssertTrue(deleted.isEmpty)
                reported.append(saved)
            }
        )
        XCTAssertEqual(reported, [[.init(.timeCapsule, "mine")]])
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<TimeCapsule>()), 2)
        let initial = actions.capsuleRevision
        let sync = ModelContext(container)
        sync.insert(TimeCapsule(id: "incoming", authorAccountID: "_bob", text: "Incoming", unlockDayKey: tomorrow.isoString))
        try sync.save()
        XCTAssertGreaterThan(actions.capsuleRevision, initial)
        XCTAssertEqual(actions.rituals.loadCapsules(now: .now, calendar: .current).count, 3)
        XCTAssertEqual(reported.count, 1)
    }

    func testMalformedLegacyDataAndConflictingBodyRemainRecoverable() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let decisions = LibraryDecisions()
        decisions.configure(container: container, importingFrom: nil)
        let key = TimeCapsuleStore.legacyKey
        let capsules = TimeCapsuleStore(container: container, onLocalSave: { _, _ in XCTFail("Unexpected write") })
        decisions.set("[broken", forKey: key)
        await decisions.flush()
        capsules.migrateLegacyLetters(decisions: decisions)
        XCTAssertEqual(decisions.string(forKey: key), "[broken")
        let current = TimeCapsule(id: "same", text: "Latest", unlockDayKey: tomorrow.isoString)
        container.mainContext.insert(current)
        try container.mainContext.save()
        let old = #"[{"id":"same","authorAccountID":"local-me","text":"Old","unlockDayKey":"2030-01-01","createdAt":1,"sealedAt":2,"updatedAt":3}]"#
        decisions.set(old, forKey: key)
        await decisions.flush()
        capsules.migrateLegacyLetters(decisions: decisions)
        let snapshot = ModelContext(container)
        XCTAssertEqual(try snapshot.fetch(FetchDescriptor<TimeCapsule>()).map(\.text), ["Latest"])
        let backup = try XCTUnwrap(try snapshot.fetch(FetchDescriptor<LocalDecision>()).first { $0.key.hasPrefix(key + ".conflict.") })
        XCTAssertEqual(LibraryDecisions.decode(backup.value) as? String, old)
    }

    func testOpenedIDsReachOwnModelAndStayOutOfSharedZone() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let decisions = LibraryDecisions()
        decisions.configure(container: container, importingFrom: nil)
        let phone = LocalDecisionCoupleRitualsStore(store: decisions, capsules: TimeCapsuleStore(container: container, onLocalSave: { _, _ in }))
        phone.markCapsulesOpened(["letter"])
        await decisions.flush()
        let source = SwiftDataSyncStore(context: ModelContext(container), accounts: accounts, orphans: SyncOrphanLinks(file: nil), coupleRitualsEnabled: { true })
        let records = try source.allRecordsWithoutPreviews()
        let key = SyncRecordKey(.peopleGroup, SyncMerger.capsuleOpenedIDsRecordID)
        let own = OwnZoneScope(accounts: accounts, coupleRitualsEnabled: true)
        for zone in [PhoneWriteRule.Zone.shared, .own(belongs: { own.verdict(for: $0, lookup: source.record(for:)) == .belongs })] {
            let sender = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: folder.appending(path: UUID().uuidString)),
                                         database: .privateDatabase, space: zone.syncSpace, local: source)
            let writer = PhoneSyncWriter(coordinator: sender, zone: zone, coupleRitualsEnabled: true)
            writer.catchUp(localRecords: records)
            XCTAssertEqual(sender.pending.hasPendingSave(key), zone.syncSpace == .own)
            guard zone.syncSpace == .own else { continue }
            let server = InMemorySyncServer()
            InMemorySyncDriver(coordinator: sender, server: server).send()
            let receiver = try MomentsPersistence.makeContainer(inMemory: true)
            let destination = SwiftDataSyncStore(context: ModelContext(receiver), accounts: accounts, orphans: SyncOrphanLinks(file: nil), coupleRitualsEnabled: { true })
            let target = SyncCoordinator(accounts: accounts, state: try SyncStateStore(folder: folder.appending(path: "mac")),
                                         database: .privateDatabase, space: .own, local: destination)
            target.coupleRitualsEnabled = { true }
            InMemorySyncDriver(coordinator: target, server: server).fetch()
            try destination.save()
            let received = LibraryDecisions()
            received.configure(container: receiver, importingFrom: nil)
            XCTAssertEqual(PhoneCoupleRitualsStore.openedCapsuleIDs(store: received), ["letter"])
        }
    }
}
