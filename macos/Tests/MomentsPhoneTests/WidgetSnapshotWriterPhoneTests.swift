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
}
