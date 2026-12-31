import MomentsCore
import SwiftUI

extension View {
    /// The field for words, and what couldn't be taken out, over the page of
    /// a chapter or over an open photo.
    func friendWriting(_ model: FriendReadingModel, isOverPhoto: Bool) -> some View {
        modifier(FriendWritingSheets(model: model, isOverPhoto: isOverPhoto))
    }
}

private struct FriendWritingSheets: ViewModifier {
    let model: FriendReadingModel
    let isOverPhoto: Bool

    func body(content: Content) -> some View {
        content
            .sheet(item: model.writing?.sheet(isOverPhoto: isOverPhoto) ?? .constant(nil)) { (editor: FriendWordsEditor) in
                FriendWriteSheet(editor: editor, starter: model.page?.starter) { model.writing?.closeEditor() }
            }
            .friendTakeOutTrouble(model.writing, isOverPhoto: isOverPhoto)
    }
}

/// "Write something" (approved mock-up p18), "Edit" (p19, p38), and when the
/// words were changed elsewhere meanwhile, both versions (p23).
struct FriendWriteSheet: View {
    let editor: FriendWordsEditor
    let starter: FriendChapterPage.Writer?
    let onClose: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var detent: PresentationDetent = Self.half
    @State private var asksToDelete = false
    @FocusState private var isFocused: Bool

    private static let half = PresentationDetent.fraction(0.62)

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage { page }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 4) { buttons }
                        .padding(.horizontal, PhoneMetrics.screenInset)
                        .padding(.vertical, 12)
                }
                .navigationTitle(Text(verbatim: FriendWords.title(editor)))
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(role: .close) { editor.closeIfKept(onClose) }
                            .accessibilityIdentifier("friends.write.close")
                    }
                }
        }
        .presentationDetents([Self.half, .large], selection: $detent)
        // Words this device couldn't store don't go with a swipe.
        .interactiveDismissDisabled(editor.isNotKept)
        .friendDeleteQuestion(isAsked: $asksToDelete) { editor.deleteFromChapter() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.write.sheet")
        .onAppear {
            if dynamicTypeSize.isAccessibilitySize { detent = .large }
            if editor.stage == .writing { isFocused = true }
        }
    }

    @ViewBuilder
    private var page: some View {
        if case .compare(let inChapter) = editor.stage {
            FriendWordsCompare(inChapter: inChapter, mine: editor.words, radius: PhoneRadius.field, titleFont: .footnote)
        } else {
            VStack(alignment: .leading, spacing: 14) {
                FriendWordsField(editor: editor, isFocused: $isFocused, minHeight: 150, radius: PhoneRadius.field)
                FriendWordsFootnote(editor: editor, starter: starter.flatMap(FriendWords.starterName), font: .footnote, radius: PhoneRadius.field)
                    .padding(.horizontal, isFull ? 0 : 12)
                if editor.record != nil { deleteRow }
            }
        }
    }

    /// Then the note has a ground of its own.
    private var isFull: Bool {
        if case .full = editor.stage { return true }
        return false
    }

    private var deleteRow: some View {
        Button {
            isFocused = false
            asksToDelete = true
        } label: {
            Label {
                Text("Delete these words…", tableName: "Friends")
                    .multilineTextAlignment(.leading)
            } icon: {
                Image(systemName: "trash")
            }
            .font(.callout)
            .foregroundStyle(Paper.accent)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .phoneGroup()
        .disabled(!editor.mayDelete)
        .accessibilityIdentifier("friends.write.delete")
    }

    @ViewBuilder
    private var buttons: some View {
        switch editor.stage {
        case .compare:
            PhoneActionButton(String(localized: "Use what I just wrote", table: "Friends")) { editor.useMine() }
                .accessibilityIdentifier("friends.compare.useMine")
            PhoneActionButton(String(localized: "Keep the one in the chapter", table: "Friends"), kind: .plain) { editor.keepTheirs() }
                .accessibilityIdentifier("friends.compare.keepTheirs")
        case .full(.unanswered):
            PhoneActionButton(FriendWords.check) { Task { await editor.check() } }
                .accessibilityIdentifier("friends.write.check")
        case .writing, .sending, .full:
            FriendWriteSendButton(editor: editor)
        }
    }
}

/// "Add to chapter", or "Done" for a change. A view of its own, so that a
/// letter being composed doesn't draw the field again.
private struct FriendWriteSendButton: View {
    let editor: FriendWordsEditor

    var body: some View {
        PhoneActionButton(title) { editor.send() }
            .disabled(!editor.maySend)
            .accessibilityIdentifier("friends.write.send")
    }

    private var title: String {
        if case .full = editor.stage { return FriendWords.tryAgain }
        return editor.record == nil ? FriendWords.add : String(localized: "Done")
    }
}
