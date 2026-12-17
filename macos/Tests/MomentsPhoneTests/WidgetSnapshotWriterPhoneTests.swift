import Foundation
import MomentsCore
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
}
