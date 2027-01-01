// high-risk: sharing: shows all that a person wrote for chapters with friends on this device, and lets go of it when asked
import Foundation
import MomentsCore
import SwiftUI
import UniformTypeIdentifiers

extension FriendWords {
    static var myWords: String { String(localized: "What I wrote", table: "Friends") }
    static var saveAsText: String { String(localized: "Save as text…", table: "Friends") }

    /// "Dec 29". The year only if it isn't this one.
    static func written(_ date: Date, now: Date = FriendWords.now) -> String {
        let isThisYear: Bool = Calendar.current.isDate(date, equalTo: now, toGranularity: .year)
        return date.formatted(isThisYear ? .dateTime.month(.abbreviated).day() : .dateTime.year().month(.abbreviated).day())
    }

    private static func mayHaveReached(_ chapter: String?) -> String {
        chapter.map { (title: String) in String(localized: "Not known if it reached “\(title)”", table: "Friends") }
            ?? String(localized: "Not known if it was added", table: "Friends")
    }

    /// - Parameter chapter: its name, while it can be opened.
    static func status(_ row: MyWordsModel.Row, chapter: String?) -> String {
        switch row.state {
        case .added: [chapter, written(row.writtenAt)].compactMap { $0 }.joined(separator: " · ")
        case .unanswered, .notKnown: mayHaveReached(chapter)
        case .notAdded, .draft:
            chapter == nil || row.isSettled
                ? String(localized: "Not added. Your words are still here.", table: "Friends")
                : String(localized: "Not in the chapter yet, only here", table: "Friends")
        }
    }

    static func unfinished(_ unfinished: MyWordsModel.Unfinished) -> (title: String, detail: String) {
        let chapter: String = unfinished.card.title
        switch unfinished.kind {
        case .photos: return (photos(unfinished.count), mayHaveReached(chapter))
        case .stop: return (chapter, String(localized: "Not sure if sharing has stopped", table: "Friends"))
        case .other: return (chapter, String(localized: "Not settled yet", table: "Friends"))
        }
    }

    static func notice(_ notice: MyWordsModel.Notice) -> (title: String, detail: String?) {
        Self.notice(notice == .offline ? FriendChaptersModel.JoinNotice.offline : .failed)
    }
}

/// The way to it, in the list of a chapter's people and where there is no
/// chapter any more.
struct FriendMyWordsRow<Group: ViewModifier>: View {
    let group: Group
    let nameFont: Font
    let detailFont: Font
    let open: () -> Void

    var body: some View {
        Button(action: open) { FriendPeopleRow(symbol: "book", title: FriendWords.myWords, nameFont: nameFont, detailFont: detailFont) }
            .buttonStyle(.plain)
            .modifier(group)
            .accessibilityIdentifier("friends.mine.open")
    }
}

/// "What I wrote" (p24, m13): what isn't settled, what was added, and what
/// the person left only here. It sends nothing itself.
struct FriendMyWordsList<Group: ViewModifier>: View {
    let model: MyWordsModel
    /// How each app draws a group of rows.
    let group: Group
    let actionFont: Font
    let detailFont: Font
    let spacing: CGFloat
    private let host = FriendChaptersHost.shared
    @State private var asked: MyWordsModel.Row?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(model: MyWordsModel, group: Group, actionFont: Font, detailFont: Font, spacing: CGFloat) {
        self.model = model
        self.group = group
        self.actionFont = actionFont
        self.detailFont = detailFont
        self.spacing = spacing
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            if let notice = model.notice {
                let words = FriendWords.notice(notice)
                note(words.title, words.detail).accessibilityIdentifier("friends.mine.notice")
            }
            if model.isUnread || model.mayMissSome {
                note(String(localized: "Not everything loaded. Some may be missing.", table: "Friends"), nil) {
                    button(FriendWords.tryAgain, id: "friends.mine.retry") { model.load() }
                }
                .accessibilityIdentifier("friends.mine.incomplete")
            }
            if model.damaged > 0 {
                note(String(localized: "\(model.damaged) texts can’t be opened. The files are still here.", table: "Friends"), nil)
                    .accessibilityIdentifier("friends.mine.damaged")
            }
            if !model.open.isEmpty || !model.unfinished.isEmpty {
                section(String(localized: "Not settled yet", table: "Friends"), model.open, unfinished: model.unfinished)
            }
            if !model.added.isEmpty { section(String(localized: "Added to chapters", table: "Friends"), model.added) }
            if !model.kept.isEmpty { section(String(localized: "Not added", table: "Friends"), model.kept) }
            if model.isEmpty, !model.isUnread, model.damaged == 0, model.unfinished.isEmpty {
                Text("What you write in chapters with friends stays here.", tableName: "Friends")
                    .font(actionFont)
                    .foregroundStyle(Paper.muted)
                    .padding(.horizontal, 12)
                    .accessibilityIdentifier("friends.mine.empty")
            }
            Text(
                "Only you can see this, and only what you wrote on this device. It stays when a photo is removed, when you leave or when sharing stops. If you delete Moments, it is gone.",
                tableName: "Friends"
            )
            .font(detailFont)
            .foregroundStyle(Paper.muted)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .accessibilityIdentifier("friends.mine.footnote")
        }
        .alert(Text("Delete these words?", tableName: "Friends"), isPresented: isAsked, presenting: asked) { (row: MyWordsModel.Row) in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { model.discard(row) }
        } message: { (row: MyWordsModel.Row) in
            Text("“\(Self.short(row.text))” will be gone from this device for good.", tableName: "Friends")
        }
    }

    private var isAsked: Binding<Bool> { Binding(get: { asked != nil }, set: { (shown: Bool) in if !shown { asked = nil } }) }

    /// Enough to know them by.
    private static func short(_ text: String) -> String { text.count > 120 ? text.prefix(120) + "…" : text }

    private func section(_ title: String, _ rows: [MyWordsModel.Row], unfinished: [MyWordsModel.Unfinished] = []) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: title)
                .font(detailFont.weight(.semibold))
                .foregroundStyle(Paper.muted)
                .padding(.horizontal, 12)
                .accessibilityAddTraits(.isHeader)
            // Built only as they come by: there may be very many.
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { (row: MyWordsModel.Row) in
                    if row.id != rows.first?.id { line }
                    self.row(row)
                }
                ForEach(unfinished) { (item: MyWordsModel.Unfinished) in
                    if !rows.isEmpty || item.id != unfinished.first?.id { line }
                    self.unfinished(item)
                }
            }
            .modifier(group)
        }
    }

    private var line: some View { Rectangle().fill(Paper.rule).frame(height: 1).padding(.horizontal, 16) }

    private func row(_ row: MyWordsModel.Row) -> some View {
        let chapter: FriendShelfCard? = model.chapter(of: row)
        return entry {
            Text(verbatim: row.text).font(PaperType.memory)
        } detail: {
            FriendWords.status(row, chapter: chapter?.title)
        } action: {
            if row.state == .unanswered, chapter != nil {
                button(FriendWords.check, id: "friends.mine.check") { await model.check(row) }
            } else if model.mayGoOn(row), let chapter {
                button(String(localized: "Continue", table: "Friends"), id: "friends.mine.continue") { host.leaveMyWords(for: chapter, goingOnWith: row) }
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button { Self.copy(row.text) } label: { Label(String(localized: "Copy These Words", table: "Recent"), systemImage: "doc.on.doc") }
                .accessibilityIdentifier("friends.mine.copy")
            if model.mayDiscard(row) {
                Button(role: .destructive) { asked = row } label: {
                    Label(String(localized: "Delete these words…", table: "Friends"), systemImage: "trash")
                }
                .accessibilityIdentifier("friends.mine.discard")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.mine.row")
    }

    /// Its own page looks after it.
    private func unfinished(_ item: MyWordsModel.Unfinished) -> some View {
        let words = FriendWords.unfinished(item)
        return entry {
            Text(verbatim: words.title).font(actionFont.monospacedDigit())
        } detail: {
            words.detail
        } action: {
            button(FriendWords.check, id: "friends.mine.openChapter") { host.leaveMyWords(for: item.card) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.mine.unfinished")
    }

    /// The button stands beside the words, or below where the text is large.
    private func entry(
        @ViewBuilder _ words: () -> some View, detail: () -> String, @ViewBuilder action: () -> some View
    ) -> some View {
        let layout: AnyLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        return layout {
            VStack(alignment: .leading, spacing: 4) {
                words().foregroundStyle(Paper.ink)
                Text(verbatim: detail())
                    .font(detailFont.monospacedDigit())
                    .foregroundStyle(Paper.muted)
                    .accessibilityIdentifier("friends.mine.status")
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            action()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func note(_ title: String, _ detail: String?, @ViewBuilder action: () -> some View = { EmptyView() }) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: title).font(actionFont.weight(.semibold)).foregroundStyle(Paper.ink)
            if let detail { Text(verbatim: detail).font(detailFont).foregroundStyle(Paper.muted) }
            action()
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .modifier(group)
        .accessibilityElement(children: .contain)
    }

    private func button(_ title: String, id: String, _ work: @escaping () async -> Void) -> some View {
        Button { Task { await work() } } label: {
            Text(verbatim: title)
                .font(actionFont)
                .foregroundStyle(Paper.accent)
                #if os(iOS)
                .frame(minHeight: 44)
                #endif
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.isWorking)
        .opacity(model.isWorking ? 0.45 : 1)
        .accessibilityIdentifier(id)
    }

    private static func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

/// The person's own words and when they wrote them, for a file they save
/// themselves.
struct FriendMyWordsFile: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    let text: String

    init(text: String) { self.text = text }

    init(configuration _: ReadConfiguration) throws { throw CocoaError(.featureUnsupported) }

    func fileWrapper(configuration _: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: Data(text.utf8)) }
}

extension View {
    /// Asks where the file goes. The words are read at the moment of the tap.
    func friendMyWordsExport(_ model: MyWordsModel, isAsked: Binding<Bool>) -> some View {
        modifier(FriendMyWordsExport(model: model, isAsked: isAsked))
    }
}

private struct FriendMyWordsExport: ViewModifier {
    let model: MyWordsModel
    @Binding var isAsked: Bool
    @State private var file: FriendMyWordsFile?
    @State private var isOpen = false

    init(model: MyWordsModel, isAsked: Binding<Bool>) {
        self.model = model
        _isAsked = isAsked
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: isAsked) { (_: Bool, now: Bool) in
                guard now else { return }
                isAsked = false
                let text: String? = try? model.exportText { (date: Date) -> String in date.formatted(date: .long, time: .shortened) }
                guard let text else { return }
                file = FriendMyWordsFile(text: text)
                isOpen = true
            }
            .fileExporter(isPresented: $isOpen, document: file, contentType: .plainText, defaultFilename: FriendWords.myWords) {
                (result: Result<URL, any Error>) in
                if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled { model.couldNotExport() }
            }
    }
}
