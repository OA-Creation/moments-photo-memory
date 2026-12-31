import MomentsCore
import SwiftUI

/// "2 people" at the top right of a chapter, and its list: with who asks and
/// "Stop sharing…" for whoever started it (approved mock-up m08), with the way
/// out for a guest (as p25 on the iPhone). A question stands over the page
/// (m14, m15): the popover closes for it.
struct FriendPeopleButton: View {
    let model: FriendReadingModel
    @State private var isShown = false
    @State private var height: CGFloat = 0

    var body: some View {
        Button { isShown.toggle() } label: {
            Label(FriendWords.people(model.people?.count ?? model.list?.count ?? model.card.people.count), systemImage: "person.2")
                .labelStyle(.titleAndIcon)
        }
        .accessibilityIdentifier("friends.people")
        .popover(isPresented: $isShown, arrowEdge: .bottom) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let people = model.people {
                        FriendPeopleCards(people: people)
                        if people.needsNewerSystem, model.listFailed { listNotice }
                        FriendPeopleList(
                            people: people, list: model.list, group: FriendMacGroup(), nameFont: .body, detailFont: .callout, spacing: 16,
                            openMyWords: openMyWords
                        )
                    }
                    if let stop = model.stop { stopRow(stop) }
                    if let stay = model.stay {
                        FriendStayCards(stay: stay)
                        if model.listFailed { listNotice }
                        FriendGuestList(
                            model: model, stay: stay, group: FriendMacGroup(), nameFont: .body, detailFont: .callout, spacing: 16,
                            openMyWords: openMyWords
                        )
                    }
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
            .task { if model.people != nil { await model.loadPeople() } }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("friends.people.list")
        }
        .onChange(of: asked) { (_: UUID?, asked: UUID?) in if asked != nil { isShown = false } }
        .onChange(of: model.isGone) { (_: Bool, isGone: Bool) in if isGone { isShown = false } }
    }

    private func openMyWords() {
        isShown = false
        FriendChaptersHost.shared.openMyWords()
    }

    private var asked: UUID? { model.people?.question?.id ?? model.stop?.question?.id ?? model.stay?.question?.id }

    private func stopRow(_ stop: FriendStopModel) -> some View {
        Button { Task { await stop.ask() } } label: {
            FriendPeopleRow(
                symbol: "xmark", title: String(localized: "Stop sharing…", table: "Friends"), color: Paper.accent, nameFont: .body,
                detailFont: .callout
            )
        }
        .buttonStyle(.plain)
        .modifier(FriendMacGroup())
        .disabled(!stop.mayStop)
        .opacity(stop.mayStop ? 1 : 0.6)
        .accessibilityIdentifier("friends.people.stop")
    }

    private var listNotice: some View {
        let words = FriendWords.peopleNotice(.offline)
        return FriendShelfNote(symbol: "info.circle", title: words.title, detail: words.detail) {
            FriendShelfAction(FriendWords.tryAgain, id: "friends.people.retry") { await model.loadList() }
        }
        .accessibilityIdentifier("friends.people.notice")
    }
}

struct FriendMacGroup: ViewModifier {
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
