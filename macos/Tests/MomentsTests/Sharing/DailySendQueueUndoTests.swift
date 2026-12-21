import CloudKit
import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

/// S2 step 7 tests: 5-second local undo send queue, zero network upload on
/// undo, scrubbed SharedPreview (0 EXIF / 0 GPS) dispatch into exact target
/// zone slots, relaunch unsent recovery, and DailyCirclesFlag-off equivalence.
final class DailySendQueueUndoTests: XCTestCase {
    private var folder: URL!
    private var containers: [ModelContainer] = []
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let ownKey = Data(repeating: 0x3C, count: 32)
    private let accounts = SyncAccountMap(currentAccountID: "_owner", partnerAccountID: "_partner")
    private let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
    private let ownPreviewsZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownPreviewsZoneName, ownerName: CKCurrentUserDefaultName)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "DailySendQueueUndoTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        containers.removeAll()
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func dir(_ name: String) -> URL {
        folder.appending(path: name, directoryHint: .isDirectory)
    }

    private func circleZoneID(_ id: String) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: id), ownerName: CKCurrentUserDefaultName)
    }

    private final class ManualClock: @unchecked Sendable {
        private struct State {
            var now: Date
            var monotonic: TimeInterval
        }
        private let state: OSAllocatedUnfairLock<State>

        init(now: Date, monotonic: TimeInterval = 100) {
            self.state = OSAllocatedUnfairLock(initialState: State(now: now, monotonic: monotonic))
        }

        func advance(by seconds: TimeInterval) {
            state.withLock {
                $0.monotonic += seconds
                $0.now = $0.now.addingTimeInterval(seconds)
            }
        }

        func makeClock() -> DailySendClock {
            DailySendClock(
                now: { [self] in state.withLock { $0.now } },
                monotonicNow: { [self] in state.withLock { $0.monotonic } },
                sleep: { _ in
                    try await Task.sleep(for: .seconds(3600))
                }
            )
        }
    }

    @MainActor
    private final class SpyBackgroundGuard: DailySendBackgroundTaskGuard {
        var beginCount = 0
        var endCount = 0
        var onExpire: (@MainActor () -> Void)?

        func begin(onExpire: @escaping @MainActor () -> Void) {
            beginCount += 1
            self.onExpire = onExpire
        }

        func end() {
            endCount += 1
            onExpire = nil
        }

        func triggerExpire() {
            onExpire?()
        }
    }

    private final class DeferredGate: @unchecked Sendable {
        private struct State {
            var released = false
            var value: Data?
            var continuation: CheckedContinuation<Data?, Never>?
        }
        private let state = OSAllocatedUnfairLock(initialState: State())

        func wait() async -> Data? {
            await withCheckedContinuation { cont in
                let immediate: (Bool, Data?) = state.withLock { box in
                    if box.released { return (true, box.value) }
                    box.continuation = cont
                    return (false, nil)
                }
                if immediate.0 { cont.resume(returning: immediate.1) }
            }
        }

        func release(with data: Data?) {
            let cont: CheckedContinuation<Data?, Never>? = state.withLock { box in
                box.released = true
                box.value = data
                let pending = box.continuation
                box.continuation = nil
                return pending
            }
            cont?.resume(returning: data)
        }
    }

    private func makeSensitiveJPEGData(width: Int = 2400, height: Int = 1600) throws -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(red: 0.65, green: 0.35, blue: 0.25, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        let props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.9,
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 48.1351,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 11.5820,
                kCGImagePropertyGPSLongitudeRef: "E"
            ],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2026:12:15 09:00:00",
                kCGImagePropertyExifUserComment: "SensitiveHomeAddress"
            ],
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "Apple",
                kCGImagePropertyTIFFModel: "iPhone 16 Pro"
            ]
        ]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    private func assertZeroExifAndZeroGPS(at fileURL: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let data = try Data(contentsOf: fileURL)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil), file: file, line: line)
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any], file: file, line: line)
        XCTAssertNotNil(CGImageSourceCreateImageAtIndex(source, 0, nil), file: file, line: line)
        XCTAssertNil(props[kCGImagePropertyGPSDictionary], "Uploaded preview must have 0 GPS", file: file, line: line)
        XCTAssertNil(props[kCGImagePropertyExifDictionary], "Uploaded preview must have 0 EXIF", file: file, line: line)
        XCTAssertNil(props[kCGImagePropertyIPTCDictionary], file: file, line: line)
        XCTAssertNil(props[kCGImagePropertyMakerAppleDictionary], file: file, line: line)
        XCTAssertNil(props[kCGImagePropertyTIFFDictionary], file: file, line: line)
        XCTAssertNil(data.range(of: Data("Exif".utf8)), file: file, line: line)
        XCTAssertFalse(PersonAvatarFiles.hasSensitiveMetadata(data), file: file, line: line)
        XCTAssertNil(data.range(of: Data("SensitiveHomeAddress".utf8)), file: file, line: line)
    }

    @MainActor
    private func makeMultiZoneEngine(
        phonePushOnly: Bool = false,
        dailyCirclesEnabled: @escaping @Sendable () -> Bool = { true }
    ) throws -> (container: ModelContainer, previews: SharedPreviewFiles, engine: CloudSyncEngine) {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        containers.append(container)
        let previews = SharedPreviewFiles(folder: dir("previews-\(UUID().uuidString)"))
        let engine = try CloudSyncEngine.makeForTesting(
            container: container,
            scope: .privateDatabase,
            zones: [
                .init(kind: .partnerShared, zoneID: sharedZoneID, stateFolder: dir("shared-\(UUID().uuidString)"), phonePushOnly: phonePushOnly),
                .init(kind: .own, zoneID: ownZoneID, stateFolder: dir("own-\(UUID().uuidString)"), phonePushOnly: phonePushOnly, recordNameKey: ownKey),
                .init(kind: .circle(id: "c-friends"), zoneID: circleZoneID("c-friends"), stateFolder: dir("friends-\(UUID().uuidString)"), phonePushOnly: phonePushOnly),
                .init(kind: .circle(id: "c-family"), zoneID: circleZoneID("c-family"), stateFolder: dir("family-\(UUID().uuidString)"), phonePushOnly: phonePushOnly)
            ],
            excludedZoneIDs: [ownPreviewsZoneID],
            accounts: accounts,
            previews: previews,
            dailyCirclesEnabled: dailyCirclesEnabled
        )
        return (container, previews, engine)
    }

    private func makeLiveDispatcher(
        container: ModelContainer,
        previews: SharedPreviewFiles,
        engine: CloudSyncEngine,
        scheduleSync: (@Sendable () async -> Void)? = nil
    ) -> LiveDailySendDispatcher {
        LiveDailySendDispatcher(
            modelContainer: container,
            previews: previews,
            hasSlot: { target in await engine.hasRegisteredSlot(for: target) },
            enqueueInSlot: { momentID, target in try await engine.enqueueDailyMoment(id: momentID, target: target) },
            discardInSlot: { momentID, target in _ = await engine.discardPendingDailyMoment(id: momentID, target: target) },
            scheduleSync: scheduleSync
        )
    }

    // MARK: - 1. Undo within 5 seconds: zero upload, zero DB write, draft restored

    @MainActor
    func testUndoWithinFiveSecondsPerformsZeroUploadAndRestoresDraft() async throws {
        let (container, previews, engine) = try makeMultiZoneEngine()
        let clock = ManualClock(now: t0, monotonic: 10)
        let bgGuard = SpyBackgroundGuard()
        let pendingFile = dir("state").appending(path: "daily-send-unsent.json")
        let imageLoaderCalled = OSAllocatedUnfairLock(initialState: 0)
        let sensitiveBytes = try makeSensitiveJPEGData()

        let queue = DailySendQueue(
            dispatcher: makeLiveDispatcher(container: container, previews: previews, engine: engine),
            clock: clock.makeClock(),
            backgroundGuard: bgGuard,
            pendingStoreURL: pendingFile,
            isDailyCirclesEnabled: { true }
        )

        let draft = DailySendDraft(
            id: "dm-undo-1",
            recipients: [.couple, .circle(id: "c-friends")],
            remarkText: "Morning coffee by the window",
            placeName: "Schwabing",
            captureDate: t0
        )
        let enqueued = queue.enqueue(
            draft,
            imageSource: .deferred {
                imageLoaderCalled.withLock { $0 += 1 }
                return sensitiveBytes
            }
        )
        guard case .success(let item) = enqueued else {
            return XCTFail("Expected enqueue to succeed")
        }
        XCTAssertTrue(item.canUndo)
        XCTAssertEqual(queue.remainingUndoSeconds, 5.0, accuracy: 0.001)
        XCTAssertEqual(queue.remainingUndoProgress, 1.0, accuracy: 0.001)
        XCTAssertEqual(bgGuard.beginCount, 1)

        // Advance to 4.5s: still inside undo window, zero upload, zero DB rows, zero image render.
        clock.advance(by: 4.5)
        queue.tick()
        XCTAssertEqual(queue.remainingUndoSeconds, 0.5, accuracy: 0.001)
        XCTAssertEqual(queue.remainingUndoProgress, 0.1, accuracy: 0.001)
        XCTAssertEqual(imageLoaderCalled.withLock { $0 }, 0)
        XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<DailyMoment>()).count, 0)
        let sharedBeforeUndo = await engine.testBuildOutgoingRecords(forKind: .partnerShared)
        let friendsBeforeUndo = await engine.testBuildOutgoingRecords(forKind: .circle(id: "c-friends"))
        XCTAssertTrue(sharedBeforeUndo.saves.isEmpty)
        XCTAssertTrue(friendsBeforeUndo.saves.isEmpty)

        // Undo at 4.5s: draft restored, persisted countdown cleared, background guard released.
        let restored = queue.undo(draftID: "dm-undo-1")
        XCTAssertEqual(restored?.id, "dm-undo-1")
        XCTAssertEqual(restored?.remarkText, "Morning coffee by the window")
        XCTAssertEqual(restored?.placeName, "Schwabing")
        XCTAssertNil(queue.activeCountdownItem)
        XCTAssertEqual(queue.items.first?.status, .cancelled)
        XCTAssertEqual(bgGuard.endCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pendingFile.path))

        // Even well past 5s, zero bytes were rendered, persisted, or enqueued into any zone slot.
        clock.advance(by: 10)
        queue.tick()
        await queue.waitForInFlightCommits()
        XCTAssertEqual(imageLoaderCalled.withLock { $0 }, 0)
        XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<DailyMoment>()).count, 0)
        let sharedAfterUndo = await engine.testBuildOutgoingRecords(forKind: .partnerShared)
        let friendsAfterUndo = await engine.testBuildOutgoingRecords(forKind: .circle(id: "c-friends"))
        let ownAfterUndo = await engine.testBuildOutgoingRecords(forKind: .own)
        XCTAssertTrue(sharedAfterUndo.saves.isEmpty)
        XCTAssertTrue(friendsAfterUndo.saves.isEmpty)
        XCTAssertTrue(ownAfterUndo.saves.isEmpty)
    }

    // MARK: - 2. After 5 seconds: enters exact target zone slot with 0 EXIF / 0 GPS preview

    @MainActor
    func testAfterFiveSecondsEnqueuesScrubbedPreviewIntoExactZoneSlot() async throws {
        for phonePushOnly in [false, true] {
            let (container, previews, engine) = try makeMultiZoneEngine(phonePushOnly: phonePushOnly)
            if !phonePushOnly { await engine.reconcile(sharingScope: .selectedTrips([])) }
            let clock = ManualClock(now: t0, monotonic: 20)
            let sensitiveBytes = try makeSensitiveJPEGData()
            let queue = DailySendQueue(
                dispatcher: makeLiveDispatcher(container: container, previews: previews, engine: engine),
                clock: clock.makeClock(),
                backgroundGuard: SpyBackgroundGuard(),
                isDailyCirclesEnabled: { true }
            )

            // A) Send to couple (.partnerShared)
            let coupleDraft = DailySendDraft(
                id: "dm-couple-\(phonePushOnly)",
                recipients: [.couple],
                remarkText: "Sunset walk",
                placeName: "Isar",
                captureDate: t0
            )
            XCTAssertTrue((try? queue.enqueue(coupleDraft, imageSource: .encodedData(sensitiveBytes)).get()) != nil)
            clock.advance(by: 4.9)
            queue.tick()
            let sharedAt49 = await engine.testBuildOutgoingRecords(forKind: .partnerShared)
            XCTAssertTrue(sharedAt49.saves.isEmpty)

            clock.advance(by: 0.1)
            queue.tick()
            await queue.waitForInFlightCommits()

            XCTAssertEqual(
                queue.items.first(where: { $0.id == coupleDraft.id })?.status,
                .sent(momentIDsByRecipient: [.couple: coupleDraft.id])
            )
            let sharedBatch = await engine.testBuildOutgoingRecords(forKind: .partnerShared)
            XCTAssertEqual(sharedBatch.saves.count, 1)
            let sharedRecord = try XCTUnwrap(sharedBatch.saves.first)
            XCTAssertEqual(sharedRecord.recordType, "DailyMoment")
            XCTAssertEqual(sharedRecord.recordID.zoneID, sharedZoneID)
            XCTAssertEqual(sharedRecord["remarkText"] as? String, "Sunset walk")
            XCTAssertEqual(sharedRecord["placeName"] as? String, "Isar")
            XCTAssertNil(sharedRecord["personID"], "DailyMoment must never carry face/person data")
            let sharedAsset = try XCTUnwrap(sharedRecord["preview"] as? CKAsset)
            try assertZeroExifAndZeroGPS(at: try XCTUnwrap(sharedAsset.fileURL))

            // Other zones must stay completely untouched.
            let friendsAfterCouple = await engine.testBuildOutgoingRecords(forKind: .circle(id: "c-friends"))
            let familyAfterCouple = await engine.testBuildOutgoingRecords(forKind: .circle(id: "c-family"))
            let ownAfterCouple = await engine.testBuildOutgoingRecords(forKind: .own)
            XCTAssertTrue(friendsAfterCouple.saves.isEmpty)
            XCTAssertTrue(familyAfterCouple.saves.isEmpty)
            XCTAssertTrue(ownAfterCouple.saves.isEmpty)

            // B) Send to friend circle (.circle("c-friends"))
            let circleDraft = DailySendDraft(
                id: "dm-friends-\(phonePushOnly)",
                recipients: [.circle(id: "c-friends")],
                remarkText: "Espresso tonic",
                placeName: "Cafe",
                captureDate: t0
            )
            XCTAssertTrue((try? queue.enqueue(circleDraft, imageSource: .encodedData(sensitiveBytes)).get()) != nil)
            clock.advance(by: 5.0)
            queue.tick()
            await queue.waitForInFlightCommits()

            let friendsBatch = await engine.testBuildOutgoingRecords(forKind: .circle(id: "c-friends"))
            XCTAssertEqual(friendsBatch.saves.count, 1)
            let friendRecord = try XCTUnwrap(friendsBatch.saves.first)
            XCTAssertEqual(friendRecord.recordType, "DailyMoment")
            XCTAssertEqual(friendRecord.recordID.zoneID, circleZoneID("c-friends"))
            XCTAssertEqual(friendRecord["remarkText"] as? String, "Espresso tonic")
            let friendAsset = try XCTUnwrap(friendRecord["preview"] as? CKAsset)
            try assertZeroExifAndZeroGPS(at: try XCTUnwrap(friendAsset.fileURL))

            // Couple zone still has only its 1 moment; sibling circle & own zone have 0.
            let sharedAfterCircle = await engine.testBuildOutgoingRecords(forKind: .partnerShared)
            let familyAfterCircle = await engine.testBuildOutgoingRecords(forKind: .circle(id: "c-family"))
            let ownAfterCircle = await engine.testBuildOutgoingRecords(forKind: .own)
            XCTAssertEqual(sharedAfterCircle.saves.count, 1)
            XCTAssertTrue(familyAfterCircle.saves.isEmpty)
            XCTAssertTrue(ownAfterCircle.saves.isEmpty)
        }
    }

    // MARK: - 3. Multi-recipient fan-out isolates each zone independently

    @MainActor
    func testMultiRecipientFanOutDispatchesDistinctMomentsToEachZoneSlot() async throws {
        let (container, previews, engine) = try makeMultiZoneEngine()
        await engine.reconcile(sharingScope: .selectedTrips([]))
        let clock = ManualClock(now: t0, monotonic: 50)
        let sensitiveBytes = try makeSensitiveJPEGData()
        let queue = DailySendQueue(
            dispatcher: makeLiveDispatcher(container: container, previews: previews, engine: engine),
            clock: clock.makeClock(),
            backgroundGuard: SpyBackgroundGuard(),
            isDailyCirclesEnabled: { true }
        )

        let draft = DailySendDraft(
            id: "dm-fanout",
            recipients: [.couple, .circle(id: "c-friends"), .onlyMe],
            remarkText: "Rainy tram",
            captureDate: t0
        )
        XCTAssertTrue((try? queue.enqueue(draft, imageSource: .encodedData(sensitiveBytes)).get()) != nil)
        clock.advance(by: 5.0)
        queue.tick()
        await queue.waitForInFlightCommits()

        guard case .sent(let map) = queue.items.first?.status else {
            return XCTFail("Expected .sent status")
        }
        XCTAssertEqual(Set(map.keys), [.couple, .circle(id: "c-friends")])
        XCTAssertNotEqual(map[.couple], map[.circle(id: "c-friends")])

        let sharedSaves = await engine.testBuildOutgoingRecords(forKind: .partnerShared).saves
        let friendsSaves = await engine.testBuildOutgoingRecords(forKind: .circle(id: "c-friends")).saves
        let familySaves = await engine.testBuildOutgoingRecords(forKind: .circle(id: "c-family")).saves
        XCTAssertEqual(sharedSaves.count, 1)
        XCTAssertEqual(friendsSaves.count, 1)
        XCTAssertTrue(familySaves.isEmpty)
    }

    // MARK: - 4. DailyCirclesFlag off: zero behavior, equivalent to main

    @MainActor
    func testDailyCirclesFlagOffHasZeroBehavior() async throws {
        let flag = OSAllocatedUnfairLock(initialState: false)
        let (container, previews, engine) = try makeMultiZoneEngine(
            dailyCirclesEnabled: { flag.withLock { $0 } }
        )
        let clock = ManualClock(now: t0, monotonic: 100)
        let bgGuard = SpyBackgroundGuard()
        let pendingFile = dir("flag-off").appending(path: "daily-send-unsent.json")
        let sensitiveBytes = try makeSensitiveJPEGData()

        let queue = DailySendQueue(
            dispatcher: makeLiveDispatcher(container: container, previews: previews, engine: engine),
            clock: clock.makeClock(),
            backgroundGuard: bgGuard,
            pendingStoreURL: pendingFile,
            isDailyCirclesEnabled: { flag.withLock { $0 } }
        )

        let result = queue.enqueue(
            DailySendDraft(id: "dm-off", recipients: [.couple], remarkText: "Should not queue"),
            imageSource: .encodedData(sensitiveBytes)
        )
        XCTAssertEqual(result, .failure(.featureDisabled))
        XCTAssertTrue(queue.items.isEmpty)
        XCTAssertNil(queue.activeCountdownItem)
        XCTAssertEqual(bgGuard.beginCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pendingFile.path))
        XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<DailyMoment>()).count, 0)
        let hasCoupleSlotOff = await engine.hasRegisteredSlot(for: .couple)
        let enqueuedOff = try await engine.enqueueDailyMoment(id: "dm-off", target: .couple)
        XCTAssertFalse(hasCoupleSlotOff)
        XCTAssertFalse(enqueuedOff)

        // Turning flag off mid-countdown also aborts dispatch at 5s with zero upload.
        flag.withLock { $0 = true }
        XCTAssertTrue((try? queue.enqueue(
            DailySendDraft(id: "dm-mid-off", recipients: [.couple], remarkText: "Toggled off"),
            imageSource: .encodedData(sensitiveBytes)
        ).get()) != nil)
        flag.withLock { $0 = false }
        clock.advance(by: 5.0)
        queue.tick()
        await queue.waitForInFlightCommits()

        XCTAssertEqual(queue.items.first(where: { $0.id == "dm-mid-off" })?.status, .failed(reason: "featureDisabled"))
        XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<DailyMoment>()).count, 0)
        let sharedAfterToggleOff = await engine.testBuildOutgoingRecords(forKind: .partnerShared)
        XCTAssertTrue(sharedAfterToggleOff.saves.isEmpty)
    }

    // MARK: - 5. Failure, late undo rejection, and rapid second send

    @MainActor
    func testFailureOnMissingSlotLateUndoAndRapidSecondSend() async throws {
        let (container, previews, engine) = try makeMultiZoneEngine()
        let clock = ManualClock(now: t0, monotonic: 200)
        let sensitiveBytes = try makeSensitiveJPEGData()
        let queue = DailySendQueue(
            dispatcher: makeLiveDispatcher(container: container, previews: previews, engine: engine),
            clock: clock.makeClock(),
            backgroundGuard: SpyBackgroundGuard(),
            isDailyCirclesEnabled: { true }
        )

        // Missing circle slot fails cleanly with zero cross-zone write.
        let missingDraft = DailySendDraft(id: "dm-missing", recipients: [.circle(id: "c-unknown")], remarkText: "Nope")
        XCTAssertTrue((try? queue.enqueue(missingDraft, imageSource: .encodedData(sensitiveBytes)).get()) != nil)
        clock.advance(by: 5.0)
        queue.tick()
        await queue.waitForInFlightCommits()
        XCTAssertEqual(queue.items.first(where: { $0.id == "dm-missing" })?.status, .failed(reason: "targetSlotUnavailable"))
        XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<DailyMoment>()).count, 0)

        // Rapid second enqueue flushes first immediately and starts countdown for second.
        let first = DailySendDraft(id: "dm-rapid-1", recipients: [.couple], remarkText: "First")
        let second = DailySendDraft(id: "dm-rapid-2", recipients: [.circle(id: "c-friends")], remarkText: "Second")
        XCTAssertTrue((try? queue.enqueue(first, imageSource: .encodedData(sensitiveBytes)).get()) != nil)
        clock.advance(by: 1.0)
        XCTAssertTrue((try? queue.enqueue(second, imageSource: .encodedData(sensitiveBytes)).get()) != nil)
        await queue.waitForInFlightCommits()
        XCTAssertEqual(
            queue.items.first(where: { $0.id == "dm-rapid-1" })?.status,
            .sent(momentIDsByRecipient: [.couple: "dm-rapid-1"])
        )
        XCTAssertEqual(queue.activeCountdownItem?.id, "dm-rapid-2")

        // Late undo on an already-sent draft is rejected explicitly.
        XCTAssertNil(queue.undo(draftID: "dm-rapid-1"))
        XCTAssertEqual(queue.lastUndoRejectionDraftID, "dm-rapid-1")
    }

    // MARK: - 6. App killed mid-countdown: relaunch keeps draft unsent until user taps Send again

    @MainActor
    func testAppKilledMidCountdownKeepsDraftUnsentAfterRelaunchUntilUserResends() async throws {
        let (container, previews, engine) = try makeMultiZoneEngine()
        let clock = ManualClock(now: t0, monotonic: 300)
        let pendingFile = dir("relaunch").appending(path: "daily-send-unsent.json")
        let sensitiveBytes = try makeSensitiveJPEGData()
        let dispatcher = makeLiveDispatcher(container: container, previews: previews, engine: engine)

        do {
            let queueBeforeKill = DailySendQueue(
                dispatcher: dispatcher,
                clock: clock.makeClock(),
                backgroundGuard: SpyBackgroundGuard(),
                pendingStoreURL: pendingFile,
                isDailyCirclesEnabled: { true }
            )
            let draft = DailySendDraft(
                id: "dm-relaunch",
                recipients: [.circle(id: "c-friends")],
                remarkText: "Almost sent before kill",
                placeName: "Bakery",
                captureDate: t0
            )
            XCTAssertTrue((try? queueBeforeKill.enqueue(draft, imageSource: .encodedData(sensitiveBytes)).get()) != nil)
            clock.advance(by: 2.0)
            queueBeforeKill.tick()
            XCTAssertTrue(FileManager.default.fileExists(atPath: pendingFile.path))
        }

        // Zero upload occurred before termination.
        XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<DailyMoment>()).count, 0)
        let friendsBeforeRelaunch = await engine.testBuildOutgoingRecords(forKind: .circle(id: "c-friends"))
        XCTAssertTrue(friendsBeforeRelaunch.saves.isEmpty)

        // Relaunch with same pendingStoreURL: restored as `.unsent`, no auto countdown, no upload.
        let queueAfterRelaunch = DailySendQueue(
            dispatcher: dispatcher,
            clock: clock.makeClock(),
            backgroundGuard: SpyBackgroundGuard(),
            pendingStoreURL: pendingFile,
            isDailyCirclesEnabled: { true }
        )
        XCTAssertNil(queueAfterRelaunch.activeCountdownItem)
        XCTAssertEqual(queueAfterRelaunch.unsentItems.count, 1)
        XCTAssertEqual(queueAfterRelaunch.unsentItems.first?.id, "dm-relaunch")
        XCTAssertEqual(queueAfterRelaunch.unsentItems.first?.draft.remarkText, "Almost sent before kill")

        clock.advance(by: 30.0)
        queueAfterRelaunch.tick()
        await queueAfterRelaunch.waitForInFlightCommits()
        XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<DailyMoment>()).count, 0)
        let friendsWhileUnsent = await engine.testBuildOutgoingRecords(forKind: .circle(id: "c-friends"))
        XCTAssertTrue(friendsWhileUnsent.saves.isEmpty)

        // User explicitly taps Send again -> enters 5s countdown -> commits after 5s.
        let resent = queueAfterRelaunch.resendUnsent(draftID: "dm-relaunch", imageSource: .encodedData(sensitiveBytes))
        guard case .success(let resentItem) = resent else {
            return XCTFail("Expected resendUnsent to succeed")
        }
        XCTAssertTrue(resentItem.canUndo)
        XCTAssertTrue(queueAfterRelaunch.unsentItems.isEmpty)

        clock.advance(by: 5.0)
        queueAfterRelaunch.tick()
        await queueAfterRelaunch.waitForInFlightCommits()

        XCTAssertEqual(
            queueAfterRelaunch.items.first(where: { $0.id == "dm-relaunch" })?.status,
            .sent(momentIDsByRecipient: [.circle(id: "c-friends"): "dm-relaunch"])
        )
        let friendsAfterResend = await engine.testBuildOutgoingRecords(forKind: .circle(id: "c-friends"))
        XCTAssertEqual(friendsAfterResend.saves.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pendingFile.path))
    }

    // MARK: - 7. Background task expiration preserves draft as unsent without partial upload

    @MainActor
    func testBackgroundExpirationPreservesDraftAsUnsentWithZeroUpload() async throws {
        let (container, previews, engine) = try makeMultiZoneEngine()
        let clock = ManualClock(now: t0, monotonic: 400)
        let bgGuard = SpyBackgroundGuard()
        let pendingFile = dir("bg-expire").appending(path: "daily-send-unsent.json")
        let sensitiveBytes = try makeSensitiveJPEGData()

        let queue = DailySendQueue(
            dispatcher: makeLiveDispatcher(container: container, previews: previews, engine: engine),
            clock: clock.makeClock(),
            backgroundGuard: bgGuard,
            pendingStoreURL: pendingFile,
            isDailyCirclesEnabled: { true }
        )

        let draft = DailySendDraft(id: "dm-bg", recipients: [.couple], remarkText: "Backgrounded")
        XCTAssertTrue((try? queue.enqueue(draft, imageSource: .encodedData(sensitiveBytes)).get()) != nil)
        bgGuard.triggerExpire()

        XCTAssertNil(queue.activeCountdownItem)
        XCTAssertEqual(queue.unsentItems.map(\.id), ["dm-bg"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingFile.path))
        XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<DailyMoment>()).count, 0)
        let sharedAfterExpire = await engine.testBuildOutgoingRecords(forKind: .partnerShared)
        XCTAssertTrue(sharedAfterExpire.saves.isEmpty)

        queue.discardUnsent(draftID: "dm-bg")
        XCTAssertTrue(queue.unsentItems.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pendingFile.path))
    }

    // MARK: - 8. B1: Cross-zone inbound DailyMoment must never overwrite preview or confuse motionClip

    @MainActor
    func testCrossZoneInboundDailyMomentDoesNotOverwritePreviewAndSeparatesMotionClip() async throws {
        let (container, previews, engine) = try makeMultiZoneEngine()
        let coupleMomentID = "shared-mid-collision"
        let originalPreview = Data("original-couple-preview-bytes".utf8)
        let attackerPreview = Data("attacker-circle-preview-bytes".utf8)
        let motionClipBytes = Data("fake-motion-clip-mp4-bytes".utf8)

        let previewKey = SharedPreview.dailyMomentPreviewKey(momentID: coupleMomentID)
        _ = try previews.write(originalPreview, mediaID: previewKey)
        container.mainContext.insert(DailyMoment(
            id: coupleMomentID,
            circleID: SyncModelCoding.coupleCircleID,
            authorAccountID: MomentsAccount.localID,
            authorDisplayName: "Me",
            createdAt: t0,
            updatedAt: t0,
            remarkText: "Couple memory"
        ))
        try container.mainContext.save()

        let attackerFile = dir("assets").appending(path: "attacker.jpg")
        try FileManager.default.createDirectory(at: attackerFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try attackerPreview.write(to: attackerFile)

        let crossZoneCK = CKRecord(
            recordType: "DailyMoment",
            recordID: CKRecord.ID(recordName: SyncRecordName.make(type: .dailyMoment, id: coupleMomentID), zoneID: circleZoneID("c-friends"))
        )
        crossZoneCK[SyncSchema.idField] = coupleMomentID as NSString
        crossZoneCK[SyncSchema.formatField] = NSNumber(value: 1)
        crossZoneCK["authorAccountID"] = "_partner" as NSString
        crossZoneCK["authorDisplayName"] = "Friend" as NSString
        crossZoneCK["createdAt"] = t0 as NSDate
        crossZoneCK["updatedAt"] = t0.addingTimeInterval(60) as NSDate
        crossZoneCK["remarkText"] = "Spoofed" as NSString
        crossZoneCK["preview"] = CKAsset(fileURL: attackerFile)

        await engine.testApplyFetched(modifications: [crossZoneCK])

        // Original couple preview on disk and couple moment row must remain intact.
        XCTAssertEqual(previews.data(mediaID: previewKey), originalPreview)
        let fetched = try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == coupleMomentID }, in: container.mainContext)
        XCTAssertEqual(fetched?.circleID, SyncModelCoding.coupleCircleID)
        XCTAssertEqual(fetched?.remarkText, "Couple memory")

        // A DailyMoment carrying only `motionClip` must never write video bytes into the JPEG preview file.
        let motionMomentID = "circle-motion-only"
        let motionFile = dir("assets").appending(path: "clip.mp4")
        try motionClipBytes.write(to: motionFile)
        let motionCK = CKRecord(
            recordType: "DailyMoment",
            recordID: CKRecord.ID(recordName: SyncRecordName.make(type: .dailyMoment, id: motionMomentID), zoneID: circleZoneID("c-friends"))
        )
        motionCK[SyncSchema.idField] = motionMomentID as NSString
        motionCK[SyncSchema.formatField] = NSNumber(value: 1)
        motionCK["authorAccountID"] = "_partner" as NSString
        motionCK["authorDisplayName"] = "Friend" as NSString
        motionCK["createdAt"] = t0 as NSDate
        motionCK["updatedAt"] = t0 as NSDate
        motionCK["remarkText"] = "Clip" as NSString
        motionCK["motionClip"] = CKAsset(fileURL: motionFile)

        await engine.testApplyFetched(modifications: [motionCK])
        XCTAssertNil(previews.data(mediaID: SharedPreview.dailyMomentPreviewKey(momentID: motionMomentID)))
    }

    // MARK: - 9. C1: Duplicate draftID re-enqueue rejected in countdown and sending

    @MainActor
    func testDuplicateDraftIDRejectedInCountdownAndSendingPreventsUploadAfterUndo() async throws {
        let (container, previews, engine) = try makeMultiZoneEngine()
        let clock = ManualClock(now: t0, monotonic: 500)
        let sensitiveBytes = try makeSensitiveJPEGData()
        let queue = DailySendQueue(
            dispatcher: makeLiveDispatcher(container: container, previews: previews, engine: engine),
            clock: clock.makeClock(),
            backgroundGuard: SpyBackgroundGuard(),
            isDailyCirclesEnabled: { true }
        )

        let draft = DailySendDraft(id: "dm-dup", recipients: [.couple], remarkText: "First")
        XCTAssertTrue((try? queue.enqueue(draft, imageSource: .encodedData(sensitiveBytes)).get()) != nil)

        // Re-enqueuing the same draftID while in countdown must fail without flushing an upload.
        let duplicateWhileQueued = queue.enqueue(draft, imageSource: .encodedData(sensitiveBytes))
        XCTAssertEqual(duplicateWhileQueued, .failure(.duplicateDraftID))

        // Undoing after rejected duplicate must leave zero DB rows and zero pending uploads.
        XCTAssertEqual(queue.undo(draftID: "dm-dup")?.id, "dm-dup")
        clock.advance(by: 10.0)
        queue.tick()
        await queue.waitForInFlightCommits()
        XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<DailyMoment>()).count, 0)
        let sharedAfterUndo = await engine.testBuildOutgoingRecords(forKind: .partnerShared)
        XCTAssertTrue(sharedAfterUndo.saves.isEmpty)

        // Duplicate draftID while `.sending` must also be rejected.
        let gate = DeferredGate()
        let sendingDraft = DailySendDraft(id: "dm-sending-dup", recipients: [.couple], remarkText: "In flight")
        XCTAssertTrue((try? queue.enqueue(sendingDraft, imageSource: .deferred {
            await gate.wait()
        }).get()) != nil)
        clock.advance(by: 5.0)
        queue.tick()
        XCTAssertEqual(queue.items.first(where: { $0.id == "dm-sending-dup" })?.status, .sending)
        XCTAssertEqual(queue.enqueue(sendingDraft, imageSource: .encodedData(sensitiveBytes)), .failure(.duplicateDraftID))
        gate.release(with: sensitiveBytes)
        await queue.waitForInFlightCommits()
    }

    // MARK: - 10. C2: Multi-target partial failure rolls back earlier slot pending & lastSentAt

    @MainActor
    func testMultiTargetPartialFailureRollsBackEnqueuedSlotAndLastSentAt() async throws {
        let (container, previews, engine) = try makeMultiZoneEngine()
        let originalLastSent = t0.addingTimeInterval(-3600)
        container.mainContext.insert(DailyCircle(
            id: "c-friends",
            zoneName: SyncStateStore.circleZoneName(for: "c-friends"),
            name: "Friends",
            lastSentAt: originalLastSent
        ))
        try container.mainContext.save()

        let scheduleCount = OSAllocatedUnfairLock(initialState: 0)
        let dispatcher = LiveDailySendDispatcher(
            modelContainer: container,
            previews: previews,
            hasSlot: { target in await engine.hasRegisteredSlot(for: target) },
            enqueueInSlot: { momentID, target in
                if target == .couple {
                    throw DailySendError.dispatchFailed("simulated-second-target-failure")
                }
                return try await engine.enqueueDailyMoment(id: momentID, target: target)
            },
            discardInSlot: { momentID, target in
                _ = await engine.discardPendingDailyMoment(id: momentID, target: target)
            },
            scheduleSync: {
                scheduleCount.withLock { $0 += 1 }
            }
        )

        let clock = ManualClock(now: t0, monotonic: 600)
        let queue = DailySendQueue(
            dispatcher: dispatcher,
            clock: clock.makeClock(),
            backgroundGuard: SpyBackgroundGuard(),
            isDailyCirclesEnabled: { true }
        )

        let draft = DailySendDraft(
            id: "dm-partial-fail",
            recipients: [.circle(id: "c-friends"), .couple],
            remarkText: "Fan out partial failure"
        )
        XCTAssertTrue((try? queue.enqueue(draft, imageSource: .encodedData(try makeSensitiveJPEGData())).get()) != nil)
        clock.advance(by: 5.0)
        queue.tick()
        await queue.waitForInFlightCommits()

        XCTAssertEqual(queue.items.first?.status, .failed(reason: "simulated-second-target-failure"))
        XCTAssertEqual(scheduleCount.withLock { $0 }, 0, "scheduleSync must not fire when fan-out fails")
        XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<DailyMoment>()).count, 0)

        let friendsOutgoing = await engine.testBuildOutgoingRecords(forKind: .circle(id: "c-friends"))
        let sharedOutgoing = await engine.testBuildOutgoingRecords(forKind: .partnerShared)
        XCTAssertTrue(friendsOutgoing.saves.isEmpty, "first target's pending save must be rolled back")
        XCTAssertTrue(friendsOutgoing.deletes.isEmpty, "rollback must not leave a delete tombstone")
        XCTAssertTrue(sharedOutgoing.saves.isEmpty)

        let friendsCircle = try SyncModelCoding.find(DailyCircle.self, #Predicate { $0.id == "c-friends" }, in: container.mainContext)
        XCTAssertEqual(friendsCircle?.lastSentAt, originalLastSent, "circle.lastSentAt must be rolled back")
    }

    // MARK: - 11. C3: Exact 5.0s undo boundary, sending crash recovery, account folder & switch cleanup

    @MainActor
    func testExactFiveSecondBoundarySendingCrashRecoveryAndAccountFolderContract() async throws {
        let (container, previews, engine) = try makeMultiZoneEngine()
        let clock = ManualClock(now: t0, monotonic: 700)
        let sensitiveBytes = try makeSensitiveJPEGData()
        let accountFolder = SyncStateStore.accountFolder(root: dir("sync-root"), accountID: "_owner")
        let pendingFile = DailySendQueue.pendingStoreURL(accountFolder: accountFolder)
        XCTAssertEqual(pendingFile.lastPathComponent, "daily-send-unsent.json")
        XCTAssertTrue(pendingFile.deletingLastPathComponent().lastPathComponent.hasPrefix("account-"))

        let dispatcher = makeLiveDispatcher(container: container, previews: previews, engine: engine)

        // A) Exact 5.0s boundary undo: commits once and reports rejection.
        let boundaryQueue = DailySendQueue(
            dispatcher: dispatcher,
            clock: clock.makeClock(),
            backgroundGuard: SpyBackgroundGuard(),
            pendingStoreURL: pendingFile,
            isDailyCirclesEnabled: { true }
        )
        let boundaryDraft = DailySendDraft(id: "dm-boundary", recipients: [.couple], remarkText: "At 5.0s")
        XCTAssertTrue((try? boundaryQueue.enqueue(boundaryDraft, imageSource: .encodedData(sensitiveBytes)).get()) != nil)

        // Verify both parent account folder and file are excluded from backups.
        let fileValues = try pendingFile.resourceValues(forKeys: [.isExcludedFromBackupKey])
        let parentValues = try accountFolder.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(fileValues.isExcludedFromBackup, true)
        XCTAssertEqual(parentValues.isExcludedFromBackup, true)

        clock.advance(by: 5.0)
        XCTAssertNil(boundaryQueue.undo(draftID: "dm-boundary"))
        XCTAssertEqual(boundaryQueue.lastUndoRejectionDraftID, "dm-boundary")
        await boundaryQueue.waitForInFlightCommits()
        XCTAssertEqual(
            boundaryQueue.items.first?.status,
            .sent(momentIDsByRecipient: [.couple: "dm-boundary"])
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: pendingFile.path))

        // B) Killed/switched during `.sending` async render: draft remains persisted and recovers as `.unsent`.
        let sendingFile = DailySendQueue.pendingStoreURL(accountFolder: dir("sending-account"))
        let renderGate = DeferredGate()
        let sendingQueue = DailySendQueue(
            dispatcher: dispatcher,
            clock: clock.makeClock(),
            backgroundGuard: SpyBackgroundGuard(),
            pendingStoreURL: sendingFile,
            isDailyCirclesEnabled: { true }
        )
        let midRenderDraft = DailySendDraft(id: "dm-mid-render", recipients: [.circle(id: "c-friends")], remarkText: "Rendering")
        XCTAssertTrue((try? sendingQueue.enqueue(midRenderDraft, imageSource: .deferred {
            await renderGate.wait()
        }).get()) != nil)
        clock.advance(by: 5.0)
        sendingQueue.tick()
        XCTAssertEqual(sendingQueue.items.first?.status, .sending)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sendingFile.path), "draft must stay persisted while rendering")
        // Allow commit task to enter `renderGate.wait()`, then clear for account switch.
        for _ in 0..<5 { await Task.yield() }
        sendingQueue.clearForAccountSwitch()
        XCTAssertTrue(sendingQueue.items.isEmpty)
        XCTAssertNil(sendingQueue.activeCountdownItem)
        // Release render gate while `sendingQueue` is still alive and wait for the cancelled task to settle.
        renderGate.release(with: nil)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: sendingFile.path), "cancelled commit must never delete account A's pending file")

        let relaunched = DailySendQueue(
            dispatcher: dispatcher,
            clock: clock.makeClock(),
            backgroundGuard: SpyBackgroundGuard(),
            pendingStoreURL: sendingFile,
            isDailyCirclesEnabled: { true }
        )
        XCTAssertEqual(relaunched.unsentItems.map(\.id), ["dm-mid-render"])

        // C) Relaunch deduplication skips drafts already committed to SwiftData.
        let deduped = DailySendQueue(
            dispatcher: dispatcher,
            clock: clock.makeClock(),
            backgroundGuard: SpyBackgroundGuard(),
            pendingStoreURL: sendingFile,
            isAlreadyCommitted: { $0.id == "dm-mid-render" },
            isDailyCirclesEnabled: { true }
        )
        XCTAssertTrue(deduped.unsentItems.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sendingFile.path))
    }

    // MARK: - 12. R2-1: clearForAccountSwitch during render neither deletes pending file nor dispatches

    @MainActor
    func testClearForAccountSwitchDuringRenderNeitherDeletesPendingFileNorDispatches() async throws {
        let (container, previews, engine) = try makeMultiZoneEngine()
        let clock = ManualClock(now: t0, monotonic: 800)
        let sensitiveBytes = try makeSensitiveJPEGData()

        for (label, releasedData) in [("nil-on-cancel", Data?.none), ("non-nil-image-after-cancel", Data?.some(sensitiveBytes))] {
            let pendingFile = DailySendQueue.pendingStoreURL(accountFolder: dir("r2-1-\(label)"))
            let dispatchCalls = OSAllocatedUnfairLock(initialState: 0)
            let committedCalls = OSAllocatedUnfairLock(initialState: 0)
            let gate = DeferredGate()
            let baseDispatcher = makeLiveDispatcher(container: container, previews: previews, engine: engine)
            let spyDispatcher = SpyDailySendDispatcher(
                onDispatch: { draft, rendered, targets in
                    dispatchCalls.withLock { $0 += 1 }
                    return try await baseDispatcher.dispatch(draft: draft, renderedPreview: rendered, targets: targets)
                }
            )

            let queue = DailySendQueue(
                dispatcher: spyDispatcher,
                clock: clock.makeClock(),
                backgroundGuard: SpyBackgroundGuard(),
                pendingStoreURL: pendingFile,
                isDailyCirclesEnabled: { true },
                onCommitted: { _, _ in committedCalls.withLock { $0 += 1 } }
            )
            let draft = DailySendDraft(id: "dm-r2-1-\(label)", recipients: [.couple], remarkText: "Account A draft")
            XCTAssertTrue((try? queue.enqueue(draft, imageSource: .deferred {
                await gate.wait()
            }).get()) != nil)

            clock.advance(by: 5.0)
            queue.tick()
            XCTAssertEqual(queue.items.first?.status, .sending)
            for _ in 0..<5 { await Task.yield() }

            // Account switch cancels in-flight render task while preserving account A's pending file.
            queue.clearForAccountSwitch()
            XCTAssertTrue(queue.items.isEmpty)

            // Unblock the deferred loader AFTER clearForAccountSwitch() with nil or valid JPEG bytes.
            gate.release(with: releasedData)
            for _ in 0..<15 { await Task.yield() }
            try await Task.sleep(for: .milliseconds(30))

            XCTAssertEqual(dispatchCalls.withLock { $0 }, 0, "\(label): cancelled commit must never call dispatcher.dispatch")
            XCTAssertEqual(committedCalls.withLock { $0 }, 0, "\(label): cancelled commit must never invoke onCommitted")
            XCTAssertTrue(FileManager.default.fileExists(atPath: pendingFile.path), "\(label): account A's pending file must stay intact")
            XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<DailyMoment>()).count, 0)
            let sharedOutgoing = await engine.testBuildOutgoingRecords(forKind: .partnerShared)
            XCTAssertTrue(sharedOutgoing.saves.isEmpty)
        }
    }

    private struct SpyDailySendDispatcher: DailySendDispatcher {
        let onDispatch: @Sendable (DailySendDraft, SharedPreview.Rendered, [DailyRecipient]) async throws -> [DailyRecipient: String]

        func dispatch(
            draft: DailySendDraft,
            renderedPreview: SharedPreview.Rendered,
            targets: [DailyRecipient]
        ) async throws -> [DailyRecipient: String] {
            try await onDispatch(draft, renderedPreview, targets)
        }
    }
}
