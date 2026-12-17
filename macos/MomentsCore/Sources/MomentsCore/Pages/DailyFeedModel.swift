import Foundation

/// Active circle filter on the Daily feed page (`All`, `Us`, or a specific circle).
public enum DailyFeedFilter: Equatable, Hashable, Sendable {
    case all, couple, circle(id: String)
}

/// Pure circle descriptor consumed by `DailyFeedModel`.
public struct DailyFeedCircleInfo: Identifiable, Equatable, Hashable, Sendable {
    public let id: String, name: String, isCouple: Bool, lastReadAt: Date?
    public init(id: String, name: String, isCouple: Bool = false, lastReadAt: Date? = nil) {
        self.id = id; self.name = name; self.isCouple = isCouple; self.lastReadAt = lastReadAt
    }
}

/// Minimal pure projection of one daily moment for filtering, unread counts, and preview selection.
public struct DailyFeedItemSummary: Identifiable, Equatable, Hashable, Sendable {
    public let id: String, circleID: String, isCoupleCircle: Bool, isOwn: Bool
    public let createdAt: Date, displayDate: Date
    public init(id: String, circleID: String, isCoupleCircle: Bool, isOwn: Bool, createdAt: Date, displayDate: Date) {
        self.id = id; self.circleID = circleID; self.isCoupleCircle = isCoupleCircle
        self.isOwn = isOwn; self.createdAt = createdAt; self.displayDate = displayDate
    }
}

/// One pill in the horizontal circle filter bar of `DailyFeedPage`.
public struct DailyFeedFilterChip: Identifiable, Equatable, Hashable, Sendable {
    public let filter: DailyFeedFilter, circleName: String?, unreadCount: Int
    public var id: String {
        switch filter {
        case .all: "all"
        case .couple: "couple"
        case .circle(let id): "circle.\(id)"
        }
    }
    public init(filter: DailyFeedFilter, circleName: String? = nil, unreadCount: Int = 0) {
        self.filter = filter; self.circleName = circleName; self.unreadCount = unreadCount
    }
}

/// Top preview card summary shown on the Recent tab (up to 2 newest items + unread badge).
public struct DailyFeedPreview: Equatable, Hashable, Sendable {
    public let itemIDs: [String], unreadCount: Int, totalCount: Int
    public var hasUnread: Bool { unreadCount > 0 }
    public var isEmpty: Bool { itemIDs.isEmpty }
    public init(itemIDs: [String], unreadCount: Int, totalCount: Int) {
        self.itemIDs = itemIDs; self.unreadCount = unreadCount; self.totalCount = totalCount
    }
}

/// Pure, Linux-testable rules for the iPhone (and Mac) Daily feed.
public enum DailyFeedModel {
    public static let coupleCircleID = "__couple__"
    public static let maxPreviewCount = 2

    public static func isUnread(_ item: DailyFeedItemSummary, lastReadByCircleID: [String: Date], readMomentIDs: Set<String>) -> Bool {
        guard !item.isOwn, !readMomentIDs.contains(item.id) else { return false }
        let readKey = item.isCoupleCircle ? coupleCircleID : item.circleID
        return lastReadByCircleID[readKey].map { item.createdAt > $0 } ?? true
    }

    public static func matches(_ item: DailyFeedItemSummary, filter: DailyFeedFilter) -> Bool {
        switch filter {
        case .all: true
        case .couple: item.isCoupleCircle
        case .circle(let id): !item.isCoupleCircle && item.circleID == id
        }
    }

    public static func filtered<T>(_ items: [T], by filter: DailyFeedFilter, summary: (T) -> DailyFeedItemSummary) -> [T] {
        let matching = filter == .all ? items : items.filter { matches(summary($0), filter: filter) }
        return orderedNewestFirst(matching, summary: summary)
    }

    public static func orderedNewestFirst(_ items: [DailyFeedItemSummary]) -> [DailyFeedItemSummary] {
        orderedNewestFirst(items) { $0 }
    }

    public static func orderedNewestFirst<T>(_ items: [T], summary: (T) -> DailyFeedItemSummary) -> [T] {
        items.sorted { lhs, rhs in
            let l = summary(lhs), r = summary(rhs)
            if l.createdAt != r.createdAt { return l.createdAt > r.createdAt }
            if l.displayDate != r.displayDate { return l.displayDate > r.displayDate }
            return l.id < r.id
        }
    }

    public static func preview(
        items: [DailyFeedItemSummary], lastReadByCircleID: [String: Date],
        readMomentIDs: Set<String>, limit: Int = maxPreviewCount
    ) -> DailyFeedPreview {
        let sorted = orderedNewestFirst(items)
        let unread = sorted.filter { isUnread($0, lastReadByCircleID: lastReadByCircleID, readMomentIDs: readMomentIDs) }.count
        return DailyFeedPreview(itemIDs: Array(sorted.prefix(max(0, limit)).map(\.id)), unreadCount: unread, totalCount: sorted.count)
    }

    public static func chips(
        items: [DailyFeedItemSummary], circles: [DailyFeedCircleInfo],
        lastReadByCircleID: [String: Date], readMomentIDs: Set<String>
    ) -> [DailyFeedFilterChip] {
        var unreadTotal = 0, coupleUnread = 0, hasCouple = circles.contains(where: \.isCouple)
        var unreadByCircle: [String: Int] = [:], latestByCircle: [String: Date] = [:]

        for item in items {
            let unread = isUnread(item, lastReadByCircleID: lastReadByCircleID, readMomentIDs: readMomentIDs)
            if unread { unreadTotal += 1 }
            if item.isCoupleCircle {
                hasCouple = true
                if unread { coupleUnread += 1 }
            } else if !item.circleID.isEmpty {
                if unread { unreadByCircle[item.circleID, default: 0] += 1 }
                if let cur = latestByCircle[item.circleID] {
                    if item.createdAt > cur { latestByCircle[item.circleID] = item.createdAt }
                } else { latestByCircle[item.circleID] = item.createdAt }
            }
        }

        var result = [DailyFeedFilterChip(filter: .all, unreadCount: unreadTotal)]
        if hasCouple { result.append(DailyFeedFilterChip(filter: .couple, unreadCount: coupleUnread)) }

        var seen: Set<String> = []
        var extra = circles.filter { !$0.isCouple && !$0.id.isEmpty && seen.insert($0.id).inserted }
        for id in latestByCircle.keys where seen.insert(id).inserted {
            extra.append(DailyFeedCircleInfo(id: id, name: id))
        }
        extra.sort { lhs, rhs in
            let l = latestByCircle[lhs.id] ?? .distantPast, r = latestByCircle[rhs.id] ?? .distantPast
            if l != r { return l > r }
            let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return lhs.id < rhs.id
        }
        return result + extra.map { DailyFeedFilterChip(filter: .circle(id: $0.id), circleName: $0.name, unreadCount: unreadByCircle[$0.id] ?? 0) }
    }
}
