import MomentsCore
import SwiftUI
import UIKit

extension View {
    func friendBringing(_ model: FriendReadingModel, isAsked: Binding<Bool>) -> some View {
        modifier(FriendBringing(model: model, isAsked: isAsked) { (flow: FriendBringFlow) in
            FriendBringSheet(model: model, flow: flow)
        })
    }
}

/// "Bring from my chapter…": from which one (approved mock-ups p15, p45), and
/// what of it goes where (p16, p17). Getting ready and why not are as when
/// photos are added.
struct FriendBringSheet: View {
    let model: FriendReadingModel
    let flow: FriendBringFlow
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var detent: PresentationDetent = Self.half
    @State private var placing: FriendBringChoice.Row?

    private static let half = PresentationDetent.fraction(0.62)

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage { page }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 4) { buttons }
                        .padding(.horizontal, PhoneMetrics.screenInset)
                        .padding(.vertical, 12)
                }
                .navigationTitle(Text(verbatim: FriendWords.title(flow)))
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(role: .close) { flow.cancel() }
                            .accessibilityIdentifier("friends.bring.close")
                    }
                }
        }
        .presentationDetents([Self.half, .large], selection: $detent)
        // A swipe doesn't call off what is on its way.
        .interactiveDismissDisabled(flow.page == .sending)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.bring.sheet")
        .sheet(item: $placing) { (row: FriendBringChoice.Row) in FriendBringPlaceSheet(model: model, flow: flow, row: row) }
        .onChange(of: flow.page, initial: true) { (_: FriendBringFlow.Page, page: FriendBringFlow.Page) in follow(page) }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }

    /// The screen stays on while photos are loaded or sent: a locked iPhone
    /// would interrupt it.
    private func follow(_ page: FriendBringFlow.Page) {
        switch page {
        case .preparing, .sending: UIApplication.shared.isIdleTimerDisabled = true
        default: UIApplication.shared.isIdleTimerDisabled = false
        }
        switch page {
        case .choose, .sending, .confirm: detent = .large
        default: detent = dynamicTypeSize.isAccessibilitySize ? .large : Self.half
        }
    }

    @ViewBuilder
    private var page: some View {
        switch flow.page {
        case .asking, .reading:
            WaitingIndicator(explanation: String(localized: "Working…"))
                .frame(maxWidth: .infinity, minHeight: 160)
        case .chapters:
            VStack(alignment: .leading, spacing: 14) {
                line(Text("From which chapter?", tableName: "Friends"))
                FriendBringChapters(flow: flow)
            }
        case .nothing:
            PaperEmptyState(
                symbol: "book.closed", title: String(localized: "No words to bring from here", table: "Friends"),
                message: String(localized: "Try another chapter, or just write something or add photos.", table: "Friends")
            ) {}
                .frame(maxWidth: .infinity)
                .padding(.top, 24)
                .accessibilityIdentifier("friends.bring.nothing")
        case .unread: FriendBringUnread(flow: flow)
        case .choose: choose
        case .sending where flow.isInOneGo: choose
        case .preparing(let done, let total): preparing(done: done, total: total)
        case .confirm, .sending, .notAdded, .notKnown: FriendBringRound(flow: flow)
        }
    }

    private func line(_ text: Text) -> some View {
        text
            .foregroundStyle(Paper.muted)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 6)
    }

    private func footnote(_ text: Text) -> some View {
        text
            .font(.footnote)
            .foregroundStyle(Paper.muted)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
    }

    private var choose: some View {
        VStack(alignment: .leading, spacing: 16) {
            line(Text("Only your own words and your own photos. Only what you tick is added.", tableName: "Friends"))
            FriendBringList(model: model, flow: flow, placing: $placing)
            footnote(Text("A copy is added with the date and time it was taken, but not the place.", tableName: "Friends"))
            footnote(Text("Words you just changed or deleted on another device that is offline may still look old here. Please have a look.", tableName: "Friends"))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.bring.choose")
    }

    private func preparing(done: Int, total: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            FriendBringPreparing(done: done, total: total)
            // What came in an earlier round stays there.
            if !flow.hasLanded { Text(verbatim: FriendWords.nothingAdded).foregroundStyle(Paper.muted) }
        }
        .font(.callout)
        .padding(.horizontal, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.bring.preparing")
    }

    // MARK: Buttons

    @ViewBuilder
    private var buttons: some View {
        switch flow.page {
        case .asking, .chapters, .reading: EmptyView()
        case .nothing:
            PhoneActionButton(FriendWords.anotherChapter) { flow.chooseAnother() }
                .accessibilityIdentifier("friends.bring.another")
        case .unread:
            PhoneActionButton(FriendWords.tryAgain) { Task { await flow.read() } }
                .accessibilityIdentifier("friends.bring.retry")
            PhoneActionButton(FriendWords.anotherChapter, kind: .plain) { flow.chooseAnother() }
                .accessibilityIdentifier("friends.bring.another")
        case .choose:
            PhoneActionButton(FriendWords.add(flow.choice)) { Task { await flow.add() } }
                .disabled(!flow.mayAdd)
                .accessibilityIdentifier("friends.bring.send")
        case .preparing: cancel
        case .sending:
            WaitingIndicator(explanation: String(localized: "Working…"))
                .accessibilityIdentifier("friends.bring.sending")
            cancel
        case .confirm:
            PhoneActionButton(FriendWords.add) { Task { await flow.add() } }
                .disabled(flow.isWorking)
                .accessibilityIdentifier("friends.bring.send")
            PhoneActionButton(String(localized: "Back", table: "Friends"), kind: .plain) { flow.back() }
                .accessibilityIdentifier("friends.bring.back")
        case .notAdded:
            PhoneActionButton(FriendWords.tryAgain) { Task { await flow.tryAgain() } }
                .disabled(!flow.mayTryAgain)
                .accessibilityIdentifier("friends.bring.again")
        case .notKnown:
            PhoneActionButton(FriendWords.check) { Task { await flow.check() } }
                .disabled(flow.isWorking)
                .accessibilityIdentifier("friends.bring.check")
        }
    }

    private var cancel: some View {
        PhoneActionButton(String(localized: "Cancel"), kind: .plain) { flow.cancel() }
            .accessibilityIdentifier("friends.bring.cancel")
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
        PhoneNavigationSheet {
            PhoneSheetPage { FriendBringPlaces(model: model, flow: flow, row: row, target: $target) }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    PhoneActionButton(String(localized: "This one", table: "Friends")) {
                        if let target { flow.put(row.id, target) }
                        dismiss()
                    }
                    .disabled(target == nil)
                    .accessibilityIdentifier("friends.bring.places.done")
                    .padding(.horizontal, PhoneMetrics.screenInset)
                    .padding(.vertical, 12)
                }
                .navigationTitle(Text(verbatim: FriendWords.whichPhoto))
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(role: .close) { dismiss() }
                            .accessibilityIdentifier("friends.bring.places.close")
                    }
                }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.bring.places.sheet")
    }
}
