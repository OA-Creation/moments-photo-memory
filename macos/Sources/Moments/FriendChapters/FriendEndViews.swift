// high-risk: sharing: asks before a chapter with friends is stopped or left on the Mac
import MomentsCore
import SwiftUI

extension View {
    /// m15, before a chapter ends for everybody.
    func friendStopQuestion(_ model: FriendReadingModel) -> some View { modifier(FriendStopQuestion(stop: model.stop, title: model.title)) }

    /// As p26 and p46 on the iPhone. A sheet: an alert can't hold the switch.
    func friendStayQuestion(_ model: FriendReadingModel) -> some View { modifier(FriendStaySheet(stay: model.stay, title: model.title)) }
}

private struct FriendStopQuestion: ViewModifier {
    let stop: FriendStopModel?
    let title: String

    func body(content: Content) -> some View {
        let question: FriendStopModel.Question? = stop?.question
        let isShown = Binding<Bool>(get: { question != nil }, set: { (shown: Bool) in
            // Also right before a button is heard, so it answers nothing.
            if !shown, let question { stop?.hide(question) }
        })
        content.alert(Text("Stop sharing “\(title)”?", tableName: "Friends"), isPresented: isShown, presenting: question) { (asked: FriendStopModel.Question) in
            Button("Cancel", role: .cancel) { stop?.cancel(asked) }
            Button(String(localized: "Stop sharing", table: "Friends"), role: .destructive) { stop?.stop(asked) }
        } message: { (asked: FriendStopModel.Question) in
            Text(
                "This shared chapter is deleted for good, with its \(asked.photos) photos and everyone’s words. Save the photos you want first. Your own chapters, photos and memories don’t change.",
                tableName: "Friends"
            )
        }
    }
}

private struct FriendStaySheet: ViewModifier {
    let stay: FriendStayModel?
    let title: String

    func body(content: Content) -> some View {
        let question: FriendStayModel.Question? = stay?.question
        let shown = Binding<FriendStayModel.Question?>(get: { question }, set: { (now: FriendStayModel.Question?) in
            if now == nil, let question { stay?.hide(question) }
        })
        content.sheet(item: shown) { (asked: FriendStayModel.Question) in
            if let stay {
                FriendStayQuestion(stay: stay, question: asked, title: title, textFont: .callout, detailFont: .caption)
                    .frame(width: 380)
                    .background(Paper.raised)
            }
        }
    }
}

/// m17, above the chapter: friends may still see it.
struct FriendStopCards: View {
    let stop: FriendStopModel

    var body: some View {
        if let notice = stop.notice {
            let words = FriendWords.peopleNotice(notice)
            FriendShelfNote(symbol: "info.circle", title: words.title, detail: words.detail) {}
                .accessibilityIdentifier("friends.stop.notice")
        }
        if stop.isUnknown {
            FriendShelfNote(
                symbol: "clock", title: String(localized: "Not sure if sharing has stopped", table: "Friends"),
                detail: String(localized: "Friends may still see it.", table: "Friends")
            ) {
                FriendShelfAction(FriendWords.check, id: "friends.stop.check") { await stop.check() }
            }
            .accessibilityIdentifier("friends.stop.card")
        }
    }
}

/// What isn't settled about this person's own stay (p41 on the iPhone), and
/// that the last try didn't work.
struct FriendStayCards: View {
    let stay: FriendStayModel

    var body: some View {
        if let notice = stay.notice {
            let words = FriendWords.peopleNotice(notice)
            FriendShelfNote(symbol: "info.circle", title: words.title, detail: words.detail) {}
                .accessibilityIdentifier("friends.stay.notice")
        }
        if let card = stay.card {
            let words = FriendWords.stay(card)
            FriendShelfNote(symbol: "clock", title: words.title, detail: words.detail) {
                FriendShelfAction(words.action, id: "friends.stay.goOn") { await stay.goOn() }
            }
            .accessibilityIdentifier("friends.stay.card")
        }
    }
}
