import MomentsCore
import SwiftUI

extension View {
    /// On the Chapters page: follows the account's chapters with friends and
    /// opens the join page over it. Nothing with the switch off.
    func friendChaptersJoining() -> some View { modifier(FriendChaptersJoining()) }
}

private struct FriendChaptersJoining: ViewModifier {
    @Bindable private var host = FriendChaptersHost.shared

    func body(content: Content) -> some View {
        content
            .modifier(FriendChaptersFollowing())
            .friendChapterClosedAlert()
            .sheet(item: $host.join) { (flow: FriendJoinFlow) in
                FriendJoinSheet(flow: flow)
            }
            .friendMyWords(over: nil)
    }
}

/// "Join with a link" (approved mock-ups p02, p06), and for whoever may go
/// in already what that means (28-p1). A yes lets the person in by itself, so
/// whoever comes here has mostly left before.
struct FriendJoinSheet: View {
    @Bindable var flow: FriendJoinFlow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var detent: PresentationDetent = Self.half
    @FocusState private var isFieldFocused: Bool

    private static let half = PresentationDetent.fraction(0.62)

    var body: some View {
        let asksToGoIn: Bool = flow.page == .beforeGoingIn
        PhoneNavigationSheet {
            PhoneSheetPage {
                if asksToGoIn { beforeGoingIn } else { paste }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 4) {
                    if asksToGoIn { goInButtons } else { askButton }
                }
                .padding(.horizontal, PhoneMetrics.screenInset)
                .padding(.vertical, 12)
            }
            .navigationTitle(asksToGoIn ? Text(verbatim: "") : joinTitle)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .close) { close() }
                        .accessibilityIdentifier("friends.join.close")
                }
            }
        }
        .presentationDetents([Self.half, .large], selection: $detent)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.join.sheet")
        .onChange(of: flow.page, initial: true) { (_: FriendJoinFlow.Page, page: FriendJoinFlow.Page) in
            isFieldFocused = false
            detent = page == .beforeGoingIn ? .large : Self.half
        }
        .onChange(of: flow.isDone, initial: true) { (_: Bool, done: Bool) in
            if done { close() }
        }
    }

    /// The approved title is the row's words without the dots.
    private var joinTitle: Text { Text("Join with a link", tableName: "Friends") }

    /// Only this opening of the page, never a later one.
    private func close() {
        let host = FriendChaptersHost.shared
        if host.join === flow { host.join = nil }
    }

    private var paste: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Did a friend send you a chapter link? Paste it here and ask to join.", tableName: "Friends")
                .font(.callout)
                .foregroundStyle(Paper.ink)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 6)
            TextField(text: $flow.text, prompt: Text(verbatim: "")) { joinTitle }
                .font(.callout)
                .foregroundStyle(Paper.ink)
                .keyboardType(.URL)
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($isFieldFocused)
                .disabled(flow.isWaiting)
                .padding(.horizontal, 16)
                .frame(minHeight: 48)
                .background(Paper.well, in: fieldShape)
                .overlay(fieldShape.strokeBorder(Paper.accent, lineWidth: isFieldFocused ? 2 : 0))
                .accessibilityIdentifier("friends.join.field")
            if let notice = flow.notice {
                FriendJoinNotice(notice: notice)
            } else {
                Text("They will see your name and the email or phone number of your Apple Account. Only use a link from someone you trust.", tableName: "Friends")
                    .font(.footnote)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .accessibilityIdentifier("friends.join.whoSees")
            }
        }
        .animation(Motion.animation(Motion.quick, reduceMotion: reduceMotion), value: flow.notice)
    }

    private var fieldShape: RoundedRectangle { RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous) }

    private var askButton: some View {
        PhoneActionButton(String(localized: "Ask to join", table: "Friends")) {
            isFieldFocused = false
            Task { await flow.ask() }
        }
        .disabled(!flow.mayAsk)
        .accessibilityIdentifier("friends.join.ask")
    }

    private var beforeGoingIn: some View {
        VStack(spacing: 14) {
            Image(systemName: "person.2")
                .font(PaperType.hero)
                .foregroundStyle(Paper.accent)
                .padding(.vertical, 20)
                .accessibilityHidden(true)
            Text("Join this chapter?", tableName: "Friends")
                .font(PaperType.title)
                .foregroundStyle(Paper.ink)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("friends.join.title")
            Group {
                Text("You’ll see the photos and what everyone wrote. You can write, add photos and save them too.", tableName: "Friends")
                Text("Everyone in it sees what you write, the photos you add and your iCloud name.", tableName: "Friends")
                Text("The photos don’t go into your Moments page by themselves.", tableName: "Friends")
            }
            .font(.callout)
            .foregroundStyle(Paper.muted)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            if let notice = flow.notice {
                FriendJoinNotice(notice: notice)
            }
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.join.before")
    }

    @ViewBuilder
    private var goInButtons: some View {
        PhoneActionButton(String(localized: "Join", table: "Friends")) {
            Task { await flow.goIn() }
        }
        .disabled(flow.isWaiting)
        .accessibilityIdentifier("friends.join.goIn")
        PhoneActionButton(String(localized: "Not now", table: "Friends"), kind: .plain) { close() }
            .accessibilityIdentifier("friends.join.notNow")
    }
}

private struct FriendJoinNotice: View {
    let notice: FriendChaptersModel.JoinNotice

    var body: some View {
        let words = FriendWords.notice(notice)
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: notice == .offline || notice == .failed ? "clock" : "exclamationmark.triangle")
                .foregroundStyle(notice == .offline || notice == .failed ? Paper.muted : Paper.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: words.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Paper.ink)
                if let detail = words.detail {
                    Text(verbatim: detail)
                        .font(.footnote)
                        .foregroundStyle(Paper.muted)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .phoneGroup()
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("friends.join.notice")
    }
}
