import Foundation
import MomentsCore
import SwiftData

/// Centralised visibility and display rules for the Mac light daily feed inside
/// `MacRecentView` (S6-Mac / X3). Keeping show-conditions in one struct makes
/// any future rule change a one-line edit.
enum MacDailyFeedPolicy {
    struct Rules: Equatable, Hashable, Sendable {
        let showsSectionWhenFlagEnabledAndEmptyWithCircles: Bool
        let collapsedReplyLimit: Int
        let maxVisibleMoments: Int

        init(showsSectionWhenFlagEnabledAndEmptyWithCircles: Bool = true, collapsedReplyLimit: Int = 3, maxVisibleMoments: Int = 30) {
            self.showsSectionWhenFlagEnabledAndEmptyWithCircles = showsSectionWhenFlagEnabledAndEmptyWithCircles
            self.collapsedReplyLimit = collapsedReplyLimit
            self.maxVisibleMoments = maxVisibleMoments
        }

        static let current = Rules()
    }

    static func showsDailyFeedSection(
        isDailyCirclesEnabled: Bool, hasMoments: Bool, hasCircles: Bool, isSharingActive: Bool, rules: Rules = .current
    ) -> Bool {
        guard isDailyCirclesEnabled else { return false }
        return hasMoments || (rules.showsSectionWhenFlagEnabledAndEmptyWithCircles && (hasCircles || isSharingActive))
    }
}

enum MacDailyCircleFilter: Hashable, Sendable {
    case couple, circle(id: String), all

    var accessibilitySuffix: String {
        switch self {
        case .couple: return "couple"
        case .circle(let id): return "circle.\(id)"
        case .all: return "all"
        }
    }
}

struct MacDailyCircleMember: Identifiable, Equatable, Hashable, Sendable {
    let accountID: String, displayName: String, isOwner: Bool, isLocalUser: Bool
    var id: String { accountID }
}

struct MacDailyCircleSummary: Identifiable, Equatable, Hashable, Sendable {
    let id: String, name: String, isOwner: Bool, isSharedDatabase: Bool
    let members: [MacDailyCircleMember], momentCount: Int, latestActivityAt: Date
}

struct MacDailyReplyItem: Identifiable, Equatable, Hashable, Sendable {
    let id: String, authorAccountID: String, authorName: String, isOwn: Bool, text: String, createdAt: Date
}

struct MacDailyCardItem: Identifiable, Equatable, Hashable, Sendable {
    let id: String, circleID: String, circleName: String, isCoupleCircle: Bool
    let authorAccountID: String, authorName: String, isOwn: Bool
    let captureDate: Date?, createdAt: Date, placeName: String?, remarkText: String
    let isLikedByMe: Bool, likeCount: Int, replies: [MacDailyReplyItem]
    let promotedMediaID: String?, promotedTripID: String?, promotedTripName: String?

    var isPromoted: Bool { promotedMediaID != nil && promotedTripID != nil }
    var canPromote: Bool { isOwn && !isPromoted }
    var displayDate: Date { captureDate ?? createdAt }
}

struct MacDailyFeedSnapshot: Equatable, Sendable {
    struct FilterPill: Equatable, Hashable, Sendable { let filter: MacDailyCircleFilter; let title: String }
    let circles: [MacDailyCircleSummary]
    let filterPills: [FilterPill]
    let allCards: [MacDailyCardItem]

    func filteredCards(for filter: MacDailyCircleFilter, limit: Int = MacDailyFeedPolicy.Rules.current.maxVisibleMoments) -> [MacDailyCardItem] {
        let matching: [MacDailyCardItem] = switch filter {
        case .all: allCards
        case .couple: allCards.filter(\.isCoupleCircle)
        case .circle(let id): allCards.filter { $0.circleID == id }
        }
        return Array(matching.prefix(max(0, limit)))
    }

    static func build(
        moments: [DailyMoment], circles: [DailyCircle], replies: [DailyReply], reactions: [DailyReaction],
        tripNamesByID: [String: String], myName: String, partnerName: String,
        justUsTitle: String = String(localized: "Just us", table: "Recent"),
        allTitle: String = String(localized: "All"),
        memberFallbackTitle: String = String(localized: "Member", table: "Recent")
    ) -> MacDailyFeedSnapshot {
        let activeMoments = moments.filter { $0.deletedAt == nil }
        let circlesByID = Dictionary(circles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let memberNamesByCircle = Dictionary(circles.map { ($0.id, CircleMemberMap.decodeMemberNames($0.memberNamesJSON)) }, uniquingKeysWith: { first, _ in first })
        let repliesByMoment = Dictionary(grouping: replies, by: \.dailyMomentID)
        let reactionsByMoment = Dictionary(grouping: reactions.filter(\.isLiked), by: \.dailyMomentID)

        var countByCircle: [String: Int] = [:], latestByCircle: [String: Date] = [:]
        for m in activeMoments {
            countByCircle[m.circleID, default: 0] += 1
            if let existing = latestByCircle[m.circleID] {
                if existing < m.createdAt { latestByCircle[m.circleID] = m.createdAt }
            } else {
                latestByCircle[m.circleID] = m.createdAt
            }
        }

        func authorName(accountID: String, stored: String, circleID: String) -> String {
            if AuthorNames.isLocal(accountID) { return AuthorNames.label(isOwn: true, myName: myName, partnerName: partnerName) }
            if let mapped = trimmed(memberNamesByCircle[circleID]?[accountID]) { return mapped }
            if let fallback = trimmed(stored) { return fallback }
            if circleID == SyncModelCoding.coupleCircleID { return AuthorNames.label(isOwn: false, myName: myName, partnerName: partnerName) }
            return memberFallbackTitle
        }

        let sortedCircles = circles.filter { $0.id != SyncModelCoding.coupleCircleID }.map { circle -> MacDailyCircleSummary in
            let members = (memberNamesByCircle[circle.id] ?? [:]).map { accountID, name -> MacDailyCircleMember in
                let isLocal = AuthorNames.isLocal(accountID) || accountID == SyncAccountMap.localAlias
                let isOwner = accountID == circle.ownerAccountID || (isLocal && !circle.isSharedDatabase)
                return MacDailyCircleMember(accountID: accountID, displayName: name, isOwner: isOwner, isLocalUser: isLocal)
            }.sorted { lhs, rhs in
                if lhs.isOwner != rhs.isOwner { return lhs.isOwner }
                let l = lhs.displayName.lowercased(), r = rhs.displayName.lowercased()
                return l != r ? l < r : lhs.accountID < rhs.accountID
            }
            return MacDailyCircleSummary(
                id: circle.id, name: trimmed(circle.name) ?? memberFallbackTitle,
                isOwner: !circle.isSharedDatabase, isSharedDatabase: circle.isSharedDatabase,
                members: members, momentCount: countByCircle[circle.id, default: 0],
                latestActivityAt: latestByCircle[circle.id] ?? circle.lastSentAt ?? circle.updatedAt
            )
        }.sorted { lhs, rhs in
            if lhs.latestActivityAt != rhs.latestActivityAt { return rhs.latestActivityAt < lhs.latestActivityAt }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        var pills = [FilterPill(filter: .couple, title: justUsTitle)]
        pills += sortedCircles.map { FilterPill(filter: .circle(id: $0.id), title: $0.name) }
        pills.append(FilterPill(filter: .all, title: allTitle))

        let cards = activeMoments.map { m -> MacDailyCardItem in
            let isCouple = m.circleID == SyncModelCoding.coupleCircleID || m.circleID.isEmpty
            let circleName = isCouple ? justUsTitle : (trimmed(circlesByID[m.circleID]?.name) ?? justUsTitle)
            let momentReplies = (repliesByMoment[m.id] ?? []).sorted {
                $0.createdAt != $1.createdAt ? $0.createdAt < $1.createdAt : $0.id < $1.id
            }.map {
                MacDailyReplyItem(
                    id: $0.id, authorAccountID: $0.authorAccountID,
                    authorName: authorName(accountID: $0.authorAccountID, stored: $0.authorDisplayName, circleID: m.circleID),
                    isOwn: AuthorNames.isLocal($0.authorAccountID), text: $0.text, createdAt: $0.createdAt
                )
            }
            let activeLikes = reactionsByMoment[m.id] ?? []
            return MacDailyCardItem(
                id: m.id, circleID: m.circleID, circleName: circleName, isCoupleCircle: isCouple,
                authorAccountID: m.authorAccountID,
                authorName: authorName(accountID: m.authorAccountID, stored: m.authorDisplayName, circleID: m.circleID),
                isOwn: DailyPromotionService.canPromote(moment: m),
                captureDate: m.captureDate, createdAt: m.createdAt,
                placeName: trimmed(m.aiPlaceName) ?? trimmed(m.placeName), remarkText: m.remarkText,
                isLikedByMe: activeLikes.contains { AuthorNames.isLocal($0.accountID) },
                likeCount: activeLikes.count, replies: momentReplies,
                promotedMediaID: m.promotedMediaID, promotedTripID: m.promotedTripID,
                promotedTripName: m.promotedTripID.flatMap { tripNamesByID[$0] }
            )
        }.sorted { $0.createdAt != $1.createdAt ? $1.createdAt < $0.createdAt : $0.id < $1.id }

        return MacDailyFeedSnapshot(circles: sortedCircles, filterPills: pills, allCards: cards)
    }

    private static func trimmed(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
}

/// SwiftData write helpers for Mac daily feed likes, replies, and one-tap chapter promotion.
@MainActor
enum MacDailyFeedActions {
    @discardableResult
    static func toggleLike(
        momentID: String,
        in context: ModelContext,
        now: Date = .now,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled,
        reactionLookup: (String, String, ModelContext) throws -> DailyReaction? = { id, accountID, ctx in
            try DailyReaction.lookup(dailyMomentID: id, accountID: accountID, in: ctx)
        }
    ) -> Bool {
        guard dailyCirclesEnabled, !momentID.isEmpty else { return false }
        let moment: DailyMoment?
        do {
            moment = try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == momentID }, in: context)
        } catch {
            return false
        }
        guard let moment, moment.deletedAt == nil else { return false }
        let existing: DailyReaction?
        do {
            existing = try reactionLookup(momentID, MomentsAccount.localID, context)
        } catch {
            return false
        }
        if let existing {
            existing.isLiked.toggle(); existing.changedAt = .edited(after: existing.changedAt, now: now)
            return context.saveOrReport()
        }
        context.insert(DailyReaction(dailyMomentID: momentID, accountID: MomentsAccount.localID, isLiked: true, changedAt: now))
        return context.saveOrReport()
    }

    @discardableResult
    static func addReply(
        momentID: String,
        text: String,
        myName: String,
        in context: ModelContext,
        now: Date = .now,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled
    ) -> DailyReply? {
        guard dailyCirclesEnabled, !momentID.isEmpty else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let moment: DailyMoment?
        do {
            moment = try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == momentID }, in: context)
        } catch {
            return nil
        }
        guard let moment, moment.deletedAt == nil else { return nil }
        let displayName = AuthorNames.label(isOwn: true, myName: myName, partnerName: "")
        let reply = DailyReply(
            dailyMomentID: momentID, authorAccountID: MomentsAccount.localID,
            authorDisplayName: displayName,
            text: trimmed, createdAt: now, updatedAt: now
        )
        context.insert(reply)
        guard context.saveOrReport() else {
            // The words stay in the field to send again; left here, a later
            // save would send them a second time.
            context.delete(reply)
            return nil
        }
        return reply
    }

    @discardableResult
    static func quickPromoteOwn(
        momentID: String, sharingScope: SharingScope, in context: ModelContext,
        previews: SharedPreviewFiles? = SharedPreviewFiles.standard,
        fallbackChapterName: String = String(localized: "Chapter"),
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled
    ) throws -> DailyPromotionResult {
        guard let moment = try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == momentID }, in: context) else {
            throw DailyPromotionError.momentNotFound
        }
        let recs = try DailyPromotionService.recommendedChapters(
            for: moment, sharingScope: sharingScope, in: context, dailyCirclesEnabled: dailyCirclesEnabled
        )
        let target: DailyPromotionTarget = recs.first.map { .existingChapter(tripID: $0.tripID) } ?? .newChapter(
            name: [moment.aiPlaceName, moment.placeName].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first(where: { !$0.isEmpty }) ?? fallbackChapterName
        )
        return try DailyPromotionService.promote(momentID: momentID, to: target, in: context, previews: previews, dailyCirclesEnabled: dailyCirclesEnabled)
    }
}
