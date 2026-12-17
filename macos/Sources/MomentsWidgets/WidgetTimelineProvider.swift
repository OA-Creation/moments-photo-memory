import Foundation
import MomentsCore
import SwiftUI
import WidgetKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct MomentsWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot?
    let redacted: LockScreenRedactedWidgetSnapshot?
    let containerURL: URL?
    let alwaysHideLockScreen: Bool

    func lockScreenDisplay(isSystemRedacted: Bool) -> LockScreenWidgetDisplay {
        if let snapshot {
            let policy = WidgetPrivacyPolicy(
                hidePrivateTextOnLockScreen: true,
                alwaysHideTextOnLockScreen: alwaysHideLockScreen || snapshot.privacyPolicy.alwaysHideTextOnLockScreen
            )
            return snapshot.withPrivacyPolicy(policy).resolvedForLockScreen(isSystemRedacted: isSystemRedacted)
        }
        return .redacted(redacted ?? LockScreenRedactedWidgetSnapshot(
            generatedAt: date, calendarDayKey: "", onThisDay: nil, latestFromPartner: nil
        ))
    }

    func thumbnailImage(filename: String?) -> Image? {
        guard let containerURL,
              let url = WidgetSnapshotStoreReader.thumbnailURL(filename: filename, in: containerURL) else { return nil }
        #if os(iOS)
        return UIImage(contentsOfFile: url.path).map(Image.init(uiImage:))
        #elseif os(macOS)
        return NSImage(contentsOf: url).map(Image.init(nsImage:))
        #else
        return nil
        #endif
    }
}

enum MomentsWidgetDataLoader {
    static func loadEntry(at now: Date = .now) -> MomentsWidgetEntry {
        let override = Bundle.main.object(forInfoDictionaryKey: WidgetAppGroupChannel.infoPlistKey) as? String
        guard let groupID = WidgetAppGroupChannel.identifier(forBundleIdentifier: Bundle.main.bundleIdentifier, infoPlistOverride: override),
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else {
            return MomentsWidgetEntry(date: now, snapshot: nil, redacted: nil, containerURL: nil, alwaysHideLockScreen: true)
        }
        let defaults = UserDefaults(suiteName: groupID)
        let alwaysHide = WidgetSnapshotStoreReader.alwaysHideTextOnLockScreen(in: defaults)
        let snapshot = WidgetSnapshotStoreReader.readSnapshot(in: container)
        let redacted = WidgetSnapshotStoreReader.readLockScreenSnapshot(in: container) ?? snapshot?.lockScreenRedacted()
        return MomentsWidgetEntry(date: now, snapshot: snapshot, redacted: redacted, containerURL: container, alwaysHideLockScreen: alwaysHide)
    }

    static func placeholderEntry(at now: Date = .now) -> MomentsWidgetEntry {
        let item = WidgetOnThisDayItem(id: "p-otd", photoID: "p", year: 2024, yearsAgo: 2, placeTitle: "Kyoto", coarseCity: "Kyoto", dateDisplay: "2024-11-14", isFavorite: true)
        let partner = WidgetPartnerMomentItem(id: "p-partner", photoID: "p", authorInitial: "M", partnerDisplayName: "Partner", placeTitle: "Otaru", writtenAt: now)
        let snap = WidgetSnapshot(generatedAt: now, calendarDayKey: "2026-12-17", privacyPolicy: .default, onThisDay: [item], latestFromPartner: partner)
        return MomentsWidgetEntry(date: now, snapshot: snap, redacted: snap.lockScreenRedacted(), containerURL: nil, alwaysHideLockScreen: false)
    }

    static func nextMidnight(after date: Date) -> Date {
        let cal = Calendar.autoupdatingCurrent
        return cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: date)) ?? date.addingTimeInterval(3600 * 6)
    }
}

struct OnThisDayTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> MomentsWidgetEntry { MomentsWidgetDataLoader.placeholderEntry() }
    func getSnapshot(in context: Context, completion: @escaping (MomentsWidgetEntry) -> Void) {
        completion(context.isPreview ? MomentsWidgetDataLoader.placeholderEntry() : MomentsWidgetDataLoader.loadEntry())
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<MomentsWidgetEntry>) -> Void) {
        let now = Date()
        completion(Timeline(entries: [MomentsWidgetDataLoader.loadEntry(at: now)], policy: .after(MomentsWidgetDataLoader.nextMidnight(after: now))))
    }
}

struct PartnerLatestTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> MomentsWidgetEntry { MomentsWidgetDataLoader.placeholderEntry() }
    func getSnapshot(in context: Context, completion: @escaping (MomentsWidgetEntry) -> Void) {
        completion(context.isPreview ? MomentsWidgetDataLoader.placeholderEntry() : MomentsWidgetDataLoader.loadEntry())
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<MomentsWidgetEntry>) -> Void) {
        let now = Date()
        completion(Timeline(entries: [MomentsWidgetDataLoader.loadEntry(at: now)], policy: .after(now.addingTimeInterval(30 * 60))))
    }
}
