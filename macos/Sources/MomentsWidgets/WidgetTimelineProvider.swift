import Foundation
import MomentsCore
import SwiftUI
import WidgetKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
import Security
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
    static func loadEntry(for family: WidgetFamily = .systemMedium, at now: Date = .now) -> MomentsWidgetEntry {
        let override = Bundle.main.object(forInfoDictionaryKey: WidgetAppGroupChannel.infoPlistKey) as? String
        #if os(macOS)
        let isMac = true
        let isCircular = false, isRectangular = false
        #else
        let isMac = false
        let isCircular = family == .accessoryCircular
        let isRectangular = family == .accessoryRectangular
        #endif
        guard let groupID = WidgetTimelineLogic.resolveWidgetAppGroupID(
            infoPlistValue: override,
            bundleIdentifier: Bundle.main.bundleIdentifier,
            isMacOS: isMac,
            entitlementCheck: hasMacAppGroupEntitlement(_:)
        ),
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else {
            return MomentsWidgetEntry(date: now, snapshot: nil, redacted: nil, containerURL: nil, alwaysHideLockScreen: true)
        }
        let defaults = UserDefaults(suiteName: groupID)
        let alwaysHide = WidgetSnapshotStoreReader.alwaysHideTextOnLockScreen(in: defaults)
        let loadFull = WidgetTimelineLogic.shouldLoadFullSnapshot(
            isCircularAccessory: isCircular, isRectangularAccessory: isRectangular, alwaysHideLockScreen: alwaysHide
        )
        let rawSnapshot = loadFull ? WidgetSnapshotStoreReader.readSnapshot(in: container) : nil
        let rawRedacted = WidgetSnapshotStoreReader.readLockScreenSnapshot(in: container) ?? rawSnapshot?.lockScreenRedacted()
        let projected = WidgetTimelineLogic.projectForDay(snapshot: rawSnapshot, redacted: rawRedacted, now: now)
        return MomentsWidgetEntry(
            date: now, snapshot: projected.snapshot, redacted: projected.redacted,
            containerURL: container, alwaysHideLockScreen: alwaysHide
        )
    }

    private static func hasMacAppGroupEntitlement(_ groupID: String) -> Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let raw = SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil),
              let groups = raw as? [String] else { return false }
        return groups.contains(groupID)
        #else
        return true
        #endif
    }

    static func placeholderEntry(at now: Date = .now) -> MomentsWidgetEntry {
        let item = WidgetOnThisDayItem(id: "p-otd", photoID: "p", year: 2024, yearsAgo: 2, placeTitle: "Kyoto", coarseCity: "Kyoto", dateDisplay: "2024-11-14", isFavorite: true)
        let partner = WidgetPartnerMomentItem(id: "p-partner", photoID: "p", authorInitial: "M", partnerDisplayName: "Partner", placeTitle: "Otaru", writtenAt: now)
        let snap = WidgetSnapshot(generatedAt: now, calendarDayKey: WidgetTimelineLogic.localCalendarDayKey(for: now), privacyPolicy: .default, onThisDay: [item], latestFromPartner: partner)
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
        completion(context.isPreview ? MomentsWidgetDataLoader.placeholderEntry() : MomentsWidgetDataLoader.loadEntry(for: context.family))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<MomentsWidgetEntry>) -> Void) {
        let now = Date()
        completion(Timeline(entries: [MomentsWidgetDataLoader.loadEntry(for: context.family, at: now)], policy: .after(MomentsWidgetDataLoader.nextMidnight(after: now))))
    }
}

struct PartnerLatestTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> MomentsWidgetEntry { MomentsWidgetDataLoader.placeholderEntry() }
    func getSnapshot(in context: Context, completion: @escaping (MomentsWidgetEntry) -> Void) {
        completion(context.isPreview ? MomentsWidgetDataLoader.placeholderEntry() : MomentsWidgetDataLoader.loadEntry(for: context.family))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<MomentsWidgetEntry>) -> Void) {
        let now = Date()
        completion(Timeline(entries: [MomentsWidgetDataLoader.loadEntry(for: context.family, at: now)], policy: .after(WidgetTimelineLogic.partnerRefreshDate(after: now))))
    }
}
