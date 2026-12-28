import Foundation
import MomentsCore
import XCTest

final class WidgetSnapshotBuilderTests: XCTestCase {
    private var utcCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        utcCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    func testEmptyLibraryProducesCleanEmptySnapshot() {
        let now = date(2026, 12, 17)
        let snapshot = WidgetSnapshotBuilder.build(photos: [], now: now, calendar: utcCalendar)

        XCTAssertEqual(snapshot.calendarDayKey, "2026-12-17")
        XCTAssertTrue(snapshot.onThisDay.isEmpty)
        XCTAssertNil(snapshot.latestFromPartner)
        XCTAssertTrue(snapshot.referencedThumbnailFilenames.isEmpty)

        let redacted = snapshot.lockScreenRedacted()
        XCTAssertEqual(redacted.calendarDayKey, "2026-12-17")
        XCTAssertNil(redacted.onThisDay)
        XCTAssertNil(redacted.latestFromPartner)
    }

    func testSealedBlindBoxPartnerMemoryHidesTextEverywhereUntilOwnMemorySaved() throws {
        let now = date(2026, 12, 17)
        let secret = "TOP_SECRET_BLIND_BOX_SURPRISE_LINE"
        let sealedPhoto = WidgetSnapshotBuilder.PhotoInput(
            photoID: "photo-sealed",
            tripID: "trip-kyoto",
            chapterName: "Kyoto Autumn",
            placeName: "Kiyomizu",
            coarseCity: "Kyoto",
            captureDate: date(2024, 12, 17),
            localDayKey: "2024-12-17",
            isFavorite: true,
            memories: [
                .init(id: "mem-sealed", text: secret, isOwn: false, createdAt: now.addingTimeInterval(-300), isSealedUntilBothWritten: true),
            ]
        )

        let snapshot = WidgetSnapshotBuilder.build(
            photos: [sealedPhoto],
            partnerDisplayName: "Lin",
            now: now,
            calendar: utcCalendar
        )

        // Partner Latest card indicates a new memory exists, but is masked with nil snippet.
        let latest = try XCTUnwrap(snapshot.latestFromPartner)
        XCTAssertTrue(latest.isBlindBoxMasked)
        XCTAssertNil(latest.memorySnippet)
        XCTAssertEqual(latest.deepLinkPath, "memory/mem-sealed")

        // On This Day still shows the favorited photo, but partnerMemory is completely omitted.
        XCTAssertEqual(snapshot.onThisDay.count, 1)
        XCTAssertNil(snapshot.onThisDay.first?.partnerMemory)

        // Encoded JSON for both full and lock-screen snapshots must contain zero sealed prose.
        let fullJSON = String(data: try WidgetSnapshotStoreReader.makeEncoder().encode(snapshot), encoding: .utf8) ?? ""
        let lockJSON = String(data: try WidgetSnapshotStoreReader.makeEncoder().encode(snapshot.lockScreenRedacted()), encoding: .utf8) ?? ""
        XCTAssertFalse(fullJSON.contains(secret))
        XCTAssertFalse(lockJSON.contains(secret))

        // Once the viewer saves their own memory on the same photo, blind-box opens together.
        let openedPhoto = WidgetSnapshotBuilder.PhotoInput(
            photoID: "photo-sealed",
            tripID: "trip-kyoto",
            chapterName: "Kyoto Autumn",
            coarseCity: "Kyoto",
            captureDate: date(2024, 12, 17),
            localDayKey: "2024-12-17",
            isFavorite: true,
            memories: [
                .init(id: "mem-sealed", text: secret, isOwn: false, createdAt: now.addingTimeInterval(-300), isSealedUntilBothWritten: true),
                .init(id: "mem-own", text: "My own memory saved.", isOwn: true, createdAt: now.addingTimeInterval(-60)),
            ]
        )
        let opened = WidgetSnapshotBuilder.build(photos: [openedPhoto], partnerDisplayName: "Lin", now: now, calendar: utcCalendar)
        XCTAssertEqual(opened.latestFromPartner?.isBlindBoxMasked, false)
        XCTAssertEqual(opened.latestFromPartner?.memorySnippet, secret)
        XCTAssertEqual(opened.onThisDay.first?.partnerMemory?.snippet, secret)
        // Lock-screen snapshot STILL hides all prose even after unsealing.
        let openedLockJSON = String(data: try WidgetSnapshotStoreReader.makeEncoder().encode(opened.lockScreenRedacted()), encoding: .utf8) ?? ""
        XCTAssertFalse(openedLockJSON.contains(secret))
    }

    func testPartnerNameRulesFallbackTrimAndNeverLeakToLockScreen() throws {
        let now = date(2026, 12, 17)
        let photo = WidgetSnapshotBuilder.PhotoInput(
            photoID: "p-1",
            captureDate: now,
            memories: [.init(id: "m-1", text: "Hot cocoa by the canal.", isOwn: false, createdAt: now)]
        )

        // Custom CJK name
        let cjk = WidgetSnapshotBuilder.build(photos: [photo], partnerDisplayName: "  小满  ", now: now, calendar: utcCalendar)
        XCTAssertEqual(cjk.latestFromPartner?.partnerDisplayName, "小满")
        XCTAssertEqual(cjk.latestFromPartner?.authorInitial, "小")
        let lockJSON = String(data: try WidgetSnapshotStoreReader.makeEncoder().encode(cjk.lockScreenRedacted()), encoding: .utf8) ?? ""
        XCTAssertFalse(lockJSON.contains("小满"))

        // Empty custom name falls back to localized defaultPartnerName
        let localizedFallback = WidgetSnapshotBuilder.build(
            photos: [photo], partnerDisplayName: "   \n ", defaultPartnerName: "另一半", now: now, calendar: utcCalendar
        )
        XCTAssertEqual(localizedFallback.latestFromPartner?.partnerDisplayName, "另一半")
        XCTAssertEqual(localizedFallback.latestFromPartner?.authorInitial, "另")

        // Empty custom and empty default fall back to "Partner"
        let ultimate = WidgetSnapshotBuilder.build(
            photos: [photo], partnerDisplayName: "", defaultPartnerName: "   ", now: now, calendar: utcCalendar
        )
        XCTAssertEqual(ultimate.latestFromPartner?.partnerDisplayName, "Partner")
        XCTAssertEqual(ultimate.latestFromPartner?.authorInitial, "P")
    }

    func testOnThisDayUsesPickerRulesAndLeapDayAndPartnerLatestSelectsNewest() {
        let now = date(2026, 2, 28) // non-leap year: includes Feb 29 fallback
        let photos: [WidgetSnapshotBuilder.PhotoInput] = [
            .init(
                photoID: "leap-2024",
                tripID: "trip-1",
                chapterName: "Winter Trip",
                coarseCity: "Sapporo",
                captureDate: date(2024, 2, 29),
                localDayKey: "2024-02-29",
                memories: [
                    .init(id: "m-old", text: "Snow everywhere.", isOwn: false, createdAt: date(2024, 3, 1)),
                    .init(id: "m-own", text: "Warm ramen after.", isOwn: true, createdAt: date(2024, 3, 2)),
                ]
            ),
            .init(
                photoID: "screenshot-2025",
                captureDate: date(2025, 2, 28),
                localDayKey: "2025-02-28",
                isFavorite: true,
                isScreenshot: true
            ),
            .init(
                photoID: "today-2026",
                chapterName: "Home",
                captureDate: now,
                localDayKey: "2026-02-28",
                memories: [
                    .init(id: "m-newest", text: "Fresh partner memory today.", isOwn: false, createdAt: now.addingTimeInterval(-120)),
                    .init(id: "m-mine-newer", text: "My own newer line.", isOwn: true, createdAt: now.addingTimeInterval(-10)),
                ]
            ),
        ]

        let snapshot = WidgetSnapshotBuilder.build(photos: photos, myDisplayName: "OA", partnerDisplayName: "Lin", now: now, calendar: utcCalendar)

        // Screenshot and current-year photo excluded from On This Day; leap-day 2024 selected.
        XCTAssertEqual(snapshot.onThisDay.map(\.photoID), ["leap-2024"])
        XCTAssertEqual(snapshot.onThisDay.first?.yearsAgo, 2)
        XCTAssertEqual(snapshot.onThisDay.first?.coarseCity, "Sapporo")
        XCTAssertEqual(snapshot.onThisDay.first?.deepLinkPath, "photo/leap-2024")
        XCTAssertEqual(snapshot.onThisDay.first?.ownMemory?.authorInitial, "O")
        XCTAssertEqual(snapshot.onThisDay.first?.partnerMemory?.authorInitial, "L")

        // Latest partner memory ignores own newer memory and selects m-newest.
        XCTAssertEqual(snapshot.latestFromPartner?.memoryID, "m-newest")
        XCTAssertEqual(snapshot.latestFromPartner?.photoID, "today-2026")
        XCTAssertEqual(snapshot.latestFromPartner?.deepLinkPath, "memory/m-newest")
    }

    /// Deterministic virtual clock/scheduler for ``WidgetRefreshDebouncer`` tests.
    /// Suspends `sleep(_:)` calls on continuations until `advance(by:)` reaches their deadline
    /// (or the sleeping task is cancelled), eliminating real-time and `Task.yield()` races.
    private final class ManualDebouncerClock: @unchecked Sendable {
        private struct SleepWaiter {
            let id: UUID
            let deadline: Date
            let continuation: CheckedContinuation<Void, Error>
        }

        private let lock = NSLock()
        private var current: Date
        private var sleepWaiters: [SleepWaiter] = []
        private var cancelledSleepIDs: Set<UUID> = []
        private var sleepCountWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
        private var _runTimestamps: [Date] = []
        private var _sleepDurations: [TimeInterval] = []

        init(_ start: Date) { self.current = start }

        func now() -> Date { lock.lock(); defer { lock.unlock() }; return current }

        var runCount: Int { lock.lock(); defer { lock.unlock() }; return _runTimestamps.count }
        var runTimestamps: [Date] { lock.lock(); defer { lock.unlock() }; return _runTimestamps }
        var sleepDurations: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return _sleepDurations }

        func recordRun() {
            lock.lock()
            _runTimestamps.append(current)
            lock.unlock()
        }

        func advance(by seconds: TimeInterval) {
            let ready: [CheckedContinuation<Void, Error>]
            lock.lock()
            current = current.addingTimeInterval(seconds)
            var remaining: [SleepWaiter] = []
            var fired: [CheckedContinuation<Void, Error>] = []
            for waiter in sleepWaiters {
                if current.timeIntervalSince(waiter.deadline) >= 0 {
                    fired.append(waiter.continuation)
                } else {
                    remaining.append(waiter)
                }
            }
            sleepWaiters = remaining
            ready = fired
            lock.unlock()
            for continuation in ready { continuation.resume() }
        }

        func sleep(_ seconds: TimeInterval) async throws {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    var immediateResult: Result<Void, Error>?
                    var satisfiedCountWaiters: [CheckedContinuation<Void, Never>] = []
                    lock.lock()
                    if Task.isCancelled || cancelledSleepIDs.remove(id) != nil {
                        immediateResult = .failure(CancellationError())
                    } else {
                        _sleepDurations.append(seconds)
                        if seconds <= 0 {
                            immediateResult = .success(())
                        } else {
                            let deadline = current.addingTimeInterval(seconds)
                            sleepWaiters.append(SleepWaiter(id: id, deadline: deadline, continuation: continuation))
                        }
                        var stillWaiting: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
                        for waiter in sleepCountWaiters {
                            if _sleepDurations.count >= waiter.target {
                                satisfiedCountWaiters.append(waiter.continuation)
                            } else {
                                stillWaiting.append(waiter)
                            }
                        }
                        sleepCountWaiters = stillWaiting
                    }
                    lock.unlock()
                    for waiter in satisfiedCountWaiters { waiter.resume() }
                    if let immediateResult { continuation.resume(with: immediateResult) }
                }
            } onCancel: {
                let cancelled: CheckedContinuation<Void, Error>?
                lock.lock()
                if let idx = sleepWaiters.firstIndex(where: { $0.id == id }) {
                    cancelled = sleepWaiters.remove(at: idx).continuation
                } else {
                    cancelledSleepIDs.insert(id)
                    cancelled = nil
                }
                lock.unlock()
                cancelled?.resume(throwing: CancellationError())
            }
        }

        func waitForSleepCount(_ target: Int) async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                var alreadyMet = false
                lock.lock()
                if _sleepDurations.count >= target {
                    alreadyMet = true
                } else {
                    sleepCountWaiters.append((target, continuation))
                }
                lock.unlock()
                if alreadyMet { continuation.resume() }
            }
        }
    }

    private final class SingleUseGate: @unchecked Sendable {
        private let lock = NSLock()
        private var entered = false
        private var released = false
        private var enteredWaiter: CheckedContinuation<Void, Never>?
        private var releaseWaiter: CheckedContinuation<Void, Never>?

        func waitForRelease() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                var alreadyReleased = false
                var notifyEntered: CheckedContinuation<Void, Never>?
                lock.lock()
                entered = true
                notifyEntered = enteredWaiter
                enteredWaiter = nil
                if released {
                    alreadyReleased = true
                } else {
                    releaseWaiter = continuation
                }
                lock.unlock()
                notifyEntered?.resume()
                if alreadyReleased { continuation.resume() }
            }
        }

        func waitUntilEntered() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                var alreadyEntered = false
                lock.lock()
                if entered { alreadyEntered = true } else { enteredWaiter = continuation }
                lock.unlock()
                if alreadyEntered { continuation.resume() }
            }
        }

        func release() {
            let waiter: CheckedContinuation<Void, Never>?
            lock.lock()
            released = true
            waiter = releaseWaiter
            releaseWaiter = nil
            lock.unlock()
            waiter?.resume()
        }
    }

    func testDebouncerCoalescesBurstsAndEnforcesMinimumInterval() async {
        let start = Date(timeIntervalSince1970: 1_765_880_000)
        let clock = ManualDebouncerClock(start)
        let debouncer = WidgetRefreshDebouncer(
            minimumInterval: 30,
            now: { clock.now() },
            sleep: { seconds in try await clock.sleep(seconds) },
            action: { clock.recordRun() }
        )

        // Leading request runs immediately.
        await debouncer.request()
        await debouncer.waitUntilIdle()
        XCTAssertEqual(clock.runCount, 1)

        // Burst: 4 rapid requests within 30s coalesce into 1 trailing run.
        clock.advance(by: 2)
        await debouncer.request()
        await clock.waitForSleepCount(1)

        clock.advance(by: 3)
        await debouncer.request()
        clock.advance(by: 4)
        await debouncer.request()
        await debouncer.request()

        // Before the 30s minimum interval elapses, the trailing run must not execute.
        clock.advance(by: 20)
        XCTAssertEqual(clock.runCount, 1, "Trailing run must wait for the full 30s minimum interval")
        XCTAssertEqual(clock.sleepDurations.count, 1)

        // Once 30s have elapsed, the single coalesced trailing run fires.
        clock.advance(by: 1)
        await debouncer.waitUntilIdle()

        XCTAssertEqual(clock.runCount, 2, "Expected 1 leading run + 1 coalesced trailing run")
        XCTAssertEqual(clock.sleepDurations.count, 1)
        XCTAssertGreaterThan(clock.sleepDurations[0], 0)
        XCTAssertLessThanOrEqual(clock.sleepDurations[0], 30)
        XCTAssertEqual(clock.sleepDurations[0], 28, accuracy: 0.001)
        XCTAssertEqual(clock.runTimestamps.map { $0.timeIntervalSince(start) }, [0, 30])

        // After >= 30s elapsed, a new request executes immediately without sleeping.
        clock.advance(by: 35)
        await debouncer.request()
        await debouncer.waitUntilIdle()
        XCTAssertEqual(clock.runCount, 3)
        XCTAssertEqual(clock.sleepDurations.count, 1)
        XCTAssertEqual(clock.runTimestamps.map { $0.timeIntervalSince(start) }, [0, 30, 65])
    }

    func testDebouncerCoalescesRequestsArrivingDuringInFlightRun() async {
        let start = Date(timeIntervalSince1970: 1_765_880_000)
        let clock = ManualDebouncerClock(start)
        let firstRunGate = SingleUseGate()
        let debouncer = WidgetRefreshDebouncer(
            minimumInterval: 30,
            now: { clock.now() },
            sleep: { seconds in try await clock.sleep(seconds) },
            action: {
                let isFirst = clock.runCount == 0
                clock.recordRun()
                if isFirst { await firstRunGate.waitForRelease() }
            }
        )

        // Start leading run at t = 0 and pause inside action.
        await debouncer.request()
        await firstRunGate.waitUntilEntered()
        XCTAssertEqual(clock.runCount, 1)

        // Burst while leading run is active.
        clock.advance(by: 2)
        await debouncer.request()
        clock.advance(by: 3)
        await debouncer.request()
        clock.advance(by: 4)
        await debouncer.request()

        // Complete leading run at t = 9; remaining interval is 21s.
        firstRunGate.release()
        await clock.waitForSleepCount(1)
        XCTAssertEqual(clock.sleepDurations, [21])

        // Still blocked at t = 29.
        clock.advance(by: 20)
        XCTAssertEqual(clock.runCount, 1)

        // Fires at t = 30.
        clock.advance(by: 1)
        await debouncer.waitUntilIdle()
        XCTAssertEqual(clock.runCount, 2)
        XCTAssertEqual(clock.sleepDurations, [21])
        XCTAssertEqual(clock.runTimestamps.map { $0.timeIntervalSince(start) }, [0, 30])
    }

    func testDebouncerStalePendingSleepCannotClobberNewerPendingSchedule() async {
        let start = Date(timeIntervalSince1970: 1_765_880_000)
        let clock = ManualDebouncerClock(start)
        let staleSleepGate = SingleUseGate()
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
        }
        let sleepCalls = Counter()

        let debouncer = WidgetRefreshDebouncer(
            minimumInterval: 30,
            now: { clock.now() },
            sleep: { seconds in
                if sleepCalls.next() == 1 {
                    // Simulate a sleeper that finished just before cancellation and is queued to call firePending().
                    await staleSleepGate.waitForRelease()
                } else {
                    try await clock.sleep(seconds)
                }
            },
            action: { clock.recordRun() }
        )

        // 1. Leading run at t = 0.
        await debouncer.request()
        await debouncer.waitUntilIdle()
        XCTAssertEqual(clock.runCount, 1)

        // 2. Request at t = 5 schedules pending sleep #1 (P1).
        clock.advance(by: 5)
        await debouncer.request()
        await staleSleepGate.waitUntilEntered()

        // 3. Advance to t = 35 (>= 30s): request cancels P1 and runs A2 immediately.
        clock.advance(by: 30)
        await debouncer.request()
        await debouncer.waitUntilIdle()
        XCTAssertEqual(clock.runCount, 2)

        // 4. Request at t = 40 (5s after A2) schedules pending sleep #2 (P2, deadline t = 65).
        clock.advance(by: 5)
        await debouncer.request()
        await clock.waitForSleepCount(1)

        // 5. Stale P1 finishes returning from sleep; it must NOT clear P2 or fire early at t = 40.
        staleSleepGate.release()
        for _ in 0..<10 { await Task.yield() }
        await debouncer.request() // coalesced into P2; also synchronizes with the debouncer actor.
        XCTAssertEqual(clock.runCount, 2, "Stale pending task must not trigger an early run before P2's interval")
        guard clock.runCount == 2 else { await debouncer.cancel(); return }

        // 6. P2 remains armed until t = 65, then executes A3 once.
        clock.advance(by: 24) // t = 64
        XCTAssertEqual(clock.runCount, 2)
        clock.advance(by: 1) // t = 65
        await debouncer.waitUntilIdle()
        XCTAssertEqual(clock.runCount, 3)
        XCTAssertEqual(clock.sleepDurations, [25])
        XCTAssertEqual(clock.runTimestamps.map { $0.timeIntervalSince(start) }, [0, 35, 65])
    }

    func testWidgetDeepLinkParsingCoversValidSlashIDsCaseInsensitivityAndInvalidURLs() throws {
        XCTAssertEqual(WidgetDeepLink.pageLink(from: try XCTUnwrap(URL(string: "com.momentsphotomemory.moments://open/photo/p-123"))), .photo("p-123"))
        XCTAssertEqual(WidgetDeepLink.pageLink(from: try XCTUnwrap(URL(string: "com.momentsphotomemory.moments://open/memory/m-456"))), .memory("m-456"))
        XCTAssertEqual(WidgetDeepLink.pageLink(from: try XCTUnwrap(URL(string: "com.momentsphotomemory.moments://open/chapter/c-789"))), .chapter("c-789"))
        XCTAssertEqual(WidgetDeepLink.pageLink(from: try XCTUnwrap(URL(string: "COM.MOMENTSPHOTOMEMORY.MOMENTS://OPEN/photo/ABC/L0/001"))), .photo("ABC/L0/001"))

        // Legitimate ID formats used across Moments (UUIDs, colon-scoped IDs, custom chapterPageIDs, Photos local identifiers).
        let legitimateLinks: [PageLink] = [
            .photo("550E8400-E29B-41D4-A716-446655440000"),
            .memory("550E8400-E29B-41D4-A716-446655440000"),
            .chapter("couple:together-start"),
            .memory("daily:550E8400-E29B-41D4-A716-446655440000:couple"),
            .chapter("chapter.550E8400-E29B-41D4-A716-446655440000"),
            .photo("4F2C9A1E-1234-5678-9ABC-DEF012345678/L0/001"),
            .daily(nil),
            .daily("dm-550E8400-E29B-41D4-A716-446655440000"),
        ]
        for link in legitimateLinks {
            let url = try XCTUnwrap(WidgetDeepLink.url(for: link), "Must build deep link URL for \(link)")
            XCTAssertEqual(WidgetDeepLink.pageLink(from: url), link, "Must round-trip legitimate deep link: \(url)")
        }

        XCTAssertNil(WidgetDeepLink.pageLink(from: try XCTUnwrap(URL(string: "https://open/photo/p-1"))))
        // Built with Moments' own name; Apple's Journal answers to the old one too.
        XCTAssertEqual(WidgetDeepLink.url(for: .photo("p-1"))?.absoluteString, "com.momentsphotomemory.moments://open/photo/p-1")
        XCTAssertEqual(WidgetDeepLink.pageLink(from: try XCTUnwrap(URL(string: "moments://open/photo/p-1"))), .photo("p-1"))
        XCTAssertNil(WidgetDeepLink.pageLink(from: try XCTUnwrap(URL(string: "com.momentsphotomemory.moments://other/photo/p-1"))))
        XCTAssertNil(WidgetDeepLink.pageLink(from: try XCTUnwrap(URL(string: "com.momentsphotomemory.moments://open/"))))
        XCTAssertNil(WidgetDeepLink.pageLink(from: try XCTUnwrap(URL(string: "com.momentsphotomemory.moments://open/photo/"))))
        XCTAssertNil(WidgetDeepLink.pageLink(from: try XCTUnwrap(URL(string: "com.momentsphotomemory.moments://open/unknown/1"))))

        // Reject whitespace, control characters, dot-traversal, empty segments, query, fragment, userinfo, and port.
        let malformedURLs = [
            "com.momentsphotomemory.moments://open/photo/%20%20",
            "com.momentsphotomemory.moments://open/chapter/%20",
            "com.momentsphotomemory.moments://open/photo/p%201",
            "com.momentsphotomemory.moments://open/memory/m%091",
            "com.momentsphotomemory.moments://open/photo/p%0A1",
            "com.momentsphotomemory.moments://open/memory/m%001",
            "com.momentsphotomemory.moments://open/chapter/c%1F1",
            "com.momentsphotomemory.moments://open/photo/%2e%2e",
            "com.momentsphotomemory.moments://open/photo/a/../b",
            "com.momentsphotomemory.moments://open/photo/.",
            "com.momentsphotomemory.moments://open/photo/p-1/",
            "com.momentsphotomemory.moments://open/photo//p-1",
            "com.momentsphotomemory.moments://open/photo/p-1?foo=bar",
            "com.momentsphotomemory.moments://open/photo/p-1?",
            "com.momentsphotomemory.moments://open/photo/p-1#frag",
            "com.momentsphotomemory.moments://open/photo/p-1#",
            "com.momentsphotomemory.moments://user@open/photo/p-1",
            "com.momentsphotomemory.moments://user:pass@open/photo/p-1",
            "com.momentsphotomemory.moments://@open/photo/p-1",
            "com.momentsphotomemory.moments://open:8080/photo/p-1",
            "com.momentsphotomemory.moments://open/photo/" + String(repeating: "a", count: 257),
        ]
        for raw in malformedURLs {
            let url = try XCTUnwrap(URL(string: raw), "Fixture must parse as URL: \(raw)")
            XCTAssertNil(WidgetDeepLink.pageLink(from: url), "Expected malformed deep link to be rejected: \(raw)")
        }
    }
}
