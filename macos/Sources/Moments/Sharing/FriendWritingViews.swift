// high-risk: sharing: what both apps show while a person writes in a chapter with friends, or takes something out
import Foundation
import MomentsCore
import SwiftUI

extension FriendWords {
    static var add: String { String(localized: "Add to chapter", table: "Friends") }
    static var tryAgain: String { String(localized: "Try again", table: "Friends") }
    static var check: String { String(localized: "Check", table: "Friends") }
    static var toStart: String { String(localized: "Put it at the start of the chapter instead", table: "Friends") }
    static var writeMore: String { String(localized: "Write something…", table: "Friends") }
    static var write: String { String(localized: "Write something", table: "Friends") }

    @MainActor
    static func title(_ editor: FriendWordsEditor) -> String {
        switch editor.stage {
        case .compare: String(localized: "These words were changed elsewhere", table: "Friends")
        case .full(.notAdded): String(localized: "Not added", table: "Friends")
        case .writing, .sending, .full: editor.record == nil ? write : String(localized: "Edit")
        }
    }

    /// Nil for oneself and for whoever iCloud doesn't name: there are no words
    /// for those yet.
    static func starterName(_ starter: FriendChapterPage.Writer) -> String? {
        if case .named(let name) = starter { return name }
        return nil
    }

    static func notAdded(_ state: FriendWritingModel.Unsent.State) -> String {
        state == .notAdded
            ? String(localized: "Not added. Your words are still here.", table: "Friends")
            : String(localized: "Not known if it was added", table: "Friends")
    }

    static var maybeRemoved: String { String(localized: "Not known if it was removed", table: "Friends") }

    /// 33-3: something may not have been taken out.
    static func notice(_ trouble: FriendWritingModel.Trouble) -> (title: String, detail: String?) {
        // Changed after it was shown, so nobody asked iCloud to take it out.
        guard trouble.mayTryAgain else { return notice(FriendChaptersModel.JoinNotice.failed) }
        let title: String = maybeRemoved
        var isOffline = false
        if case .wait = trouble.why { isOffline = true }
        if FriendPhotoID(name: trouble.name) != nil {
            return (title, isOffline
                ? String(localized: "The photo may still be in the chapter. Try again once you’re online.", table: "Friends")
                : String(localized: "The photo may still be in the chapter.", table: "Friends"))
        }
        return (title, isOffline
            ? String(localized: "The words may still be in the chapter. Try again once you’re online.", table: "Friends")
            : String(localized: "The words may still be in the chapter.", table: "Friends"))
    }
}

extension FriendWritingModel {
    /// The field in a sheet, over the page or over an open photo.
    func sheet(isOverPhoto: Bool) -> Binding<FriendWordsEditor?> {
        Binding(
            get: { self.isPhotoOpen == isOverPhoto ? self.editor : nil },
            set: { (shown: FriendWordsEditor?) in if shown == nil, self.isPhotoOpen == isOverPhoto { self.closeEditor() } }
        )
    }
}

/// Changes one's own words.
struct FriendPencil: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "pencil")
                .font(.callout)
                .foregroundStyle(Paper.muted)
                #if os(iOS)
                .frame(width: 44, height: 44)
                #else
                .frame(width: 28, height: 28)
                #endif
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(String(localized: "Edit"))
        .accessibilityLabel(String(localized: "Edit"))
        .accessibilityIdentifier("friends.words.edit")
    }
}

/// Words that aren't in the chapter, or may not be (p33, p34), under those
/// that are.
struct FriendUnsentRow: View {
    let words: FriendWritingModel.Unsent
    let writing: FriendWritingModel
    let faceSide: CGFloat
    let nameFont: Font
    @State private var isRunning = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            FriendWordsRow(
                words: FriendChapterPage.Words(id: words.id, writer: .me, text: words.text), faceSide: faceSide, nameFont: nameFont,
                // Without their photo a field for them could only be closed.
                onEdit: words.state == .unanswered || writing.isBusy(words) || writing.mayMoveToStart(words) ? nil : { writing.open(words) }
            )
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { status.fixedSize(); action }
                VStack(alignment: .leading, spacing: 0) { status; action }
            }
            .padding(.leading, faceSide + 14)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.unsent")
    }

    private var status: some View {
        Label(FriendWords.notAdded(words.state), systemImage: "clock")
            .font(nameFont)
            .foregroundStyle(Paper.muted)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("friends.unsent.status")
    }

    @ViewBuilder
    private var action: some View {
        if words.state == .unanswered {
            button(FriendWords.check, id: "friends.unsent.check") { await writing.check(words) }
        } else if writing.mayTryAgain(words) {
            button(FriendWords.tryAgain, id: "friends.unsent.again") { await writing.tryAgain(words) }
        } else if writing.mayMoveToStart(words) {
            button(FriendWords.toStart, id: "friends.unsent.toStart") { await writing.moveToStart(words) }
        }
    }

    private func button(_ title: String, id: String, _ work: @escaping () async -> Void) -> some View {
        Button {
            isRunning = true
            Task {
                await work()
                isRunning = false
            }
        } label: {
            Text(verbatim: title)
                .font(nameFont.weight(.semibold))
                .multilineTextAlignment(.leading)
                .foregroundStyle(Paper.accent)
                #if os(iOS)
                .frame(minHeight: 44)
                #else
                .frame(minHeight: 24)
                #endif
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isRunning || writing.isBusy(words) ? 0.45 : 1)
        .disabled(isRunning || writing.isBusy(words))
        .accessibilityIdentifier(id)
    }
}

/// The system's own text field with its own undo. `MyWriting` saves what is
/// typed while the person goes on; here only the moments after which there
/// may be no other.
struct FriendWordsField: View {
    @Bindable var editor: FriendWordsEditor
    var isFocused: FocusState<Bool>.Binding
    let minHeight: CGFloat
    let radius: CGFloat
    @Environment(\.scenePhase) private var scenePhase

    #if os(iOS)
    private static let ending = UIApplication.willTerminateNotification
    #else
    private static let ending = NSApplication.willTerminateNotification
    #endif

    var body: some View {
        TextEditor(text: $editor.text)
            .font(PaperType.memory)
            .foregroundStyle(Paper.ink)
            .scrollContentBackground(.hidden)
            .focused(isFocused)
            .disabled(editor.stage != .writing)
            .background { FriendWordsProbe(editor: editor).accessibilityHidden(true) }
            .padding(10)
            .frame(minHeight: minHeight)
            .background(Paper.well, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .accessibilityLabel(FriendWords.write)
            .accessibilityIdentifier("friends.write.field")
            .onChange(of: scenePhase) { (_: ScenePhase, now: ScenePhase) in if now != .active { editor.keep() } }
            .onChange(of: isFocused.wrappedValue) { (_: Bool, isIn: Bool) in
                if isIn { editor.screenChanged() } else { editor.keep() }
            }
            .onReceive(NotificationCenter.default.publisher(for: Self.ending)) { (_: Notification) in editor.keep() }
    }
}

/// Under the field: who will see it, or what is in the way.
struct FriendWordsFootnote: View {
    let editor: FriendWordsEditor
    /// Whoever started the chapter; nil if it can't be said who that is.
    let starter: String?
    let font: Font
    let radius: CGFloat

    var body: some View {
        Group {
            if case .full(let state) = editor.stage { full(state) } else { said }
        }
        .font(font)
        .foregroundStyle(Paper.muted)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("friends.write.footnote")
    }

    /// 33-2: seen at a glance, as on the page of a photo.
    private func full(_ state: FriendWritingModel.Unsent.State) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.body)
                .foregroundStyle(Paper.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                if let starter {
                    Text("\(starter)’s iCloud is full", tableName: "Friends")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Paper.ink)
                    Text("You can add more once \(starter) has made space.", tableName: "Friends")
                }
                Text(verbatim: FriendWords.notAdded(state))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .background(Paper.well, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    private var said: some View {
        VStack(alignment: .leading, spacing: 4) {
            if editor.isNotKept {
                Text(verbatim: String(localized: "Moments couldn’t save this, so it wasn’t sent.", table: "Recent"))
                    .foregroundStyle(Paper.accent)
                    .accessibilityIdentifier("friends.write.notKept")
            }
            Text("Everyone in this chapter can see it. If the photo is removed later, your words stay in the chapter.", tableName: "Friends")
        }
    }
}

/// p23: what stands in the chapter now, and what this person wrote.
struct FriendWordsCompare: View {
    let inChapter: String
    let mine: String
    let radius: CGFloat
    let titleFont: Font

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            version(Text("In the chapter now", tableName: "Friends"), inChapter)
                .accessibilityIdentifier("friends.compare.chapter")
            version(Text("What you just wrote", tableName: "Friends"), mine)
                .padding(.top, 8)
                .accessibilityIdentifier("friends.compare.mine")
        }
    }

    private func version(_ title: Text, _ words: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            title
                .font(titleFont.weight(.semibold))
                .foregroundStyle(Paper.muted)
                .padding(.horizontal, 12)
            Text(verbatim: words)
                .font(PaperType.memory)
                .foregroundStyle(Paper.ink)
                .textSelection(.enabled)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Paper.well, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}

extension FriendWordsEditor {
    /// The person's way out. If this device can't store the words, the field
    /// stays once and says so.
    func closeIfKept(_ close: () -> Void) {
        let knew: Bool = isNotKept
        if keep() || knew { close() }
    }
}

extension View {
    /// p38, before one's own words are deleted.
    func friendDeleteQuestion(isAsked: Binding<Bool>, delete: @escaping () -> Void) -> some View {
        alert(Text("Delete these words?", tableName: "Friends"), isPresented: isAsked) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive, action: delete)
        } message: {
            Text("Nobody in the chapter will see them anymore. A copy stays in “What I wrote”.", tableName: "Friends")
        }
    }

    /// p21, before one's own photo is taken out.
    func friendRemoveQuestion(isAsked: Binding<Bool>, remove: @escaping () -> Void) -> some View {
        alert(Text("Remove this photo from the chapter?", tableName: "Friends"), isPresented: isAsked) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive, action: remove)
        } message: {
            Text(
                "Nobody will see it here anymore. The words under it stay, marked “Photo removed”. Copies already saved can’t be taken back.",
                tableName: "Friends"
            )
        }
    }

    /// Something may not have been taken out: it is still shown, and nothing
    /// says that it is gone.
    func friendTakeOutTrouble(_ writing: FriendWritingModel?, isOverPhoto: Bool) -> some View {
        modifier(FriendTakeOutTrouble(writing: writing, isOverPhoto: isOverPhoto))
    }
}

private struct FriendTakeOutTrouble: ViewModifier {
    let writing: FriendWritingModel?
    let isOverPhoto: Bool

    func body(content: Content) -> some View {
        // Not under an open field, where it couldn't come up.
        let trouble: FriendWritingModel.Trouble? = writing?.isPhotoOpen == isOverPhoto && writing?.editor == nil ? writing?.trouble : nil
        let isShown = Binding<Bool>(get: { trouble != nil }, set: { (shown: Bool) in
            if !shown, let trouble, writing?.isPhotoOpen == isOverPhoto { writing?.callOff(trouble) }
        })
        content.alert(Text(verbatim: trouble.map(FriendWords.notice)?.title ?? FriendWords.maybeRemoved), isPresented: isShown, presenting: trouble) { (trouble: FriendWritingModel.Trouble) in
            if trouble.mayTryAgain {
                Button("Cancel", role: .cancel) { writing?.callOff(trouble) }
                Button(FriendWords.tryAgain) { writing?.takeOut(trouble.name) }
            } else {
                Button("OK", role: .cancel) { writing?.callOff(trouble) }
            }
        } message: { (trouble: FriendWritingModel.Trouble) in
            if let detail = FriendWords.notice(trouble).detail { Text(verbatim: detail) }
        }
    }
}
