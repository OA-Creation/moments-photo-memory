import Foundation
import MomentsCore
import QuartzCore
import SwiftData
import XCTest
@testable import Moments

/// 50,000-photo headless micro-benchmarks and correctness tests for bulk chapter
/// edits, regrouping, bulk deletion/undo, and post-import follow-up work.
/// Uses a temporary on-disk SQLite store and a main-run-loop observer so
/// main-thread stalls and worker timings match the live app without opening a window.
@MainActor
final class BulkEditScaleBenchmarkTests: XCTestCase {
    private static let totalPhotos = 50_000

    private final class MainRunLoopMonitor {
        private var observer: CFRunLoopObserver?
        private var wokeAt: CFTimeInterval = 0
        private(set) var stretches: [Double] = []

        func start() {
            stretches = []
            wokeAt = 0
            let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
            observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { [weak self] _, activity in
                let now = CACurrentMediaTime()
                guard let self else { return }
                if activity == .afterWaiting {
                    self.wokeAt = now
                } else if self.wokeAt > 0 {
                    self.stretches.append(now - self.wokeAt)
                    self.wokeAt = 0
                }
            }
            if let observer {
                CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            }
        }

        func stop() {
            if let observer {
                CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
                self.observer = nil
            }
        }

        var longestMs: Double { (stretches.max() ?? 0) * 1_000 }
        var totalMs: Double { stretches.reduce(0, +) * 1_000 }
        var over100MsCount: Int { stretches.filter { $0 >= 0.1 }.count }
    }

    private struct SeededLibrary {
        let directory: URL
        let container: ModelContainer
        let store: LibraryStore
        let tripIDs: [String]
        let defaults: UserDefaults
        let suiteName: String

        @MainActor
        func tearDown() {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Seeds a 50,000-photo synthetic on-disk library:
    /// - 30,000 daily-life photos near synthetic home (10.0, 20.0) across 1,000 days
    /// - 20,000 trip photos across 40 suggested trips (500 photos each) at distinct away destinations
    private func seed50kLibrary() throws -> SeededLibrary {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "moments-1d-bench-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let storeURL = dir.appending(path: "bench.sqlite")
        let container = try MomentsPersistence.makeContainer(inMemory: false, url: storeURL)
        let suiteName = "BulkEditScaleBenchmarkTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))

        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        let bg = ModelContext(container)
        bg.autosaveEnabled = false

        let homeCity = Place(id: "city-home", name: "SynthHome", kind: .city, latitude: 10.0, longitude: 20.0)
        bg.insert(homeCity)

        var tripIDs: [String] = []
        var tripModels: [Trip] = []
        var cityModels: [Place] = []
        for t in 0..<40 {
            let lat = 15.0 + Double(t % 10) * 1.5
            let lon = 25.0 + Double(t / 10) * 2.0
            let city = Place(id: "city-trip-\(t)", name: "SynthCity\(t)", kind: .city, latitude: lat, longitude: lon)
            bg.insert(city)
            cityModels.append(city)

            let startDay = t * 25 + 10
            let startDate = origin.addingTimeInterval(Double(startDay) * 86_400 + 32_400)
            let endDate = origin.addingTimeInterval(Double(startDay + 4) * 86_400 + 64_800)
            let trip = Trip(
                id: "trip-\(t)",
                name: "SynthCity\(t)",
                startDate: startDate,
                endDate: endDate,
                suggestionStatusRaw: "suggestion"
            )
            bg.insert(trip)
            tripIDs.append(trip.id)
            tripModels.append(trip)
        }

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let dayFormatter = DateFormatter()
        dayFormatter.calendar = utc
        dayFormatter.timeZone = utc.timeZone
        dayFormatter.dateFormat = "yyyy-MM-dd"

        var dayKeys: [Int: String] = [:]
        for d in 0..<1_050 {
            let date = origin.addingTimeInterval(Double(d) * 86_400)
            dayKeys[d] = dayFormatter.string(from: date)
        }

        for i in 0..<30_000 {
            let day = i % 1_000
            let offsetInDay = Double((i / 1_000) * 600 + 32_400)
            let date = origin.addingTimeInterval(Double(day) * 86_400 + offsetInDay)
            let item = MediaItem(
                id: "home-\(i)",
                captureDate: date,
                latitude: 10.0 + Double(i % 7) * 0.001,
                longitude: 20.0 + Double(i % 5) * 0.001,
                title: "Home \(i)",
                tripID: nil,
                trip: nil,
                localDayKey: dayKeys[day]
            )
            item.place = homeCity
            bg.insert(item)
            if (i + 1).isMultiple(of: 5_000) { try bg.save() }
        }
        try bg.save()

        for t in 0..<40 {
            let trip = tripModels[t]
            let city = cityModels[t]
            let baseDay = t * 25 + 10
            let lat = 15.0 + Double(t % 10) * 1.5
            let lon = 25.0 + Double(t / 10) * 2.0
            var tripPhotos: [MediaItem] = []
            tripPhotos.reserveCapacity(500)
            for j in 0..<500 {
                let day = baseDay + (j % 5)
                let offset = Double((j / 5) * 300 + 32_400)
                let date = origin.addingTimeInterval(Double(day) * 86_400 + offset)
                let item = MediaItem(
                    id: "trip-\(t)-photo-\(j)",
                    captureDate: date,
                    latitude: lat + Double(j % 5) * 0.001,
                    longitude: lon + Double(j % 5) * 0.001,
                    title: "Trip \(t) Photo \(j)",
                    tripID: trip.id,
                    trip: nil,
                    localDayKey: dayKeys[day]
                )
                item.place = city
                bg.insert(item)
                tripPhotos.append(item)
            }
            trip.items.append(contentsOf: tripPhotos)
            if (t + 1).isMultiple(of: 10) { try bg.save() }
        }
        try bg.save()

        let store = LibraryStore()
        store.start(context: container.mainContext)
        XCTAssertEqual(store.items.count, Self.totalPhotos)
        return SeededLibrary(
            directory: dir,
            container: container,
            store: store,
            tripIDs: tripIDs,
            defaults: defaults,
            suiteName: suiteName
        )
    }

    private func waitForStoreSettle(_ store: LibraryStore, after initialRefresh: Int, timeout: TimeInterval = 15) async {
        let deadline = CACurrentMediaTime() + timeout
        while store.refreshCount == initialRefresh && CACurrentMediaTime() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        let settleEnd = CACurrentMediaTime() + 0.5
        while CACurrentMediaTime() < settleEnd && CACurrentMediaTime() < deadline {
            try? await Task.sleep(for: .milliseconds(30))
        }
    }

    private func waitForWorkerIdle(timeout: TimeInterval = 15) async {
        let deadline = CACurrentMediaTime() + timeout
        while !BackgroundTripEdits.isIdle && CACurrentMediaTime() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func testMeasure50kMoveUndoDeleteRegroupAndPostImport() async throws {
        let lib = try seed50kLibrary()
        defer { lib.tearDown() }

        // Keep correction log writes inside the temporary benchmark directory.
        let tempLogURL = lib.directory.appending(path: "trip-corrections.jsonl")
        let previousLog = TripCorrectionRecorder.log
        let previousCountryLookup = TripCorrectionRecorder.countryLookup
        TripCorrectionRecorder.log = TripCorrectionLog(fileURL: tempLogURL)
        TripCorrectionRecorder.countryLookup = { _ in nil }
        defer {
            TripCorrectionRecorder.log = previousLog
            TripCorrectionRecorder.countryLookup = previousCountryLookup
        }

        let prevCheck = LibraryStore.checksPhotoListPatches
        LibraryStore.checksPhotoListPatches = false
        defer { LibraryStore.checksPhotoListPatches = prevCheck }

        TripEditTimings.setEnabled(true)
        defer { TripEditTimings.setEnabled(false) }

        // 1) Move 500 photos from trip-0 to trip-1
        let movingIDs = (0..<500).map { "trip-0-photo-\($0)" }
        let targetTripID = lib.tripIDs[1]
        let monitor1 = MainRunLoopMonitor()
        let beforeMoveRefresh = lib.store.refreshCount
        monitor1.start()
        let moveWallStart = CACurrentMediaTime()
        let undo = await BackgroundTripEdits.edit(container: lib.container, defaults: lib.defaults) { session in
            guard let trip = session.trip(id: targetTripID) else { return }
            TripEdits.add(movingIDs, to: trip, session: session)
        }
        let moveWorkerWallMs = (CACurrentMediaTime() - moveWallStart) * 1_000
        let moveSteps = TripEditTimings.take()
        await waitForStoreSettle(lib.store, after: beforeMoveRefresh)
        monitor1.stop()
        print(String(
            format: "[BENCH-1D] MOVE 500: worker=%.1f ms | main longest=%.1f ms | main total=%.1f ms | >100ms=%d | refreshes=%d",
            moveWorkerWallMs, monitor1.longestMs, monitor1.totalMs, monitor1.over100MsCount, lib.store.refreshCount - beforeMoveRefresh
        ))
        for (name, sec) in moveSteps {
            print(String(format: "  step %-28s %.1f ms", (name as NSString).utf8String!, sec * 1_000))
        }
        XCTAssertLessThan(monitor1.longestMs, 80, "Move 500 main-thread stall must stay below 80 ms")
        let verifyAfterMove = ModelContext(lib.container)
        let movedSample = ChunkedFetch.items(withIDs: movingIDs, context: verifyAfterMove)
        XCTAssertEqual(movedSample.count, 500)
        XCTAssertTrue(movedSample.allSatisfy { $0.tripID == targetTripID }, "All 500 photos must belong to target trip")

        // 2) Undo the 500-photo move
        let monitor2 = MainRunLoopMonitor()
        let beforeUndoRefresh = lib.store.refreshCount
        monitor2.start()
        let undoWallStart = CACurrentMediaTime()
        await BackgroundTripEdits.undo(undo, container: lib.container, defaults: lib.defaults)
        let undoWorkerWallMs = (CACurrentMediaTime() - undoWallStart) * 1_000
        let undoSteps = TripEditTimings.take()
        await waitForStoreSettle(lib.store, after: beforeUndoRefresh)
        monitor2.stop()
        print(String(
            format: "[BENCH-1D] UNDO 500: worker=%.1f ms | main longest=%.1f ms | main total=%.1f ms | >100ms=%d | refreshes=%d",
            undoWorkerWallMs, monitor2.longestMs, monitor2.totalMs, monitor2.over100MsCount, lib.store.refreshCount - beforeUndoRefresh
        ))
        for (name, sec) in undoSteps {
            print(String(format: "  step %-28s %.1f ms", (name as NSString).utf8String!, sec * 1_000))
        }
        XCTAssertLessThan(monitor2.longestMs, 80, "Undo 500 main-thread stall must stay below 80 ms")
        let verifyAfterUndo = ModelContext(lib.container)
        let restoredSample = ChunkedFetch.items(withIDs: movingIDs, context: verifyAfterUndo)
        XCTAssertEqual(restoredSample.count, 500)
        XCTAssertTrue(restoredSample.allSatisfy { $0.tripID == "trip-0" }, "All 500 photos must return to trip-0 on undo")

        // 3) Bulk delete 200 photos + Undo the delete
        let selection = SelectionModel()
        let deletingIDs = (0..<200).map { "home-\($0)" }
        let monitorDel = MainRunLoopMonitor()
        let beforeDelRefresh = lib.store.refreshCount
        monitorDel.start()
        let delCallStart = CACurrentMediaTime()
        PhotoDeletion.perform(deletingIDs, selection: selection, context: lib.container.mainContext, undoManager: nil)
        let delSyncMainMs = (CACurrentMediaTime() - delCallStart) * 1_000
        await waitForWorkerIdle()
        await waitForStoreSettle(lib.store, after: beforeDelRefresh)
        monitorDel.stop()
        print(String(
            format: "[BENCH-1D] DELETE 200: syncMain=%.1f ms | main longest=%.1f ms | main total=%.1f ms | >100ms=%d",
            delSyncMainMs, monitorDel.longestMs, monitorDel.totalMs, monitorDel.over100MsCount
        ))
        XCTAssertLessThan(delSyncMainMs, 80)
        XCTAssertLessThan(monitorDel.longestMs, 80)
        let notice = try XCTUnwrap(selection.lastDeletion)
        let verifyDeleted = ChunkedFetch.items(withIDs: deletingIDs, context: ModelContext(lib.container))
        XCTAssertTrue(verifyDeleted.allSatisfy { $0.deletedAt != nil }, "All 200 deleted photos must be in Recently Deleted")

        let monitorUndoDel = MainRunLoopMonitor()
        let beforeUndoDelRefresh = lib.store.refreshCount
        monitorUndoDel.start()
        let undoDelStart = CACurrentMediaTime()
        PhotoDeletion.undo(notice, selection: selection, context: lib.container.mainContext, undoManager: nil)
        let undoDelSyncMainMs = (CACurrentMediaTime() - undoDelStart) * 1_000
        await waitForWorkerIdle()
        await waitForStoreSettle(lib.store, after: beforeUndoDelRefresh)
        monitorUndoDel.stop()
        print(String(
            format: "[BENCH-1D] UNDO DELETE 200: syncMain=%.1f ms | main longest=%.1f ms | main total=%.1f ms | >100ms=%d",
            undoDelSyncMainMs, monitorUndoDel.longestMs, monitorUndoDel.totalMs, monitorUndoDel.over100MsCount
        ))
        XCTAssertLessThan(undoDelSyncMainMs, 80)
        XCTAssertLessThan(monitorUndoDel.longestMs, 80)
        let verifyRecovered = ChunkedFetch.items(withIDs: deletingIDs, context: ModelContext(lib.container))
        XCTAssertTrue(verifyRecovered.allSatisfy { $0.deletedAt == nil }, "All 200 recovered photos must be live again")

        // 4) Regroup chapters (marking one trip city as a known place -> its trips leave, rest stay untouched)
        var book = KnownPlaceStore.book(defaults: lib.defaults)
        book.add(KnownPlace(name: "SecondHome", role: .notTrip, centre: GeoPoint(latitude: 15.0, longitude: 25.0), addedAt: .now))
        KnownPlaceStore.save(book, defaults: lib.defaults)
        let monitor3 = MainRunLoopMonitor()
        let beforeRegroupRefresh = lib.store.refreshCount
        monitor3.start()
        let regroupStart = CACurrentMediaTime()
        let regroupTask = KnownPlaceStore.regroupInBackground(context: lib.container.mainContext, defaults: lib.defaults)
        let regroupSyncMainMs = (CACurrentMediaTime() - regroupStart) * 1_000
        await regroupTask.value
        let regroupWorkerWallMs = (CACurrentMediaTime() - regroupStart) * 1_000
        let regroupSteps = TripEditTimings.take()
        await waitForStoreSettle(lib.store, after: beforeRegroupRefresh)
        monitor3.stop()
        print(String(
            format: "[BENCH-1D] REGROUP 50k: syncMain=%.1f ms | worker=%.1f ms | main longest=%.1f ms | main total=%.1f ms | >100ms=%d | refreshes=%d",
            regroupSyncMainMs, regroupWorkerWallMs, monitor3.longestMs, monitor3.totalMs, monitor3.over100MsCount, lib.store.refreshCount - beforeRegroupRefresh
        ))
        for (name, sec) in regroupSteps {
            print(String(format: "  step %-28s %.1f ms", (name as NSString).utf8String!, sec * 1_000))
        }
        XCTAssertLessThan(monitor3.longestMs, 80, "Regroup 50k main-thread stall must stay below 80 ms")
        let verifyRegroup = ModelContext(lib.container)
        let leftTripPhotos = ChunkedFetch.items(withIDs: ["trip-0-photo-0", "trip-0-photo-250"], context: verifyRegroup)
        XCTAssertTrue(leftTripPhotos.allSatisfy { $0.tripID == nil }, "Photos at newly added known place must leave their suggested trip")
        let keptTripPhotos = ChunkedFetch.items(withIDs: ["trip-1-photo-0", "trip-1-photo-250"], context: verifyRegroup)
        XCTAssertTrue(keptTripPhotos.allSatisfy { $0.tripID == "trip-1" }, "Unaffected suggested trip must keep its ID and photos")

        // 5) Post-import EventSuggestions queued off the main thread (via BackgroundTripEdits.perform)
        let monitorEvents = MainRunLoopMonitor()
        monitorEvents.start()
        let eventDispatchStart = CACurrentMediaTime()
        let defaults = lib.defaults
        let eventTask = BackgroundTripEdits.perform(container: lib.container) { worker in
            _ = EventSuggestions.suggest(in: worker, defaults: defaults)
        }
        let eventSyncMainMs = (CACurrentMediaTime() - eventDispatchStart) * 1_000
        await eventTask.value
        let eventWorkerWallMs = (CACurrentMediaTime() - eventDispatchStart) * 1_000
        monitorEvents.stop()
        print(String(
            format: "[BENCH-1D] POST-IMPORT EventSuggestions (off-main): syncMain=%.1f ms | worker=%.1f ms | main longest=%.1f ms",
            eventSyncMainMs, eventWorkerWallMs, monitorEvents.longestMs
        ))
        XCTAssertLessThan(eventSyncMainMs, 10, "Dispatching post-import EventSuggestions must not block main thread")
        XCTAssertLessThan(monitorEvents.longestMs, 80)

        // Ensure deferred correction log snapshots finish and write valid JSONL entries.
        await TripCorrectionRecorder.flush()
        let logData = try Data(contentsOf: tempLogURL)
        let lines = String(decoding: logData, as: UTF8.self).split(whereSeparator: \.isNewline)
        XCTAssertEqual(lines.count, 2, "Move + Undo must write 2 complete correction log entries")
    }
}
