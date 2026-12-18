import Foundation
import MomentsCore
import SwiftData
import UIKit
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

    @MainActor
    func testPhoneAccountSwitchOtherAccountAndMoveAsideClearWidgetsAndBlockRefreshes() async throws {
        let baseTemp = FileManager.default.temporaryDirectory.standardizedFileURL
        let root = baseTemp.appendingPathComponent("moments-phone-acct-switch-\(UUID().uuidString)", isDirectory: true)
        XCTAssertTrue(root.standardizedFileURL.path.hasPrefix(baseTemp.path), "Test data must live inside temporaryDirectory")
        defer { try? FileManager.default.removeItem(at: root) }

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let cal = utc
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 12))!

        func makeOwnedLibrary(name: String, owner: String, defaults: UserDefaults, memoryID: String, secret: String) throws -> PhoneLibrary {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            let lib = PhoneLibrary(folder: folder)
            try lib.prepare()
            try lib.apply(.adopt(owner))
            do {
                let container = try lib.open(notices: defaults)
                let photo = MediaItem(id: "\(name)-photo", captureDate: now, title: "Secret", localDayKey: "2026-12-17")
                container.mainContext.insert(photo)
                container.mainContext.insert(Memory(
                    id: memoryID, text: secret, author: .partner,
                    authorAccountID: "partner-a", createdAt: now, updatedAt: now, mediaItem: photo
                ))
                try container.mainContext.save()
            }
            return lib
        }

        // 1. Optimistic fast-open (owner == lastSeen == mark-A) followed by CloudKit answering mark-B (.otherAccount):
        //    must stop coordinator, wipe Account A's snapshot/thumbnails, and block foreground/background/save rewrites.
        let suite1 = "moments-phone-acct-1-\(UUID().uuidString)"
        let defaults1 = try XCTUnwrap(UserDefaults(suiteName: suite1))
        defer { defaults1.removePersistentDomain(forName: suite1) }
        defaults1.set("mark-A", forKey: PhoneAccount.lastSeenKey)
        let lib1 = try makeOwnedLibrary(name: "lib1", owner: "mark-A", defaults: defaults1, memoryID: "acctA-m1", secret: "ACCOUNT_A_SECRET_1")
        let writer1 = WidgetSnapshotWriter(
            containerURL: root.appendingPathComponent("ag1", isDirectory: true),
            defaults: defaults1, defaultsSuiteName: suite1, reloadTimelines: {}
        )
        let coord1 = WidgetSnapshotCoordinator(
            writer: writer1, authorNamesDefaults: defaults1, minimumInterval: 0,
            now: { now }, calendar: { cal }, thumbnailLoader: { _ in nil }
        )
        defer { coord1.stop() }
        // Seed existing Account A snapshot in App Group.
        let seedA = WidgetSnapshot(
            generatedAt: now, calendarDayKey: "2026-12-17",
            latestFromPartner: WidgetPartnerMomentItem(
                id: "acctA-m1", photoID: "lib1-photo", memoryID: "acctA-m1",
                authorInitial: "A", partnerDisplayName: "PartnerA",
                memorySnippet: "ACCOUNT_A_SECRET_1", writtenAt: now
            )
        )
        XCTAssertTrue(writer1.write(snapshot: seedA))
        XCTAssertNotNil(writer1.readSnapshot())

        let launch = PhoneLaunch(library: .inMemory, scenario: nil, link: nil, isUnitTestHost: false)
        let app1 = PhoneApp(
            launch: launch,
            openSession: { _ in
                try await PhoneSession.openOwn(
                    library: lib1, defaults: defaults1,
                    lookUp: {
                        try? await Task.sleep(for: .milliseconds(30))
                        return .signedIn("mark-B")
                    },
                    widgetSnapshotCoordinator: coord1
                )
            }
        )
        await app1.start()
        let session1 = try XCTUnwrap(app1.session)
        let settled1Deadline = Date().addingTimeInterval(5)
        while session1.status.connection != .otherAccount && Date() < settled1Deadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(session1.status.connection, .otherAccount)
        XCTAssertFalse(session1.allowsWidgetSnapshots)
        XCTAssertNil(writer1.readSnapshot(), "Foreign account switch in settle() must clear Account A widget snapshot")
        XCTAssertNil(writer1.readLockScreenSnapshot())

        // Foreground, background, and SwiftData saves must never rewrite Account A's snapshot while in .otherAccount.
        await app1.cameToFront()
        await app1.refreshInBackground()
        await app1.refreshWidgetSnapshotIfAllowed()
        session1.container.mainContext.insert(Memory(
            id: "acctA-after", text: "Should never write", author: .partner,
            authorAccountID: "partner-a", createdAt: now.addingTimeInterval(60), updatedAt: now.addingTimeInterval(60)
        ))
        try session1.container.mainContext.save()
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertNil(writer1.readSnapshot(), "Blocked .otherAccount session must never rewrite widget snapshot")

        // 2. Mid-session connected session switches account via handleForeignAccountDetected(mark:):
        //    must clear active Account A snapshot and block further refreshes.
        let suite2 = "moments-phone-acct-2-\(UUID().uuidString)"
        let defaults2 = try XCTUnwrap(UserDefaults(suiteName: suite2))
        defer { defaults2.removePersistentDomain(forName: suite2) }
        defaults2.set("mark-A", forKey: PhoneAccount.lastSeenKey)
        let lib2 = try makeOwnedLibrary(name: "lib2", owner: "mark-A", defaults: defaults2, memoryID: "acctA-m2", secret: "ACCOUNT_A_SECRET_2")
        let writer2 = WidgetSnapshotWriter(
            containerURL: root.appendingPathComponent("ag2", isDirectory: true),
            defaults: defaults2, defaultsSuiteName: suite2, reloadTimelines: {}
        )
        let coord2 = WidgetSnapshotCoordinator(
            writer: writer2, authorNamesDefaults: defaults2, minimumInterval: 0,
            now: { now }, calendar: { cal }, thumbnailLoader: { _ in nil }
        )
        defer { coord2.stop() }
        let session2 = try await PhoneSession.openOwn(
            library: lib2, defaults: defaults2, lookUp: { .signedIn("mark-A") }, widgetSnapshotCoordinator: coord2
        )
        let connDeadline = Date().addingTimeInterval(5)
        while session2.status.connection != .connected && Date() < connDeadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(session2.status.connection, .connected)
        session2.configureWidgetSnapshots()
        let wroteBeforeSwitch = await session2.refreshWidgetSnapshotNow()
        XCTAssertTrue(wroteBeforeSwitch)
        XCTAssertEqual(writer2.readSnapshot()?.latestFromPartner?.memoryID, "acctA-m2")

        session2.handleForeignAccountDetected(mark: "mark-B")
        XCTAssertEqual(session2.status.connection, .otherAccount)
        XCTAssertNil(writer2.readSnapshot(), "Mid-session foreign account detection must clear widget snapshot")
        XCTAssertNil(writer2.readLockScreenSnapshot())
        session2.configureWidgetSnapshots()
        let wroteAfterSwitch = await session2.refreshWidgetSnapshotNow()
        XCTAssertFalse(wroteAfterSwitch)
        XCTAssertNil(writer2.readSnapshot())

        // 3. Launch library move-aside (library.apply(.moveAside)) must clear prior Account A App Group snapshot immediately.
        let suite3 = "moments-phone-acct-3-\(UUID().uuidString)"
        let defaults3 = try XCTUnwrap(UserDefaults(suiteName: suite3))
        defer { defaults3.removePersistentDomain(forName: suite3) }
        defaults3.set("mark-B", forKey: PhoneAccount.lastSeenKey)
        let lib3 = try makeOwnedLibrary(name: "lib3", owner: "mark-A", defaults: defaults3, memoryID: "acctA-m3", secret: "ACCOUNT_A_SECRET_3")
        let writer3 = WidgetSnapshotWriter(
            containerURL: root.appendingPathComponent("ag3", isDirectory: true),
            defaults: defaults3, defaultsSuiteName: suite3, reloadTimelines: {}
        )
        let coord3 = WidgetSnapshotCoordinator(
            writer: writer3, authorNamesDefaults: defaults3, minimumInterval: 0,
            now: { now }, calendar: { cal }, thumbnailLoader: { _ in nil }
        )
        defer { coord3.stop() }
        XCTAssertTrue(writer3.write(snapshot: seedA))
        XCTAssertNotNil(writer3.readSnapshot())

        let session3 = try await PhoneSession.openOwn(
            library: lib3, defaults: defaults3, lookUp: { .signedIn("mark-B") }, widgetSnapshotCoordinator: coord3
        )
        XCTAssertEqual(lib3.owner, "mark-B", "Library must have moved aside for Account B")
        XCTAssertNil(writer3.readSnapshot(), "Moving another account's library aside must immediately clear App Group widget snapshot")
        XCTAssertNil(writer3.readLockScreenSnapshot())
        _ = session3
    }

    @MainActor
    func testPhoneAppDelegateOpenHoldingOnAwaitsWidgetRefreshAndHandlesExpiration() async throws {
        let baseTemp = FileManager.default.temporaryDirectory.standardizedFileURL
        let root = baseTemp.appendingPathComponent("moments-phone-push-hold-\(UUID().uuidString)", isDirectory: true)
        XCTAssertTrue(root.standardizedFileURL.path.hasPrefix(baseTemp.path), "Test data must live inside temporaryDirectory")
        defer { try? FileManager.default.removeItem(at: root) }

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let cal = utc
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 12))!
        let launch = PhoneLaunch(library: .inMemory, scenario: nil, link: nil, isUnitTestHost: false)

        // 1. Silent-push cold launch: openHoldingOn must await widget refresh BEFORE ending UIBackgroundTask.
        let suite1 = "moments-phone-push-1-\(UUID().uuidString)"
        let defaults1 = try XCTUnwrap(UserDefaults(suiteName: suite1))
        defer { defaults1.removePersistentDomain(forName: suite1) }
        let writer1 = WidgetSnapshotWriter(
            containerURL: root.appendingPathComponent("push-ok", isDirectory: true),
            defaults: defaults1, defaultsSuiteName: suite1, reloadTimelines: {}
        )
        let coord1 = WidgetSnapshotCoordinator(
            writer: writer1, authorNamesDefaults: defaults1, minimumInterval: 30,
            now: { now }, calendar: { cal },
            thumbnailLoader: { _ in
                try? await Task.sleep(for: .milliseconds(50))
                return nil
            }
        )
        defer { coord1.stop() }

        var events: [String] = []
        var memoryAtTaskEnd: String?
        let app1 = PhoneApp(
            launch: launch,
            openSession: { _ in
                let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
                let photo = MediaItem(id: "push-photo-1", captureDate: now, title: "Sunset", localDayKey: "2026-12-17")
                session.container.mainContext.insert(photo)
                session.container.mainContext.insert(Memory(
                    id: "push-mem-1", text: "Arrived via silent push.", author: .partner,
                    authorAccountID: "partner-push", createdAt: now, updatedAt: now, mediaItem: photo
                ))
                try session.container.mainContext.save()
                coord1.configure(container: session.container, triggerInitialRefresh: true)
                return session
            },
            refreshWidgetSnapshot: {
                events.append("refresh-start")
                let ok = await coord1.refreshNow()
                events.append("refresh-end")
                return ok
            }
        )
        let delegate1 = PhoneAppDelegate(app: app1)
        let holdID1 = UIBackgroundTaskIdentifier(rawValue: 701)
        var endedIDs1: [UIBackgroundTaskIdentifier] = []
        let work1 = delegate1.openHoldingOn(
            beginBackgroundTask: { _ in
                events.append("begin")
                return holdID1
            },
            endBackgroundTask: { id in
                memoryAtTaskEnd = writer1.readSnapshot()?.latestFromPartner?.memoryID
                endedIDs1.append(id)
                events.append("end")
            }
        )
        await work1.value
        XCTAssertEqual(events, ["begin", "refresh-start", "refresh-end", "end"], "openHoldingOn must finish widget refresh before ending UIBackgroundTask")
        XCTAssertEqual(endedIDs1, [holdID1])
        XCTAssertEqual(memoryAtTaskEnd, "push-mem-1", "Widget snapshot must already be persisted when endBackgroundTask runs")

        // 2. Expiration during silent-push launch hold: cancels widget refresh promptly and does not write.
        final class ExpProbe: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var started = false
            private(set) var cancelled = false
            private(set) var reloads = 0
            func markStarted() { lock.lock(); started = true; lock.unlock() }
            func markCancelled() { lock.lock(); cancelled = true; lock.unlock() }
            func incReload() { lock.lock(); reloads += 1; lock.unlock() }
        }
        let expProbe = ExpProbe()
        let suite2 = "moments-phone-push-2-\(UUID().uuidString)"
        let defaults2 = try XCTUnwrap(UserDefaults(suiteName: suite2))
        defer { defaults2.removePersistentDomain(forName: suite2) }
        let writer2 = WidgetSnapshotWriter(
            containerURL: root.appendingPathComponent("push-exp", isDirectory: true),
            defaults: defaults2, defaultsSuiteName: suite2, reloadTimelines: { expProbe.incReload() }
        )
        let coord2 = WidgetSnapshotCoordinator(
            writer: writer2, authorNamesDefaults: defaults2, minimumInterval: 30,
            now: { now }, calendar: { cal },
            thumbnailLoader: { _ in
                expProbe.markStarted()
                do { try await Task.sleep(for: .seconds(30)) } catch { expProbe.markCancelled() }
                return nil
            }
        )
        defer { coord2.stop() }
        let app2 = PhoneApp(
            launch: launch,
            openSession: { _ in
                let session = try PhoneSession.openInMemory(scenario: nil, startsStore: false)
                let photo = MediaItem(id: "push-exp-photo", captureDate: now, title: "Pier", localDayKey: "2026-12-17")
                session.container.mainContext.insert(photo)
                session.container.mainContext.insert(Memory(
                    id: "push-exp-mem", text: "Must unwind on expiration.", author: .partner,
                    authorAccountID: "partner-push", createdAt: now, updatedAt: now, mediaItem: photo
                ))
                try session.container.mainContext.save()
                coord2.configure(container: session.container, triggerInitialRefresh: false)
                return session
            },
            refreshWidgetSnapshot: { await coord2.refreshNow() }
        )
        let delegate2 = PhoneAppDelegate(app: app2)
        let holdID2 = UIBackgroundTaskIdentifier(rawValue: 702)
        var expireHandler: (@MainActor () -> Void)?
        var endedIDs2: [UIBackgroundTaskIdentifier] = []
        let work2 = delegate2.openHoldingOn(
            beginBackgroundTask: { onExpire in
                expireHandler = onExpire
                return holdID2
            },
            endBackgroundTask: { id in
                endedIDs2.append(id)
            }
        )
        let startDeadline = Date().addingTimeInterval(5)
        while !expProbe.started && Date() < startDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(expProbe.started, "openHoldingOn must enter widget refresh during launch hold")
        let clock = ContinuousClock()
        let expiredAt = clock.now
        expireHandler?()
        await work2.value
        XCTAssertLessThan(clock.now - expiredAt, .seconds(2), "Expired launch hold must cancel widget refresh promptly")
        XCTAssertEqual(endedIDs2, [holdID2])
        XCTAssertTrue(expProbe.cancelled)
        XCTAssertEqual(expProbe.reloads, 0)
        XCTAssertNil(writer2.readSnapshot())
    }
}
