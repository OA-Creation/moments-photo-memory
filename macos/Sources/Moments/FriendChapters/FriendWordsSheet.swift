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
                FriendWordsSheet(editor: editor, starter: model.page?.starter) { model.writing?.closeEditor() }
            }
            .friendTakeOutTrouble(model.writing, isOverPhoto: isOverPhoto)
    }
}

/// What the iPhone's p18, p19, p23 and p38 say, in a sheet of the Mac: new
/// words, a change of one's own, and both versions when the words were
/// changed elsewhere meanwhile.
struct FriendWordsSheet: View {
    let editor: FriendWordsEditor
    let starter: FriendChapterPage.Writer?
    let onClose: () -> Void
    @State private var asksToDelete = false
    @FocusState private var isFocused: Bool

    var body: some View {
        PaperSheet(FriendWords.title(editor)) {
            if case .compare(let inChapter) = editor.stage {
                ScrollView { FriendWordsCompare(inChapter: inChapter, mine: editor.words, radius: PaperRadius.control, titleFont: .caption) }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    FriendWordsField(editor: editor, isFocused: $isFocused, minHeight: 140, radius: PaperRadius.control)
                    FriendWordsFootnote(editor: editor, starter: starter.flatMap(FriendWords.starterName), font: .caption, radius: PaperRadius.control)
                    if editor.record != nil { delete }
                }
            }
        } footer: {
            Button(String(localized: "Close")) { editor.closeIfKept(onClose) }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("friends.write.close")
            buttons
        }
        .frame(width: 520, height: 420)
        .interactiveDismissDisabled(editor.isNotKept)
        .friendDeleteQuestion(isAsked: $asksToDelete) { editor.deleteFromChapter() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.write.sheet")
        .onAppear { if editor.stage == .writing { isFocused = true } }
    }

    private var delete: some View {
        Button { asksToDelete = true } label: {
            Label {
                Text("Delete these words…", tableName: "Friends")
            } icon: {
                Image(systemName: "trash")
            }
            .foregroundStyle(Paper.accent)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!editor.mayDelete)
        .accessibilityIdentifier("friends.write.delete")
    }

    @ViewBuilder
    private var buttons: some View {
        switch editor.stage {
        case .compare:
            Button(String(localized: "Keep the one in the chapter", table: "Friends")) { editor.keepTheirs() }
                .accessibilityIdentifier("friends.compare.keepTheirs")
            Button(String(localized: "Use what I just wrote", table: "Friends")) { editor.useMine() }
                .buttonStyle(.borderedProminent)
                .tint(Paper.accent)
                .accessibilityIdentifier("friends.compare.useMine")
        case .writing, .sending, .full:
            FriendSendButton(editor: editor)
        }
    }
}

/// "Add to chapter", or "Done" for a change. Return alone is a new line.
struct FriendSendButton: View {
    let editor: FriendWordsEditor

    var body: some View {
        if editor.mayCheck {
            Button(FriendWords.check) { Task { await editor.check() } }
                .buttonStyle(.borderedProminent)
                .tint(Paper.accent)
                .accessibilityIdentifier("friends.write.check")
        } else {
            Button(title) { editor.send() }
                .buttonStyle(.borderedProminent)
                .tint(Paper.accent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!editor.maySend)
                .accessibilityIdentifier("friends.write.send")
        }
    }

    private var title: String {
        if case .full = editor.stage { return FriendWords.tryAgain }
        return editor.record == nil ? FriendWords.add : String(localized: "Done")
    }
}

/// A view of its own, so that a letter being composed doesn't draw the field
/// again.
private struct FriendWordsPrompt: View {
    let editor: FriendWordsEditor

    var body: some View {
        if editor.words.isEmpty {
            Text(verbatim: FriendWords.writeMore)
                .font(PaperType.memory)
                .foregroundStyle(Paper.muted)
                // Where the system's field starts its text.
                .padding(.horizontal, 5)
                .padding(10)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// The field beside an open photo (approved mock-up m12). It belongs to one
/// photo; what is typed there waits for the next time it is opened.
struct FriendWordsInlineField: View {
    let writing: FriendWritingModel
    let photo: FriendPhotoID
    let starter: FriendChapterPage.Writer?
    var isFocused: FocusState<Bool>.Binding
    @State private var editor: FriendWordsEditor?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let editor {
                FriendWordsField(editor: editor, isFocused: isFocused, minHeight: 84, radius: PaperRadius.control)
                    .frame(maxHeight: 84)
                    .overlay(alignment: .topLeading) { FriendWordsPrompt(editor: editor) }
                    // For the next words a new one: this may still be
                    // composing letters that were sent.
                    .id(editor.id)
                FriendWordsFootnote(editor: editor, starter: starter.flatMap(FriendWords.starterName), font: .caption, radius: PaperRadius.control)
                FriendSendButton(editor: editor)
            }
        }
        .onAppear { if editor == nil { editor = writing.newWords(at: photo) } }
        .onDisappear {
            // The next photo came: what is on its way goes on.
            editor?.leave(stopsSending: false)
            editor = nil
        }
        // Added, or shown above as not added: the field is for the next words.
        .onChange(of: editor?.isDone) { (_: Bool?, isDone: Bool?) in
            if isDone == true { editor = writing.newWords(at: photo) }
        }
    }
}
