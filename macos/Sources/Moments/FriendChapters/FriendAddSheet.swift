import MomentsCore
import SwiftUI

extension View {
    func friendAdding(_ model: FriendReadingModel, isAsked: Binding<Bool>) -> some View {
        modifier(FriendAdding(model: model, isAsked: isAsked) { (flow: FriendAddFlow, copies: FriendAddCopies) in
            FriendAddSheet(flow: flow, copies: copies)
        })
    }
}

/// "Add photos…" on the Mac: what goes into the chapter (approved mock-up
/// m10); getting them ready and why they aren't there as when a chapter is
/// started (m05).
struct FriendAddSheet: View {
    let flow: FriendAddFlow
    let copies: FriendAddCopies
    @AppStorage(AuthorNames.myNameKey) private var myName = ""

    var body: some View {
        page
            .fixedSize(horizontal: false, vertical: true)
            .interactiveDismissDisabled()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("friends.add.sheet")
    }

    @ViewBuilder
    private var page: some View {
        switch flow.page {
        case .preparing(let done, let total): preparing(done: done, total: total)
        case .confirm, .sending: confirmation
        case .notAdded, .notKnown: trouble
        }
    }

    private func tiles(_ photos: [Int]) -> some View {
        FriendAddTiles(photos: photos, copies: copies, ratio: 235 / 139, spacing: 16, radius: PaperRadius.photo)
    }

    private func leave(_ title: String, id: String) -> some View {
        Button(title) { flow.cancel() }
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier(id)
    }

    // MARK: Getting ready

    private func preparing(done: Int, total: Int) -> some View {
        let current: Int = min(done + 1, max(total, 1))
        return PaperSheet(FriendWords.title(flow), titleID: "friends.add.preparing") {
            VStack(alignment: .leading, spacing: 12) {
                ProgressView(value: Double(min(done, total)), total: Double(max(total, 1)))
                    .tint(Paper.accent)
                Text("Photo \(current) of \(total). Some have to be downloaded from iCloud first.", tableName: "Friends")
                    .foregroundStyle(Paper.muted)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
        } footer: {
            Text(verbatim: FriendWords.nothingAdded)
                .foregroundStyle(Paper.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
            leave(String(localized: "Cancel"), id: "friends.add.cancel")
        }
        .frame(width: 440)
    }

    // MARK: What goes

    private var confirmation: some View {
        PaperSheet(FriendWords.title(flow), titleID: "friends.add.confirm") {
            if let round = flow.round {
                VStack(alignment: .leading, spacing: 12) {
                    tiles(round.photos)
                    if flow.page == .sending {
                        WaitingIndicator(explanation: String(localized: "Working…"))
                            .frame(maxWidth: .infinity)
                            .accessibilityIdentifier("friends.add.sending")
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        // How much it takes stands below.
                        ForEach(FriendAddFact.all(round, of: flow).filter { $0.id != "size" }) { (fact: FriendAddFact) in
                            // Who comes later stands on the iPhone only, as approved.
                            Text(verbatim: fact.id == "who" ? fact.title : fact.line)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("friends.add.fact.\(fact.id)")
                        }
                        if let left = FriendWords.left(flow) {
                            Text(verbatim: left)
                                .monospacedDigit()
                                .accessibilityIdentifier("friends.add.left")
                        }
                    }
                    .font(.callout)
                    .foregroundStyle(Paper.muted)
                }
            }
        } footer: {
            if let round = flow.round {
                Text(verbatim: FriendWords.size(round.bytes, starter: flow.starter))
                    .foregroundStyle(Paper.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("friends.add.fact.size")
            }
            leave(String(localized: "Cancel"), id: "friends.add.cancel")
            Button(FriendWords.add) { Task { await flow.add() } }
                .buttonStyle(.borderedProminent)
                .tint(Paper.accent)
                .keyboardShortcut(.defaultAction)
                .disabled(flow.isWorking || flow.page == .sending)
                .accessibilityIdentifier("friends.add.send")
        }
        .frame(width: 667)
    }

    // MARK: Why not

    private var trouble: some View {
        PaperSheet(FriendWords.title(flow), titleID: "friends.add.trouble") {
            VStack(alignment: .leading, spacing: 12) {
                if let note = FriendAddFact.trouble(of: flow, myName: myName) {
                    PaperStatus(.info, note.title)
                        .accessibilityIdentifier("friends.add.reason")
                    if let detail = note.detail {
                        Text(verbatim: detail)
                            .font(.callout)
                            .foregroundStyle(Paper.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let round = flow.round { tiles(round.photos) }
            }
        } footer: {
            leave(FriendWords.notNow, id: "friends.add.notNow")
            if flow.page == .notKnown {
                again(FriendWords.check, id: "friends.add.check") { await flow.check() }
                    .disabled(flow.isWorking)
            } else {
                again(FriendWords.tryAgain, id: "friends.add.again") { await flow.tryAgain() }
                    .disabled(!flow.mayTryAgain)
            }
        }
        .frame(width: 480)
    }

    private func again(_ title: String, id: String, _ work: @escaping () async -> Void) -> some View {
        Button(title) { Task { await work() } }
            .buttonStyle(.borderedProminent)
            .tint(Paper.accent)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier(id)
    }
}
