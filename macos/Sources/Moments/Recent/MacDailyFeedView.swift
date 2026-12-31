import Foundation
import MomentsCore
import SwiftData
import SwiftUI

/// Light daily photo feed hosted inside Mac's Recent page (`MacRecentView`, X3 + X-copy.md).
struct MacDailyFeedView: View {
    let snapshot: MacDailyFeedSnapshot
    let sharingScope: SharingScope
    let onOpenChapter: (String) -> Void

    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""

    @State private var selectedFilter: MacDailyCircleFilter = .all
    @State private var showsGroupsSheet = false
    @State private var promotingCard: MacDailyCardItem?
    @State private var isNarrow = false

    private var activeFilter: MacDailyCircleFilter {
        snapshot.filterPills.contains(where: { $0.filter == selectedFilter }) ? selectedFilter : .all
    }
    private var visibleCards: [MacDailyCardItem] { snapshot.filteredCards(for: activeFilter) }
    private var glossary: TranslationGlossary { TranslationGlossary.fromAuthorNames(myName: myName, partnerName: partnerName) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerRow
            if visibleCards.isEmpty {
                Text(
                    activeFilter == .all
                        ? String(localized: "No daily moments from iPhone yet.", table: "Recent")
                        : String(localized: "No moments in this group yet.", table: "Recent")
                )
                .font(.callout).foregroundStyle(Paper.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .paperCard(padding: 16)
                .accessibilityIdentifier("recent.daily.empty")
            } else {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(visibleCards) { card in
                        MacDailyMomentCard(
                            item: card, photoSize: MacDailyPhotoLayout.size(isNarrow: isNarrow), glossary: glossary, locale: locale,
                            onToggleLike: { _ = MacDailyFeedActions.toggleLike(momentID: card.id, in: modelContext) },
                            onSubmitReply: { MacDailyFeedActions.addReply(momentID: card.id, text: $0, myName: myName, in: modelContext) != nil },
                            onPromote: { promotingCard = card },
                            onOpenChapter: onOpenChapter
                        )
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Bool.self) { proxy in
            MacDailyPhotoLayout.isNarrow(feedWidth: proxy.size.width)
        } action: { narrow in
            isNarrow = narrow
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recent.daily")
        .sheet(isPresented: $showsGroupsSheet) { MacDailyCirclesSheet(circles: snapshot.circles) }
        .sheet(item: $promotingCard) { card in
            MacDailyPromoteSheet(card: card, sharingScope: sharingScope) { _ in }
        }
    }

    private var headerRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("Daily", tableName: "Recent")
                    .font(PaperType.heading).foregroundStyle(Paper.ink)
                    .accessibilityAddTraits(.isHeader).accessibilityIdentifier("recent.daily.heading")
                Text(
                    String(localized: "Recent moments shared from iPhone", table: "Recent")
                        + " · "
                        + String(localized: "Stays in Daily until you add it to a chapter.", table: "Recent")
                )
                .font(.caption).foregroundStyle(Paper.muted).lineLimit(1)
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                ForEach(snapshot.filterPills, id: \.filter) { pill in
                    let isSelected = activeFilter == pill.filter
                    Button {
                        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { selectedFilter = pill.filter }
                    } label: {
                        Text(pill.title)
                            .font(.caption.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? Paper.accent : Paper.ink)
                            .paperChip(selected: isSelected)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("recent.daily.filter.\(pill.filter.accessibilitySuffix)")
                }
                Button { showsGroupsSheet = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "person.2").inlineIcon()
                        Text("Small groups", tableName: "Recent")
                    }
                    .font(.caption).foregroundStyle(Paper.muted).paperChip().contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(String(localized: "Manage small groups", table: "Recent"))
                .accessibilityIdentifier("recent.daily.manageGroups")
            }
        }
    }
}

/// Print sizes approved on 2026-12-22 (`mac-recent.daily-feed`): 4:3, smaller
/// in a narrow window so the words and buttons beside it keep their room.
enum MacDailyPhotoLayout {
    static let wide = CGSize(width: 340, height: 255)
    static let narrow = CGSize(width: 280, height: 210)
    /// Below this feed width the words beside a wide print would get under
    /// about 340 points.
    static let narrowFeedWidth: CGFloat = 740
    /// Long edge to decode: a 3:4 portrait has to fill the 340-point width at
    /// 2x (680 pixels), which makes it 907 pixels tall. Previews on disk are
    /// up to 2,048, so nothing more is downloaded.
    static let maxPixelSize = 910

    static func isNarrow(feedWidth: CGFloat) -> Bool { feedWidth < narrowFeedWidth }
    static func size(isNarrow: Bool) -> CGSize { isNarrow ? narrow : wide }
}

private struct MacDailyMomentCard: View {
    let item: MacDailyCardItem
    let photoSize: CGSize
    let glossary: TranslationGlossary
    let locale: Locale
    let onToggleLike: () -> Void
    let onSubmitReply: (String) -> Bool
    let onPromote: () -> Void
    let onOpenChapter: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var repliesExpanded = false

    private var visibleReplies: [MacDailyReplyItem] {
        let limit = MacDailyFeedPolicy.Rules.current.collapsedReplyLimit
        return (repliesExpanded || item.replies.count <= limit) ? item.replies : Array(item.replies.prefix(limit))
    }
    private var hiddenReplyCount: Int { max(0, item.replies.count - visibleReplies.count) }

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            MacDailyPrintPhoto(momentID: item.id, size: photoSize, placeName: item.placeName, createdAt: item.createdAt, locale: locale)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    let initial = String(item.authorName.prefix(1)).uppercased()
                    Text(initial.isEmpty ? "·" : initial)
                        .font(.caption.weight(.semibold)).foregroundStyle(Color.white)
                        .frame(width: 22, height: 22)
                        .background(item.isOwn ? Paper.accent : Paper.partner, in: Circle())
                        .accessibilityHidden(true)
                    Text(item.authorName).font(.callout.weight(.semibold)).foregroundStyle(item.isOwn ? Paper.accent : Paper.partner)
                    Text(String(localized: "Shared with “\(item.circleName)”", table: "Recent")).font(.caption).foregroundStyle(Paper.muted)
                }

                if !item.remarkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    TranslatedTextBlock(
                        itemID: "daily-moment:\(item.id)", text: item.remarkText, author: item.isOwn ? .own : .partner,
                        glossary: glossary, presentation: .expanded, font: PaperType.memory, foregroundStyle: Paper.ink,
                        textSelectionEnabled: true, accessibilityIDPrefix: "recent.daily.moment.\(item.id).remark"
                    )
                }

                if !item.replies.isEmpty { repliesBox }
                // Level with the foot of the print when the words are short.
                actionBar.frame(maxHeight: .infinity, alignment: .bottom)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // The card is as tall as its taller side, and both sides know it.
        .fixedSize(horizontal: false, vertical: true)
        .paperCard(padding: 14)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recent.daily.card.\(item.id)")
    }

    private var repliesBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(visibleReplies) { reply in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(reply.authorName).font(.callout.weight(.medium)).foregroundStyle(reply.isOwn ? Paper.accent : Paper.partner)
                    TranslatedTextBlock(
                        itemID: "daily-reply:\(reply.id)", text: reply.text, author: reply.isOwn ? .own : .partner,
                        glossary: glossary, presentation: .expanded, font: PaperType.comment, foregroundStyle: Paper.ink,
                        textSelectionEnabled: true, accessibilityIDPrefix: "recent.daily.reply.\(reply.id)", showsLanguagePackPrompt: false
                    )
                }
            }
            if hiddenReplyCount > 0 {
                Button(String(localized: "Show \(hiddenReplyCount) more replies", table: "Recent")) {
                    withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { repliesExpanded = true }
                }.buttonStyle(.plain).font(.caption).foregroundStyle(Paper.muted)
            } else if repliesExpanded && item.replies.count > MacDailyFeedPolicy.Rules.current.collapsedReplyLimit {
                Button(String(localized: "Show fewer replies", table: "Recent")) {
                    withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { repliesExpanded = false }
                }.buttonStyle(.plain).font(.caption).foregroundStyle(Paper.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .paperWell(padding: 10)
    }

    private var actionBar: some View {
        HStack(spacing: 10) {
            Button(action: onToggleLike) {
                // Where the word is long (German) and the window small, the
                // heart alone, so the reply field keeps its room.
                ViewThatFits(in: .horizontal) {
                    likeLabel(showsWord: true)
                    likeLabel(showsWord: false)
                }
                .font(.caption.weight(.medium)).foregroundStyle(item.isLikedByMe ? Paper.accent : Paper.muted)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(item.isLikedByMe ? Paper.accent.opacity(0.14) : Paper.raised, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Like", table: "Recent"))
            .accessibilityValue(item.isLikedByMe ? "liked" : "unliked")
            .accessibilityIdentifier("recent.daily.like.\(item.id)")

            MacDailyReplyField(momentID: item.id, onSubmit: onSubmitReply)
                .frame(maxWidth: .infinity)

            if let tripID = item.promotedTripID {
                let label = item.promotedTripName.map { String(localized: "Kept in “\($0)”", table: "Recent") } ?? String(localized: "Keep in Chapter", table: "Recent")
                Button { onOpenChapter(tripID) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill").inlineIcon()
                        Text(label).lineLimit(1)
                    }
                    .font(.caption.weight(.medium)).foregroundStyle(Paper.positive)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Paper.positive.opacity(0.12), in: Capsule()).contentShape(Capsule())
                }.buttonStyle(.plain).accessibilityIdentifier("recent.daily.promoted.\(item.id)")
            } else if item.canPromote {
                Button(action: onPromote) {
                    Text("+ Keep in Chapter", tableName: "Recent").lineLimit(1).fixedSize()
                        .font(.caption.weight(.medium)).foregroundStyle(Paper.muted)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Paper.raised, in: Capsule()).contentShape(Capsule())
                }.buttonStyle(.plain).accessibilityIdentifier("recent.daily.promote.\(item.id)")
            }
        }
        .paperWell(padding: 8)
    }

    private func likeLabel(showsWord: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: item.isLikedByMe ? "heart.fill" : "heart").inlineIcon()
                .accessibilityLabel(Text("Like", tableName: "Recent"))
                .accessibilityHidden(showsWord)
            if showsWord { Text("Like", tableName: "Recent").lineLimit(1) }
            if item.likeCount > 1 { Text("\(item.likeCount)").monospacedDigit() }
        }
    }
}

/// The reply line of a card. Words that are not sent yet are kept.
private struct MacDailyReplyField: View {
    let momentID: String
    /// False when it could not be sent: the words stay in the field.
    let onSubmit: (String) -> Bool
    @State private var draft: String
    @State private var keeper: DailyReplyDraftKeeper
    @State private var shown = FieldWords(.line)
    @FocusState private var isFocused: Bool

    init(momentID: String, store: any DecisionStore = LibraryDecisions.shared, onSubmit: @escaping (String) -> Bool) {
        self.momentID = momentID
        self.onSubmit = onSubmit
        _draft = State(initialValue: DailyReplyDraftKeeper.words(for: momentID, in: store))
        _keeper = State(initialValue: DailyReplyDraftKeeper(store: store, momentID: momentID))
    }

    var body: some View {
        HStack(spacing: 6) {
            TextField(String(localized: "Write a reply…", table: "Recent"), text: $draft)
                .textFieldStyle(.plain).font(.callout).foregroundStyle(Paper.ink)
                .focused($isFocused)
                .read(by: shown, in: $draft, isFocused: isFocused)
                .onSubmit(submit)
                .accessibilityIdentifier("recent.daily.replyField.\(momentID)")
            FieldWordsReader {
                if !shown.words(draft).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button(action: submit) {
                        Text("Send").font(.caption.weight(.medium)).foregroundStyle(Paper.accent)
                    }.buttonStyle(.plain).accessibilityIdentifier("recent.daily.replySend.\(momentID)")
                }
            }
        }
        .keepingDailyReply(draft, with: keeper) { shown.words(draft) }
        // Kept on leaving the field, so quitting only has to ask the field being typed in.
        .onChange(of: isFocused) { _, isFocused in
            if !isFocused { keeper.keep(shown.now(draft)) }
        }
        .savesBeforeQuit(when: isFocused) { keeper.keep(shown.words(draft)) }
    }

    private func submit() {
        let words = shown.now(draft)
        let trimmed = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, onSubmit(trimmed) else { return }
        keeper.finish(sent: words)
        shown.clear()
        draft = ""
    }
}

private struct MacDailyPrintPhoto: View {
    let momentID: String, size: CGSize, placeName: String?, createdAt: Date, locale: Locale
    @State private var image: CGImage?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                Paper.well
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                } else {
                    Image(systemName: "photo").font(.callout).foregroundStyle(Paper.muted.opacity(0.6))
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))

            HStack(spacing: 6) {
                if let placeName, !placeName.isEmpty { Text(placeName).lineLimit(1) }
                Spacer(minLength: 4)
                Text(createdAt.formatted(.relative(presentation: .named).locale(locale))).lineLimit(1)
            }.font(.caption).foregroundStyle(Paper.muted)
        }
        .padding(8).frame(width: size.width + 16)
        .background(Paper.printPaper, in: shape)
        .shadow(color: Paper.shadow.opacity(0.06), radius: 2, y: 1)
        .task(id: momentID) {
            image = await MacDailyPreviewLoader.loadThumbnail(momentID: momentID, maxPixelSize: MacDailyPhotoLayout.maxPixelSize)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recent.daily.print.\(momentID)")
    }
}

/// Validates preview presence and decodes daily moment thumbnails completely
/// off `@MainActor` so scrolling never performs main-thread disk or ImageIO I/O.
enum MacDailyPreviewLoader {
    static func loadThumbnail(
        momentID: String,
        maxPixelSize: Int,
        files: SharedPreviewFiles? = SharedPreviewFiles.standard,
        presence: PreviewPresence = SharedPreviewFiles.presence,
        onBackgroundWorkStart: (@Sendable () -> Void)? = nil
    ) async -> CGImage? {
        let key = SharedPreview.dailyMomentPreviewKey(momentID: momentID)
        return await Task.detached(priority: .userInitiated) {
            onBackgroundWorkStart?()
            guard let url = presence.validatedURL(mediaID: key, in: files) else { return nil }
            return ImageDecoding.thumbnail(at: url, maxPixelSize: maxPixelSize)
        }.value
    }
}
