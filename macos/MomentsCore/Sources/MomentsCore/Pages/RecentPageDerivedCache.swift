import Foundation

/// Exact version token for the unified iPhone `MediaItem` badge + local/cloud
/// identifier index. Moves only when media rows change, never on unrelated
/// memory/comment/favorite/draft saves.
public struct RecentMediaIndexVersion: Equatable, Hashable, Sendable {
    public let serial: Int
    public let photoPlaceRevision: Int
    public let liveItemsGeneration: Int
    public let mediaSaveGeneration: Int

    public init(
        serial: Int,
        photoPlaceRevision: Int,
        liveItemsGeneration: Int,
        mediaSaveGeneration: Int
    ) {
        self.serial = serial
        self.photoPlaceRevision = photoPlaceRevision
        self.liveItemsGeneration = liveItemsGeneration
        self.mediaSaveGeneration = mediaSaveGeneration
    }
}

/// Exact version token for synced memory dates and comments read by `RecentPage`.
public struct RecentActionsActivityVersion: Equatable, Hashable, Sendable {
    public let commentsRevision: Int
    public let writtenTextRevision: Int
    public let chapterSourcesRevision: Int
    public let saveGeneration: Int

    public init(
        commentsRevision: Int,
        writtenTextRevision: Int,
        chapterSourcesRevision: Int,
        saveGeneration: Int
    ) {
        self.commentsRevision = commentsRevision
        self.writtenTextRevision = writtenTextRevision
        self.chapterSourcesRevision = chapterSourcesRevision
        self.saveGeneration = saveGeneration
    }
}

/// Exact version token for synced partner-activity read IDs read by `RecentPage`.
public struct RecentActionsReadStateVersion: Equatable, Hashable, Sendable {
    public let writtenTextRevision: Int
    public let recentSyncRevision: Int
    public let saveGeneration: Int

    public init(
        writtenTextRevision: Int,
        recentSyncRevision: Int,
        saveGeneration: Int
    ) {
        self.writtenTextRevision = writtenTextRevision
        self.recentSyncRevision = recentSyncRevision
        self.saveGeneration = saveGeneration
    }
}

/// Exact version token for synced day memories and pre-import photo drafts read
/// by `RecentPage`'s stage-2 day grouping.
public struct RecentActionsDayDraftVersion: Equatable, Hashable, Sendable {
    public let writtenTextRevision: Int
    public let chapterSourcesRevision: Int
    public let recentSyncRevision: Int
    public let saveGeneration: Int

    public init(
        writtenTextRevision: Int,
        chapterSourcesRevision: Int,
        recentSyncRevision: Int,
        saveGeneration: Int
    ) {
        self.writtenTextRevision = writtenTextRevision
        self.chapterSourcesRevision = chapterSourcesRevision
        self.recentSyncRevision = recentSyncRevision
        self.saveGeneration = saveGeneration
    }
}

/// Invalidation key for `RecentPage`'s projected shelf/activity/media-link inputs.
public struct RecentPageInputsCacheKey: Equatable, Hashable, Sendable {
    public let shelfRevision: Int
    public let cardCount: Int
    public let activityVersion: RecentActionsActivityVersion
    public let mediaIndexVersion: RecentMediaIndexVersion
    public let partnerBindingCount: Int

    public init(
        shelfRevision: Int,
        cardCount: Int,
        activityVersion: RecentActionsActivityVersion,
        mediaIndexVersion: RecentMediaIndexVersion,
        partnerBindingCount: Int
    ) {
        self.shelfRevision = shelfRevision
        self.cardCount = cardCount
        self.activityVersion = activityVersion
        self.mediaIndexVersion = mediaIndexVersion
        self.partnerBindingCount = partnerBindingCount
    }
}

/// Invalidation key for `RecentFeed.build(...)` derived from cached inputs and
/// merged read state.
public struct RecentPageFeedCacheKey: Equatable, Hashable, Sendable {
    public let inputsVersion: Int
    public let dayMemoryStoreRevision: Int
    public let readStateVersion: RecentActionsReadStateVersion

    public init(
        inputsVersion: Int,
        dayMemoryStoreRevision: Int,
        readStateVersion: RecentActionsReadStateVersion
    ) {
        self.inputsVersion = inputsVersion
        self.dayMemoryStoreRevision = dayMemoryStoreRevision
        self.readStateVersion = readStateVersion
    }
}

/// Invalidation key for stage-2 day groups and per-photo media badges on `RecentPage`.
public struct RecentPageDayGroupsCacheKey<AssetsKey: Equatable & Sendable>: Equatable, Sendable {
    public let inputsVersion: Int
    public let isActive: Bool
    public let authorization: RecentPhotoAuthorization
    public let assetsKey: AssetsKey
    public let dayMemoryStoreRevision: Int
    public let dayDraftVersion: RecentActionsDayDraftVersion
    public let peopleRevision: Int
    public let selectedPersonID: String?
    public let calendarKey: MomentsGridCalendarKey

    public init(
        inputsVersion: Int,
        isActive: Bool,
        authorization: RecentPhotoAuthorization,
        assetsKey: AssetsKey,
        dayMemoryStoreRevision: Int,
        dayDraftVersion: RecentActionsDayDraftVersion,
        peopleRevision: Int,
        selectedPersonID: String?,
        calendarKey: MomentsGridCalendarKey
    ) {
        self.inputsVersion = inputsVersion
        self.isActive = isActive
        self.authorization = authorization
        self.assetsKey = assetsKey
        self.dayMemoryStoreRevision = dayMemoryStoreRevision
        self.dayDraftVersion = dayDraftVersion
        self.peopleRevision = peopleRevision
        self.selectedPersonID = selectedPersonID
        self.calendarKey = calendarKey
    }
}

/// Layered version-keyed cache for `RecentPage`'s three derived stages:
/// 1. `inputs` (shelf chapters, partner activities, media-link lookup tables)
/// 2. `feed` (`RecentFeed.build`)
/// 3. `dayGroups` (stage-2 day collages, writer dots, video/Live Photo sets)
///
/// Reuses cached results across unrelated SwiftUI body evaluations (sheet
/// presentations, partner name updates, loading toggles) and isolates person
/// filter switches so `inputs` and `feed` do not rebuild when only
/// `selectedPersonID` changes.
public final class RecentPageDerivedCache<Inputs, Feed, DayGroups, AssetsKey: Equatable & Sendable> {
    private var lastInputsKey: RecentPageInputsCacheKey?
    private var cachedInputs: Inputs?
    public private(set) var inputsVersion = 0
    public private(set) var inputsComputeCount = 0
    public private(set) var inputsHitCount = 0

    private var lastFeedKey: RecentPageFeedCacheKey?
    private var cachedFeed: Feed?
    public private(set) var feedComputeCount = 0
    public private(set) var feedHitCount = 0

    private var lastDayGroupsKey: RecentPageDayGroupsCacheKey<AssetsKey>?
    private var cachedDayGroups: DayGroups?
    public private(set) var dayGroupsComputeCount = 0
    public private(set) var dayGroupsHitCount = 0

    public init() {}

    public func inputs(
        for key: RecentPageInputsCacheKey,
        compute: () -> Inputs
    ) -> (value: Inputs, version: Int) {
        if lastInputsKey == key, let cachedInputs {
            inputsHitCount += 1
            return (cachedInputs, inputsVersion)
        }
        let built: Inputs = compute()
        lastInputsKey = key
        cachedInputs = built
        inputsVersion += 1
        inputsComputeCount += 1
        return (built, inputsVersion)
    }

    public func feed(
        for key: RecentPageFeedCacheKey,
        compute: () -> Feed
    ) -> Feed {
        if lastFeedKey == key, let cachedFeed {
            feedHitCount += 1
            return cachedFeed
        }
        let built: Feed = compute()
        lastFeedKey = key
        cachedFeed = built
        feedComputeCount += 1
        return built
    }

    public func dayGroups(
        for key: RecentPageDayGroupsCacheKey<AssetsKey>,
        compute: () -> DayGroups
    ) -> DayGroups {
        if lastDayGroupsKey == key, let cachedDayGroups {
            dayGroupsHitCount += 1
            return cachedDayGroups
        }
        let built: DayGroups = compute()
        lastDayGroupsKey = key
        cachedDayGroups = built
        dayGroupsComputeCount += 1
        return built
    }

    public func invalidate() {
        lastInputsKey = nil
        cachedInputs = nil
        lastFeedKey = nil
        cachedFeed = nil
        lastDayGroupsKey = nil
        cachedDayGroups = nil
    }
}
