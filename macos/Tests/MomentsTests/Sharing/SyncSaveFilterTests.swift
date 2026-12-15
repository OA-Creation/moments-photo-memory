import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// A save of only faces and scan records doesn't start sharing's read of the
/// library; a save of anything sharing sends does, and so does a
/// notification that doesn't say what changed.
@MainActor
final class SyncSaveFilterTests: XCTestCase {
    /// Held for the whole test: a ModelContext whose container is released crashes.
    private var container: ModelContainer?

    override func tearDown() {
        container = nil
        super.tearDown()
    }

    func testFacesAloneDoNotTouchSharingButAMemoryDoes() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        let item = MediaItem(id: "m1", captureDate: Date(timeIntervalSince1970: 1_700_000_000))
        context.insert(item)
        try context.save()

        let facesOnly: [AnyHashable: Any]? = try savedUserInfo(context) {
            context.insert(FaceObservation(id: "f1", mediaID: "m1", rect: (0.1, 0.1, 0.2, 0.2), embedding: Data(), cropData: Data(), quality: 1))
            context.insert(FaceScanRecord(id: "m1"))
        }
        XCTAssertFalse(SyncSaveFilter.touchesSyncedRecords(facesOnly))

        let withMemory: [AnyHashable: Any]? = try savedUserInfo(context) {
            context.insert(FaceObservation(id: "f2", mediaID: "m1", rect: (0.3, 0.1, 0.2, 0.2), embedding: Data(), cropData: Data(), quality: 1))
            context.insert(Memory(text: "Synthetic", mediaItem: item))
        }
        XCTAssertTrue(SyncSaveFilter.touchesSyncedRecords(withMemory))

        let photoEdit: [AnyHashable: Any]? = try savedUserInfo(context) {
            item.title = "Renamed"
        }
        XCTAssertTrue(SyncSaveFilter.touchesSyncedRecords(photoEdit))
    }

    func testANotificationThatListsNothingCounts() {
        XCTAssertTrue(SyncSaveFilter.touchesSyncedRecords(nil))
        XCTAssertTrue(SyncSaveFilter.touchesSyncedRecords([:]))
        XCTAssertTrue(SyncSaveFilter.touchesSyncedRecords(["invalidatedAll": [String]()]))
    }

    func testEverySyncedModelIsListed() {
        // Every kind sharing sends is a model of the same name, except the
        // preview, which is a file next to the library.
        let sent: Set<String> = Set(SyncRecordType.allCases.filter { $0.spaces.contains(.shared) && $0 != .previewAsset }.map(\.rawValue))
        XCTAssertEqual(SyncSaveFilter.syncedEntityNames, sent)
        XCTAssertFalse(SyncSaveFilter.syncedEntityNames.contains("FaceObservation"))
    }

    func testOwnZoneSaveFilterIncludesPeopleFacesAndDecisionsButNeverFaceScans() throws {
        XCTAssertEqual(SyncSaveFilter.ownOnlyEntityNames, ["Person", "FaceObservation", "LocalDecision"])
        XCTAssertFalse(SyncSaveFilter.entityNames(for: [.shared]).contains("Person"))
        XCTAssertFalse(SyncSaveFilter.entityNames(for: [.shared]).contains("FaceObservation"))
        XCTAssertFalse(SyncSaveFilter.entityNames(for: [.shared]).contains("LocalDecision"))
        XCTAssertTrue(SyncSaveFilter.entityNames(for: [.own]).contains("Person"))
        XCTAssertTrue(SyncSaveFilter.entityNames(for: [.own]).contains("FaceObservation"))
        XCTAssertTrue(SyncSaveFilter.entityNames(for: [.own]).contains("LocalDecision"))
        XCTAssertFalse(SyncSaveFilter.entityNames(for: [.shared, .own]).contains("FaceScanRecord"))

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext

        let personSave = try savedUserInfo(context) {
            context.insert(Person(id: "p1", name: "Synthetic"))
        }
        XCTAssertFalse(SyncSaveFilter.touchesSyncedRecords(personSave, spaces: [.shared]))
        XCTAssertTrue(SyncSaveFilter.touchesSyncedRecords(personSave, spaces: [.own]))
        XCTAssertEqual(SyncSaveFilter.changes(in: personSave, spaces: [.own]).saved.map(\.entityName), ["Person"])

        let faceSave = try savedUserInfo(context) {
            context.insert(FaceObservation(id: "f1", mediaID: "m1", rect: (0.1, 0.1, 0.2, 0.2), embedding: Data(), cropData: Data(), quality: 0.9))
        }
        XCTAssertFalse(SyncSaveFilter.touchesSyncedRecords(faceSave, spaces: [.shared]))
        XCTAssertTrue(SyncSaveFilter.touchesSyncedRecords(faceSave, spaces: [.own]))

        let decisionSave = try savedUserInfo(context) {
            context.insert(LocalDecision(key: KnownPlaceStore.key, value: LibraryDecisions.encode("{}") ?? Data()))
        }
        XCTAssertFalse(SyncSaveFilter.touchesSyncedRecords(decisionSave, spaces: [.shared]))
        XCTAssertTrue(SyncSaveFilter.touchesSyncedRecords(decisionSave, spaces: [.own]))

        let scanSave = try savedUserInfo(context) {
            context.insert(FaceScanRecord(id: "m1"))
        }
        XCTAssertFalse(SyncSaveFilter.touchesSyncedRecords(scanSave, spaces: [.shared]))
        XCTAssertFalse(SyncSaveFilter.touchesSyncedRecords(scanSave, spaces: [.own]))
        XCTAssertFalse(SyncSaveFilter.touchesSyncedRecords(scanSave, spaces: [.shared, .own]))
    }

    func testDailyAndCircleSaveFilterSeparation() throws {
        XCTAssertEqual(SyncSaveFilter.entityNames(for: [.circle]), ["DailyCircle", "DailyMoment", "DailyReply", "DailyReaction"])
        XCTAssertFalse(SyncSaveFilter.entityNames(for: [.shared]).contains("DailyCircle"))
        XCTAssertTrue(SyncSaveFilter.entityNames(for: [.shared]).contains("DailyMoment"))
        XCTAssertTrue(SyncSaveFilter.entityNames(for: [.shared]).contains("DailyReply"))
        XCTAssertTrue(SyncSaveFilter.entityNames(for: [.shared]).contains("DailyReaction"))
        for dailyName in ["DailyCircle", "DailyMoment", "DailyReply", "DailyReaction"] {
            XCTAssertFalse(SyncSaveFilter.entityNames(for: [.own]).contains(dailyName), "\(dailyName) must never wake .own-only observers")
        }

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext

        let circleSave = try savedUserInfo(context) {
            context.insert(DailyCircle(id: "c1", zoneName: SyncStateStore.circleZoneName(for: "c1"), name: "Friends"))
        }
        XCTAssertTrue(SyncSaveFilter.touchesSyncedRecords(circleSave, spaces: [.circle]))
        XCTAssertFalse(SyncSaveFilter.touchesSyncedRecords(circleSave, spaces: [.shared]))
        XCTAssertFalse(SyncSaveFilter.touchesSyncedRecords(circleSave, spaces: [.own]))

        let momentSave = try savedUserInfo(context) {
            context.insert(DailyMoment(id: "dm1", circleID: SyncModelCoding.coupleCircleID))
        }
        XCTAssertTrue(SyncSaveFilter.touchesSyncedRecords(momentSave, spaces: [.shared]))
        XCTAssertTrue(SyncSaveFilter.touchesSyncedRecords(momentSave, spaces: [.circle]))
        XCTAssertFalse(SyncSaveFilter.touchesSyncedRecords(momentSave, spaces: [.own]))

        let replySave = try savedUserInfo(context) {
            context.insert(DailyReply(id: "dr1", dailyMomentID: "dm1", text: "Hi"))
        }
        XCTAssertTrue(SyncSaveFilter.touchesSyncedRecords(replySave, spaces: [.shared]))
        XCTAssertTrue(SyncSaveFilter.touchesSyncedRecords(replySave, spaces: [.circle]))
        XCTAssertFalse(SyncSaveFilter.touchesSyncedRecords(replySave, spaces: [.own]))

        let reactionSave = try savedUserInfo(context) {
            context.insert(DailyReaction(dailyMomentID: "dm1", isLiked: true))
        }
        XCTAssertTrue(SyncSaveFilter.touchesSyncedRecords(reactionSave, spaces: [.shared]))
        XCTAssertTrue(SyncSaveFilter.touchesSyncedRecords(reactionSave, spaces: [.circle]))
        XCTAssertFalse(SyncSaveFilter.touchesSyncedRecords(reactionSave, spaces: [.own]))
    }

    func testDeletingASyncedRowTouchesSharing() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        let item = MediaItem(id: "m1", captureDate: Date(timeIntervalSince1970: 1_700_000_000))
        context.insert(item)
        context.insert(Memory(text: "Synthetic", mediaItem: item))
        try context.save()

        let deletion: [AnyHashable: Any]? = try savedUserInfo(context) {
            context.delete(item)
        }
        XCTAssertTrue(SyncSaveFilter.touchesSyncedRecords(deletion))
    }

    /// The main thread is held (a semaphore wait) while a utility thread,
    /// as an import's or the place-name backfill's, saves a scan record,
    /// then a photo: both saves end anyway, and once the main thread is free
    /// sharing hears of the photo, with the context that saved it, at the
    /// main thread's priority rather than the saving thread's. The scan
    /// record alone is not handed on.
    func testABackgroundSaveEndsWhileTheMainThreadIsHeldAndIsHandedOnAfter() throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let heard: Heard = Heard()
        let observer: NSObjectProtocol = SyncSaveFilter.observeSaves { (changes: SyncLocalChanges, source: ObjectIdentifier?) -> Void in
            heard.calls.append((changes, source))
            heard.priorities.append(Task.currentPriority)
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let saved: DispatchSemaphore = DispatchSemaphore(value: 0)
        let outcome: BackgroundSaves = BackgroundSaves()
        DispatchQueue.global(qos: .utility).async {
            let scans: ModelContext = ModelContext(container)
            let photos: ModelContext = ModelContext(container)
            // Kept until the test ends, so no other context takes their identity.
            outcome.contexts = [scans, photos]
            outcome.scans = ObjectIdentifier(scans)
            outcome.photos = ObjectIdentifier(photos)
            scans.insert(FaceScanRecord(id: "scanned"))
            photos.insert(MediaItem(id: "saved-elsewhere", captureDate: Date(timeIntervalSince1970: 1_700_000_000)))
            do {
                try scans.save()
                try photos.save()
            } catch {
                outcome.failed = true
            }
            saved.signal()
        }
        // Held here: nothing the main thread was given runs meanwhile.
        XCTAssertEqual(saved.wait(timeout: .now() + 10), .success, "a background save waited for the main thread")
        XCTAssertFalse(outcome.failed)

        let photos: ObjectIdentifier? = outcome.photos
        let handedOn: Bool = spin(timeout: 10) { () -> Bool in
            heard.calls.contains { (call: (changes: SyncLocalChanges, source: ObjectIdentifier?)) -> Bool in call.source == photos }
        }
        XCTAssertTrue(handedOn, "sharing heard of the photo once the main thread was free")
        let photoCall: (changes: SyncLocalChanges, source: ObjectIdentifier?)? = heard.calls.first { (call: (changes: SyncLocalChanges, source: ObjectIdentifier?)) -> Bool in
            call.source == photos
        }
        let savedNames: [String] = photoCall?.changes.saved.map(\.entityName) ?? []
        XCTAssertEqual(savedNames, ["MediaItem"])
        for priority in heard.priorities {
            XCTAssertGreaterThanOrEqual(priority.rawValue, TaskPriority.userInitiated.rawValue, "handed on at the saving thread's priority")
        }
        // Main-actor jobs needn't run in the order they were made: a little
        // longer for one the scan record's save might have made.
        _ = spin(timeout: 0.3) { () -> Bool in false }
        let scans: ObjectIdentifier? = outcome.scans
        XCTAssertFalse(heard.calls.contains { (call: (changes: SyncLocalChanges, source: ObjectIdentifier?)) -> Bool in call.source == scans })
    }

    /// A save on the main thread is handed on too, with the main context.
    func testAMainThreadSaveIsHandedOnWithItsContext() throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let heard: Heard = Heard()
        let observer: NSObjectProtocol = SyncSaveFilter.observeSaves { (changes: SyncLocalChanges, source: ObjectIdentifier?) -> Void in
            heard.calls.append((changes, source))
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let context: ModelContext = container.mainContext
        context.insert(MediaItem(id: "m1", captureDate: Date(timeIntervalSince1970: 1_700_000_000)))
        try context.save()
        let main: ObjectIdentifier = ObjectIdentifier(context)
        let handedOn: Bool = spin(timeout: 10) { () -> Bool in
            heard.calls.contains { (call: (changes: SyncLocalChanges, source: ObjectIdentifier?)) -> Bool in call.source == main }
        }
        XCTAssertTrue(handedOn)
    }

    /// Lets the main queue run until `condition` holds, or `timeout` passes.
    private func spin(timeout: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline: Date = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }

    private func savedUserInfo(_ context: ModelContext, _ change: () -> Void) throws -> [AnyHashable: Any]? {
        let captured = Captured()
        let observer = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: context, queue: nil) { note in
            captured.userInfo = note.userInfo
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        change()
        try context.save()
        return captured.userInfo
    }
}

/// The save is posted on this thread, before `save()` returns.
private final class Captured: @unchecked Sendable {
    var userInfo: [AnyHashable: Any]?
}

/// What sharing was handed, on the main actor.
@MainActor
private final class Heard {
    var calls: [(changes: SyncLocalChanges, source: ObjectIdentifier?)] = []
    var priorities: [TaskPriority] = []
}

/// Written by the saving thread, read after it signalled.
private final class BackgroundSaves: @unchecked Sendable {
    var contexts: [ModelContext] = []
    var scans: ObjectIdentifier?
    var photos: ObjectIdentifier?
    var failed = false
}
