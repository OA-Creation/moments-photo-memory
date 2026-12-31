import AppKit
import MomentsCore
import SwiftData
import SwiftUI

/// "Share with friends…" at the top right of one's own chapter, beside
/// "Share" (approved mock-up m01).
struct FriendStartButton: View {
    let trip: Trip
    /// The chapter's own, not one somebody only chose for themselves.
    let name: String
    @Environment(\.modelContext) private var context
    @Environment(SharingController.self) private var sharing: SharingController?

    var body: some View {
        let title = String(localized: "Share with friends…", table: "Friends")
        return Button {
            // All of the chapter, also what a filter hides just now.
            let photos: [MediaItem] = trip.orderedItems.filter { $0.deletedAt == nil }
            FriendStarting.shared.open(trip.id, name: name, photos: photos, container: context.container, sharing: sharing)
        } label: {
            if FriendStarting.shared.isNarrow {
                Image(systemName: "person.2")
            } else {
                Label(title, systemImage: "person.2")
                    .labelStyle(.titleAndIcon)
            }
        }
        .foregroundStyle(Paper.accent)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier("friends.start")
    }
}

/// The question whose words these are (m16), and then the page.
struct FriendStartPresenting: ViewModifier {
    @Bindable private var starting = FriendStarting.shared

    func body(content: Content) -> some View {
        let isAsking: Bool = starting.start?.page == .asking
        content
            .sheet(item: Binding<FriendStartFlow?>(
                get: { () -> FriendStartFlow? in isAsking ? nil : starting.start },
                set: { (flow: FriendStartFlow?) in
                    if flow == nil, starting.start?.page != .asking { starting.start = nil }
                }
            )) { (flow: FriendStartFlow) in
                FriendStartSheet(flow: flow, items: starting.items)
            }
            .alert(
                String(localized: "Did you write all the words here?", table: "Friends"),
                isPresented: Binding<Bool>(get: { isAsking }, set: { (_: Bool) in })
            ) {
                // The careful answer is the one that Return and Escape give.
                Button(String(localized: "All mine", table: "Friends")) { answer(true) }
                Button(String(localized: "Not all", table: "Friends"), role: .cancel) { answer(false) }
                    .keyboardShortcut(.defaultAction)
            } message: {
                Text("Someone else may have used Moments on this device with their own iCloud account. We ask so that nobody’s words are shared by mistake. If you choose “Not all”, you can still add photos, just without earlier words.", tableName: "Friends")
            }
            // The Chapters page itself went away, by a link or a notification.
            .onDisappear { starting.start = nil }
    }

    private func answer(_ allMine: Bool) {
        guard let flow = starting.start else { return }
        flow.answer(allMine: allMine)
        Task { await flow.begin() }
    }
}

/// One page after the other: photos and words (m02), getting ready (m05),
/// what friends will see (m04), the link (m06), or why not.
struct FriendStartSheet: View {
    @Bindable var flow: FriendStartFlow
    let items: [String: MediaItem]
    @State private var showsOmissions = false
    @State private var hasCopied = false

    var body: some View {
        page
            .interactiveDismissDisabled()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("friends.start.sheet")
            .onChange(of: flow.isDone, initial: true) { (_: Bool, done: Bool) in
                if done { close() }
            }
    }

    /// Only this opening of the page, never a later one.
    private func close() {
        let starting = FriendStarting.shared
        if starting.start === flow { starting.start = nil }
    }

    @ViewBuilder
    private var page: some View {
        switch flow.page {
        case .reading, .asking: reading
        case .unread: unread
        case .choose: choose
        case .preparing(let done, let total): preparing(done: done, total: total)
        case .confirm, .sending: FriendStartConfirmation(flow: flow)
        case .ready: ready
        case .notAdded, .notKnown, .unfinished: FriendStartTrouble(flow: flow)
        }
    }

    /// The menu item's words without their ellipsis, as the approved page.
    private var title: String {
        String(localized: "Share with friends…", table: "Friends").trimmingCharacters(in: CharacterSet(charactersIn: " …\u{a0}"))
    }

    private var cancel: some View {
        Button(String(localized: "Cancel")) { flow.cancel() }
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("friends.start.cancel")
    }

    // MARK: Photos and words

    private var reading: some View {
        PaperSheet(title, subtitle: explanation) {
            WaitingIndicator(explanation: String(localized: "Working…"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } footer: {
            cancel
        }
        .frame(width: 800, height: 610)
    }

    private var unread: some View {
        PaperSheet(title) {
            PaperStatus(.info, String(localized: "Not everything loaded. Some may be missing.", table: "Friends"))
                .accessibilityIdentifier("friends.start.unread")
        } footer: {
            cancel
            Button(String(localized: "Try again", table: "Friends")) { Task { await flow.read() } }
                .buttonStyle(.borderedProminent)
                .tint(Paper.accent)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("friends.start.retry")
        }
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var explanation: String {
        String(localized: "Ticked photos and words go into a new chapter. Friends don’t see the rest.", table: "Friends")
            + "\n" + String(localized: "Words you just changed or deleted on another device that is offline may still look old here. Please have a look.", table: "Friends")
    }

    private var choose: some View {
        let photos: [String] = flow.choice.photos
        let words: [FriendChapterWords.Word] = flow.choice.chapterWords
        return PaperSheet(title, subtitle: explanation) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if flow.hasNewWords {
                        PaperStatus(.info, String(localized: "These words were changed elsewhere", table: "Friends"))
                            .accessibilityIdentifier("friends.start.changed")
                    }
                    if !flow.choice.failed.isEmpty {
                        PaperStatus(.info, String(localized: "This photo can’t be loaded now", table: "Friends"))
                            .accessibilityIdentifier("friends.start.failed")
                    }
                    if !words.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("At the start of the chapter", tableName: "Friends")
                                .font(.headline)
                                .foregroundStyle(Paper.ink)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(words, id: \.id) { (word: FriendChapterWords.Word) in
                                FriendStartWord(flow: flow, word: word)
                            }
                        }
                    }
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: 14, alignment: .top), count: 4),
                        alignment: .leading, spacing: 20
                    ) {
                        ForEach(photos, id: \.self) { (id: String) in
                            FriendStartPhoto(flow: flow, id: id, item: items[id])
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("friends.start.choose")
        } footer: {
            HStack(spacing: 14) {
                Text(verbatim: FriendStartWords.counts(
                    photos: flow.choice.chosenPhotos.count, texts: flow.choice.chosenWords.count
                ))
                .foregroundStyle(Paper.muted)
                .monospacedDigit()
                .accessibilityIdentifier("friends.start.counts")
                if !flow.choice.omissions.isEmpty {
                    Button(String(localized: "See what’s not included…", table: "Friends")) { showsOmissions = true }
                        .buttonStyle(.plain)
                        .foregroundStyle(Paper.accent)
                        .accessibilityIdentifier("friends.start.omissions")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            cancel
            Button(String(localized: "Next", table: "Friends")) { Task { await flow.next() } }
                .buttonStyle(.borderedProminent)
                .tint(Paper.accent)
                .keyboardShortcut(.defaultAction)
                .disabled(!flow.mayGoOn)
                .accessibilityIdentifier("friends.start.next")
        }
        .frame(width: 800, height: 610)
        .sheet(isPresented: $showsOmissions) {
            FriendStartOmissionsSheet(omissions: flow.choice.omissions)
        }
    }

    // MARK: Getting ready

    private func preparing(done: Int, total: Int) -> some View {
        let current: Int = min(done + 1, max(total, 1))
        return PaperSheet(String(localized: "Getting photos ready", table: "Friends")) {
            VStack(alignment: .leading, spacing: 12) {
                ProgressView(value: Double(min(done, total)), total: Double(max(total, 1)))
                    .tint(Paper.accent)
                if total > 0 {
                    Text("Photo \(current) of \(total). Some have to be downloaded from iCloud first.", tableName: "Friends")
                        .foregroundStyle(Paper.muted)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } footer: {
            // What came in an earlier round stays there.
            if flow.isNothingThere {
                Text("Nothing has been added yet.", tableName: "Friends")
                    .foregroundStyle(Paper.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            cancel
        }
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.start.preparing")
    }

    // MARK: The link

    private var ready: some View {
        PaperSheet(String(localized: "Your chapter is ready", table: "Friends")) {
            VStack(alignment: .leading, spacing: 12) {
                Text("People with the link ask first and come in only when you approve. You can send the same link to several people.", tableName: "Friends")
                    .foregroundStyle(Paper.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let link = flow.link {
                    Text(verbatim: link.absoluteString)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
                        .accessibilityIdentifier("friends.start.link")
                } else if !flow.isWorking {
                    HStack {
                        PaperStatus(.info, String(localized: "No connection"))
                        Button(String(localized: "Try again", table: "Friends")) { Task { await flow.loadLink() } }
                            .accessibilityIdentifier("friends.start.loadLink")
                    }
                }
                if hasCopied { PaperStatus(.done, String(localized: "Copied", table: "Settings")) }
                if !flow.choice.failed.isEmpty {
                    PaperStatus(.info, String(localized: "This photo can’t be loaded now", table: "Friends"))
                        .accessibilityIdentifier("friends.start.failed")
                }
                if flow.left > 0 { more }
            }
        } footer: {
            Button(String(localized: "Later", table: "Friends")) { flow.cancel() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("friends.start.later")
            Button(String(localized: "Copy link", table: "Friends")) {
                guard let link = flow.link else { return }
                NSPasteboard.general.clearContents()
                hasCopied = NSPasteboard.general.setString(link.absoluteString, forType: .string)
            }
            .disabled(flow.link == nil)
            .accessibilityIdentifier("friends.start.copy")
            if let link = flow.link {
                ShareLink(item: link) { Text("Send…", tableName: "Friends") }
                    .buttonStyle(.borderedProminent)
                    .tint(Paper.accent)
                    .accessibilityIdentifier("friends.start.send")
            }
        }
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// More was ticked than one step holds. The rest goes when they say so.
    private var more: some View {
        HStack(spacing: 10) {
            Text("\(flow.left) left.", tableName: "Friends")
                .monospacedDigit()
                .foregroundStyle(Paper.ink)
                .accessibilityIdentifier("friends.start.left")
            Button(String(localized: "Add photos…", table: "Friends")) { Task { await flow.addMore() } }
                .disabled(flow.isWorking)
                .accessibilityIdentifier("friends.start.more")
        }
    }
}

/// A photo with its tick, and the person's words under it with theirs.
private struct FriendStartPhoto: View {
    let flow: FriendStartFlow
    let id: String
    let item: MediaItem?

    var body: some View {
        let isTicked: Bool = flow.choice.isTicked(photo: id)
        VStack(alignment: .leading, spacing: 8) {
            Button { flow.toggle(photo: id) } label: {
                Paper.well
                    .aspectRatio(1.5, contentMode: .fit)
                    .overlay {
                        if let item { ThumbnailView(item: item, width: 360, height: 240) }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        FriendStartTick(isOn: isTicked, isOnPicture: true)
                            .padding(8)
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Photo"))
            .accessibilityAddTraits(isTicked ? .isSelected : [])
            .accessibilityValue(isTicked ? String(localized: "Selected") : String(localized: "Not selected"))
            .accessibilityIdentifier("friends.start.photo")
            // Words can't go without their photo.
            ForEach(flow.choice.words(under: id), id: \.id) { (word: FriendChapterWords.Word) in
                FriendStartWord(flow: flow, word: word)
            }
            .disabled(!isTicked)
            .opacity(isTicked ? 1 : 0.45)
        }
    }
}

/// The whole text: what goes out is what they see here.
private struct FriendStartWord: View {
    let flow: FriendStartFlow
    let word: FriendChapterWords.Word

    var body: some View {
        let isTicked: Bool = flow.choice.isTicked(word: word.id)
        Button { flow.toggle(word: word.id) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                FriendStartTick(isOn: isTicked, isOnPicture: false)
                Text(verbatim: word.text)
                    .foregroundStyle(Paper.ink)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(word.text)
        .accessibilityAddTraits(isTicked ? .isSelected : [])
        .accessibilityValue(isTicked ? String(localized: "Selected") : String(localized: "Not selected"))
        .accessibilityIdentifier("friends.start.word")
    }
}

private struct FriendStartTick: View {
    let isOn: Bool
    let isOnPicture: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
            .font(isOnPicture ? .title3 : .body)
            .symbolRenderingMode(.palette)
            .foregroundStyle(isOn || isOnPicture ? Paper.raised : Paper.muted, isOn ? Paper.accent : Paper.shadow.opacity(0.45))
            .shadow(color: Paper.shadow.opacity(isOnPicture ? 0.35 : 0), radius: 2)
            .animation(Motion.animation(Motion.quick, reduceMotion: reduceMotion), value: isOn)
            .accessibilityHidden(true)
    }
}
