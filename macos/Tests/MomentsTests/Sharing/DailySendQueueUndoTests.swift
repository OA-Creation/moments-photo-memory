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
        engine: CloudSyncEngine
    ) -> LiveDailySendDispatcher {
        LiveDailySendDispatcher(
            modelContainer: container,
            previews: previews,
            hasSlot: { target in await engine.hasRegisteredSlot(for: target) },
            enqueueInSlot: { momentID, target in try await engine.enqueueDailyMoment(id: momentID, target: target) }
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
}
