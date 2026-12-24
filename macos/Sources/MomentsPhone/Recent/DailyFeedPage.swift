import MomentsCore
import SwiftUI

/// Pure display helpers shared by `RecentDailyPreviewSectionView` and `DailyFeedPage`.
enum DailyFeedDisplay {
    static func authorName(for moment: PhoneDailyMoment, myName: String, partnerName: String) -> String {
        if moment.isOwn { return myName.isEmpty ? String(localized: "Me") : myName }
        let raw = moment.authorDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? partnerName : raw
    }

    static func circleLabel(for moment: PhoneDailyMoment) -> String {
        if moment.isCoupleCircle { return String(localized: "Us", table: "Recent") }
        if let name = moment.circleName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        return moment.sourceRecipient == .onlyMe
            ? String(localized: "Only you", table: "Recent")
            : String(localized: "Daily", table: "Recent")
    }

    static func chipTitle(for chip: DailyFeedFilterChip) -> String {
        switch chip.filter {
        case .all: String(localized: "All")
        case .couple: String(localized: "Us", table: "Recent")
        case .circle: chip.circleName ?? String(localized: "Daily", table: "Recent")
        }
    }

    static func authorInitial(for name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? "·"
    }

    static let aiNotConfiguredMessage: String = PhoneTranslationGuidance.aiNotConfiguredMessage
    static let aiNotConfiguredActionTitle: String = PhoneTranslationGuidance.aiNotConfiguredActionTitle

    static func headerSubtitle(timestamp: String, placeName: String?, aiPlaceName: String?) -> String {
        guard let place = placeName, !place.isEmpty, place != aiPlaceName else { return timestamp }
        return "\(timestamp) · \(place)"
    }
}

/// Pure rules for `DailyFeedPage` unread clearing, deep-link scroll readiness,
/// incremental feed paging, and preview task keys (unit-tested directly).
enum DailyFeedStateRules {
    static let initialPageSize = 15
    static let pageIncrement = 15
    static let prefetchTailMargin = 4

    static func shouldMarkFilterReadOnSelect(_ filter: DailyFeedFilter) -> Bool {
        filter != .all
    }

    static func previewTaskKey(momentID: String, maxPixelSize: Int, hasCachedImage: Bool, revision: Int) -> String {
        hasCachedImage ? "\(momentID)|\(maxPixelSize)|cached" : "\(momentID)|\(maxPixelSize)|\(revision)"
    }

    static func resolvedPageLimit(currentLimit: Int, totalCount: Int, targetID: String?, orderedIDs: [String]) -> Int {
        guard totalCount > 0 else { return initialPageSize }
        var limit = min(max(currentLimit, initialPageSize), totalCount)
        if let targetID, let index = orderedIDs.firstIndex(of: targetID), index >= limit {
            limit = min(totalCount, index + 1)
        }
        return limit
    }

    static func expandedPageLimitIfNearTail(appearedID: String, displayedIDs: [String], totalCount: Int, currentLimit: Int) -> Int {
        guard displayedIDs.count < totalCount,
              let index = displayedIDs.firstIndex(of: appearedID),
              index >= max(0, displayedIDs.count - prefetchTailMargin) else {
            return currentLimit
        }
        return min(totalCount, max(currentLimit, displayedIDs.count) + pageIncrement)
    }

    static func scrollTargetReady(initialMomentID: String?, hasScrolled: Bool, displayedIDs: [String]) -> String? {
        guard !hasScrolled, let target = initialMomentID, displayedIDs.contains(target) else { return nil }
        return target
    }
}

/// The preview in exactly the space it is given. The photo lies in an overlay,
/// because a filling photo in a stack makes the stack as wide as itself.
struct DailyMomentPreviewSlot: View {
    let image: UIImage?

    var body: some View {
        Paper.well.overlay {
            if let image {
                Image(uiImage: image).resizable().scaledToFill().allowsHitTesting(false)
            } else {
                Image(systemName: "photo").font(.callout).foregroundStyle(Paper.muted.opacity(0.6))
                    .accessibilityHidden(true)
            }
        }
    }
}

/// Loads one daily moment's shared preview image off-main via `PhoneDailyStore`,
/// serving cached thumbnails synchronously on frame 0 and skipping re-decodes
/// across unrelated `daily.revision` bumps.
struct DailyMomentPreviewImage: View {
    let momentID: String
    let maxPixelSize: Int
    let cornerRadius: CGFloat

    @Environment(PhoneDailyStore.self) private var daily
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var slot = ThumbnailSlot<UIImage>()

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let exact = daily.cachedPreviewImage(for: momentID, maxPixelSize: maxPixelSize)
        let best = exact ?? daily.bestCachedPreviewImage(for: momentID)
        let displayed = slot.shown(for: momentID, exact: exact, best: best)
        let taskKey = DailyFeedStateRules.previewTaskKey(
            momentID: momentID, maxPixelSize: maxPixelSize,
            hasCachedImage: exact != nil, revision: daily.revision
        )
        DailyMomentPreviewSlot(image: displayed)
            .clipShape(shape)
            .accessibilityHidden(true)
            .task(id: taskKey) {
                let id = momentID
                if let exact {
                    slot.finish(id, loaded: exact)
                    return
                }
                slot.begin(id)
                guard let fetched = await daily.loadPreviewImage(for: id, maxPixelSize: maxPixelSize),
                      !Task.isCancelled else { return }
                withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) {
                    slot.finish(id, loaded: fetched)
                }
            }
    }
}

/// Full Daily feed pushed from the Recent tab's top preview card: horizontal
/// circle filter chips, warm-paper cards with `TranslatedTextBlock`, AI place
/// badge, replies preview, and promoted chapter link.
struct DailyFeedPage: View {
    var initialMomentID: String? = nil

    @Environment(PhoneDailyStore.self) private var daily
    @Environment(PhonePeople.self) private var people: PhonePeople?
    @Environment(PhoneRouter.self) private var router
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AuthorNames.myNameKey) private var storedMyName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var storedPartnerName = ""

    @State private var selectedFilter: DailyFeedFilter = .all
    @State private var pageLimit = DailyFeedStateRules.initialPageSize
    @State private var hasScrolledToInitial = false
    @State private var replyingMomentID: String?
    @State private var promotingMoment: PhoneDailyMoment?

    private var translationGlossary: TranslationGlossary {
        people?.translationGlossary(myName: storedMyName, partnerName: storedPartnerName)
            ?? PhoneTranslationGlossary.make(people: [], myName: storedMyName, partnerName: storedPartnerName)
    }

    var body: some View {
        let chips = daily.filterChips
        let visibleMoments = daily.filteredMoments(for: selectedFilter)
        let orderedIDs = visibleMoments.map(\.id)
        let effectiveLimit = DailyFeedStateRules.resolvedPageLimit(
            currentLimit: pageLimit, totalCount: visibleMoments.count,
            targetID: hasScrolledToInitial ? nil : initialMomentID, orderedIDs: orderedIDs
        )
        let displayedMoments = Array(visibleMoments.prefix(effectiveLimit))
        let displayedIDs = displayedMoments.map(\.id)
        let myName = AuthorNames.label(isOwn: true, myName: storedMyName, partnerName: storedPartnerName)
        let partnerName = AuthorNames.label(isOwn: false, myName: storedMyName, partnerName: storedPartnerName)
        let glossary = translationGlossary

        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if chips.count > 1 { filterChipStrip(chips) }
                    if displayedMoments.isEmpty {
                        PaperEmptyState(
                            symbol: "sparkles.rectangle.stack",
                            title: selectedFilter == .all
                                ? String(localized: "No daily shares yet", table: "Recent")
                                : String(localized: "No shares in this circle yet", table: "Recent"),
                            message: String(localized: "Photos you share from Recent will appear here, separate from your chapters.", table: "Recent")
                        )
                        .padding(.horizontal, PhoneMetrics.screenInset).padding(.top, 24)
                        .accessibilityIdentifier("daily.feed.empty")
                    } else {
                        LazyVStack(alignment: .leading, spacing: 16) {
                            ForEach(displayedMoments) { moment in
                                DailyFeedCardView(
                                    moment: moment, myName: myName, partnerName: partnerName,
                                    selfFace: people?.selfAvatarImage(), partnerFace: people?.partnerAvatarImage(),
                                    glossary: glossary,
                                    isReplying: replyingMomentID == moment.id,
                                    onToggleLike: { withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { _ = daily.toggleLike(momentID: moment.id) } },
                                    onBeginReply: {
                                        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                                            replyingMomentID = replyingMomentID == moment.id ? nil : moment.id
                                        }
                                    },
                                    onSendReply: { text in
                                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                                        guard !trimmed.isEmpty, daily.addReply(momentID: moment.id, text: trimmed, authorDisplayName: myName) != nil else { return false }
                                        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { replyingMomentID = nil }
                                        return true
                                    },
                                    onOpenPromotedChapter: { router.recentPath.append(.chapter($0)) },
                                    onPromote: { promotingMoment = moment }
                                )
                                .id(moment.id)
                                .onScrollVisibilityChange(threshold: 0.6) { isVisible in
                                    if isVisible, moment.isUnread { daily.markMomentRead(moment.id) }
                                }
                                .onAppear {
                                    let expanded = DailyFeedStateRules.expandedPageLimitIfNearTail(
                                        appearedID: moment.id, displayedIDs: displayedIDs,
                                        totalCount: visibleMoments.count, currentLimit: effectiveLimit
                                    )
                                    if expanded > pageLimit { pageLimit = expanded }
                                }
                            }
                        }
                        .padding(.horizontal, PhoneMetrics.screenInset)
                        .accessibilityIdentifier("daily.feed.list")
                    }
                }
                .padding(.top, 10).padding(.bottom, 32)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Paper.canvas.ignoresSafeArea())
            .task(id: "\(initialMomentID ?? "")|\(daily.revision)|\(effectiveLimit)|\(hasScrolledToInitial)") {
                if effectiveLimit > pageLimit {
                    pageLimit = effectiveLimit
                    return
                }
                guard let target = DailyFeedStateRules.scrollTargetReady(
                    initialMomentID: initialMomentID, hasScrolled: hasScrolledToInitial, displayedIDs: displayedIDs
                ) else { return }
                hasScrolledToInitial = true
                proxy.scrollTo(target, anchor: .top)
            }
            .onChange(of: selectedFilter) { _, next in
                pageLimit = DailyFeedStateRules.initialPageSize
                if DailyFeedStateRules.shouldMarkFilterReadOnSelect(next) { daily.markFilterRead(next) }
            }
        }
        .foregroundStyle(Paper.ink)
        .navigationTitle(String(localized: "Daily", table: "Recent"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("daily.feed.page")
        .sheet(item: $promotingMoment) { moment in
            DailyPromoteSheet(moment: moment)
        }
    }

    private func filterChipStrip(_ chips: [DailyFeedFilterChip]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(chips) { chip in
                    let isSelected = selectedFilter == chip.filter
                    let showsUnread = !isSelected && chip.unreadCount > 0
                    Button {
                        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { selectedFilter = chip.filter }
                    } label: {
                        HStack(spacing: 6) {
                            if showsUnread {
                                Circle().fill(Paper.accent).frame(width: 6, height: 6).accessibilityHidden(true)
                            }
                            Text(DailyFeedDisplay.chipTitle(for: chip)).font(.footnote.weight(.medium)).lineLimit(1)
                        }
                        .foregroundStyle(isSelected ? .white : Paper.ink)
                        .padding(.horizontal, 14).frame(minHeight: PhoneMetrics.chip)
                        .background(isSelected ? PhoneGlass.accentFill : Paper.well, in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(showsUnread ? "\(chip.unreadCount)" : "")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("daily.filter.\(chip.id)")
                }
            }
            .padding(.horizontal, PhoneMetrics.screenInset)
        }
        .accessibilityIdentifier("daily.filter.strip")
    }
}

private struct DailyFeedCardView: View {
    let moment: PhoneDailyMoment, myName: String, partnerName: String
    let selfFace: Image?, partnerFace: Image?, glossary: TranslationGlossary
    let isReplying: Bool
    let onToggleLike: () -> Void
    let onBeginReply: () -> Void
    let onSendReply: (String) -> Bool
    let onOpenPromotedChapter: (String) -> Void
    let onPromote: () -> Void

    var body: some View {
        let author = DailyFeedDisplay.authorName(for: moment, myName: myName, partnerName: partnerName)
        let timestamp = RecentDateFormat.string(for: moment.createdAt)
        let subtitle = DailyFeedDisplay.headerSubtitle(timestamp: timestamp, placeName: moment.placeName, aiPlaceName: moment.aiPlaceName)
        let badgeTint = moment.isCoupleCircle ? Paper.partner : Paper.positive

        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                authorAvatar(name: author)
                VStack(alignment: .leading, spacing: 2) {
                    Text(author).font(.subheadline.weight(.semibold)).foregroundStyle(Paper.ink).lineLimit(1)
                    Text(subtitle).font(.caption).monospacedDigit().foregroundStyle(Paper.muted).lineLimit(1)
                }
                Spacer(minLength: 8)
                Text(DailyFeedDisplay.circleLabel(for: moment))
                    .font(.caption2.weight(.medium)).foregroundStyle(badgeTint)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(badgeTint.opacity(0.12), in: Capsule()).lineLimit(1)
            }

            DailyMomentPreviewImage(momentID: moment.id, maxPixelSize: 960, cornerRadius: PhoneRadius.photo)
                .aspectRatio(4.0 / 3.0, contentMode: .fit).frame(maxWidth: .infinity)

            if !moment.remarkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                TranslatedTextBlock(
                    itemID: "daily-\(moment.id)", text: moment.remarkText,
                    author: moment.isOwn ? .own : .partner, glossary: glossary,
                    presentation: .expanded, font: PaperType.memory, foregroundStyle: Paper.ink, lineSpacing: 2,
                    translationContext: {
                        TranslationContext(
                            authorRoleDescription: moment.isCoupleCircle ? "partner daily share" : "friend daily share",
                            coarsePlaceName: moment.placeName
                        )
                    },
                    accessibilityIDPrefix: "daily.remark.\(moment.id)",
                    aiNotConfiguredMessage: DailyFeedDisplay.aiNotConfiguredMessage,
                    aiNotConfiguredActionTitle: DailyFeedDisplay.aiNotConfiguredActionTitle
                )
            }

            if let aiPlace = moment.aiPlaceName {
                HStack(spacing: 4) {
                    Image(systemName: "sparkles").font(.caption2).accessibilityHidden(true)
                    Text(aiPlace).font(.caption.weight(.medium)).lineLimit(1)
                }
                .foregroundStyle(Paper.accent).padding(.horizontal, 10).padding(.vertical, 5)
                .background(Paper.accent.opacity(0.10), in: Capsule())
            }

            if !moment.replies.isEmpty { repliesBlock }
            if isReplying { DailyInlineReplyComposer(momentID: moment.id, onSend: onSendReply) }
            footerRow
        }
        .phoneCard(padding: 14)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("daily.card.\(moment.id)")
    }

    @ViewBuilder
    private func authorAvatar(name: String) -> some View {
        if moment.isOwn, let selfFace { PhoneAvatar(face: selfFace, size: .chip) }
        else if !moment.isOwn && moment.isCoupleCircle, let partnerFace { PhoneAvatar(face: partnerFace, size: .chip) }
        else {
            let tint = moment.isOwn ? Paper.accent : (moment.isCoupleCircle ? Paper.partner : Paper.positive)
            Text(DailyFeedDisplay.authorInitial(for: name))
                .font(.caption.weight(.semibold)).foregroundStyle(.white)
                .frame(width: 28, height: 28).background(tint, in: Circle()).accessibilityHidden(true)
        }
    }

    private var repliesBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(moment.replies) { reply in
                let name = reply.isOwn ? myName : (reply.authorDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? partnerName : reply.authorDisplayName)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.caption.weight(.semibold)).foregroundStyle(reply.isOwn ? Paper.accent : Paper.partner)
                    TranslatedTextBlock(
                        itemID: "daily-reply-\(reply.id)", text: reply.text,
                        author: reply.isOwn ? .own : .partner, glossary: glossary,
                        presentation: .expanded, font: PaperType.comment, foregroundStyle: Paper.ink,
                        lineSpacing: 1,
                        translationContext: {
                            TranslationContext(
                                authorRoleDescription: moment.isCoupleCircle ? "partner daily reply" : "friend daily reply",
                                coarsePlaceName: moment.placeName
                            )
                        },
                        accessibilityIDPrefix: "daily.reply.\(reply.id)",
                        showsLanguagePackPrompt: false,
                        aiNotConfiguredMessage: DailyFeedDisplay.aiNotConfiguredMessage,
                        aiNotConfiguredActionTitle: DailyFeedDisplay.aiNotConfiguredActionTitle
                    )
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
        .background(Paper.well.opacity(0.65), in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
    }

    private var footerRow: some View {
        HStack(spacing: 14) {
            Button(action: onToggleLike) {
                HStack(spacing: 4) {
                    Image(systemName: moment.isLikedByMe ? "heart.fill" : "heart").font(.footnote)
                        .foregroundStyle(moment.isLikedByMe ? Paper.accent : Paper.muted).accessibilityHidden(true)
                    if moment.likeCount > 0 {
                        Text(verbatim: "\(moment.likeCount)").font(.caption.weight(.medium)).monospacedDigit()
                            .foregroundStyle(moment.isLikedByMe ? Paper.accent : Paper.muted)
                    } else {
                        Text("Like", tableName: "Recent").font(.caption).foregroundStyle(Paper.muted)
                    }
                }
                .frame(minHeight: PhoneMetrics.chip).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Like", table: "Recent"))
            .accessibilityValue(moment.likeCount > 0 ? "\(moment.likeCount)" : "")
            .accessibilityAddTraits(moment.isLikedByMe ? .isSelected : [])
            .accessibilityIdentifier("daily.card.like.\(moment.id)")

            Button(action: onBeginReply) {
                HStack(spacing: 4) {
                    Image(systemName: "bubble.left").font(.footnote).foregroundStyle(isReplying ? Paper.accent : Paper.muted).accessibilityHidden(true)
                    Text("Write a reply…", tableName: "Recent").font(.caption).foregroundStyle(isReplying ? Paper.accent : Paper.muted)
                }
                .frame(minHeight: PhoneMetrics.chip).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityIdentifier("daily.card.replyButton.\(moment.id)")

            Spacer(minLength: 0)
            if let tripID = moment.promotedTripID, let tripName = moment.promotedTripName {
                Button { onOpenPromotedChapter(tripID) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark").font(.caption2.weight(.semibold)).accessibilityHidden(true)
                        Text(String(localized: "Kept in “\(tripName)”", table: "Recent")).font(.caption.weight(.medium)).lineLimit(1)
                    }
                    .foregroundStyle(Paper.positive).padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Paper.positive.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain).accessibilityIdentifier("daily.card.promoted.\(moment.id)")
            } else if moment.canKeepInChapter {
                Button(action: onPromote) {
                    Text("+ Keep in Chapter", tableName: "Recent")
                        .font(.caption.weight(.medium)).lineLimit(1)
                        .foregroundStyle(Paper.accent)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(Paper.accent.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain).accessibilityIdentifier("daily.card.promote.\(moment.id)")
            }
        }
        .padding(.top, 2)
    }
}

/// Isolated inline reply composer so typing each character never invalidates
/// `DailyFeedPage.body` or re-sorts the feed on `@MainActor`.
private struct DailyInlineReplyComposer: View {
    let momentID: String
    let onSend: (String) -> Bool

    @State private var replyDraft: String
    @State private var keeper: DailyReplyDraftKeeper

    init(momentID: String, store: any DecisionStore = LibraryDecisions.shared, onSend: @escaping (String) -> Bool) {
        self.momentID = momentID
        self.onSend = onSend
        _replyDraft = State(initialValue: DailyReplyDraftKeeper.words(for: momentID, in: store))
        _keeper = State(initialValue: DailyReplyDraftKeeper(store: store, momentID: momentID))
    }

    var body: some View {
        let canSend = !replyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        HStack(spacing: 8) {
            TextField(String(localized: "Write a reply…", table: "Recent"), text: $replyDraft, axis: .vertical)
                .lineLimit(1...3).textFieldStyle(.paper).submitLabel(.send)
                .onSubmit { if canSend { send() } }
                .accessibilityIdentifier("daily.reply.field.\(momentID)")
            Button {
                if canSend { send() }
            } label: {
                Text("Send").font(.footnote.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 12).frame(minHeight: PhoneMetrics.chip)
                    .background(PhoneGlass.accentFill.opacity(canSend ? 1 : 0.45), in: Capsule())
            }
            .buttonStyle(.plain).disabled(!canSend).accessibilityIdentifier("daily.reply.send.\(momentID)")
        }
        .keepingDailyReply(replyDraft, with: keeper)
        .accessibilityElement(children: .contain).accessibilityIdentifier("daily.reply.composer.\(momentID)")
    }

    private func send() {
        guard onSend(replyDraft) else { return }
        keeper.finish(sent: replyDraft)
        replyDraft = ""
    }
}
