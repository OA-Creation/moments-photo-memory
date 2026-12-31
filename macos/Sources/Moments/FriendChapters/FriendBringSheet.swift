import MomentsCore
import SwiftUI

extension View {
    func friendBringing(_ model: FriendReadingModel, isAsked: Binding<Bool>) -> some View {
        modifier(FriendBringing(model: model, isAsked: isAsked) { (flow: FriendBringFlow) in
            FriendBringSheet(model: model, flow: flow)
        })
    }
}

/// "Bring from my chapter…" on the Mac: which words go under which photo and
/// which photos go along (approved mock-up m11). The chapters and "Which photo
/// is this about?" as on the iPhone (p15, p17, p45), getting ready and why not
/// as when photos are added.
struct FriendBringSheet: View {
    let model: FriendReadingModel
    let flow: FriendBringFlow
    @State private var placing: FriendBringChoice.Row?

    var body: some View {
        page
            .interactiveDismissDisabled()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("friends.bring.sheet")
            .sheet(item: $placing) { (row: FriendBringChoice.Row) in
                FriendBringPlaceSheet(model: model, flow: flow, row: row)
            }
    }

    @ViewBuilder
    private var page: some View {
        switch flow.page {
        case .asking, .chapters, .reading, .unread, .nothing: before
        case .choose: choose
        case .sending where flow.isInOneGo: choose
        case .preparing(let done, let total): preparing(done: done, total: total)
        case .confirm, .sending, .notAdded, .notKnown: part
        }
    }

    private func leave(_ title: String, id: String) -> some View {
        Button(title) { flow.cancel() }
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier(id)
    }

    private var cancel: some View { leave(String(localized: "Cancel"), id: "friends.bring.cancel") }

    private func main(_ title: String, id: String, _ work: @escaping () async -> Void) -> some View {
        Button(title) { Task { await work() } }
            .buttonStyle(.borderedProminent)
            .tint(Paper.accent)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier(id)
    }

    // MARK: Which chapter

    private var before: some View {
        PaperSheet(
            FriendWords.title(flow), subtitle: flow.page == .chapters ? String(localized: "From which chapter?", table: "Friends") : nil,
            titleID: "friends.bring.title"
        ) {
            switch flow.page {
            case .nothing:
                PaperEmptyState(
                    symbol: "book.closed", title: String(localized: "No words to bring from here", table: "Friends"),
                    message: String(localized: "Try another chapter, or just write something or add photos.", table: "Friends")
                ) {}
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("friends.bring.nothing")
            case .unread: FriendBringUnread(flow: flow)
            case .chapters: ScrollView { FriendBringChapters(flow: flow) }
            default:
                WaitingIndicator(explanation: String(localized: "Working…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } footer: {
            cancel
            switch flow.page {
            case .nothing: main(FriendWords.anotherChapter, id: "friends.bring.another") { flow.chooseAnother() }
            case .unread:
                Button(FriendWords.anotherChapter) { flow.chooseAnother() }
                    .accessibilityIdentifier("friends.bring.another")
                main(FriendWords.tryAgain, id: "friends.bring.retry") { await flow.read() }
            default: EmptyView()
            }
        }
        .frame(width: 560, height: 480)
    }

    // MARK: What goes, and where

    private var choose: some View {
        PaperSheet(FriendWords.bringTitle, subtitle: explanation, titleID: "friends.bring.title") {
            ScrollView { FriendBringList(model: model, flow: flow, placing: $placing) }
                .accessibilityIdentifier("friends.bring.choose")
        } footer: {
            HStack(spacing: 14) {
                if let choice = flow.choice {
                    Text(verbatim: FriendWords.counts(choice))
                        .foregroundStyle(Paper.muted)
                        .monospacedDigit()
                        .accessibilityIdentifier("friends.bring.counts")
                }
                if flow.page == .sending { sending }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            cancel
            main(FriendWords.add, id: "friends.bring.send") { await flow.add() }
                .disabled(!flow.mayAdd)
        }
        .frame(width: 689, height: 610)
    }

    private var sending: some View {
        WaitingIndicator(explanation: String(localized: "Working…"))
            .accessibilityIdentifier("friends.bring.sending")
    }

    private var explanation: String {
        [
            String(localized: "Only your own words and your own photos. Only what you tick is added.", table: "Friends"),
            String(localized: "A copy is added with the date and time it was taken, but not the place.", table: "Friends"),
        ].joined(separator: FriendWords.isChinese ? "" : " ")
            + "\n" + String(localized: "Words you just changed or deleted on another device that is offline may still look old here. Please have a look.", table: "Friends")
    }

    // MARK: Getting ready

    private func preparing(done: Int, total: Int) -> some View {
        PaperSheet(FriendWords.title(flow), titleID: "friends.bring.preparing") {
            FriendBringPreparing(done: done, total: total)
        } footer: {
            // What came in an earlier round stays there.
            if !flow.hasLanded {
                Text(verbatim: FriendWords.nothingAdded)
                    .foregroundStyle(Paper.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            cancel
        }
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Only a part can go, and why not

    private var part: some View {
        PaperSheet(FriendWords.title(flow), titleID: "friends.bring.part") {
            FriendBringRound(flow: flow)
        } footer: {
            switch flow.page {
            case .confirm:
                Button(String(localized: "Back", table: "Friends")) { flow.back() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("friends.bring.back")
                main(FriendWords.add, id: "friends.bring.send") { await flow.add() }
                    .disabled(flow.isWorking)
            case .notAdded:
                leave(FriendWords.notNow, id: "friends.bring.notNow")
                main(FriendWords.tryAgain, id: "friends.bring.again") { await flow.tryAgain() }
                    .disabled(!flow.mayTryAgain)
            case .notKnown:
                leave(FriendWords.notNow, id: "friends.bring.notNow")
                main(FriendWords.check, id: "friends.bring.check") { await flow.check() }
                    .disabled(flow.isWorking)
            default:
                sending.frame(maxWidth: .infinity, alignment: .leading)
                cancel
            }
        }
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct FriendBringPlaceSheet: View {
    let model: FriendReadingModel
    let flow: FriendBringFlow
    let row: FriendBringChoice.Row
    @Environment(\.dismiss) private var dismiss
    @State private var target: FriendBringChoice.Target?

    init(model: FriendReadingModel, flow: FriendBringFlow, row: FriendBringChoice.Row) {
        self.model = model
        self.flow = flow
        self.row = row
        _target = State(initialValue: row.target)
    }

    var body: some View {
        PaperSheet(FriendWords.whichPhoto, titleID: "friends.bring.places") {
            ScrollView { FriendBringPlaces(model: model, flow: flow, row: row, target: $target) }
        } footer: {
            Button(String(localized: "Cancel")) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("friends.bring.places.cancel")
            Button(String(localized: "This one", table: "Friends")) {
                if let target { flow.put(row.id, target) }
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .tint(Paper.accent)
            .keyboardShortcut(.defaultAction)
            .disabled(target == nil)
            .accessibilityIdentifier("friends.bring.places.done")
        }
        .frame(width: 600, height: 560)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.bring.places.sheet")
    }
}
