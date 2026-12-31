import MomentsCore
import SwiftUI

/// "What I wrote" in a sheet of the Mac (approved mock-up m13).
struct FriendMyWordsSheet: View {
    let model: MyWordsModel
    let onClose: () -> Void
    @State private var wantsFile = false

    init(model: MyWordsModel, onClose: @escaping () -> Void) {
        self.model = model
        self.onClose = onClose
    }

    var body: some View {
        PaperSheet(FriendWords.myWords) {
            ScrollView {
                FriendMyWordsList(model: model, group: FriendMacGroup(), actionFont: .body, detailFont: .callout, spacing: 16)
            }
            .scrollBounceBehavior(.basedOnSize)
        } footer: {
            Button(FriendWords.saveAsText) { wantsFile = true }
                .disabled(model.isEmpty)
                .accessibilityIdentifier("friends.mine.save")
            Button(String(localized: "Done"), action: onClose)
                .buttonStyle(.borderedProminent)
                .tint(Paper.accent)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("friends.mine.close")
        }
        .frame(width: 520, height: 520)
        .friendMyWordsExport(model, isAsked: $wantsFile)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.mine.sheet")
    }
}
