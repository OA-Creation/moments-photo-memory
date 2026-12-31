import MomentsCore
import SwiftUI

/// The people of a chapter: for whoever started it who asks, who is in and
/// the link (approved mock-ups p08, p27, p42), for a guest who is in and the
/// way out (p25, p26). A chapter is only stopped on the Mac, so that row says
/// so.
struct FriendPeopleSheet: View {
    let model: FriendReadingModel
    let onClose: () -> Void
    let openMyWords: () -> Void
    @State private var detent: PresentationDetent = .large

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                VStack(alignment: .leading, spacing: 20) {
                    if let people = model.people {
                        FriendPeopleCards(people: people)
                        FriendPeopleList(
                            people: people, list: model.list, group: FriendPhoneGroup(), nameFont: .callout, detailFont: .footnote, spacing: 20,
                            openMyWords: openMyWords
                        )
                        FriendPeopleRow(
                            symbol: "info.circle", title: String(localized: "Stop sharing", table: "Friends"),
                            detail: String(localized: "Do this on your Mac.", table: "Friends"), nameFont: .callout, detailFont: .footnote
                        )
                        .phoneGroup()
                        .accessibilityIdentifier("friends.people.stopOnMac")
                    }
                    if let stay = model.stay {
                        FriendStayCards(stay: stay)
                        if model.listFailed { FriendListNotice(model: model) }
                        FriendGuestList(
                            model: model, stay: stay, group: FriendPhoneGroup(), nameFont: .callout, detailFont: .footnote, spacing: 20,
                            openMyWords: openMyWords
                        )
                    }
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
        .friendPeopleQuestion(model.people)
        .friendStayQuestion(model, isHere: true)
        .task { if model.people != nil { await model.loadPeople() } }
        // One that came after the sheet had closed is old.
        .onAppear { model.people?.cancelQuestion() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.people.sheet")
    }
}

extension View {
    /// p26 and p46, over the page or its list. No alert: it couldn't hold the
    /// switch, and wouldn't come while another page is open.
    /// - Parameter isHere: which of the two shows the question about leaving.
    func friendStayQuestion(_ model: FriendReadingModel, isHere: Bool) -> some View {
        modifier(FriendStayQuestionCard(model: model, isHere: isHere))
    }
}

private struct FriendStayQuestionCard: ViewModifier {
    let model: FriendReadingModel
    let isHere: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let question: FriendStayModel.Question? = isHere ? model.stay?.question : nil
        content
            .accessibilityHidden(question != nil)
            .overlay {
                if let question, let stay = model.stay {
                    ZStack {
                        Paper.shadow.opacity(0.35).ignoresSafeArea()
                            .contentShape(Rectangle())
                            .onTapGesture {}
                            .accessibilityHidden(true)
                        FriendStayQuestion(stay: stay, question: question, title: model.title, textFont: .callout, detailFont: .footnote)
                            .background(Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.panel, style: .continuous))
                            .frame(maxWidth: 360)
                            .padding(24)
                            .accessibilityAddTraits(.isModal)
                            .id(question.id)
                    }
                    .transition(.opacity)
                }
            }
            .animation(Motion.animation(Motion.quick, reduceMotion: reduceMotion), value: question?.id)
    }
}

/// The list of people couldn't be had.
private struct FriendListNotice: View {
    let model: FriendReadingModel

    var body: some View {
        let words = FriendWords.peopleNotice(.offline)
        FriendNoteCard(symbol: "info.circle", title: Text(verbatim: words.title), message: words.detail.map { Text(verbatim: $0) }) {
            FriendNoteAction(Text(verbatim: FriendWords.tryAgain), id: "friends.people.retry") { await model.loadList() }
        }
        .accessibilityIdentifier("friends.people.notice")
    }
}

/// What isn't settled about this person's own stay (p41), and that the last
/// try didn't work.
struct FriendStayCards: View {
    let stay: FriendStayModel

    var body: some View {
        if let notice = stay.notice {
            let words = FriendWords.peopleNotice(notice)
            FriendNoteCard(symbol: "info.circle", title: Text(verbatim: words.title), message: words.detail.map { Text(verbatim: $0) }) {}
                .accessibilityIdentifier("friends.stay.notice")
        }
        if let card = stay.card {
            let words = FriendWords.stay(card)
            FriendNoteCard(symbol: "clock", title: Text(verbatim: words.title), message: words.detail.map { Text(verbatim: $0) }) {
                FriendNoteAction(Text(verbatim: words.action), id: "friends.stay.goOn") { await stay.goOn() }
            }
            .accessibilityIdentifier("friends.stay.card")
        }
    }
}

struct FriendPhoneGroup: ViewModifier {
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
