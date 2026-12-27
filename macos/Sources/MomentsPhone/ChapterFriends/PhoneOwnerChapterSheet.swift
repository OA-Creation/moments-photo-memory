import MomentsCore
import SwiftUI

/// Sharing one chapter of the library with friends, as on the Mac: what to
/// share, and once it is shared, who is in it and what they see.
struct PhoneOwnerChapterSheet: View {
    enum Route: Hashable { case add, takeOut }

    /// The chapter in the library.
    let chapterID: String
    /// From a list of shared chapters: exactly this one, also when it is no
    /// longer in the library.
    var sharedID: FriendChapter.ID?
    @Environment(\.chapterFriends) private var friends
    @Environment(\.dismiss) private var dismiss
    @State private var steps = OwnerChapterSteps()
    @State private var path: [Route] = []
    @State private var adding: ChapterShareChoice?
    /// Set once the shared chapter was on this page. When it ends, the page
    /// closes instead of offering to share it again.
    @State private var wasShared = false

    var body: some View {
        let chapter: FriendChapter? = sharedID == nil
            ? friends?.sharedChapter(of: chapterID)
            : friends?.chapters.first { $0.id == sharedID }
        PhoneNavigationSheet(path: $path) {
            Group {
                if let friends, let chapter {
                    PhoneOwnerManagePage(chapter: chapter, friends: friends, steps: steps, startAdding: { startAdding(to: chapter, friends) }, takeOut: {
                        steps.forgetProblem()
                        path = [.takeOut]
                    })
                } else if let friends, !wasShared, sharedID == nil {
                    PhoneOwnerChoosePage(chapterID: chapterID, friends: friends, steps: steps)
                } else {
                    Color.clear
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .close) { dismiss() }
                        .disabled(steps.isActing)
                        .accessibilityIdentifier("owner-chapter.close")
                }
            }
        } destination: { (route: Route) in
            if let friends, let chapter {
                switch route {
                case .add: PhoneOwnerAddPage(chapter: chapter, chapterID: chapterID, friends: friends, steps: steps, choice: $adding, done: { path = [] })
                case .takeOut: PhoneOwnerTakeOutPage(chapter: chapter, friends: friends, steps: steps, done: { path = [] })
                }
            }
        }
        .phoneSheetFillsScreen()
        .interactiveDismissDisabled(steps.isActing)
        .onChange(of: chapter?.id, initial: true) { (_: String?, now: String?) -> Void in
            if now != nil {
                wasShared = true
                steps.forgetProblem()
            } else if wasShared { dismiss() }
        }
        .onChange(of: chapter?.state) { (_: FriendChapter.State?, now: FriendChapter.State?) -> Void in
            // Ended on another device while photos were being chosen here.
            if now == .stopping { path = [] }
        }
        .accessibilityIdentifier("owner-chapter")
    }

    private func startAdding(to chapter: FriendChapter, _ friends: any ChapterFriends) {
        Task {
            guard let offer = await steps.offer(of: chapterID, with: friends) else { return }
            // The chapter may have changed or ended while this was looked up.
            guard let now = friends.sharedChapter(of: chapterID), now.id == chapter.id, now.state != .stopping else { return }
            adding = ChapterShareChoice(addingTo: now, from: offer)
            path = [.add]
        }
    }
}

/// Before sharing: the photos and words that go, and what stays out.
private struct PhoneOwnerChoosePage: View {
    let chapterID: String
    let friends: any ChapterFriends
    let steps: OwnerChapterSteps
    @State private var choice: ChapterShareChoice?

    var body: some View {
        PhoneOwnerPageBody(steps: steps, hasFriends: false) {
            if let choice {
                page(choice)
            } else if steps.running == .look {
                WaitingLine()
            } else {
                PhoneActionButton("Try Again") { Task { await look() } }
            }
        }
        .navigationTitle(Text("Share with friends", tableName: "ChapterFriends"))
        .navigationSubtitle(Text(verbatim: choice?.offer.name ?? ""))
        .task { if choice == nil { await look() } }
    }

    @ViewBuilder
    private func page(_ choice: ChapterShareChoice) -> some View {
        if choice.photoIDs.isEmpty {
            PaperStatus(.info, String(localized: "None of the photos in this chapter are yours, so there's nothing to share.", table: "ChapterFriends"))
                .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                PhoneOwnerPhotoChoice(choice: choice, toggle: { (id: String) -> Void in self.choice?.togglePhoto(id) }, toggleAll: { self.choice?.toggleEveryPhoto() })
                PhoneOwnerWordsWithPhotos(choice: choice)
            }
            words(choice)
        }
        PhoneOwnerLeftOut(offer: choice.offer)
        if !choice.photoIDs.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Everyone who joins sees all the photos here, where they were taken, and what everybody writes.", tableName: "ChapterFriends")
                Text("What you write later under a shared photo or about the chapter, your friends see too.", tableName: "ChapterFriends")
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(14)
            .phoneGroup()
            PhoneActionButton(String(localized: "Share \(choice.photosToSend.count) photos", table: "ChapterFriends")) {
                // Once shared, the sheet shows who is in it.
                Task {
                    guard await steps.share(choice, chapterID: chapterID, with: friends) == nil else { return }
                    if let now = await steps.lookAgain(at: choice, of: chapterID, with: friends) { self.choice = now }
                }
            }
            .disabled(choice.photosToSend.isEmpty || steps.running != nil)
            .accessibilityIdentifier("owner-chapter.share")
            PhoneOwnerNote(text: String(localized: "Nobody sees it until you invite someone.", table: "ChapterFriends"))
        }
    }

    @ViewBuilder
    private func words(_ choice: ChapterShareChoice) -> some View {
        if !choice.offer.chapterWords.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                PhoneOwnerHeading(text: String(localized: "What you wrote about the chapter", table: "ChapterFriends"))
                ForEach(choice.offer.chapterWords) { (words: ChapterOffer.Text) in
                    Toggle(isOn: Binding<Bool>(
                        get: { choice.chosenWords.contains(words.id) },
                        set: { (_: Bool) -> Void in self.choice?.toggleWords(words.id) }
                    )) {
                        Text(words.text).font(PaperType.memory).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(14)
                    .phoneGroup()
                }
            }
        }
    }

    private func look() async {
        guard let offer = await steps.offer(of: chapterID, with: friends) else { return }
        choice = ChapterShareChoice(sharing: offer)
    }
}

private struct PhoneOwnerAddPage: View {
    let chapter: FriendChapter
    let chapterID: String
    let friends: any ChapterFriends
    let steps: OwnerChapterSteps
    @Binding var choice: ChapterShareChoice?
    let done: () -> Void

    var body: some View {
        PhoneOwnerPageBody(steps: steps, hasFriends: !chapter.friendsInside.isEmpty) {
            if let choice, !choice.photoIDs.isEmpty {
                PhoneOwnerNote(text: String(localized: "\(choice.photoIDs.count) photos in this chapter aren't shared yet.", table: "ChapterFriends"))
                PhoneOwnerPhotoChoice(choice: choice, toggle: { (id: String) -> Void in self.choice?.togglePhoto(id) }, toggleAll: { self.choice?.toggleEveryPhoto() })
                PhoneOwnerWordsWithPhotos(choice: choice)
                PhoneOwnerNote(text: String(localized: "What you write later under a shared photo or about the chapter, your friends see too.", table: "ChapterFriends"))
                PhoneActionButton(String(localized: "Add \(choice.photosToSend.count) photos", table: "ChapterFriends")) {
                    Task {
                        if await steps.add(choice, to: chapter.id, with: friends) {
                            done()
                        } else if let now = await steps.lookAgain(at: choice, of: chapterID, with: friends) {
                            self.choice = now
                        }
                    }
                }
                .disabled(choice.photosToSend.isEmpty || steps.running != nil || chapter.isMissing)
                .accessibilityIdentifier("owner-chapter.add.confirm")
            } else {
                PaperStatus(.info, String(localized: "There are no more photos of yours to add.", table: "ChapterFriends"))
            }
            if let offer = choice?.offer {
                if !offer.chapterWords.isEmpty {
                    PhoneOwnerNote(text: String(localized: "Only photos and what's written under them are added here.", table: "ChapterFriends"))
                }
                PhoneOwnerLeftOut(offer: offer)
            }
        }
        .navigationTitle(Text("Add photos", tableName: "ChapterFriends"))
        .onDisappear { steps.forgetProblem() }
    }
}

private struct PhoneOwnerTakeOutPage: View {
    let chapter: FriendChapter
    let friends: any ChapterFriends
    let steps: OwnerChapterSteps
    let done: () -> Void
    @State private var chosen: Set<String> = []

    var body: some View {
        let kept: [FriendChapter.Photo] = chapter.photosKept
        // Without one that another device took out meanwhile.
        let ids: Set<String> = chosen.intersection(kept.map(\.id))
        return PhoneOwnerPageBody(steps: steps, hasFriends: !chapter.friendsInside.isEmpty) {
            PhoneOwnerNote(text: String(localized: "Friends no longer see these photos, and what they wrote under them goes too. Your own photos stay in your library.", table: "ChapterFriends"))
            PhoneOwnerPhotoGrid {
                ForEach(Array(kept.enumerated()), id: \.element.id) { (index: Int, photo: FriendChapter.Photo) in
                    PhoneOwnerPhotoTile(
                        libraryID: photo.libraryID, shared: (photo.id, chapter.id),
                        place: String(localized: "Photo \(index + 1) of \(kept.count)"), isChosen: chosen.contains(photo.id)
                    ) {
                        if chosen.remove(photo.id) == nil { chosen.insert(photo.id) }
                    }
                }
            }
            PhoneActionButton(String(localized: "Take out \(ids.count) photos", table: "ChapterFriends")) {
                Task { if await steps.takeOut(ids, from: chapter, with: friends) { done() } }
            }
            .disabled(ids.isEmpty || steps.running != nil)
            .accessibilityIdentifier("owner-chapter.take-out.confirm")
        }
        .navigationTitle(Text("Take photos out", tableName: "ChapterFriends"))
        .onDisappear { steps.forgetProblem() }
    }
}
