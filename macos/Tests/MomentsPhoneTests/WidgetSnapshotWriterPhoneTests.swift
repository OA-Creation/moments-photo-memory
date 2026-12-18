import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

final class WidgetSnapshotWriterPhoneTests: XCTestCase {
    func testPhoneSharedWriterWritesRedactedLockScreenSnapshotInTempContainer() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-phone-widget-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let suiteName = "moments-phone-widget-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let writer = WidgetSnapshotWriter(
            containerURL: tempRoot,
            defaults: defaults,
            defaultsSuiteName: suiteName,
            reloadTimelines: {}
        )
        let now = Date(timeIntervalSince1970: 1_765_880_000)
        let snapshot = WidgetSnapshot(
            generatedAt: now,
            calendarDayKey: "2026-12-17",
            latestFromPartner: WidgetPartnerMomentItem(
                id: "p1",
                photoID: "photo-1",
                memoryID: "mem-1",
                authorInitial: "S",
                partnerDisplayName: "HiddenPartnerName",
                memorySnippet: "HiddenPrivateMemoryLine",
                writtenAt: now
            )
        )

        XCTAssertTrue(writer.write(snapshot: snapshot))
        let lockURL = WidgetAppGroupChannel.lockScreenSnapshotURL(in: tempRoot)
        let lockRaw = try String(contentsOf: lockURL, encoding: .utf8)
        XCTAssertFalse(lockRaw.contains("HiddenPartnerName"))
        XCTAssertFalse(lockRaw.contains("HiddenPrivateMemoryLine"))
        XCTAssertEqual(writer.readLockScreenSnapshot()?.latestFromPartner?.hasNewMemory, true)

        XCTAssertEqual(SettingsPage.widgetLockScreenHideAccessibilityIdentifier, "settings.widgets.alwaysHideLockScreen")
        XCTAssertTrue(SettingsPage.isWidgetLockScreenToggleEnabled(for: writer))
        XCTAssertFalse(writer.alwaysHideTextOnLockScreen)
        writer.setAlwaysHideTextOnLockScreen(true)
        XCTAssertTrue(writer.alwaysHideTextOnLockScreen)
        XCTAssertTrue(try XCTUnwrap(writer.readSnapshot()).privacyPolicy.alwaysHideTextOnLockScreen)

        // Unsigned/dev iOS build (empty MomentsAppGroupIdentifier) degrades to nil, disables the Settings toggle, and triggers zero reloads.
        XCTAssertNil(WidgetSnapshotWriter.resolveAppGroupID(
            infoPlistValue: "", bundleIdentifier: "com.momentsphotomemory.Moments.dev", isMacOS: false, entitlementCheck: { _ in true }
        ))
        var reloads = 0
        let unavailable = WidgetSnapshotWriter(containerURL: nil, defaults: nil, reloadTimelines: { reloads += 1 })
        XCTAssertFalse(unavailable.isAvailable)
        XCTAssertFalse(SettingsPage.isWidgetLockScreenToggleEnabled(for: unavailable))
        unavailable.setAlwaysHideTextOnLockScreen(true)
        XCTAssertFalse(unavailable.alwaysHideTextOnLockScreen)
        unavailable.clearSnapshot()
        XCTAssertEqual(reloads, 0)
    }

    @MainActor
    func testPhoneAppHandleDeepLinkURLRoutesPhotoMemoryAndRejectsInvalidURLs() async throws {
        let wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        defer {
            WidgetSnapshotCoordinator.shared.stop()
            PhotoReplica.isEnabled = wasReplicaEnabled
        }

        let launch = PhoneLaunch(library: .inMemory, scenario: .threeChapters, link: nil, isUnitTestHost: false)
        let app = PhoneApp(launch: launch)

        // Cold-launch URL before session opens is held as pending.
        let coldURL = try XCTUnwrap(URL(string: "moments://open/photo/pending-photo"))
        XCTAssertTrue(app.handleDeepLinkURL(coldURL))
        XCTAssertEqual(app.router.pending, .photo("pending-photo"))

        // Invalid URL is rejected and leaves pending intact.
        XCTAssertFalse(app.handleDeepLinkURL(try XCTUnwrap(URL(string: "https://example.com/photo/p-1"))))
        XCTAssertEqual(app.router.pending, .photo("pending-photo"))

        // Once session & shelf open, photo and memory deep links route directly to Chapters stack.
        await app.start()
        let session = try XCTUnwrap(app.session)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if await session.shelf.refresh(), session.shelf.isBuilt, !session.shelf.cards.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let card = try XCTUnwrap(session.shelf.cards.first)
        let chapter = try XCTUnwrap(session.shelf.chapter(id: card.id))
        let photo = try XCTUnwrap(chapter.orderedItems.first)

        let photoURL = try XCTUnwrap(WidgetDeepLink.url(for: .photo(photo.id)))
        XCTAssertTrue(app.handleDeepLinkURL(photoURL))
        XCTAssertEqual(app.router.tab, .chapters)
        XCTAssertEqual(app.router.chaptersPath, [.chapter(chapter.id), .photo(photo.id, memoryID: nil)])

        if let memory = chapter.orderedItems.flatMap(\.memories).first(where: { !$0.memoryID.isEmpty }),
           let photoID = session.shelf.photoID(ofMemory: memory.memoryID) {
            let memURL = try XCTUnwrap(WidgetDeepLink.url(for: .memory(memory.memoryID)))
            XCTAssertTrue(app.handleDeepLinkURL(memURL))
            XCTAssertEqual(app.router.chaptersPath, [.chapter(chapter.id), .photo(photoID, memoryID: memory.memoryID)])
        }
    }

    @MainActor
    func testPhoneCoordinatorWritesSanitizedSnapshotAndDegradesWhenUnavailable() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 12))!
        let photo = MediaItem(id: "ios-photo-1", captureDate: now, title: "Cafe", localDayKey: "2026-12-17")
        context.insert(photo)
        context.insert(Memory(
            id: "ios-mem-sealed", text: "IOS_SEALED_SECRET_LINE", author: .partner,
            authorAccountID: "partner-ios", createdAt: now, updatedAt: now,
            mediaItem: photo, sealedUntilBothWritten: true
        ))
        try context.save()

        // Unavailable writer: complete no-op with zero reloads.
        final class Counter: @unchecked Sendable {
            private let lock = NSLock(); private(set) var reloads = 0
            func inc() { lock.lock(); reloads += 1; lock.unlock() }
        }
        let counter = Counter()
        let unavailable = WidgetSnapshotWriter(containerURL: nil, defaults: nil, reloadTimelines: { counter.inc() })
        let noopCoord = WidgetSnapshotCoordinator(writer: unavailable, now: { now }, calendar: { cal }, thumbnailLoader: { _ in nil })
        noopCoord.configure(container: container, triggerInitialRefresh: true)
        let wroteNoop = await noopCoord.refreshNow()
        XCTAssertFalse(wroteNoop)
        noopCoord.stop()
        XCTAssertEqual(counter.reloads, 0)

        // Temp writer: writes masked partner moment with zero sealed text.
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("moments-phone-coord-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let suiteName = "moments-phone-coord-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let writer = WidgetSnapshotWriter(containerURL: tempRoot, defaults: defaults, defaultsSuiteName: suiteName, reloadTimelines: { counter.inc() })
        let coord = WidgetSnapshotCoordinator(writer: writer, authorNamesDefaults: defaults, now: { now }, calendar: { cal }, thumbnailLoader: { _ in nil })
        coord.configure(container: container, triggerInitialRefresh: false)
        defer { coord.stop() }
        let wroteLive = await coord.refreshNow()
        XCTAssertTrue(wroteLive)
        XCTAssertEqual(counter.reloads, 1)

        let snap = try XCTUnwrap(writer.readSnapshot())
        XCTAssertEqual(snap.latestFromPartner?.isBlindBoxMasked, true)
        XCTAssertNil(snap.latestFromPartner?.memorySnippet)
        XCTAssertEqual(snap.latestFromPartner?.deepLinkPath, "memory/ios-mem-sealed")
    }

    @MainActor
    func testPhoneAppRefreshInBackgroundAwaitsSnapshotWriteAndHandlesExpiration() async throws {
        defer { WidgetSnapshotCoordinator.shared.stop() }

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-phone-bg-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let suiteName = "moments-phone-bg-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        final class Probe: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var reloads = 0
            private(set) var loaderStarted = false
            private(set) var loaderCancelled = false
            private(set) var refreshCalls = 0
            func incReload() { lock.lock(); reloads += 1; lock.unlock() }
            func markStarted() { lock.lock(); loaderStarted = true; lock.unlock() }
            func markCancelled() { lock.lock(); loaderCancelled = true; lock.unlock() }
            func incCalls() { lock.lock(); refreshCalls += 1; lock.unlock() }
        }

        // 1. Normal background refresh: refreshInBackground() must await the off-main write before returning.
        let probe = Probe()
        let writer = WidgetSnapshotWriter(
            containerURL: tempRoot, defaults: defaults, defaultsSuiteName: suiteName,
            reloadTimelines: { probe.incReload() }
        )
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 12))!
        let coord = WidgetSnapshotCoordinator(
            writer: writer, authorNamesDefaults: defaults, minimumInterval: 30,
            now: { now }, calendar: { cal },
            thumbnailLoader: { _ in
                try? await Task.sleep(for: .milliseconds(60))
                return nil
            }
        )
        defer { coord.stop() }

        let launch = PhoneLaunch(library: .inMemory, scenario: nil, link: nil, isUnitTestHost: false)
        let app = PhoneApp(
            launch: launch,
            openSession: { _ in
                let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
                let photo = MediaItem(id: "bg-photo-1", captureDate: now, title: "Station", localDayKey: "2026-12-17")
                session.container.mainContext.insert(photo)
                session.container.mainContext.insert(Memory(
                    id: "bg-mem-1", text: "Arrived safely in the rain.", author: .partner,
                    authorAccountID: "partner-bg", createdAt: now, updatedAt: now, mediaItem: photo
                ))
                try session.container.mainContext.save()
                coord.configure(container: session.container, triggerInitialRefresh: false)
                return session
            },
            refreshWidgetSnapshot: {
                probe.incCalls()
                return await coord.refreshNow()
            }
        )

        await app.refreshInBackground()
        XCTAssertEqual(probe.refreshCalls, 1)
        XCTAssertEqual(probe.reloads, 1, "Background refresh must await snapshot write before BGAppRefreshTask ends")
        let written = try XCTUnwrap(writer.readSnapshot())
        XCTAssertEqual(written.latestFromPartner?.memoryID, "bg-mem-1")
        XCTAssertEqual(written.latestFromPartner?.memorySnippet, "Arrived safely in the rain.")

        // 2. Expiration during refresh: cancelling the BGAppRefreshTask stops thumbnail work promptly without writing.
        let expRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-phone-bg-exp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: expRoot) }
        let expSuite = "moments-phone-bg-exp-\(UUID().uuidString)"
        let expDefaults = try XCTUnwrap(UserDefaults(suiteName: expSuite))
        defer { expDefaults.removePersistentDomain(forName: expSuite) }
        let expProbe = Probe()
        let expWriter = WidgetSnapshotWriter(
            containerURL: expRoot, defaults: expDefaults, defaultsSuiteName: expSuite,
            reloadTimelines: { expProbe.incReload() }
        )
        let expCoord = WidgetSnapshotCoordinator(
            writer: expWriter, authorNamesDefaults: expDefaults, minimumInterval: 30,
            now: { now }, calendar: { cal },
            thumbnailLoader: { _ in
                expProbe.markStarted()
                do { try await Task.sleep(for: .seconds(30)) } catch { expProbe.markCancelled() }
                return nil
            }
        )
        defer { expCoord.stop() }

        let expApp = PhoneApp(
            launch: launch,
            openSession: { _ in
                let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
                let photo = MediaItem(id: "bg-exp-photo", captureDate: now, title: "Harbor", localDayKey: "2026-12-17")
                session.container.mainContext.insert(photo)
                session.container.mainContext.insert(Memory(
                    id: "bg-exp-mem", text: "Cancelled before write.", author: .partner,
                    authorAccountID: "partner-bg", createdAt: now, updatedAt: now, mediaItem: photo
                ))
                try session.container.mainContext.save()
                expCoord.configure(container: session.container, triggerInitialRefresh: false)
                return session
            },
            refreshWidgetSnapshot: {
                expProbe.incCalls()
                return await expCoord.refreshNow()
            }
        )

        let bgTask = Task { @MainActor in await expApp.refreshInBackground() }
        let startDeadline = Date().addingTimeInterval(5)
        while !expProbe.loaderStarted && Date() < startDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(expProbe.loaderStarted)
        let clock = ContinuousClock()
        let cancelledAt = clock.now
        bgTask.cancel()
        await bgTask.value
        XCTAssertLessThan(clock.now - cancelledAt, .seconds(2), "Expired background task must unwind promptly")
        XCTAssertTrue(expProbe.loaderCancelled)
        XCTAssertEqual(expProbe.reloads, 0)
        XCTAssertNil(expWriter.readSnapshot(), "Expired background refresh must not write a snapshot")

        // 3. Already expired before refresh starts: snapshot refresh must not even begin.
        let preCancelProbe = Probe()
        let preCancelApp = PhoneApp(
            launch: launch,
            openSession: { _ in try PhoneSession.openInMemory(scenario: nil, startsStore: false) },
            refreshWidgetSnapshot: { preCancelProbe.incCalls(); return true }
        )
        let preCancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await preCancelApp.refreshInBackground()
        }
        await preCancelled.value
        XCTAssertEqual(preCancelProbe.refreshCalls, 0)

        // 4. Cold background start with triggerInitialRefresh: true overlaps leading refresh with refreshNow() without livelock.
        let overlapRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-phone-bg-overlap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: overlapRoot) }
        let overlapSuite = "moments-phone-bg-overlap-\(UUID().uuidString)"
        let overlapDefaults = try XCTUnwrap(UserDefaults(suiteName: overlapSuite))
        defer { overlapDefaults.removePersistentDomain(forName: overlapSuite) }
        let overlapProbe = Probe()
        let overlapWriter = WidgetSnapshotWriter(
            containerURL: overlapRoot, defaults: overlapDefaults, defaultsSuiteName: overlapSuite,
            reloadTimelines: { overlapProbe.incReload() }
        )
        let overlapCal = cal
        let overlapCoord = WidgetSnapshotCoordinator(
            writer: overlapWriter, authorNamesDefaults: overlapDefaults, minimumInterval: 30,
            now: { now }, calendar: { overlapCal },
            thumbnailLoader: { _ in
                overlapProbe.markStarted()
                try? await Task.sleep(for: .milliseconds(60))
                return nil
            }
        )
        defer { overlapCoord.stop() }
        let overlapApp = PhoneApp(
            launch: launch,
            openSession: { _ in
                let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
                let photo = MediaItem(id: "bg-overlap-photo", captureDate: now, title: "Ferry", localDayKey: "2026-12-17")
                session.container.mainContext.insert(photo)
                session.container.mainContext.insert(Memory(
                    id: "bg-overlap-mem", text: "Boarded on time.", author: .partner,
                    authorAccountID: "partner-bg", createdAt: now, updatedAt: now, mediaItem: photo
                ))
                try session.container.mainContext.save()
                overlapCoord.configure(container: session.container, triggerInitialRefresh: true)
                return session
            },
            refreshWidgetSnapshot: {
                let deadline = Date().addingTimeInterval(5)
                while !overlapProbe.loaderStarted && Date() < deadline {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                overlapProbe.incCalls()
                return await overlapCoord.refreshNow()
            }
        )
        await overlapApp.refreshInBackground()
        XCTAssertEqual(overlapProbe.refreshCalls, 1)
        XCTAssertEqual(overlapProbe.reloads, 2)
        XCTAssertEqual(overlapWriter.readSnapshot()?.latestFromPartner?.memoryID, "bg-overlap-mem")
    }
}
