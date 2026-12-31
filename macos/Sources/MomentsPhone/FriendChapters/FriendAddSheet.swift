import MomentsCore
import SwiftUI
import UIKit

extension View {
    func friendAdding(_ model: FriendReadingModel, isAsked: Binding<Bool>) -> some View {
        modifier(FriendAdding(model: model, isAsked: isAsked) { (flow: FriendAddFlow, copies: FriendAddCopies) in
            FriendAddSheet(flow: flow, copies: copies)
        })
    }
}

/// What becomes of the photos somebody picked: getting them ready (approved
/// mock-up p14), what goes into the chapter (p13), and why it isn't there
/// (p35).
struct FriendAddSheet: View {
    let flow: FriendAddFlow
    let copies: FriendAddCopies
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var detent: PresentationDetent = Self.half

    private static let half = PresentationDetent.fraction(0.5)
    private static let tall = PresentationDetent.fraction(0.74)

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage { page }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    button
                        .padding(.horizontal, PhoneMetrics.screenInset)
                        .padding(.vertical, 12)
                }
                .navigationTitle(Text(verbatim: FriendWords.title(flow)))
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(role: .close) { flow.cancel() }
                            .accessibilityIdentifier("friends.add.close")
                    }
                }
        }
        .presentationDetents([Self.half, Self.tall, .large], selection: $detent)
        // A swipe doesn't call off what is on its way.
        .interactiveDismissDisabled(flow.page == .sending)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.add.sheet")
        .onChange(of: flow.page, initial: true) { (_: FriendAddFlow.Page, page: FriendAddFlow.Page) in follow(page) }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }

    /// The screen stays on while photos are loaded or sent: a locked iPhone
    /// would interrupt it.
    private func follow(_ page: FriendAddFlow.Page) {
        let isUnderWay: Bool
        switch page {
        case .preparing, .sending: isUnderWay = true
        case .confirm, .notAdded, .notKnown: isUnderWay = false
        }
        UIApplication.shared.isIdleTimerDisabled = isUnderWay
        if dynamicTypeSize.isAccessibilitySize { detent = .large; return }
        switch page {
        case .confirm, .sending: detent = Self.tall
        case .preparing, .notAdded, .notKnown: detent = Self.half
        }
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
        FriendAddTiles(photos: photos, copies: copies, ratio: 122 / 138, spacing: 8, radius: PhoneRadius.thumbnail)
    }

    private func preparing(done: Int, total: Int) -> some View {
        let current: Int = min(done + 1, max(total, 1))
        return VStack(alignment: .leading, spacing: 14) {
            tiles(Array(0 ..< flow.count))
            ProgressView(value: Double(min(done, total)), total: Double(max(total, 1)))
                .tint(Paper.accent)
            Text("Photo \(current) is downloading from iCloud. Nothing has been added yet.", tableName: "Friends")
                .font(.callout.monospacedDigit())
                .foregroundStyle(Paper.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 6)
                .accessibilityIdentifier("friends.add.preparing")
        }
    }

    // MARK: What goes

    @ViewBuilder
    private var confirmation: some View {
        if let round = flow.round {
            VStack(alignment: .leading, spacing: 14) {
                tiles(round.photos)
                if flow.page == .sending {
                    WaitingIndicator(explanation: String(localized: "Working…"))
                        .frame(maxWidth: .infinity)
                        .accessibilityIdentifier("friends.add.sending")
                }
                VStack(alignment: .leading, spacing: 0) {
                    let facts: [FriendAddFact] = FriendAddFact.all(round, of: flow)
                    ForEach(facts) { (fact: FriendAddFact) in
                        if fact.id != facts.first?.id { Rectangle().fill(Paper.rule).frame(height: 1) }
                        row(fact)
                    }
                }
                .padding(.horizontal, 16)
                .phoneGroup()
                if let left = FriendWords.left(flow) {
                    Text(verbatim: left)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(Paper.muted)
                        .padding(.horizontal, 12)
                        .accessibilityIdentifier("friends.add.left")
                }
            }
        }
    }

    private func row(_ fact: FriendAddFact) -> some View {
        HStack(spacing: 14) {
            Image(systemName: fact.symbol)
                .foregroundStyle(Paper.ink)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: fact.title)
                    .font(.subheadline)
                    .foregroundStyle(Paper.ink)
                if let detail = fact.detail {
                    Text(verbatim: detail)
                        .font(.footnote)
                        .foregroundStyle(Paper.muted)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("friends.add.fact.\(fact.id)")
    }

    // MARK: Why not

    private var trouble: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let note = FriendAddFact.trouble(of: flow, myName: myName) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Image(systemName: note.symbol)
                        .foregroundStyle(Paper.accent)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: note.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Paper.ink)
                        if let detail = note.detail {
                            Text(verbatim: detail)
                                .font(.footnote)
                                .foregroundStyle(Paper.muted)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(16)
                .phoneGroup()
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("friends.add.reason")
            }
            tiles(flow.round?.photos ?? flow.failed)
        }
    }

    // MARK: Buttons

    @ViewBuilder
    private var button: some View {
        switch flow.page {
        case .preparing, .sending:
            PhoneActionButton(String(localized: "Cancel"), kind: .plain) { flow.cancel() }
                .accessibilityIdentifier("friends.add.cancel")
        case .confirm:
            PhoneActionButton(FriendWords.add) { Task { await flow.add() } }
                .disabled(flow.isWorking)
                .accessibilityIdentifier("friends.add.send")
        case .notAdded:
            if flow.mayTryAgain {
                PhoneActionButton(FriendWords.tryAgain) { Task { await flow.tryAgain() } }
                    .accessibilityIdentifier("friends.add.again")
            } else {
                PhoneActionButton(FriendWords.notNow, kind: .plain) { flow.cancel() }
                    .accessibilityIdentifier("friends.add.notNow")
            }
        case .notKnown:
            PhoneActionButton(FriendWords.check) { Task { await flow.check() } }
                .disabled(flow.isWorking)
                .accessibilityIdentifier("friends.add.check")
        }
    }
}
