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
}

/// Loads one daily moment's shared preview image off-main via `PhoneDailyStore`,
/// keeping the previous frame across reloads (`ThumbnailSlot`).
struct DailyMomentPreviewImage: View {
    let momentID: String
    let maxPixelSize: Int
    let cornerRadius: CGFloat

    @Environment(PhoneDailyStore.self) private var daily
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var slot = ThumbnailSlot<UIImage>()

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let displayed = slot.shown(for: momentID, exact: nil, best: nil)
        ZStack {
            Paper.well
            if let displayed {
                Image(uiImage: displayed).resizable().scaledToFill()
                    .frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
            } else {
                Image(systemName: "photo").font(.callout).foregroundStyle(Paper.muted.opacity(0.6))
                    .accessibilityHidden(true)
            }
        }
        .clipShape(shape)
        .accessibilityHidden(true)
        .task(id: "\(momentID)|\(daily.revision)|\(maxPixelSize)") {
            let id = momentID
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
    @State private var hasScrolledToInitial = false
    @State private var replyingMomentID: String?
    @State private var replyDraft = ""
    @State private var promotingMoment: PhoneDailyMoment?

    private var translationGlossary: TranslationGlossary {
        people?.translationGlossary(myName: storedMyName, partnerName: storedPartnerName)
            ?? PhoneTranslationGlossary.make(people: [], myName: storedMyName, partnerName: storedPartnerName)
    }

    var body: some View {
        let chips = daily.filterChips
        let visibleMoments = daily.filteredMoments(for: selectedFilter)
        let myName = AuthorNames.label(isOwn: true, myName: storedMyName, partnerName: storedPartnerName)
        let partnerName = AuthorNames.label(isOwn: false, myName: storedMyName, partnerName: storedPartnerName)
        let glossary = translationGlossary

        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if chips.count > 1 { filterChipStrip(chips) }
                    if visibleMoments.isEmpty {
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
                            ForEach(visibleMoments) { moment in
                                DailyFeedCardView(
                                    moment: moment, myName: myName, partnerName: partnerName,
                                    selfFace: people?.selfAvatarImage(), partnerFace: people?.partnerAvatarImage(),
                                    glossary: glossary,
                                    isReplying: replyingMomentID == moment.id,
                                    replyDraft: replyingMomentID == moment.id ? $replyDraft : .constant(""),
                                    onToggleLike: { withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { _ = daily.toggleLike(momentID: moment.id) } },
                                    onBeginReply: {
                                        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                                            replyingMomentID = replyingMomentID == moment.id ? nil : moment.id
                                            replyDraft = ""
                                        }
                                    },
                                    onSendReply: {
                                        let trimmed = replyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                        guard !trimmed.isEmpty, daily.addReply(momentID: moment.id, text: trimmed, authorDisplayName: myName) != nil else { return }
                                        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { replyDraft = ""; replyingMomentID = nil }
                                    },
                                    onOpenPromotedChapter: { router.recentPath.append(.chapter($0)) },
                                    onPromote: { promotingMoment = moment }
                                )
                                .id(moment.id)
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
            .task(id: initialMomentID) {
                daily.markFilterRead(selectedFilter)
                guard let target = initialMomentID, !hasScrolledToInitial else { return }
                hasScrolledToInitial = true
                proxy.scrollTo(target, anchor: .top)
            }
            .onChange(of: selectedFilter) { _, next in daily.markFilterRead(next) }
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
                    Button {
                        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { selectedFilter = chip.filter }
                    } label: {
                        HStack(spacing: 6) {
                            if !isSelected && chip.unreadCount > 0 {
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
    @Binding var replyDraft: String
    let onToggleLike: () -> Void
    let onBeginReply: () -> Void
    let onSendReply: () -> Void
    let onOpenPromotedChapter: (String) -> Void
    let onPromote: () -> Void

    var body: some View {
        let author = DailyFeedDisplay.authorName(for: moment, myName: myName, partnerName: partnerName)
        let timestamp = RecentDateFormat.string(for: moment.createdAt)
        let subtitle = moment.placeName.map { "\(timestamp) · \($0)" } ?? timestamp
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
                    accessibilityIDPrefix: "daily.remark.\(moment.id)"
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
            if isReplying { inlineReplyComposer }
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
                        lineSpacing: 1, accessibilityIDPrefix: "daily.reply.\(reply.id)",
                        showsLanguagePackPrompt: false
                    )
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
        .background(Paper.well.opacity(0.65), in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
    }

    private var inlineReplyComposer: some View {
        let canSend = !replyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: 8) {
            TextField(String(localized: "Write a reply…", table: "Recent"), text: $replyDraft, axis: .vertical)
                .lineLimit(1...3).textFieldStyle(.paper).submitLabel(.send)
                .onSubmit { if canSend { onSendReply() } }
                .accessibilityIdentifier("daily.reply.field.\(moment.id)")
            Button(action: onSendReply) {
                Text("Send").font(.footnote.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 12).frame(minHeight: PhoneMetrics.chip)
                    .background(PhoneGlass.accentFill.opacity(canSend ? 1 : 0.45), in: Capsule())
            }
            .buttonStyle(.plain).disabled(!canSend).accessibilityIdentifier("daily.reply.send.\(moment.id)")
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("daily.reply.composer.\(moment.id)")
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
