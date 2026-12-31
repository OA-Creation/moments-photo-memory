import MomentsCore
import SwiftUI

/// "2 people" at the top right of a chapter that this person started, and
/// its list (approved mock-up m08). The question before somebody is put out
/// stands over the page (m14): the popover closes for it.
struct FriendPeopleButton: View {
    let people: FriendPeopleModel
    /// As the shelf counted them, until the list was seen.
    let before: Int
    @State private var isShown = false
    @State private var height: CGFloat = 0

    var body: some View {
        Button { isShown.toggle() } label: {
            Label(FriendWords.people(people.count ?? before), systemImage: "person.2")
                .labelStyle(.titleAndIcon)
        }
        .accessibilityIdentifier("friends.people")
        .popover(isPresented: $isShown, arrowEdge: .bottom) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    FriendPeopleCards(people: people)
                    FriendPeopleList(people: people, group: FriendMacGroup(), nameFont: .body, detailFont: .callout, spacing: 16)
                }
                .padding(16)
                .onGeometryChange(for: CGFloat.self) { (proxy: GeometryProxy) -> CGFloat in
                    proxy.size.height
                } action: { (new: CGFloat) in
                    height = new
                }
            }
            .frame(width: 360, height: min(max(height, 160), 560))
            .background(Paper.raised)
            .task { await people.refresh() }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("friends.people.list")
        }
        .onChange(of: people.question?.id) { (_: UUID?, asked: UUID?) in if asked != nil { isShown = false } }
    }
}

private struct FriendMacGroup: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous))
    }
}

/// What isn't settled about somebody (p28, p40, p47 on the iPhone), and that
/// the last try didn't work.
struct FriendPeopleCards: View {
    let people: FriendPeopleModel
    /// The page itself says that it can't be read.
    var isOnPage = false

    var body: some View {
        if let notice = people.notice, !isOnPage || people.isAboutAnswer || !people.cards.isEmpty {
            let words = FriendWords.peopleNotice(notice)
            FriendShelfNote(symbol: "info.circle", title: words.title, detail: words.detail) {
                FriendShelfAction(FriendWords.tryAgain, id: "friends.people.retry") { await people.refresh() }
            }
            .accessibilityIdentifier("friends.people.notice")
        }
        ForEach(people.cards) { (card: FriendPeopleModel.Card) in
            let words = FriendWords.card(card)
            FriendShelfNote(symbol: words.symbol, title: words.title, detail: words.detail) {
                if let action = FriendWords.action(card) {
                    FriendShelfAction(action, id: "friends.people.goOn") { await people.goOn(with: card) }
                }
                if case .gone = card.kind {
                    FriendShelfAction(String(localized: "Keep for now", table: "Friends"), id: "friends.people.keep") { people.keepForNow(card) }
                }
            }
            .accessibilityIdentifier("friends.people.card")
        }
    }
}
