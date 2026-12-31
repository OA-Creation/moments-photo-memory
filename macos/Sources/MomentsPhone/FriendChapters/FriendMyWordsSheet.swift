import MomentsCore
import SwiftUI

extension View {
    /// "What I wrote" over the page of a chapter, or over the Chapters page
    /// while none is open (`page` is nil).
    func friendMyWords(over page: FriendReadingModel?) -> some View { modifier(FriendMyWordsPresenting(page: page)) }
}

private struct FriendMyWordsPresenting: ViewModifier {
    let page: FriendReadingModel?
    private let host = FriendChaptersHost.shared
    @Environment(PhoneRouter.self) private var router: PhoneRouter?

    init(page: FriendReadingModel?) { self.page = page }

    func body(content: Content) -> some View {
        let shown = Binding<MyWordsModel?>(get: { host.reading === page ? host.myWords : nil }, set: { (now: MyWordsModel?) in
            if now == nil, host.reading === page { host.myWords = nil }
        })
        content.sheet(item: shown, onDismiss: grantWish) { (model: MyWordsModel) in
            FriendMyWordsSheet(model: model) { if host.myWords === model { host.myWords = nil } }
        }
    }

    /// Another chapter takes the place of the open one.
    private func grantWish() {
        guard let router, router.chaptersPath.allSatisfy(\.isFriendChapter), let card = host.grantWish() else { return }
        router.chaptersPath = [.friendChapter(card.zone)]
    }
}

/// "What I wrote" (approved mock-up p24).
struct FriendMyWordsSheet: View {
    let model: MyWordsModel
    let onClose: () -> Void
    @State private var wantsFile = false

    init(model: MyWordsModel, onClose: @escaping () -> Void) {
        self.model = model
        self.onClose = onClose
    }

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                FriendMyWordsList(model: model, group: FriendPhoneGroup(), actionFont: .callout, detailFont: .footnote, spacing: 20)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                PhoneActionButton(FriendWords.saveAsText, kind: .plain) { wantsFile = true }
                    .disabled(model.isEmpty)
                    .accessibilityIdentifier("friends.mine.save")
                    .padding(.horizontal, PhoneMetrics.screenInset)
                    .padding(.vertical, 12)
            }
            .navigationTitle(Text(verbatim: FriendWords.myWords))
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .close, action: onClose)
                        .accessibilityIdentifier("friends.mine.close")
                }
            }
        }
        .presentationDetents([.large])
        .friendMyWordsExport(model, isAsked: $wantsFile)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.mine.sheet")
    }
}
