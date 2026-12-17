import Foundation
import Testing
@testable import MomentsCore

struct WidgetTimelineLogicTests {
    @Test func macEntitlementGuardRejectsUnsignedAndAllowsEntitled() {
        #expect(WidgetTimelineLogic.resolveWidgetAppGroupID(
            infoPlistValue: WidgetAppGroupChannel.productionGroupID,
            bundleIdentifier: "com.momentsphotomemory.Moments.MacWidgets",
            isMacOS: true,
            entitlementCheck: { _ in false }
        ) == nil)

        #expect(WidgetTimelineLogic.resolveWidgetAppGroupID(
            infoPlistValue: WidgetAppGroupChannel.productionGroupID,
            bundleIdentifier: "com.momentsphotomemory.Moments.MacWidgets",
            isMacOS: true,
            entitlementCheck: { $0 == WidgetAppGroupChannel.productionGroupID }
        ) == WidgetAppGroupChannel.productionGroupID)

        // iOS uses strict Info.plist gating (empty/unexpanded degrades to nil without touching container).
        #expect(WidgetTimelineLogic.resolveWidgetAppGroupID(
            infoPlistValue: "",
            bundleIdentifier: "com.momentsphotomemory.Moments.dev.PhoneWidgets",
            isMacOS: false,
            entitlementCheck: { _ in true }
        ) == nil)
        #expect(WidgetTimelineLogic.resolveWidgetAppGroupID(
            infoPlistValue: WidgetAppGroupChannel.productionGroupID,
            bundleIdentifier: "com.momentsphotomemory.Moments.PhoneWidgets",
            isMacOS: false,
            entitlementCheck: { _ in false }
        ) == WidgetAppGroupChannel.productionGroupID)
    }

    @Test func lockScreenSkipsFullSnapshotForCircularAndAlwaysHideRectangular() {
        #expect(WidgetTimelineLogic.shouldLoadFullSnapshot(
            isCircularAccessory: true, isRectangularAccessory: false, alwaysHideLockScreen: false
        ) == false)
        #expect(WidgetTimelineLogic.shouldLoadFullSnapshot(
            isCircularAccessory: false, isRectangularAccessory: true, alwaysHideLockScreen: true
        ) == false)
        #expect(WidgetTimelineLogic.shouldLoadFullSnapshot(
            isCircularAccessory: false, isRectangularAccessory: true, alwaysHideLockScreen: false
        ) == true)
        #expect(WidgetTimelineLogic.shouldLoadFullSnapshot(
            isCircularAccessory: false, isRectangularAccessory: false, alwaysHideLockScreen: true
        ) == true)
    }

    @Test func smallWidgetRedactsWhenSystemRedactedOrStandByAlwaysHide() {
        #expect(WidgetTimelineLogic.shouldRedactSmallWidget(
            isSystemRedacted: true, showsContainerBackground: true, alwaysHideLockScreen: false
        ) == true)
        #expect(WidgetTimelineLogic.shouldRedactSmallWidget(
            isSystemRedacted: false, showsContainerBackground: false, alwaysHideLockScreen: true
        ) == true)
        #expect(WidgetTimelineLogic.shouldRedactSmallWidget(
            isSystemRedacted: false, showsContainerBackground: true, alwaysHideLockScreen: true
        ) == false)
        #expect(WidgetTimelineLogic.shouldRedactSmallWidget(
            isSystemRedacted: false, showsContainerBackground: false, alwaysHideLockScreen: false
        ) == false)
    }

    @Test func midnightProjectionClearsStaleOnThisDayWhilePreservingPartnerLatest() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let dec17 = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 0, minute: 5))!
        let dec16 = cal.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 23, minute: 55))!

        let otd = WidgetOnThisDayItem(
            id: "otd-1", photoID: "p-1", year: 2024, yearsAgo: 2,
            placeTitle: "Kyoto", coarseCity: "Kyoto", dateDisplay: "2024-12-16"
        )
        let partner = WidgetPartnerMomentItem(
            id: "pm-1", photoID: "p-2", authorInitial: "S",
            partnerDisplayName: "Sora", memorySnippet: "Quiet morning", writtenAt: dec16
        )
        let stale = WidgetSnapshot(
            generatedAt: dec16, calendarDayKey: "2026-12-16",
            onThisDay: [otd], latestFromPartner: partner
        )
        let staleRedacted = stale.lockScreenRedacted()

        // Same day keeps both On This Day and latestFromPartner.
        let sameDay = WidgetTimelineLogic.projectForDay(snapshot: stale, redacted: staleRedacted, now: dec16, calendar: cal)
        #expect(sameDay.snapshot?.onThisDay.count == 1)
        #expect(sameDay.redacted?.onThisDay?.coarseCity == "Kyoto")
        #expect(sameDay.snapshot?.latestFromPartner?.id == "pm-1")

        // After midnight drops stale On This Day to empty state while keeping partner's latest memory.
        let afterMidnight = WidgetTimelineLogic.projectForDay(snapshot: stale, redacted: staleRedacted, now: dec17, calendar: cal)
        #expect(afterMidnight.snapshot?.onThisDay.isEmpty == true)
        #expect(afterMidnight.redacted?.onThisDay == nil)
        #expect(afterMidnight.snapshot?.latestFromPartner?.id == "pm-1")
        #expect(afterMidnight.redacted?.latestFromPartner?.hasNewMemory == true)
    }

    @Test func partnerRefreshBudgetStaysWellBelowAppleDailyLimit() {
        let now = Date(timeIntervalSince1970: 1_765_880_000)
        let next = WidgetTimelineLogic.partnerRefreshDate(after: now)
        let interval = next.timeIntervalSince(now)
        #expect(interval >= 4 * 3600)
        #expect(86400 / interval <= 6)
    }

    @Test func lockScreenOnThisDaySubtitleOmitsDuplicatePrefixAndEmptyCity() {
        #expect(WidgetTimelineLogic.lockScreenOnThisDaySubtitle(agoLabel: "2 years ago", coarseCity: "Kyoto") == "2 years ago · Kyoto")
        #expect(WidgetTimelineLogic.lockScreenOnThisDaySubtitle(agoLabel: "1 year ago", coarseCity: "   ") == "1 year ago")
        #expect(WidgetTimelineLogic.lockScreenOnThisDaySubtitle(agoLabel: "1 year ago", coarseCity: nil) == "1 year ago")
    }

    @Test func emptyPartnerDisplayNameFallsBackCleanly() {
        #expect(WidgetTimelineLogic.resolvedPartnerDisplayName("", fallback: "Your partner") == "Your partner")
        #expect(WidgetTimelineLogic.resolvedPartnerDisplayName("   \n ", fallback: "Your partner") == "Your partner")
        #expect(WidgetTimelineLogic.resolvedPartnerDisplayName("  Sora ", fallback: "Your partner") == "Sora")
    }
}
