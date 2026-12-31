import MomentsCore
import SwiftUI

/// "Chapters with friends" under the own chapters (approved mock-ups p01,
/// p03, p05, p07, p43): the cards, what was asked for, and the way in by a
/// link. Only shown while `FriendChaptersHost.isShown`.
struct FriendChaptersSection: View {
    private let host = FriendChaptersHost.shared
    @Environment(PhoneRouter.self) private var router: PhoneRouter?

    var body: some View {
        let model: FriendChaptersModel = host.model
        VStack(alignment: .leading, spacing: 16) {
            Text("Chapters with friends", tableName: "Friends")
                .font(PaperType.title)
                .foregroundStyle(Paper.ink)
                .padding(.horizontal, 4)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("friends.section")
            if model.mayMissSome {
                FriendNoteCard(symbol: "info.circle", title: Text("Not everything loaded. Some may be missing.", tableName: "Friends")) {
                    FriendNoteAction(Text("Try again", tableName: "Friends"), id: "friends.incomplete.retry") { await model.refresh() }
                }
                .accessibilityIdentifier("friends.incomplete")
            }
            ForEach(model.cards) { (card: FriendShelfCard) in
                Button { open(card) } label: { FriendChapterCardRow(card: card) }
                    .buttonStyle(ChapterCardButtonStyle())
                    .accessibilityIdentifier("friends.card")
            }
            ForEach(model.requests) { (request: FriendRequestNote) in
                FriendRequestCard(request: request)
            }
            if model.canAsk {
                joinRow
            }
            if model.isWhole, model.cards.isEmpty, model.requests.isEmpty {
                Text("To share one of your own chapters, start on your Mac.", tableName: "Friends")
                    .font(.footnote)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.top, -8)
                    .accessibilityIdentifier("friends.startOnMac")
            }
            // Else the people of a chapter lead there.
            if model.cards.isEmpty, host.hasMyWords {
                FriendMyWordsRow(group: FriendPhoneGroup(), nameFont: .body, detailFont: .footnote) { host.openMyWords() }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Once: a second tap while the page opens does nothing.
    private func open(_ card: FriendShelfCard) {
        guard let router, router.chaptersPath.isEmpty else { return }
        host.openReading(card)
        guard host.reading != nil else { return }
        router.chaptersPath.append(.friendChapter(card.zone))
    }

    private var joinRow: some View {
        Button { host.openJoin() } label: {
            Label {
                Text("Join with a link…", tableName: "Friends")
                    .foregroundStyle(Paper.ink)
                    .multilineTextAlignment(.leading)
            } icon: {
                Image(systemName: "link")
                    .foregroundStyle(Paper.ink)
            }
            .font(.body)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
            .background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.card, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(ChapterCardButtonStyle())
        .accessibilityIdentifier("friends.join")
    }
}

/// One chapter with friends: its first photo, the name, how many photos and
/// people, and their faces; for whoever started it, that somebody asks.
struct FriendChapterCardRow: View {
    /// The card opens into its page and closes back into its place.
    static func zoomID(_ zone: FriendChapterZone) -> String { "friends.\(zone.zoneOwnerName).\(zone.zoneName)" }

    let card: FriendShelfCard
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.chapterZoomNamespace) private var zoomNamespace

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            FriendCoverPicture(card: card)
                .frame(height: 150)
                .overlay(alignment: .topLeading) {
                    if card.someoneAsks {
                        Text("Someone wants to join", tableName: "Friends")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Paper.accent)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(Paper.raised, in: Capsule())
                            .padding(14)
                    }
                }
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 10) {
                        words
                        faces
                    }
                } else {
                    HStack(alignment: .bottom, spacing: 10) {
                        words
                        faces
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .clipShape(RoundedRectangle(cornerRadius: PhoneRadius.card, style: .continuous))
        .phoneCard(padding: 0)
        .chapterZoomSource(id: Self.zoomID(card.zone), in: zoomNamespace)
        .accessibilityElement(children: .combine)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: card.title)
                .font(PaperType.title)
                .foregroundStyle(Paper.ink)
                .lineLimit(2)
            Text(verbatim: FriendWords.counts(card))
                .font(.footnote)
                .monospacedDigit()
                .foregroundStyle(Paper.muted)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var faces: some View { FriendFaces(people: card.people, side: 30) }
}

/// What this person asked for. Nobody hears of a no, so it only says when.
private struct FriendRequestCard: View {
    let request: FriendRequestNote

    var body: some View {
        let host = FriendChaptersHost.shared
        if request.isConfirmed {
            FriendNoteCard(
                symbol: "clock",
                title: Text(verbatim: FriendWords.asked(request)),
                message: Text("Moments can’t tell if it was declined. Ask the person who sent the link.", tableName: "Friends")
            ) {
                FriendNoteAction(Text("Check for approval", tableName: "Friends"), id: "friends.asked.check") { await host.model.refresh() }
                FriendNoteAction(Text("Ask again", tableName: "Friends"), id: "friends.asked.again") { host.openJoin() }
                FriendNoteAction(Text("Hide this", tableName: "Friends"), id: "friends.asked.hide") { host.model.hide(request) }
            }
            .accessibilityIdentifier("friends.asked")
        } else {
            FriendNoteCard(symbol: "clock", title: Text("Not known if your request went out", tableName: "Friends")) {
                FriendNoteAction(Text("Check", tableName: "Friends"), id: "friends.unknown.check") { await host.model.refresh() }
                FriendNoteAction(Text("Ask again", tableName: "Friends"), id: "friends.unknown.again") { host.openJoin() }
            }
            .accessibilityIdentifier("friends.unknown")
        }
    }
}

/// A note on the page: a quiet icon, a line, what it means, and answers in
/// a row under the words, which take more rows when they need them.
struct FriendNoteCard<Actions: View>: View {
    let symbol: String
    let title: Text
    var message: Text?
    @ViewBuilder var actions: Actions
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: symbol)
                .foregroundStyle(Paper.muted)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                title
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Paper.ink)
                if let message {
                    message
                        .font(.footnote)
                        .foregroundStyle(Paper.muted)
                }
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 0) { actions }
                } else {
                    PhoneStampFlowLayout(spacing: 20, rowSpacing: 0) { actions }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .phoneCard(padding: 16)
        .accessibilityElement(children: .contain)
    }
}

/// Plain accent words. Pale while its own work runs, so that a tap is seen
/// even when nothing comes of it.
struct FriendNoteAction: View {
    let title: Text
    let id: String
    let action: () async -> Void
    @State private var isRunning = false

    init(_ title: Text, id: String, action: @escaping () async -> Void) {
        self.title = title
        self.id = id
        self.action = action
    }

    var body: some View {
        Button {
            isRunning = true
            Task {
                await action()
                isRunning = false
            }
        } label: {
            title
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Paper.accent)
                .multilineTextAlignment(.leading)
                .frame(minHeight: PhoneMetrics.control)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isRunning ? 0.45 : 1)
        .disabled(isRunning)
        .accessibilityIdentifier(id)
    }
}
