import MomentsCore
import SwiftUI

extension View {
    /// On the Chapters page: follows the account's chapters with friends and
    /// opens the join page over it. Nothing with the switch off.
    /// - Parameter showsButton: while the shelf itself is on screen.
    func friendChaptersJoining(showsButton: Bool) -> some View {
        modifier(FriendChaptersJoining(showsButton: showsButton))
    }
}

private struct FriendChaptersJoining: ViewModifier {
    let showsButton: Bool
    @Bindable private var host = FriendChaptersHost.shared
    /// Too narrow for words in the toolbar.
    @State private var isNarrow = false

    init(showsButton: Bool) { self.showsButton = showsButton }

    func body(content: Content) -> some View {
        content
            .modifier(FriendChaptersFollowing())
            .friendChapterClosedAlert()
            .onGeometryChange(for: Bool.self) { (proxy: GeometryProxy) -> Bool in
                proxy.size.width < 900
            } action: { (narrow: Bool) in
                isNarrow = narrow
                FriendStarting.shared.isNarrow = narrow
            }
            .toolbar {
                if showsButton, host.isShown, host.model.canAsk {
                    ToolbarItem(placement: .primaryAction) { button }
                }
            }
            .sheet(item: $host.join) { (flow: FriendJoinFlow) in
                FriendJoinSheet(flow: flow)
            }
            .sheet(item: $host.myWords, onDismiss: { _ = host.grantWish() }) { (model: MyWordsModel) in
                FriendMyWordsSheet(model: model) { if host.myWords === model { host.myWords = nil } }
            }
            .modifier(FriendStartPresenting())
    }

    private var button: some View {
        let title = String(localized: "Join with a link…", table: "Friends")
        return Button { host.openJoin() } label: {
            if isNarrow {
                Image(systemName: "link")
            } else {
                Label(title, systemImage: "link")
                    .labelStyle(.titleAndIcon)
            }
        }
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier("friends.join")
    }
}

/// "Join with a link" (approved mock-up m07), and for whoever may go in
/// already what that means, in the words of the iPhone's page (28-m10).
struct FriendJoinSheet: View {
    @Bindable var flow: FriendJoinFlow
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        let asksToGoIn: Bool = flow.page == .beforeGoingIn
        PaperSheet(asksToGoIn ? String(localized: "Join this chapter?", table: "Friends") : String(localized: "Join with a link", table: "Friends")) {
            VStack(alignment: .leading, spacing: 12) {
                if asksToGoIn { beforeGoingIn } else { paste }
                if let notice = flow.notice {
                    FriendJoinNotice(notice: notice)
                }
            }
        } footer: {
            if asksToGoIn {
                Button(String(localized: "Not now", table: "Friends")) { close() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("friends.join.notNow")
                Button(String(localized: "Join", table: "Friends")) { Task { await flow.goIn() } }
                    .buttonStyle(.borderedProminent)
                    .tint(Paper.accent)
                    .disabled(flow.isWaiting)
                    .accessibilityIdentifier("friends.join.goIn")
            } else {
                Button(String(localized: "Cancel")) { close() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("friends.join.close")
                Button(String(localized: "Ask to join", table: "Friends")) { Task { await flow.ask() } }
                    .buttonStyle(.borderedProminent)
                    .tint(Paper.accent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!flow.mayAsk)
                    .accessibilityIdentifier("friends.join.ask")
            }
        }
        .frame(width: 480)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.join.sheet")
        .onAppear { isFieldFocused = true }
        .onChange(of: flow.isDone, initial: true) { (_: Bool, done: Bool) in
            if done { close() }
        }
    }

    /// Only this opening of the page, never a later one.
    private func close() {
        let host = FriendChaptersHost.shared
        if host.join === flow { host.join = nil }
    }

    @ViewBuilder
    private var paste: some View {
        Text("Did a friend send you a chapter link? Paste it here and ask to join.", tableName: "Friends")
            .foregroundStyle(Paper.ink)
            .fixedSize(horizontal: false, vertical: true)
        TextField("", text: $flow.text)
            .textFieldStyle(.paper)
            .focused($isFieldFocused)
            .disabled(flow.isWaiting)
            .accessibilityLabel(String(localized: "Join with a link", table: "Friends"))
            .accessibilityIdentifier("friends.join.field")
        Text("They will see your name and the email or phone number of your Apple Account. Only use a link from someone you trust.", tableName: "Friends")
            .font(.callout)
            .foregroundStyle(Paper.muted)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("friends.join.whoSees")
    }

    private var beforeGoingIn: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("You’ll see the photos and what everyone wrote. You can write, add photos and save them too.", tableName: "Friends")
            Text("Everyone in it sees what you write, the photos you add and your iCloud name.", tableName: "Friends")
            Text("The photos don’t go into your Moments page by themselves.", tableName: "Friends")
        }
        .foregroundStyle(Paper.ink)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.join.before")
    }
}

private struct FriendJoinNotice: View {
    let notice: FriendChaptersModel.JoinNotice

    var body: some View {
        let words = FriendWords.notice(notice)
        VStack(alignment: .leading, spacing: 2) {
            PaperStatus(notice == .offline || notice == .failed ? .waiting : .problem, words.title)
            if let detail = words.detail {
                Text(verbatim: detail)
                    .font(.callout)
                    .foregroundStyle(Paper.muted)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("friends.join.notice")
    }
}
