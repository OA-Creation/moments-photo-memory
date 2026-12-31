// high-risk: sharing: what both apps say and show while a person adds photos to a chapter with friends
import CoreGraphics
import MomentsCore
import PhotosUI
import SwiftUI

extension FriendWords {
    static var addPhotos: String { String(localized: "Add photos…", table: "Friends") }
    static var notNow: String { String(localized: "Not now", table: "Friends") }
    static var nothingAdded: String { String(localized: "Nothing has been added yet.", table: "Friends") }
    static var notLoaded: String { String(localized: "This photo can’t be loaded now", table: "Friends") }

    /// Of the page while it isn't about the photos that go.
    @MainActor
    static func title(_ flow: FriendAddFlow) -> String {
        switch flow.page {
        case .preparing: String(localized: "Getting photos ready", table: "Friends")
        case .confirm, .sending: String(localized: "Add \(flow.round?.photos.count ?? 0) photos", table: "Friends")
        case .notAdded where flow.wasNever: String(localized: "Not added", table: "Friends")
        case .notAdded, .notKnown: String(localized: "Not known if it was added", table: "Friends")
        }
    }

    @MainActor
    static func left(_ flow: FriendAddFlow) -> String? {
        flow.left > 0 ? String(localized: "\(flow.left) left.", table: "Friends") : nil
    }

    /// "Taken Nov 29 – Nov 30", and how many have no date.
    static func taken(_ round: FriendAddFlow.Round) -> (taken: String?, undated: String?) {
        (
            round.days.map { String(localized: "Taken \(days($0))", table: "Friends") },
            round.undated > 0
                ? String(localized: "Without a date: \(round.undated). They go to the end of the chapter.", table: "Friends") : nil
        )
    }

    /// Whose iCloud it takes, as far as that is known.
    static func size(_ bytes: Int, starter: FriendChapterPage.Writer) -> String {
        let size: String = megabytes(bytes)
        return switch starter {
        case .me: String(localized: "About \(size) of your iCloud storage", table: "Friends")
        case .named(let name): String(localized: "About \(size), stored in \(name)’s iCloud", table: "Friends")
        // No words for that yet, so only what is certain.
        case .unknown: size
        }
    }

    /// Never less than the copies take: rounded up to a tenth, in Apple's MB.
    static func megabytes(_ bytes: Int) -> String {
        let tenths: Double = max(1, (Double(bytes) / 100_000).rounded(.up))
        return (tenths / 10).formatted(.number.precision(.fractionLength(0 ... 1))) + " MB"
    }

    /// Why it didn't work, where there are words for it.
    /// - Parameter myName: how this person calls themselves here.
    static func reason(_ trouble: FriendSendTrouble?, starter: FriendChapterPage.Writer, myName: String) -> (title: String, detail: String?)? {
        switch trouble {
        case .storageFull?:
            if let name = starterName(starter) {
                return (
                    String(localized: "\(name)’s iCloud is full", table: "Friends"),
                    String(localized: "You can add more once \(name) has made space.", table: "Friends")
                )
            }
            let name: String = myName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard starter == .me, !name.isEmpty else { return nil }
            return (String(localized: "\(name)’s iCloud is full", table: "Friends"), nil)
        case .wait?:
            return (String(localized: "No connection"), String(localized: "Check your connection and try again.", table: "Settings"))
        default: return nil
        }
    }

    /// Photos and brought words whose sending was interrupted.
    static func notice(_ notice: FriendWritingModel.PhotoNotice) -> (title: String, detail: String) {
        (
            notice.state == .notAdded
                ? String(localized: "Not added", table: "Friends") : String(localized: "Not known if it was added", table: "Friends"),
            notice.texts == 0 ? photos(notice.count) : FriendCounts.counts(photos: notice.count, texts: notice.texts)
        )
    }
}

/// The words the pages put together from numbers.
enum FriendCounts {
    /// "12 photos · 4 texts". What there is none of isn't named.
    static func counts(photos: Int, texts: Int) -> String {
        photos > 0 && texts > 0 ? self.photos(photos) + " · " + self.texts(texts) : sentence(photos: photos, texts: texts)
    }

    /// "12 photos, 4 texts"
    static func sentence(photos: Int, texts: Int) -> String {
        guard texts > 0 else { return self.photos(photos) }
        let words: String = self.texts(texts)
        guard photos > 0 else { return words }
        let pictures: String = self.photos(photos)
        return String(localized: "\(pictures), \(words)", table: "Friends")
    }

    static func photos(_ count: Int) -> String { String(localized: "\(count) photos") }
    static func texts(_ count: Int) -> String { String(localized: "\(count) texts", table: "Friends") }
}

/// "Add photos…" on the page of a chapter: the system's own picker, and then
/// the page about what was picked.
struct FriendAdding<Page: View>: ViewModifier {
    let model: FriendReadingModel
    /// The button was pressed.
    @Binding var isAsked: Bool
    @ViewBuilder let page: (FriendAddFlow, FriendAddCopies) -> Page
    @State private var isPicking = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var copies: FriendAddCopies?

    func body(content: Content) -> some View {
        content
            .photosPicker(
                isPresented: $isPicking, selection: $picked, maxSelectionCount: FriendPostLimit.measured.photos, selectionBehavior: .ordered,
                matching: .images, preferredItemEncoding: .current
            )
            .sheet(item: Binding<FriendAddFlow?>(get: { shown }, set: { (flow: FriendAddFlow?) in if flow == nil { close() } }), onDismiss: {
                // Only once it is off the screen, which still shows them.
                if shown == nil { copies = nil }
            }) { (flow: FriendAddFlow) in
                if let copies { page(flow, copies) }
            }
            .onChange(of: isAsked) { (_: Bool, asked: Bool) in
                guard asked else { return }
                isAsked = false
                #if DEBUG
                if let picks = FriendAddDemo.picks { start(picks); return }
                #endif
                picked = []
                isPicking = true
            }
            // The selection arrives with the picker's closing, before or after.
            .onChange(of: isPicking) { (_: Bool, _: Bool) in take() }
            .onChange(of: picked) { (_: [PhotosPickerItem], _: [PhotosPickerItem]) in take() }
    }

    /// Another window shows the same chapter, but these are not its photos.
    private var shown: FriendAddFlow? { copies.flatMap { $0.flow }.flatMap { model.adding === $0 ? $0 : nil } }

    private func close() {
        if let flow = shown { model.closeAdding(flow) }
    }

    private func take() {
        guard !isPicking, !picked.isEmpty else { return }
        let picks: [FriendAddPick] = picked.map(FriendAddPick.init)
        picked = []
        start(picks)
    }

    private func start(_ picks: [FriendAddPick]) {
        guard model.adding == nil else { return }
        let new = FriendAddCopies(picks)
        model.startAdding(picks.count, tools: new.tools)
        new.flow = model.adding
        copies = new
    }
}

/// The picked photos side by side, three in the width, and an empty place for
/// each that is still on its way.
struct FriendAddTiles: View {
    let photos: [Int]
    let copies: FriendAddCopies
    let ratio: CGFloat
    let spacing: CGFloat
    let radius: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: spacing) {
                ForEach(photos, id: \.self) { (index: Int) in
                    Paper.well
                        .overlay {
                            if let picture = copies.small[index] {
                                Image(decorative: picture, scale: 1)
                                    .resizable()
                                    .scaledToFill()
                                    .transition(.opacity)
                            }
                        }
                        .aspectRatio(ratio, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                        .containerRelativeFrame(.horizontal, count: 3, spacing: spacing)
                        .animation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion), value: copies.small[index] != nil)
                }
            }
        }
        .scrollIndicators(.never)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: FriendWords.photos(photos.count)))
        .accessibilityIdentifier("friends.add.photos")
    }
}

/// One thing to know before photos go into a chapter: rows on the iPhone
/// (p13), lines on the Mac (m10).
struct FriendAddFact: Identifiable {
    let id: String
    let symbol: String
    let title: String
    var detail: String?

    /// On one line.
    var line: String { [title, detail].compactMap { $0 }.joined(separator: " · ") }

    @MainActor
    static func all(_ round: FriendAddFlow.Round, of flow: FriendAddFlow) -> [FriendAddFact] {
        photos(when: FriendWords.taken(round), failed: flow.failed.count, bytes: round.bytes, starter: flow.starter)
    }

    static func photos(
        when: (taken: String?, undated: String?), failed: Int, bytes: Int, starter: FriendChapterPage.Writer
    ) -> [FriendAddFact] {
        var facts: [FriendAddFact] = [
            FriendAddFact(
                id: "who", symbol: "person.2", title: String(localized: "Everyone in the chapter can see and save them", table: "Friends"),
                detail: String(localized: "So can people who join later.", table: "Friends")
            ),
            FriendAddFact(
                id: "copy", symbol: "photo",
                title: String(localized: "A copy is added with the date and time it was taken, but not the place.", table: "Friends")
            ),
        ]
        if let title = when.taken ?? when.undated {
            facts.append(FriendAddFact(id: "dates", symbol: "clock", title: title, detail: when.taken == nil ? nil : when.undated))
        }
        if failed > 0 { facts.append(notLoaded(failed)) }
        facts.append(FriendAddFact(id: "size", symbol: "icloud.and.arrow.up", title: FriendWords.size(bytes, starter: starter)))
        return facts
    }

    static func notLoaded(_ count: Int) -> FriendAddFact {
        FriendAddFact(id: "failed", symbol: "exclamationmark.triangle", title: FriendWords.photos(count), detail: FriendWords.notLoaded)
    }

    /// Nil where there are no words for it.
    @MainActor
    static func trouble(of flow: FriendAddFlow, myName: String) -> FriendAddFact? {
        if flow.page == .notAdded, flow.round == nil {
            return notLoaded(flow.failed.count)
        }
        return reason(flow.trouble, starter: flow.starter, myName: myName)
    }

    static func reason(_ trouble: FriendSendTrouble?, starter: FriendChapterPage.Writer, myName: String) -> FriendAddFact? {
        FriendWords.reason(trouble, starter: starter, myName: myName).map {
            FriendAddFact(id: "reason", symbol: "exclamationmark.triangle", title: $0.title, detail: $0.detail)
        }
    }
}
