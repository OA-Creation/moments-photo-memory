import MomentsCore
import SwiftUI

/// Sharing one chapter of the library with friends: what to share, and once
/// it is shared, who is in it and what they see.
struct OwnerChapterSheet: View {
    /// The chapter in the library.
    let chapterID: String
    /// From a list of shared chapters: exactly this one, also when it is no
    /// longer in the library.
    var sharedID: FriendChapter.ID?
    @Environment(\.chapterFriends) private var friends
    @Environment(\.dismiss) private var dismiss
    @State private var steps = OwnerChapterSteps()
    /// Set once the shared chapter was on this page. When it ends, the page
    /// closes instead of offering to share it again.
    @State private var wasShared = false

    var body: some View {
        let chapter: FriendChapter? = sharedID == nil
            ? friends?.sharedChapter(of: chapterID)
            : friends?.chapters.first { $0.id == sharedID }
        Group {
            if let friends, let chapter {
                OwnerChapterManagePage(chapter: chapter, chapterID: chapterID, friends: friends, steps: steps)
            } else if let friends, !wasShared, sharedID == nil {
                OwnerChapterChoosePage(chapterID: chapterID, friends: friends, steps: steps)
            } else {
                Paper.canvas
            }
        }
        // Fits a window of 900 × 600; what does not fit scrolls.
        .frame(width: 560, height: 540)
        .tint(Paper.accent)
        .onChange(of: chapter?.id, initial: true) { (_: String?, now: String?) -> Void in
            if now != nil {
                wasShared = true
                steps.forgetProblem()
            } else if wasShared { dismiss() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("owner-chapter")
    }
}

/// Before sharing: the photos and words that go, and what stays out.
struct OwnerChapterChoosePage: View {
    let chapterID: String
    let friends: any ChapterFriends
    let steps: OwnerChapterSteps
    @Environment(\.dismiss) private var dismiss
    @State private var choice: ChapterShareChoice?

    var body: some View {
        PaperSheet(String(localized: "Share with friends", table: "ChapterFriends"), subtitle: choice?.offer.name) {
            OwnerPageBody(steps: steps, hasFriends: false, spacing: 14) {
                if let choice {
                    if choice.photoIDs.isEmpty {
                        PaperStatus(.info, String(localized: "None of the photos in this chapter are yours, so there's nothing to share.", table: "ChapterFriends"))
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        chosen(choice)
                    }
                    OwnerLeftOut(offer: choice.offer)
                    if !choice.photoIDs.isEmpty { whoSees }
                } else if steps.running == .look {
                    WaitingLine()
                }
            }
        } footer: {
            if steps.isActing { WaitingLine() }
            Button(String(localized: "Cancel")) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .disabled(steps.isActing)
            if let choice {
                Button(String(localized: "Share \(choice.photosToSend.count) photos", table: "ChapterFriends")) { share(choice) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(choice.photosToSend.isEmpty || steps.running != nil)
                    .accessibilityIdentifier("owner-chapter.share")
            } else {
                Button(String(localized: "Try Again")) { Task { await look() } }
                    .disabled(steps.running != nil)
            }
        }
        .task { await look() }
    }

    @ViewBuilder
    private func chosen(_ choice: ChapterShareChoice) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            OwnerPhotoChoice(choice: choice, toggle: { (id: String) -> Void in self.choice?.togglePhoto(id) }, toggleAll: { self.choice?.toggleEveryPhoto() })
            OwnerWordsWithPhotos(choice: choice)
        }
        if !choice.offer.chapterWords.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                OwnerHeading(String(localized: "What you wrote about the chapter", table: "ChapterFriends"))
                ForEach(choice.offer.chapterWords) { (words: ChapterOffer.Text) in
                    Toggle(isOn: Binding<Bool>(
                        get: { choice.chosenWords.contains(words.id) },
                        set: { (_: Bool) -> Void in self.choice?.toggleWords(words.id) }
                    )) {
                        Text(words.text)
                            .font(PaperType.memory)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .paperWell()
                }
            }
        }
    }

    private var whoSees: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(String(localized: "Everyone who joins sees all the photos here, where they were taken, and what everybody writes.", table: "ChapterFriends"))
            Text(String(localized: "What you write later under a shared photo or about the chapter, your friends see too.", table: "ChapterFriends"))
            Text(String(localized: "Nobody sees it until you invite someone.", table: "ChapterFriends"))
                .font(.callout)
                .foregroundStyle(Paper.muted)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .paperWell()
    }

    private func look() async {
        guard let offer = await steps.offer(of: chapterID, with: friends) else { return }
        choice = ChapterShareChoice(sharing: offer)
    }

    /// Once shared, the sheet shows who is in it.
    private func share(_ choice: ChapterShareChoice) {
        Task {
            guard await steps.share(choice, chapterID: chapterID, with: friends) == nil else { return }
            if let now = await steps.lookAgain(at: choice, of: chapterID, with: friends) { self.choice = now }
        }
    }
}
