// high-risk: sharing: what both apps say about the people of a chapter with friends, and ask before somebody is put out
import Foundation
import MomentsCore
import SwiftUI

extension FriendWords {
    static func people(_ count: Int) -> String { String(localized: "\(count) people", table: "Friends") }
    static var remove: String { String(localized: "Remove… (person)", table: "Friends") }
    static var sendLink: String { String(localized: "Send the link…", table: "Friends") }

    /// Whoever iCloud doesn't name.
    static func somebody(_ name: String?) -> String { name ?? String(localized: "this person") }

    static func somebody(_ writer: FriendChapterPage.Writer) -> String { somebody(name(writer)) }

    /// A name, or "this person", may stand first.
    private static func sentence(_ text: String) -> String { text.prefix(1).uppercased() + text.dropFirst() }

    static func detail(_ person: FriendPeopleModel.Person) -> String? {
        if person.isExpected { return String(localized: "Not here yet. Ask \(somebody(person.name)) to open the link again.", table: "Friends") }
        guard let photos = person.photos else { return nil }
        return person.isStarter
            ? String(localized: "Started this chapter · added \(photos)", table: "Friends")
            : String(localized: "added \(photos)", table: "Friends")
    }

    static func card(_ card: FriendPeopleModel.Card) -> (symbol: String, title: String, detail: String?) {
        let name: String = somebody(card.name)
        let isOut = String(localized: "\(name) is no longer on the list", table: "Friends")
        switch card.kind {
        case .gone(let photos):
            return ("person.2", sentence(isOut), String(
                localized: "Remove the \(photos) photos \(name) added? We check once more first. The words stay.", table: "Friends"
            ))
        case .photosLeft(let count, let wasRemoved):
            let title: String = wasRemoved
                ? String(localized: "\(name) has been removed. Some photos are still here.", table: "Friends") : isOut
            return ("clock", sentence(title), count.map { (count: Int) in String(localized: "\(count) left.", table: "Friends") })
        case .stillIn:
            return ("info.circle", sentence(String(localized: "\(name) is still in the chapter. No photos were removed.", table: "Friends")), nil)
        case .notSettled:
            return ("clock", String(localized: "Not settled yet", table: "Friends"), card.name)
        }
    }

    /// What goes on with it. Nil if there is nothing one could do.
    static func action(_ card: FriendPeopleModel.Card) -> String? {
        switch card.kind {
        case .gone: String(localized: "Remove photos", table: "Friends")
        case .photosLeft(let count, _): count == nil ? nil : String(localized: "Continue (removing)", table: "Friends")
        case .stillIn: nil
        case .notSettled: check
        }
    }

    static func question(_ question: FriendPeopleModel.Question) -> (title: String, detail: String?, yes: String) {
        switch question.kind {
        case .first(let card):
            let words = self.card(card)
            return (words.title, words.detail, action(card) ?? check)
        case .remove(let photos):
            let name: String = somebody(question.name)
            // Without photos, or if nobody can tell which are theirs, the
            // approved words without their first sentence.
            let detail: String = photos.map { $0 > 0 } == true
                ? String(
                    localized: "The \(photos ?? 0) photos \(name) added are removed too. The words stay. \(name) can’t see this chapter anymore, but copies already saved can’t be taken back.",
                    table: "Friends"
                )
                : String(
                    localized: "The words stay. \(name) can’t see this chapter anymore, but copies already saved can’t be taken back.", table: "Friends"
                )
            return (
                String(localized: "Remove \(name) from the chapter?", table: "Friends"), sentence(detail),
                String(localized: "Remove (person)", table: "Friends")
            )
        }
    }

    static func peopleNotice(_ notice: FriendPeopleModel.Notice) -> (title: String, detail: String?) {
        Self.notice(notice == .offline ? FriendChaptersModel.JoinNotice.offline : .failed)
    }
}

extension View {
    /// Before somebody is put out (m14), and before somebody who was in
    /// earlier can come in again. Nothing is sent before the yes.
    func friendPeopleQuestion(_ people: FriendPeopleModel?) -> some View { modifier(FriendPeopleQuestion(people: people)) }

    /// p39, before the starter takes out what somebody else wrote.
    /// - Parameter asked: the words as they stood there then. The page may be
    ///   read again behind the question.
    func friendTakeOutQuestion(_ asked: Binding<FriendChapterPage.Words?>, remove: @escaping (FriendChapterPage.Words) -> Void) -> some View {
        let name: String = asked.wrappedValue.map { FriendWords.somebody($0.writer) } ?? ""
        let isAsked = Binding<Bool>(get: { asked.wrappedValue != nil }, set: { (shown: Bool) in if !shown { asked.wrappedValue = nil } })
        return alert(
            Text("Remove these words by \(name)?", tableName: "Friends"), isPresented: isAsked, presenting: asked.wrappedValue
        ) { (words: FriendChapterPage.Words) in
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { remove(words) }
        } message: { (_: FriendChapterPage.Words) in
            Text("Nobody in the chapter will see them anymore. This doesn’t delete \(name)’s own copy.", tableName: "Friends")
        }
    }
}

private struct FriendPeopleQuestion: ViewModifier {
    let people: FriendPeopleModel?

    func body(content: Content) -> some View {
        let question: FriendPeopleModel.Question? = people?.question
        let words = question.map(FriendWords.question)
        let isShown = Binding<Bool>(get: { question != nil }, set: { (shown: Bool) in
            // Not a newer one that came meanwhile.
            if !shown, people?.question == question { people?.cancelQuestion() }
        })
        content.alert(Text(verbatim: words?.title ?? ""), isPresented: isShown, presenting: question) { (asked: FriendPeopleModel.Question) in
            Button("Cancel", role: .cancel) {}
            Button(FriendWords.question(asked).yes, role: .destructive) { people?.accept(asked) }
        } message: { (asked: FriendPeopleModel.Question) in
            if let detail = FriendWords.question(asked).detail { Text(verbatim: detail) }
        }
    }
}

/// p22: on what somebody else wrote.
struct FriendTakeOutMenu: ViewModifier {
    let isOffered: Bool
    let ask: () -> Void

    func body(content: Content) -> some View {
        if isOffered {
            content
                .contentShape(Rectangle())
                .contextMenu {
                    Button(role: .destructive, action: ask) {
                        Label(String(localized: "Remove these words from the chapter…", table: "Friends"), systemImage: "trash")
                    }
                    .accessibilityIdentifier("friends.words.takeOut")
                }
        } else {
            content
        }
    }
}

/// The people of a chapter, for whoever started it (p08, p27, p42, m08): who
/// asks, who is in, the link for others, and the way to "What I wrote".
struct FriendPeopleList<Group: ViewModifier>: View {
    let people: FriendPeopleModel
    /// Where the system is too old to tell who asks: only who is in.
    var list: [FriendPeopleModel.Person]? = nil
    /// How each app draws a group of rows.
    let group: Group
    let nameFont: Font
    let detailFont: Font
    let spacing: CGFloat
    let openMyWords: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            if !people.askers.isEmpty {
                section(Text("Wants to join", tableName: "Friends")) {
                    ForEach(people.askers) { (asker: FriendAsker) in FriendAskerRow(asker: asker, people: people, nameFont: nameFont, detailFont: detailFont).modifier(group) }
                    Text("Make sure this is someone you know. If in doubt, ask them first.", tableName: "Friends")
                        .font(detailFont)
                        .foregroundStyle(Paper.muted)
                        .padding(.horizontal, 12)
                }
            }
            let expected: [FriendPeopleModel.Person] = people.people.filter(\.isExpected)
            if !expected.isEmpty {
                section(Text("Approved", tableName: "Friends")) { rows(expected) }
            }
            section(Text("People in this chapter", tableName: "Friends")) {
                if people.hasLooked {
                    rows(people.people.filter { !$0.isExpected })
                } else if let list {
                    rows(list)
                } else if people.isWorking {
                    WaitingIndicator()
                        .frame(maxWidth: .infinity, minHeight: 80)
                        .accessibilityIdentifier("friends.people.waiting")
                }
            }
            if let link = people.link {
                ShareLink(item: link) {
                    FriendPeopleRow(symbol: "link", title: FriendWords.sendLink, nameFont: nameFont, detailFont: detailFont)
                }
                .buttonStyle(.plain)
                .modifier(group)
                .accessibilityIdentifier("friends.people.link")
            }
            FriendMyWordsRow(group: group, nameFont: nameFont, detailFont: detailFont, open: openMyWords)
        }
        .fixedSize(horizontal: false, vertical: true)
        .task { await people.loadLink() }
    }

    private func rows(_ shown: [FriendPeopleModel.Person]) -> some View {
        FriendPersonRows(shown: shown, people: people, nameFont: nameFont, detailFont: detailFont).modifier(group)
    }

    private func section(_ title: Text, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            title
                .font(detailFont.weight(.semibold))
                .foregroundStyle(Paper.muted)
                .padding(.horizontal, 12)
                .accessibilityAddTraits(.isHeader)
            content()
        }
    }
}

/// Who is in, one row each, with "Remove…" where this person may.
struct FriendPersonRows: View {
    let shown: [FriendPeopleModel.Person]
    /// Nil for a guest, who can put out nobody.
    let people: FriendPeopleModel?
    let nameFont: Font
    let detailFont: Font

    var body: some View {
        VStack(spacing: 0) {
            ForEach(shown) { (person: FriendPeopleModel.Person) in
                if person.id != shown.first?.id { Rectangle().fill(Paper.rule).frame(height: 1) }
                HStack(spacing: 12) {
                    FriendPersonLabel(
                        name: person.isMe ? String(localized: "Me") : person.name, detail: FriendWords.detail(person), isMe: person.isMe,
                        nameFont: nameFont, detailFont: detailFont
                    )
                    .accessibilityIdentifier("friends.people.person")
                    if let people, person.mayBeRemoved {
                        Button { people.askToRemove(person) } label: {
                            Text(verbatim: FriendWords.remove)
                                .font(nameFont)
                                .foregroundStyle(Paper.accent)
                                #if os(iOS)
                                .frame(minHeight: 44)
                                #endif
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!people.mayRemove)
                        .opacity(people.mayRemove ? 1 : 0.45)
                        .accessibilityIdentifier("friends.people.remove")
                    }
                }
                .padding(.vertical, 10)
            }
        }
        .padding(.horizontal, 16)
    }
}

/// A face, a name and one line under it.
private struct FriendPersonLabel: View {
    let name: String?
    let detail: String?
    let isMe: Bool
    let nameFont: Font
    let detailFont: Font

    var body: some View {
        HStack(spacing: 12) {
            FriendFace(person: FriendShelfCard.Person(name: name, isMe: isMe), side: 36)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: FriendWords.somebody(name))
                    .font(nameFont)
                    .foregroundStyle(Paper.ink)
                if let detail {
                    Text(verbatim: detail)
                        .font(detailFont.monospacedDigit())
                        .foregroundStyle(Paper.muted)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Somebody who asks. Without a name and an address nobody can tell who it
/// is, so they can only be refused.
private struct FriendAskerRow: View {
    let asker: FriendAsker
    let people: FriendPeopleModel
    let nameFont: Font
    let detailFont: Font

    var body: some View {
        VStack(spacing: 10) {
            FriendPersonLabel(
                name: asker.name ?? asker.contact, detail: asker.name == nil ? nil : asker.contact, isMe: false,
                nameFont: nameFont, detailFont: detailFont
            )
            .accessibilityIdentifier("friends.people.asker")
            Rectangle().fill(Paper.rule).frame(height: 1)
            #if os(iOS)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { buttons }
                VStack(spacing: 8) { buttons }
            }
            #else
            HStack(spacing: 8) { buttons }
                .frame(maxWidth: .infinity, alignment: .leading)
            #endif
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .disabled(!people.mayAnswer)
        .opacity(people.mayAnswer ? 1 : 0.6)
    }

    @ViewBuilder
    private var buttons: some View {
        button(Text("Decline", tableName: "Friends"), isYes: false) { await people.refuse(asker) }
        if asker.isKnown {
            button(Text("Approve", tableName: "Friends"), isYes: true) { await people.approve(asker) }
        }
    }

    private func button(_ title: Text, isYes: Bool, _ work: @escaping () async -> Void) -> some View {
        Button { Task { await work() } } label: {
            title
                .font(nameFont.weight(.semibold))
                .foregroundStyle(isYes ? Color.white : Paper.ink)
                .lineLimit(1)
                #if os(iOS)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 44)
                #else
                .padding(.horizontal, 12)
                .frame(minHeight: 28)
                #endif
                .background(isYes ? Paper.accent : Paper.line, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(isYes ? "friends.people.approve" : "friends.people.decline")
    }
}

/// A row with a symbol: the link, and what is done elsewhere.
struct FriendPeopleRow: View {
    let symbol: String
    let title: String
    var detail: String?
    var color: Color = Paper.ink
    let nameFont: Font
    let detailFont: Font

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .foregroundStyle(Paper.ink)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .font(nameFont)
                    .foregroundStyle(color)
                if let detail {
                    Text(verbatim: detail)
                        .font(detailFont)
                        .foregroundStyle(Paper.muted)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
