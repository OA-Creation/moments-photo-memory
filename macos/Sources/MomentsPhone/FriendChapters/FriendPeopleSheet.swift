import MomentsCore
import SwiftUI

/// The people of a chapter that this person started (approved mock-ups p08,
/// p27, p42). A chapter is only stopped on the Mac, so that row says so.
struct FriendPeopleSheet: View {
    let people: FriendPeopleModel
    let onClose: () -> Void
    @State private var detent: PresentationDetent = .large

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                VStack(alignment: .leading, spacing: 20) {
                    FriendPeopleCards(people: people)
                    FriendPeopleList(
                        people: people, group: FriendPhoneGroup(), nameFont: .callout, detailFont: .footnote, spacing: 20
                    )
                    FriendPeopleRow(
                        symbol: "info.circle", title: String(localized: "Stop sharing", table: "Friends"),
                        detail: String(localized: "Do this on your Mac.", table: "Friends"), nameFont: .callout, detailFont: .footnote
                    )
                    .phoneGroup()
                    .accessibilityIdentifier("friends.people.stopOnMac")
                }
            }
            .navigationTitle(Text("People in this chapter", tableName: "Friends"))
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .close, action: onClose)
                        .accessibilityIdentifier("friends.people.close")
                }
            }
        }
        .presentationDetents([.fraction(0.62), .large], selection: $detent)
        .friendPeopleQuestion(people)
        .task { await people.refresh() }
        // One that came after the sheet had closed is old.
        .onAppear { people.cancelQuestion() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.people.sheet")
    }
}

private struct FriendPhoneGroup: ViewModifier {
    func body(content: Content) -> some View { content.phoneGroup() }
}

/// What isn't settled about somebody (p28, p40, p47), and that the last try
/// didn't work.
struct FriendPeopleCards: View {
    let people: FriendPeopleModel
    /// The page itself says that it can't be read.
    var isOnPage = false

    var body: some View {
        if let notice = people.notice, !isOnPage || people.isAboutAnswer || !people.cards.isEmpty {
            let words = FriendWords.peopleNotice(notice)
            FriendNoteCard(symbol: "info.circle", title: Text(verbatim: words.title), message: words.detail.map { Text(verbatim: $0) }) {
                FriendNoteAction(Text(verbatim: FriendWords.tryAgain), id: "friends.people.retry") { await people.refresh() }
            }
            .accessibilityIdentifier("friends.people.notice")
        }
        ForEach(people.cards) { (card: FriendPeopleModel.Card) in
            let words = FriendWords.card(card)
            FriendNoteCard(symbol: words.symbol, title: Text(verbatim: words.title), message: words.detail.map { Text(verbatim: $0) }) {
                if let action = FriendWords.action(card) {
                    FriendNoteAction(Text(verbatim: action), id: "friends.people.goOn") { await people.goOn(with: card) }
                }
                if case .gone = card.kind {
                    FriendNoteAction(Text("Keep for now", tableName: "Friends"), id: "friends.people.keep") { people.keepForNow(card) }
                }
            }
            .accessibilityIdentifier("friends.people.card")
        }
    }
}
