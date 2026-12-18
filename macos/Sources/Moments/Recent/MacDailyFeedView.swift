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
    @State private var promoteErrorMessage: String?

    private var activeFilter: MacDailyCircleFilter {
        snapshot.filterPills.contains(where: { $0.filter == selectedFilter }) ? selectedFilter : .all
    }
    private var visibleCards: [MacDailyCardItem] { snapshot.filteredCards(for: activeFilter) }
    private var glossary: TranslationGlossary { TranslationGlossary.fromAuthorNames(myName: myName, partnerName: partnerName) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerRow
            if let promoteErrorMessage {
                PaperStatus(.problem, promoteErrorMessage).font(.callout).accessibilityIdentifier("recent.daily.error")
            }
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
                            item: card, glossary: glossary, locale: locale,
                            onToggleLike: { _ = MacDailyFeedActions.toggleLike(momentID: card.id, in: modelContext) },
                            onSubmitReply: { _ = MacDailyFeedActions.addReply(momentID: card.id, text: $0, myName: myName, in: modelContext) },
                            onPromote: { promoteOwnMoment(card) },
                            onOpenChapter: onOpenChapter
                        )
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recent.daily")
        .sheet(isPresented: $showsGroupsSheet) { MacDailyCirclesSheet(circles: snapshot.circles) }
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
                            .foregroundStyle(isSelected ? Color.white : Paper.ink)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(isSelected ? Paper.accent : Paper.well, in: Capsule())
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

    private func promoteOwnMoment(_ card: MacDailyCardItem) {
        promoteErrorMessage = nil
        do {
            _ = try MacDailyFeedActions.quickPromoteOwn(momentID: card.id, sharingScope: sharingScope, in: modelContext)
        } catch {
            promoteErrorMessage = String(localized: "Couldn’t keep this photo in the chapter right now.", table: "Recent")
        }
    }
}

private struct MacDailyMomentCard: View {
    let item: MacDailyCardItem
    let glossary: TranslationGlossary
    let locale: Locale
    let onToggleLike: () -> Void
    let onSubmitReply: (String) -> Void
    let onPromote: () -> Void
    let onOpenChapter: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var replyDraft = ""
    @State private var repliesExpanded = false

    private var visibleReplies: [MacDailyReplyItem] {
        let limit = MacDailyFeedPolicy.Rules.current.collapsedReplyLimit
        return (repliesExpanded || item.replies.count <= limit) ? item.replies : Array(item.replies.prefix(limit))
    }
    private var hiddenReplyCount: Int { max(0, item.replies.count - visibleReplies.count) }

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            MacDailyPrintPhoto(momentID: item.id, placeName: item.placeName, createdAt: item.createdAt, locale: locale)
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
                actionBar
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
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
                HStack(spacing: 5) {
                    Image(systemName: item.isLikedByMe ? "heart.fill" : "heart").inlineIcon()
                    Text("Like", tableName: "Recent")
                    if item.likeCount > 1 { Text("\(item.likeCount)").monospacedDigit() }
                }
                .font(.caption.weight(.medium)).foregroundStyle(item.isLikedByMe ? Paper.accent : Paper.muted)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(item.isLikedByMe ? Paper.accent.opacity(0.14) : Paper.raised, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityValue(item.isLikedByMe ? "liked" : "unliked")
            .accessibilityIdentifier("recent.daily.like.\(item.id)")

            HStack(spacing: 6) {
                TextField(String(localized: "Write a reply…", table: "Recent"), text: $replyDraft)
                    .textFieldStyle(.plain).font(.callout).foregroundStyle(Paper.ink)
                    .onSubmit(submitReply)
                    .accessibilityIdentifier("recent.daily.replyField.\(item.id)")
                if !replyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button(action: submitReply) {
                        Text("Send").font(.caption.weight(.medium)).foregroundStyle(Paper.accent)
                    }.buttonStyle(.plain).accessibilityIdentifier("recent.daily.replySend.\(item.id)")
                }
            }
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
                    Text("+ Keep in Chapter", tableName: "Recent").font(.caption.weight(.medium))
                }.buttonStyle(.borderedProminent).controlSize(.small).accessibilityIdentifier("recent.daily.promote.\(item.id)")
            }
        }
        .paperWell(padding: 8)
    }

    private func submitReply() {
        let trimmed = replyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onSubmitReply(trimmed); replyDraft = ""
    }
}

private struct MacDailyPrintPhoto: View {
    let momentID: String, placeName: String?, createdAt: Date, locale: Locale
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
            .frame(width: 212, height: 152)
            .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))

            HStack(spacing: 6) {
                if let placeName, !placeName.isEmpty { Text(placeName).lineLimit(1) }
                Spacer(minLength: 4)
                Text(createdAt.formatted(.relative(presentation: .named).locale(locale))).lineLimit(1)
            }.font(.caption).foregroundStyle(Paper.muted)
        }
        .padding(8).frame(width: 228)
        .background(Paper.printPaper, in: shape)
        .shadow(color: Paper.shadow.opacity(0.06), radius: 2, y: 1)
        .task(id: momentID) {
            image = await MacDailyPreviewLoader.loadThumbnail(momentID: momentID, maxPixelSize: 480)
        }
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
