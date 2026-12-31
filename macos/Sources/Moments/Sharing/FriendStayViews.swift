// high-risk: sharing: asks a guest before they leave a chapter with friends, and what stays of an earlier time
import MomentsCore
import SwiftUI

extension FriendWords {
    static func stay(_ card: FriendStayModel.Card) -> (title: String, detail: String?, action: String) {
        let unsettled = String(localized: "Not settled yet", table: "Friends")
        switch card {
        case .leaving: return (String(localized: "Your photos are removed. Not sure yet if you have left.", table: "Friends"), nil, check)
        case .photosLeft(let count):
            return (unsettled, String(localized: "\(count) left.", table: "Friends"), String(localized: "Continue (removing)", table: "Friends"))
        case .notSettled: return (unsettled, nil, check)
        }
    }

    /// - Parameter withWords: the switch in the question is on.
    static func question(_ question: FriendStayModel.Question, title: String, withWords: Bool) -> (title: String, detail: String) {
        switch question.kind {
        case .cameBack(let photos):
            return (
                String(localized: "Keep the \(photos) photos you added before?", table: "Friends"),
                String(
                    localized: "You may have left “\(title)” before, but these photos are still here. Keep them or remove them. Your words stay either way.",
                    table: "Friends"
                )
            )
        case .leave(let photos, _):
            return (
                String(localized: "Leave “\(title)”?", table: "Friends"), leaving(photos: photos, keepsWords: question.mayDeleteWords && !withWords)
            )
        }
    }

    /// p26 names one photo, and that the words stay. The others say only what
    /// is true for them, in the same words.
    static func leaving(photos: Int, keepsWords: Bool) -> String {
        switch (photos > 0, keepsWords) {
        case (true, true) where photos == 1:
            String(
                localized: "The photo you added is removed too. Your words stay, and so does what others wrote under it. After leaving you can’t change or delete words here.",
                table: "Friends"
            )
        case (true, true):
            String(
                localized: "The \(photos) photos you added are removed too. Your words stay, and so does what others wrote. After leaving you can’t change or delete words here.",
                table: "Friends"
            )
        case (true, false):
            String(localized: "The \(photos) photos you added are removed too. After leaving you can’t change or delete words here.", table: "Friends")
        case (false, true):
            String(localized: "Your words stay, and so does what others wrote. After leaving you can’t change or delete words here.", table: "Friends")
        case (false, false): String(localized: "After leaving you can’t change or delete words here.", table: "Friends")
        }
    }
}

/// The question itself (p26, p46). Nothing is sent before one of its buttons.
struct FriendStayQuestion: View {
    let stay: FriendStayModel
    let question: FriendStayModel.Question
    /// Of the chapter.
    let title: String
    let textFont: Font
    let detailFont: Font
    /// Off at the start, also when it is asked again.
    @State private var withWords = false

    var body: some View {
        ViewThatFits(in: .vertical) {
            content
            ScrollView { content }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.stay.question")
    }

    private var content: some View {
        let words = FriendWords.question(question, title: title, withWords: withWords)
        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: words.title)
                    .font(.headline)
                    .foregroundStyle(Paper.ink)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: words.detail)
                    .font(textFont)
                    .foregroundStyle(Paper.muted)
                    .accessibilityIdentifier("friends.stay.detail")
            }
            .fixedSize(horizontal: false, vertical: true)
            if case .leave(_, let count) = question.kind, question.mayDeleteWords {
                Toggle(isOn: $withWords) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Also delete my words", tableName: "Friends")
                            .font(textFont)
                            .foregroundStyle(Paper.ink)
                        // Not the ones that couldn't be read.
                        if count > 0 {
                            Text("\(count) texts (short)", tableName: "Friends")
                                .font(detailFont.monospacedDigit())
                                .foregroundStyle(Paper.muted)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .tint(Paper.accent)
                .padding(12)
                .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous))
                .accessibilityIdentifier("friends.stay.withWords")
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { buttons }
                VStack(spacing: 8) { buttons }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var buttons: some View {
        switch question.kind {
        case .leave:
            button(Text("Cancel"), id: "friends.stay.cancel", color: Paper.ink) { stay.cancel(question) }
                .keyboardShortcut(.cancelAction)
            button(Text("Leave"), id: "friends.stay.leave", color: Paper.accent) { stay.leave(question, withWords: withWords) }
        case .cameBack:
            button(Text("Remove"), id: "friends.stay.remove", color: Paper.ink) { stay.answer(question, keepsPhotos: false) }
            button(Text("Keep", tableName: "Friends"), id: "friends.stay.keep", color: Paper.ink) { stay.answer(question, keepsPhotos: true) }
        }
    }

    private func button(_ title: Text, id: String, color: Color, _ work: @escaping () -> Void) -> some View {
        Button(action: work) {
            title
                .font(textFont.weight(.semibold))
                .foregroundStyle(color)
                .lineLimit(1)
                .padding(.horizontal, 12)
                #if os(iOS)
                .frame(maxWidth: .infinity, minHeight: 44)
                #else
                .frame(maxWidth: .infinity, minHeight: 30)
                #endif
                .background(Paper.well, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}

/// Who is in a chapter that somebody else started, the way to "What I wrote",
/// and the way out (p25).
struct FriendGuestList<Group: ViewModifier>: View {
    let model: FriendReadingModel
    let stay: FriendStayModel
    /// How each app draws a group of rows.
    let group: Group
    let nameFont: Font
    let detailFont: Font
    let spacing: CGFloat
    let openMyWords: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            VStack(alignment: .leading, spacing: 8) {
                if let list = model.list {
                    FriendPersonRows(shown: list, people: nil, nameFont: nameFont, detailFont: detailFont).modifier(group)
                } else if !model.listFailed {
                    WaitingIndicator()
                        .frame(maxWidth: .infinity, minHeight: 80)
                        .accessibilityIdentifier("friends.people.waiting")
                }
                Text("Everyone here can see all the photos and words.", tableName: "Friends")
                    .font(detailFont)
                    .foregroundStyle(Paper.muted)
                    .padding(.horizontal, 12)
            }
            FriendMyWordsRow(group: group, nameFont: nameFont, detailFont: detailFont, open: openMyWords)
            Button { Task { await stay.askToLeave() } } label: {
                HStack(spacing: 12) {
                    Text("Leave this chapter…", tableName: "Friends")
                        .font(nameFont)
                        .foregroundStyle(Paper.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if stay.isWorking { WaitingIndicator() }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .modifier(group)
            .disabled(!stay.mayLeave)
            .opacity(stay.mayLeave ? 1 : 0.6)
            .accessibilityIdentifier("friends.people.leave")
        }
        .fixedSize(horizontal: false, vertical: true)
        .task { await model.loadList() }
    }
}
