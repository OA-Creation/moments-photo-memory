import MomentsCore
import SwiftUI

/// "Chapters with friends" under the own chapters (approved mock-up m07;
/// the cards as on the iPhone). Only while `FriendChaptersHost.isShown`.
struct FriendChaptersShelfSection: View {
    private let host = FriendChaptersHost.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let model: FriendChaptersModel = host.model
        VStack(alignment: .leading, spacing: 14) {
            Text("Chapters with friends", tableName: "Friends")
                .font(PaperType.heading)
                .foregroundStyle(Paper.ink)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("friends.section")
            // The Mac can still read and write in one.
            if !model.canAsk {
                Text("Joining with a link needs macOS 26. You can also join on your iPhone.", tableName: "Friends")
                    .font(.callout)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("friends.join.needsNewerSystem")
            }
            if model.mayMissSome || FriendStarting.shared.mayMissSome {
                FriendShelfNote(
                    symbol: "info.circle", title: String(localized: "Not everything loaded. Some may be missing.", table: "Friends")
                ) {
                    FriendShelfAction(String(localized: "Try again", table: "Friends"), id: "friends.incomplete.retry") {
                        FriendStarting.shared.showInterrupted()
                        await model.refresh()
                    }
                }
                .accessibilityIdentifier("friends.incomplete")
            }
            if !model.cards.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 250, maximum: 420), spacing: 20, alignment: .top)], alignment: .leading, spacing: 20) {
                    ForEach(model.cards) { (card: FriendShelfCard) in
                        Button { withAnimation(Motion.animation(Motion.open, reduceMotion: reduceMotion)) { host.openReading(card) } } label: {
                            FriendShelfCardView(card: card)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("friends.card")
                    }
                }
            }
            ForEach(model.requests) { (request: FriendRequestNote) in
                self.request(request)
            }
            ForEach(FriendStarting.shared.interrupted) { (start: FriendInterruptedStart) in
                self.interrupted(start)
            }
            if model.isWhole, model.cards.isEmpty, model.requests.isEmpty, FriendStarting.shared.interrupted.isEmpty,
               !FriendStarting.shared.mayMissSome {
                Text("None yet. The ones you start and the ones you join will be here.", tableName: "Friends")
                    .font(.callout)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("friends.none")
            }
            // Else the people of a chapter lead there.
            if model.cards.isEmpty, host.hasMyWords {
                FriendMyWordsRow(group: FriendMacGroup(), nameFont: .body, detailFont: .callout) { host.openMyWords() }
                    .frame(maxWidth: 420)
            }
        }
        .frame(maxWidth: 880, alignment: .leading)
        .padding(.top, 12)
        // A chapter's page may have found out meanwhile.
        .onAppear { FriendStarting.shared.showInterrupted() }
    }

    /// Nothing goes on by itself: the person looks, or takes away what is
    /// there without contents.
    private func interrupted(_ start: FriendInterruptedStart) -> some View {
        FriendShelfNote(
            symbol: "clock",
            title: start.isEmpty
                ? String(localized: "A new chapter isn’t finished", table: "Friends")
                : start.hasPhotos ? String(localized: "Not known if your photos were added", table: "Friends")
                : String(localized: "Not known if it was added", table: "Friends"),
            detail: start.isEmpty
                ? String(localized: "It has no photos or words yet. Removing it doesn’t change your own chapter.", table: "Friends")
                : start.hasPhotos ? String(localized: "Moments stopped partway. Check to find out. Nothing is added twice.", table: "Friends") : nil
        ) {
            FriendShelfAction(String(localized: "Check (start)", table: "Friends"), id: "friends.start.check") { await FriendStarting.shared.check(start) }
            if start.isEmpty {
                FriendShelfAction(String(localized: "Remove"), id: "friends.start.remove") { await FriendStarting.shared.remove(start) }
            }
        }
        .accessibilityIdentifier(start.isEmpty ? "friends.start.unfinished" : "friends.start.unknown")
    }

    @ViewBuilder
    private func request(_ request: FriendRequestNote) -> some View {
        let again = FriendShelfAction(String(localized: "Ask again", table: "Friends"), id: "friends.request.again") { host.openJoin() }
        if request.isConfirmed {
            FriendShelfNote(
                symbol: "clock", title: FriendWords.asked(request),
                detail: FriendWords.afterAsking(isUnapproved: host.model.isUnapproved(request))
            ) {
                FriendShelfAction(String(localized: "Check for approval", table: "Friends"), id: "friends.asked.check") { await host.model.check(request) }
                again
                FriendShelfAction(String(localized: "Hide this", table: "Friends"), id: "friends.asked.hide") { host.model.hide(request) }
            }
            .accessibilityIdentifier("friends.asked")
        } else {
            FriendShelfNote(symbol: "clock", title: String(localized: "Not known if your request went out", table: "Friends")) {
                FriendShelfAction(String(localized: "Check", table: "Friends"), id: "friends.unknown.check") { await host.model.refresh() }
                again
            }
            .accessibilityIdentifier("friends.unknown")
        }
    }
}

private struct FriendShelfCardView: View {
    let card: FriendShelfCard

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            FriendCoverPicture(card: card)
                .frame(height: 130)
                .overlay(alignment: .topLeading) {
                    if card.someoneAsks {
                        Text("Someone wants to join", tableName: "Friends")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Paper.accent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Paper.raised, in: Capsule())
                            .padding(10)
                    }
                }
            HStack(alignment: .bottom, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: card.title)
                        .font(PaperType.title)
                        .foregroundStyle(Paper.ink)
                        .lineLimit(2)
                    Text(verbatim: FriendWords.counts(card))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Paper.muted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                FriendFaces(people: card.people, side: 28)
            }
            .padding(14)
        }
        .clipShape(RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
        .paperCard(padding: 0)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// A note among the cards: a quiet icon, a line, what it means, and answers.
struct FriendShelfNote<Actions: View>: View {
    let symbol: String
    let title: String
    var detail: String?
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(Paper.muted)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Paper.ink)
                if let detail {
                    Text(verbatim: detail)
                        .font(.callout)
                        .foregroundStyle(Paper.muted)
                }
                FlowLayout(spacing: 16) { actions }
                    .padding(.top, 4)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .paperCard()
        .accessibilityElement(children: .contain)
    }
}

/// Accent words. Pale while their own work runs, so that a click is seen
/// even when nothing comes of it.
struct FriendShelfAction: View {
    let title: String
    let id: String
    let action: () async -> Void
    @State private var isRunning = false

    init(_ title: String, id: String, action: @escaping () async -> Void) {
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
            Text(verbatim: title)
                .font(.callout.weight(.semibold))
                .foregroundStyle(Paper.accent)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isRunning ? 0.45 : 1)
        .disabled(isRunning)
        .accessibilityIdentifier(id)
    }
}
