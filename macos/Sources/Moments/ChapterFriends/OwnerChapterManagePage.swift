import MomentsCore
import SwiftUI

/// A chapter shared with friends, as its owner sees it: the people in it, the
/// photos they have, and how to change or end it.
struct OwnerChapterManagePage: View {
    private enum Page { case overview, add, takeOut }

    /// What is asked before it is done.
    private enum Question: Identifiable {
        case invite
        case remove(FriendChapter.Person)
        case stop

        var id: String {
            switch self {
            case .invite: return "invite"
            case .remove(let person): return "remove." + person.id
            case .stop: return "stop"
            }
        }
    }

    /// Rows of the overview; the shared chapter itself shows every photo.
    private static let photosShown = 12

    let chapter: FriendChapter
    let chapterID: String
    let friends: any ChapterFriends
    let steps: OwnerChapterSteps
    @Environment(\.dismiss) private var dismiss
    @State private var page = Page.overview
    @State private var adding: ChapterShareChoice?
    @State private var takingOut: Set<String> = []
    @State private var question: Question?
    @State private var isReading = false
    @State private var linkAnchor = SharingPickerAnchor.Holder()

    var body: some View {
        Group {
            switch page {
            case .overview: overview
            case .add: addPage
            case .takeOut: takeOutPage
            }
        }
        .onChange(of: isEnding) { (_: Bool, ends: Bool) -> Void in
            // Ended on another device while photos were being chosen here.
            guard ends else { return }
            page = .overview
            question = nil
        }
    }

    /// Nothing can be changed any more; iCloud only has to confirm the end.
    private var isEnding: Bool { chapter.state == .stopping }
    private var isBlocked: Bool { isEnding || steps.running != nil }

    // MARK: Overview

    private var overview: some View {
        PaperSheet(chapter.name, subtitle: OwnerChapterText.summary(of: chapter)) {
            OwnerPageBody(steps: steps, hasFriends: !chapter.friendsInside.isEmpty, spacing: 16) {
                OwnerWaitingLines(chapter: chapter)
                if let line = OwnerChapterText.missing(chapter) {
                    PaperStatus(.info, line).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("owner-chapter.missing")
                }
                if let line = OwnerChapterText.notAdded(in: chapter) {
                    PaperStatus(.info, line)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("owner-chapter.not-added")
                }
                people
                photos
                HStack(spacing: 16) {
                    Button(String(localized: "Open the shared chapter", table: "ChapterFriends")) { isReading = true }
                        .accessibilityIdentifier("owner-chapter.read")
                    Spacer()
                    if !isEnding {
                        Button(String(localized: "Stop sharing…")) { question = .stop }
                            .disabled(isBlocked)
                            .accessibilityIdentifier("owner-chapter.stop")
                    }
                }
                .buttonStyle(.link)
                .foregroundStyle(Paper.accent)
            }
        } footer: {
            if steps.running != nil { WaitingLine() }
            Button(String(localized: "Done")) { dismiss() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(steps.isActing)
        }
        .confirmationDialog(title(of: question), isPresented: isAsking, titleVisibility: .visible, presenting: question) { (asked: Question) in
            answers(to: asked)
        } message: { (asked: Question) in
            Text(message(of: asked))
        }
        .sheet(isPresented: $isReading) {
            FriendChapterPage(chapterID: chapter.id)
                .frame(minWidth: 640, idealWidth: 760, minHeight: 480, idealHeight: 540)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "Done")) { isReading = false }
                            .accessibilityIdentifier("owner-chapter.read.close")
                    }
                }
        }
    }

    private var people: some View {
        VStack(alignment: .leading, spacing: 8) {
            OwnerHeading(String(localized: "In this chapter", table: "ChapterFriends"))
            VStack(alignment: .leading, spacing: 8) {
                ForEach(chapter.people) { (person: FriendChapter.Person) in
                    row(person)
                    Divider()
                }
                if let link = steps.link(in: chapter) {
                    HStack {
                        PaperStatus(.done, String(localized: "The link is ready", table: "ChapterFriends"))
                        Spacer()
                        Button(String(localized: "Send link…", table: "ChapterFriends")) { send(link) }
                            .buttonStyle(.link)
                            .foregroundStyle(Paper.accent)
                            .accessibilityIdentifier("owner-chapter.send-link")
                    }
                    Divider()
                }
                Button(String(localized: "Invite someone…", table: "ChapterFriends")) { question = .invite }
                    .buttonStyle(.link)
                    .foregroundStyle(Paper.accent)
                    .disabled(isBlocked || chapter.isMissing)
                    .background(SharingPickerAnchor(holder: linkAnchor))
                    .accessibilityIdentifier("owner-chapter.invite")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .paperWell()
        }
    }

    private func row(_ person: FriendChapter.Person) -> some View {
        let name: String = OwnerChapterText.name(of: person)
        return HStack(spacing: 10) {
            OwnerPersonMark(person: person, name: name)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).lineLimit(1)
                Text(OwnerChapterText.standing(of: person)).font(.caption).foregroundStyle(Paper.muted)
            }
            Spacer(minLength: 8)
            if !person.isOwner {
                Button(person.hasJoined ? String(localized: "Remove…", table: "ChapterFriends") : String(localized: "Withdraw…", table: "ChapterFriends")) {
                    question = .remove(person)
                }
                .buttonStyle(.link)
                .foregroundStyle(Paper.accent)
                .disabled(isBlocked)
                .accessibilityIdentifier("owner-chapter.remove.\(person.id)")
            }
        }
    }

    private var photos: some View {
        let kept: [FriendChapter.Photo] = chapter.photosKept
        return VStack(alignment: .leading, spacing: 8) {
            OwnerHeading(String(localized: "Shared photos · \(kept.count)", table: "ChapterFriends"))
            OwnerPhotoGrid {
                ForEach(kept.prefix(Self.photosShown)) { (photo: FriendChapter.Photo) in
                    OwnerPhotoPicture(libraryID: photo.libraryID, shared: (photo.id, chapter.id))
                }
            }
            if !isEnding {
                HStack(spacing: 16) {
                    Button(String(localized: "Add photos…", table: "ChapterFriends")) { startAdding() }
                        .disabled(chapter.isMissing)
                        .accessibilityIdentifier("owner-chapter.add")
                    Button(String(localized: "Take out…", table: "ChapterFriends")) {
                        takingOut = []
                        steps.forgetProblem()
                        page = .takeOut
                    }
                    .disabled(kept.isEmpty)
                    .accessibilityIdentifier("owner-chapter.take-out")
                }
                .buttonStyle(.link)
                .foregroundStyle(Paper.accent)
                .disabled(isBlocked)
                Text(String(localized: "New photos in the chapter are shared only when you add them.", table: "ChapterFriends") + "\n"
                    + String(localized: "A photo that moves to another chapter is no longer shared here.", table: "ChapterFriends") + "\n"
                    + String(localized: "What you write later under a shared photo or about the chapter, your friends see too.", table: "ChapterFriends"))
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
            }
        }
    }

    // MARK: Questions

    private var isAsking: Binding<Bool> {
        Binding<Bool>(get: { question != nil }, set: { (shown: Bool) -> Void in if !shown { question = nil } })
    }

    private func title(of question: Question?) -> String {
        switch question {
        case .invite: return OwnerChapterText.inviteTitle(chapter)
        case .remove(let person): return OwnerChapterText.removeTitle(person)
        case .stop: return OwnerChapterText.stopTitle(chapter)
        case nil: return ""
        }
    }

    private func message(of question: Question) -> String {
        switch question {
        case .invite: return OwnerChapterText.inviteMessage
        case .remove(let person): return OwnerChapterText.removeMessage(person)
        case .stop: return OwnerChapterText.stopMessage
        }
    }

    @ViewBuilder
    private func answers(to question: Question) -> some View {
        switch question {
        case .invite:
            Button(String(localized: "Make the link", table: "ChapterFriends")) { invite() }
        case .remove(let person):
            Button(OwnerChapterText.removeAnswer(person), role: .destructive) {
                Task { _ = await steps.remove(person, from: chapter.id, with: friends) }
            }
        case .stop:
            Button(String(localized: "Stop sharing"), role: .destructive) {
                Task { _ = await steps.stop(chapter.id, with: friends) }
            }
        }
        Button(String(localized: "Cancel"), role: .cancel) {}
    }

    private func invite() {
        Task {
            guard let link = await steps.invite(to: chapter.id, with: friends) else { return }
            send(link)
        }
    }

    /// The system's sharing panel. The link stays on the page until somebody
    /// used it, so closing the panel loses nothing.
    private func send(_ link: URL) {
        guard let view = linkAnchor.view, view.window != nil else { return }
        NSSharingServicePicker(items: [link]).show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }

    // MARK: Adding and taking out

    private func startAdding() {
        Task {
            guard let offer = await steps.offer(of: chapterID, with: friends) else { return }
            // The chapter may have changed or ended while this was looked up.
            guard let now = friends.sharedChapter(of: chapterID), now.id == chapter.id, now.state != .stopping else { return }
            adding = ChapterShareChoice(addingTo: now, from: offer)
            page = .add
        }
    }

    private var addPage: some View {
        let count: Int = adding?.photosToSend.count ?? 0
        return PaperSheet(String(localized: "Add photos", table: "ChapterFriends"), subtitle: chapter.name) {
            OwnerPageBody(steps: steps, hasFriends: !chapter.friendsInside.isEmpty, spacing: 12) {
                if let adding, !adding.photoIDs.isEmpty {
                    note(String(localized: "\(adding.photoIDs.count) photos in this chapter aren't shared yet.", table: "ChapterFriends"))
                    OwnerPhotoChoice(choice: adding, toggle: { (id: String) -> Void in self.adding?.togglePhoto(id) }, toggleAll: { self.adding?.toggleEveryPhoto() })
                    OwnerWordsWithPhotos(choice: adding)
                    note(String(localized: "What you write later under a shared photo or about the chapter, your friends see too.", table: "ChapterFriends"))
                } else {
                    PaperStatus(.info, String(localized: "There are no more photos of yours to add.", table: "ChapterFriends"))
                }
                if let offer = adding?.offer {
                    if !offer.chapterWords.isEmpty {
                        note(String(localized: "Only photos and what's written under them are added here.", table: "ChapterFriends"))
                    }
                    OwnerLeftOut(offer: offer)
                }
            }
        } footer: {
            if steps.isActing { WaitingLine() }
            backButton
            Button(String(localized: "Add \(count) photos", table: "ChapterFriends")) {
                guard let adding else { return }
                Task {
                    if await steps.add(adding, to: chapter.id, with: friends) {
                        page = .overview
                    } else if let now = await steps.lookAgain(at: adding, of: chapterID, with: friends) {
                        self.adding = now
                    }
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(count == 0 || isBlocked || chapter.isMissing)
            .accessibilityIdentifier("owner-chapter.add.confirm")
        }
    }

    private var takeOutPage: some View {
        let kept: [FriendChapter.Photo] = chapter.photosKept
        // Without one that another device took out meanwhile.
        let ids: Set<String> = takingOut.intersection(kept.map(\.id))
        return PaperSheet(String(localized: "Take photos out", table: "ChapterFriends"), subtitle: chapter.name) {
            OwnerPageBody(steps: steps, hasFriends: !chapter.friendsInside.isEmpty, spacing: 12) {
                note(String(localized: "Friends no longer see these photos, and what they wrote under them goes too. Your own photos stay in your library.", table: "ChapterFriends"))
                OwnerPhotoGrid {
                    ForEach(Array(kept.enumerated()), id: \.element.id) { (index: Int, photo: FriendChapter.Photo) in
                        OwnerPhotoTile(
                            libraryID: photo.libraryID, shared: (photo.id, chapter.id),
                            place: String(localized: "Photo \(index + 1) of \(kept.count)"), isChosen: takingOut.contains(photo.id)
                        ) {
                            if takingOut.remove(photo.id) == nil { takingOut.insert(photo.id) }
                        }
                    }
                }
            }
        } footer: {
            if steps.isActing { WaitingLine() }
            backButton
            Button(String(localized: "Take out \(ids.count) photos", table: "ChapterFriends"), role: .destructive) {
                Task { if await steps.takeOut(ids, from: chapter, with: friends) { page = .overview } }
            }
            .buttonStyle(.borderedProminent)
            .disabled(ids.isEmpty || isBlocked)
            .accessibilityIdentifier("owner-chapter.take-out.confirm")
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(Paper.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var backButton: some View {
        Button(String(localized: "Cancel")) {
            steps.forgetProblem()
            page = .overview
        }
        .keyboardShortcut(.cancelAction)
        .disabled(steps.isActing)
    }
}

/// What has not happened for the friends yet, and that it goes on by itself.
struct OwnerWaitingLines: View {
    let chapter: FriendChapter

    var body: some View {
        let lines: [String] = OwnerChapterText.waiting(in: chapter)
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(lines, id: \.self) { (line: String) in PaperStatus(.waiting, line) }
                Text(OwnerChapterText.goesOn(isOffline: chapter.isOffline)).font(.callout).foregroundStyle(Paper.muted)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .paperWell()
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("owner-chapter.waiting")
        }
    }
}

/// The first letter of a name in a circle; an arrow for an open invitation.
struct OwnerPersonMark: View {
    let person: FriendChapter.Person
    let name: String

    var body: some View {
        Group {
            if person.hasJoined {
                Text(name.prefix(1)).foregroundStyle(.white)
            } else {
                Image(systemName: "paperplane").foregroundStyle(Paper.muted)
            }
        }
        .font(.callout.weight(.medium))
        .frame(width: 32, height: 32)
        .background(Circle().fill(person.hasJoined ? Paper.partner : Paper.rule))
        .accessibilityHidden(true)
    }
}
