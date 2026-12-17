import AppKit
import Foundation
import SwiftData
import SwiftUI
import XCTest
@testable import Moments

@MainActor
final class SettingsTopTabsAndLanguageTests: XCTestCase {
    // MARK: - Deliverable 1: 4 Balanced Top Tabs & Direct SettingsJump Routing

    func testSettingsTabsHaveExpectedOrderSymbolsAndIdentifiers() {
        XCTAssertEqual(
            SettingsTab.allCases,
            [.general, .sharing, .aiFilms, .backupAbout]
        )
        XCTAssertEqual(SettingsTab.general.symbol, "gearshape")
        XCTAssertEqual(SettingsTab.sharing.symbol, "icloud")
        XCTAssertEqual(SettingsTab.aiFilms.symbol, "film")
        XCTAssertEqual(SettingsTab.backupAbout.symbol, "archivebox")

        XCTAssertEqual(SettingsTab.general.selectedSymbol, "gearshape.fill")
        XCTAssertEqual(SettingsTab.sharing.selectedSymbol, "icloud.fill")
        XCTAssertEqual(SettingsTab.aiFilms.selectedSymbol, "film.fill")
        XCTAssertEqual(SettingsTab.backupAbout.selectedSymbol, "archivebox.fill")

        for tab in SettingsTab.allCases {
            XCTAssertEqual(tab.symbol(selected: false), tab.symbol)
            XCTAssertEqual(tab.symbol(selected: true), tab.selectedSymbol)
            XCTAssertNotNil(
                NSImage(systemSymbolName: tab.symbol, accessibilityDescription: nil),
                "Missing SF Symbol \(tab.symbol)"
            )
            XCTAssertNotNil(
                NSImage(systemSymbolName: tab.selectedSymbol, accessibilityDescription: nil),
                "Missing SF Symbol \(tab.selectedSymbol)"
            )
        }

        XCTAssertEqual(SettingsTab.general.accessibilityIdentifier, "settings.tab.general")
        XCTAssertEqual(SettingsTab.sharing.accessibilityIdentifier, "settings.tab.sharing")
        XCTAssertEqual(SettingsTab.aiFilms.accessibilityIdentifier, "settings.tab.aiFilms")
        XCTAssertEqual(SettingsTab.backupAbout.accessibilityIdentifier, "settings.tab.backupAbout")

        for tab in SettingsTab.allCases {
            XCTAssertFalse(tab.title.isEmpty, "Tab \(tab) must have a localized title")
        }
    }

    func testSettingsTabsKeepDistinctCommandNumberShortcuts() {
        let keys = SettingsTab.allCases.map { $0.shortcutKey.character }
        XCTAssertEqual(keys, ["1", "2", "3", "4"])
        XCTAssertEqual(Set(SettingsTab.allCases.map(\.accessibilityIdentifier)).count, SettingsTab.allCases.count)
    }

    func testSettingsJumpRoutesEverySectionToExactHostingTab() {
        XCTAssertEqual(SettingsTab.tab(forJumpSection: SettingsJump.language), .general)
        XCTAssertEqual(SettingsTab.tab(forJumpSection: SettingsJump.weather), .general)
        XCTAssertEqual(SettingsTab.tab(forJumpSection: SettingsJump.places), .general)
        XCTAssertEqual(SettingsTab.tab(forJumpSection: SettingsJump.chapterKinds), .general)

        XCTAssertEqual(SettingsTab.tab(forJumpSection: SettingsJump.sharing), .sharing)
        XCTAssertEqual(SettingsTab.tab(forJumpSection: "settings.section.sharing.cache"), .sharing)

        XCTAssertEqual(SettingsTab.tab(forJumpSection: SettingsJump.ai), .aiFilms)
        XCTAssertEqual(SettingsTab.tab(forJumpSection: SettingsJump.film), .aiFilms)
        XCTAssertEqual(SettingsTab.tab(forJumpSection: "settings.section.film.relay"), .aiFilms)

        XCTAssertEqual(SettingsTab.tab(forJumpSection: SettingsJump.backup), .backupAbout)
        XCTAssertEqual(SettingsTab.tab(forJumpSection: SettingsJump.about), .backupAbout)

        // Unknown identifiers fall back cleanly to General.
        XCTAssertEqual(SettingsTab.tab(forJumpSection: "settings.section.unknown"), .general)
    }

    func testSettingsJumpRequestAndTakeDeliversTargetOnce() {
        _ = SettingsJump.take()
        XCTAssertNil(SettingsJump.take())

        SettingsJump.request(SettingsJump.film)
        let taken = SettingsJump.take()
        XCTAssertEqual(taken, SettingsJump.film)
        XCTAssertEqual(taken.map(SettingsTab.tab(forJumpSection:)), .aiFilms)
        XCTAssertNil(SettingsJump.take(), "Pending SettingsJump must be cleared after take()")
    }

    // MARK: - Deliverable 2: In-App Language Picker & Pending-Relaunch Banner State

    func testLanguagePickerShowsRelaunchBannerOnlyWhenSelectionDiffersFromLaunch() {
        for launch in AppLanguage.allCases {
            XCTAssertFalse(
                LanguageSettingsPresentation.needsRelaunch(selected: launch, atLaunch: launch),
                "Selecting the launch language \(launch) must hide the relaunch banner"
            )
            for candidate in AppLanguage.allCases where candidate != launch {
                XCTAssertTrue(
                    LanguageSettingsPresentation.needsRelaunch(selected: candidate, atLaunch: launch),
                    "Changing from \(launch) to \(candidate) must reveal the relaunch banner"
                )
            }
        }
    }

    func testLanguagePickerPersistsChoiceAndClearsBannerWhenRevertedToLaunch() throws {
        let suite = "MomentsTests.SettingsLanguagePicker.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let launch: AppLanguage = AppLanguage.chosen(in: defaults, domain: suite)
        XCTAssertEqual(launch, .system)
        XCTAssertFalse(LanguageSettingsPresentation.needsRelaunch(selected: launch, atLaunch: launch))

        AppLanguage.choose(.chineseSimplified, in: defaults)
        let afterChinese = AppLanguage.chosen(in: defaults, domain: suite)
        XCTAssertEqual(afterChinese, .chineseSimplified)
        XCTAssertTrue(LanguageSettingsPresentation.needsRelaunch(selected: afterChinese, atLaunch: launch))

        AppLanguage.choose(.german, in: defaults)
        let afterGerman = AppLanguage.chosen(in: defaults, domain: suite)
        XCTAssertEqual(afterGerman, .german)
        XCTAssertTrue(LanguageSettingsPresentation.needsRelaunch(selected: afterGerman, atLaunch: launch))

        // Reverting back to launch language hides the relaunch banner again.
        AppLanguage.choose(.system, in: defaults)
        let reverted = AppLanguage.chosen(in: defaults, domain: suite)
        XCTAssertEqual(reverted, .system)
        XCTAssertFalse(LanguageSettingsPresentation.needsRelaunch(selected: reverted, atLaunch: launch))
    }

    func testAppBundleContainsAllTabAndLanguageRelaunchTranslations() throws {
        let bundle = Bundle(for: MediaItem.self)
        let expected: [(key: String, zhHans: String, de: String)] = [
            ("General", "通用", "Allgemein"),
            ("Sharing & iCloud", "共享与云端", "Teilen & iCloud"),
            ("AI & Films", "AI 与电影", "KI & Filme"),
            ("Backup & About", "备份与关于", "Backup & Info"),
            ("Restart Now", "立即重启", "Jetzt neu starten"),
            (
                "Restart Moments to switch menus and windows to the new language.",
                "重启 Moments 后即可将菜单与全部界面切换为新语言。",
                "Starte Moments neu, damit Menüs und Fenster in der neuen Sprache erscheinen."
            ),
        ]

        let zhBundle = try XCTUnwrap(bundle.path(forResource: "zh-Hans", ofType: "lproj").flatMap(Bundle.init(path:)))
        let deBundle = try XCTUnwrap(bundle.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))

        for entry in expected {
            XCTAssertEqual(
                zhBundle.localizedString(forKey: entry.key, value: nil, table: nil),
                entry.zhHans,
                "Unexpected zh-Hans translation for \(entry.key)"
            )
            XCTAssertEqual(
                deBundle.localizedString(forKey: entry.key, value: nil, table: nil),
                entry.de,
                "Unexpected de translation for \(entry.key)"
            )
        }
    }

    func testSettingsLayoutAdaptsHeightPerTabAndStoreAvailability() {
        let generalWithStore = SettingsLayout.defaultHeight(for: .general, hasStore: true)
        let sharingWithStore = SettingsLayout.defaultHeight(for: .sharing, hasStore: true)
        let aiWithStore = SettingsLayout.defaultHeight(for: .aiFilms, hasStore: true)
        let backupWithStore = SettingsLayout.defaultHeight(for: .backupAbout, hasStore: true)

        XCTAssertLessThan(backupWithStore, aiWithStore, "Backup & About should be shorter than AI & Films")
        XCTAssertGreaterThanOrEqual(backupWithStore, SettingsLayout.minHeight)
        XCTAssertLessThanOrEqual(aiWithStore, SettingsLayout.maxHeight)
        XCTAssertNotEqual(generalWithStore, backupWithStore)
        XCTAssertNotEqual(sharingWithStore, backupWithStore)

        // Without a store, General and Sharing omit store-backed sections and stay shorter.
        XCTAssertLessThan(SettingsLayout.defaultHeight(for: .general, hasStore: false), generalWithStore)
        XCTAssertLessThan(SettingsLayout.defaultHeight(for: .sharing, hasStore: false), sharingWithStore)

        // Clamping obeys [minHeight, maxHeight] and screen visible height cap.
        XCTAssertEqual(SettingsLayout.clampedHeight(100), SettingsLayout.minHeight)
        XCTAssertEqual(SettingsLayout.clampedHeight(999), SettingsLayout.maxHeight)
        XCTAssertEqual(SettingsLayout.clampedHeight(650, screenVisibleHeight: 620), 480)
        XCTAssertEqual(SettingsLayout.clampedHeight(.nan), SettingsLayout.height)
        XCTAssertEqual(SettingsLayout.clampedHeight(0), SettingsLayout.height)

        // Resolved height uses valid measured content height and falls back safely.
        XCTAssertEqual(
            SettingsLayout.resolvedHeight(for: .backupAbout, hasStore: true, measuredContentHeight: 432.2),
            433
        )
        XCTAssertEqual(
            SettingsLayout.resolvedHeight(for: .backupAbout, hasStore: true, measuredContentHeight: nil),
            backupWithStore
        )
        XCTAssertEqual(
            SettingsLayout.resolvedHeight(for: .aiFilms, hasStore: true, measuredContentHeight: 920),
            SettingsLayout.maxHeight
        )
    }

    func testSettingsTableContainsCopiedAndNoMatchingCitiesTranslations() throws {
        let bundle = Bundle(for: MediaItem.self)
        let zhBundle = try XCTUnwrap(bundle.path(forResource: "zh-Hans", ofType: "lproj").flatMap(Bundle.init(path:)))
        let deBundle = try XCTUnwrap(bundle.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))

        let expected: [(key: String, zhHans: String, de: String)] = [
            ("Copied", "已复制", "Kopiert"),
            ("No matching cities", "没有匹配的城市", "Keine passenden Städte"),
        ]
        for entry in expected {
            XCTAssertEqual(
                zhBundle.localizedString(forKey: entry.key, value: nil, table: L10nTable.settings.rawValue),
                entry.zhHans,
                "Unexpected zh-Hans Settings translation for \(entry.key)"
            )
            XCTAssertEqual(
                deBundle.localizedString(forKey: entry.key, value: nil, table: L10nTable.settings.rawValue),
                entry.de,
                "Unexpected de Settings translation for \(entry.key)"
            )
        }
    }

    func testTransientCheckmarkUsesSagePositiveColorAndPostsVoiceOverAnnouncement() {
        var light = EnvironmentValues()
        light.colorScheme = .light
        let checkmarkColor = TransientCheckmark.color.resolve(in: light)
        let positiveColor = Paper.positive.resolve(in: light)
        XCTAssertEqual(checkmarkColor.red, positiveColor.red, accuracy: 0.001)
        XCTAssertEqual(checkmarkColor.green, positiveColor.green, accuracy: 0.001)
        XCTAssertEqual(checkmarkColor.blue, positiveColor.blue, accuracy: 0.001)

        XCTAssertEqual(TransientCheckmark.announcementText(for: "Copied"), "Copied")
        XCTAssertFalse(TransientCheckmark.announcementText(for: nil).isEmpty)

        var posted: [String] = []
        PaperAnnouncement.sink = { posted.append($0) }
        defer { PaperAnnouncement.sink = nil }

        PaperAnnouncement.post("   ")
        XCTAssertTrue(posted.isEmpty, "Blank messages should not be announced")
        PaperAnnouncement.post("Copied")
        XCTAssertEqual(posted, ["Copied"])
    }

    // MARK: - Offscreen NSHostingView Bitmap Snapshot Verification (Zero Window / Zero Focus)

    func testOffscreenSnapshotsRenderAllFourTabsAndPendingRelaunchCleanly() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let sharing = SharingController()
        let backups = BackupController()
        let updates = AppUpdates(updater: StandInUpdater())
        let snapshotDir = ProcessInfo.processInfo.environment["MOMENTS_SETTINGS_SNAPSHOT_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }

        if let snapshotDir {
            try FileManager.default.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
        }

        let cases: [(name: String, tab: SettingsTab, hasStore: Bool, launch: AppLanguage, current: AppLanguage)] = [
            ("01-general", .general, true, .english, .english),
            ("01b-general-relaunch", .general, true, .english, .chineseSimplified),
            ("02-sharing", .sharing, true, .english, .english),
            ("03-ai-films", .aiFilms, true, .english, .english),
            ("04-backup-about", .backupAbout, true, .english, .english),
            ("05-no-store-sharing", .sharing, false, .english, .english),
        ]

        for item in cases {
            let rootView = SettingsView(
                hasStore: item.hasStore,
                initialTab: item.tab,
                launchLanguage: item.launch,
                loadLanguage: { item.current },
                saveLanguage: { _ in },
                relaunch: {}
            )
            .modelContainer(container)
            .environment(sharing)
            .environment(backups)
            .environment(updates)
            .preferredColorScheme(Self.snapshotDark ? .dark : .light)

            let size = NSSize(width: SettingsLayout.width, height: SettingsLayout.height)
            let hostingView = NSHostingView(rootView: rootView)
            hostingView.appearance = NSAppearance(named: Self.snapshotDark ? .darkAqua : .aqua)
            hostingView.frame = NSRect(origin: .zero, size: size)
            hostingView.layoutSubtreeIfNeeded()

            // Verify layout never overflows SettingsLayout bounds.
            let fitting = hostingView.fittingSize
            XCTAssertLessThanOrEqual(
                fitting.width,
                SettingsLayout.width + 1,
                "\(item.name) horizontal layout overflowed: \(fitting.width) > \(SettingsLayout.width)"
            )
            XCTAssertEqual(hostingView.bounds.size.width, SettingsLayout.width, accuracy: 0.5)
            XCTAssertEqual(hostingView.bounds.size.height, SettingsLayout.height, accuracy: 0.5)

            let bitmap = try XCTUnwrap(
                hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds),
                "Failed to allocate bitmap for \(item.name)"
            )
            hostingView.cacheDisplay(in: hostingView.bounds, to: bitmap)

            XCTAssertGreaterThan(bitmap.pixelsWide, 0)
            XCTAssertGreaterThan(bitmap.pixelsHigh, 0)

            // Confirm the rendered tab contains both Paper.sidebar/canvas background
            // and foreground contrast pixels (not blank/all-one-color).
            let distinctSamples = Self.sampleDistinctRGBBuckets(in: bitmap)
            XCTAssertGreaterThan(
                distinctSamples,
                3,
                "Offscreen render for \(item.name) appears blank (distinct color buckets: \(distinctSamples))"
            )

            if let snapshotDir, let png = bitmap.representation(using: .png, properties: [:]) {
                try png.write(to: snapshotDir.appendingPathComponent("\(item.name).png"))
            }
        }
    }

    /// Set only to take the dark-appearance picture for a PR (the Mac app itself is locked to light).
    private static var snapshotDark: Bool {
        ProcessInfo.processInfo.environment["MOMENTS_SETTINGS_SNAPSHOT_DARK"] == "1"
    }

    private static func sampleDistinctRGBBuckets(in bitmap: NSBitmapImageRep) -> Int {
        let width = bitmap.pixelsWide
        let height = bitmap.pixelsHigh
        guard width > 0, height > 0 else { return 0 }
        let stepX = max(1, width / 40)
        let stepY = max(1, height / 40)
        var buckets: Set<Int> = []
        for y in stride(from: 0, to: height, by: stepY) {
            for x in stride(from: 0, to: width, by: stepX) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let r = Int((color.redComponent * 15).rounded())
                let g = Int((color.greenComponent * 15).rounded())
                let b = Int((color.blueComponent * 15).rounded())
                buckets.insert((r << 8) | (g << 4) | b)
            }
        }
        return buckets.count
    }
}
