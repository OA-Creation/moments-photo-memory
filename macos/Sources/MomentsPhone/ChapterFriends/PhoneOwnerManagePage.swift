import MomentsCore
import SwiftUI

/// A chapter shared with friends, as its owner sees it: the people in it, the
/// photos they have, and how to change or end it.
struct PhoneOwnerManagePage: View {
    private enum Question {
        case invite
        case remove(FriendChapter.Person)
        case stop
    }

    private struct Link: Identifiable {
        let url: URL
        var id: String { url.absoluteString }
    }

    /// Two rows; the shared chapter itself shows every photo.
    private static let photosShown = 8

    let chapter: FriendChapter
    let friends: any ChapterFriends
    let steps: OwnerChapterSteps
    let startAdding: () -> Void
    let takeOut: () -> Void
    @State private var question: Question?
    @State private var sending: Link?
    @State private var isReading = false

    /// Nothing can be changed any more; iCloud only has to confirm the end.
    private var isEnding: Bool { chapter.state == .stopping }
    private var isBlocked: Bool { isEnding || steps.running != nil }

    var body: some View {
        PhoneOwnerPageBody(steps: steps, hasFriends: !chapter.friendsInside.isEmpty) {
            PhoneOwnerWaiting(chapter: chapter)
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
            VStack(alignment: .leading, spacing: 0) {
                action(Text("Open the shared chapter", tableName: "ChapterFriends"), "read") { isReading = true }
                if !isEnding {
                    Divider()
                    action(Text("Stop sharing…"), "stop") { question = .stop }.disabled(isBlocked)
                }
            }
            .padding(.horizontal, 14)
            .phoneGroup()
        }
        .onChange(of: isEnding) { (_: Bool, ends: Bool) -> Void in if ends { question = nil } }
        .navigationTitle(Text(verbatim: chapter.name))
        .navigationSubtitle(Text(verbatim: OwnerChapterText.summary(of: chapter)))
        .confirmationDialog(title, isPresented: isAsking, titleVisibility: .visible, presenting: question) { (asked: Question) in
            answers(to: asked)
        } message: { (asked: Question) in
            Text(message(of: asked))
        }
        .sheet(item: $sending) { (link: Link) in PhoneCloudShareSheet(link: link.url) { (_: Bool) in sending = nil } }
        .sheet(isPresented: $isReading) { PhoneOwnerReading(chapterID: chapter.id) }
    }

    private var people: some View {
        VStack(alignment: .leading, spacing: 8) {
            PhoneOwnerHeading(text: String(localized: "In this chapter", table: "ChapterFriends"))
            VStack(alignment: .leading, spacing: 0) {
                ForEach(chapter.people) { (person: FriendChapter.Person) in
                    row(person)
                    Divider()
                }
                if let link = steps.link(in: chapter) {
                    HStack {
                        PaperStatus(.done, String(localized: "The link is ready", table: "ChapterFriends"))
                        Spacer(minLength: 8)
                        action(Text("Send link…", tableName: "ChapterFriends"), "send-link") { sending = Link(url: link) }.fixedSize()
                    }
                    Divider()
                }
                HStack {
                    action(Text("Invite someone…", tableName: "ChapterFriends"), "invite") { question = .invite }.disabled(isBlocked || chapter.isMissing)
                    if steps.running != nil { WaitingLine() }
                }
            }
            .padding(.horizontal, 14)
            .phoneGroup()
        }
    }

    /// The words and what can be done stand beside each other, or under each
    /// other when the text is large.
    private func row(_ person: FriendChapter.Person) -> some View {
        let name: String = OwnerChapterText.name(of: person)
        let words = HStack(spacing: 12) {
            PhoneAvatar(face: nil, size: .row).overlay {
                Image(systemName: person.hasJoined ? "person.fill" : "paperplane")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Paper.partner)
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                Text(OwnerChapterText.standing(of: person)).font(.footnote).foregroundStyle(Paper.muted)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        return ViewThatFits(in: .horizontal) {
            HStack { words.fixedSize(); Spacer(minLength: 8); removal(person, name) }
            VStack(alignment: .leading, spacing: 0) { words; removal(person, name) }
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func removal(_ person: FriendChapter.Person, _ name: String) -> some View {
        if !person.isOwner {
            let title: String = person.hasJoined ? String(localized: "Remove…", table: "ChapterFriends") : String(localized: "Withdraw…", table: "ChapterFriends")
            action(Text(title), "remove.\(person.id)") { question = .remove(person) }
                .fixedSize()
                .disabled(isBlocked)
                .accessibilityLabel(Text(verbatim: title + " " + name))
        }
    }

    private var photos: some View {
        let kept: [FriendChapter.Photo] = chapter.photosKept
        return VStack(alignment: .leading, spacing: 8) {
            PhoneOwnerHeading(text: String(localized: "Shared photos · \(kept.count)", table: "ChapterFriends"))
            PhoneOwnerPhotoGrid {
                ForEach(kept.prefix(Self.photosShown)) { (photo: FriendChapter.Photo) in
                    PhoneOwnerPhotoPicture(libraryID: photo.libraryID, shared: (photo.id, chapter.id))
                }
            }
            .accessibilityHidden(true)
            if !isEnding {
                HStack(spacing: 20) {
                    action(Text("Add photos…", tableName: "ChapterFriends"), "add", then: startAdding).disabled(chapter.isMissing)
                    action(Text("Take out…", tableName: "ChapterFriends"), "take-out", then: takeOut).disabled(kept.isEmpty)
                }
                .disabled(isBlocked)
                PhoneOwnerNote(text: String(localized: "New photos in the chapter are shared only when you add them.", table: "ChapterFriends"))
                PhoneOwnerNote(text: String(localized: "A photo that moves to another chapter is no longer shared here.", table: "ChapterFriends"))
                PhoneOwnerNote(text: String(localized: "What you write later under a shared photo or about the chapter, your friends see too.", table: "ChapterFriends"))
            }
        }
    }

    private func action(_ title: Text, _ identifier: String, then: @escaping () -> Void) -> some View {
        Button(action: then) {
            title
                .foregroundStyle(Paper.accent)
                .frame(maxWidth: .infinity, minHeight: PhoneMetrics.control, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("owner-chapter.\(identifier)")
    }

    // MARK: Questions

    private var isAsking: Binding<Bool> {
        Binding<Bool>(get: { question != nil }, set: { (shown: Bool) -> Void in if !shown { question = nil } })
    }

    private var title: String {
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
            Button(String(localized: "Make the link", table: "ChapterFriends")) {
                Task {
                    guard let link = await steps.invite(to: chapter.id, with: friends) else { return }
                    sending = Link(url: link)
                }
            }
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
}

/// Settings › Sharing: the chapters shared with friends. Not there while none is.
struct PhoneOwnerChaptersSection: View {
    @Environment(\.chapterFriends) private var friends
    /// The shared chapter whose sheet is open: shared again it has a new ID,
    /// so a sheet never opens by itself.
    @State private var opened: FriendChapter.ID?

    var body: some View {
        if let friends, friends.isEnabled, !friends.ownChapters.isEmpty {
            Section {
                ForEach(friends.ownChapters) { (chapter: FriendChapter) in
                    Button {
                        opened = chapter.id
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(chapter.name).foregroundStyle(Paper.ink)
                            PhoneOwnerNote(text: OwnerChapterText.summary(of: chapter))
                            if let line = OwnerChapterText.missing(chapter) { PaperStatus(.info, line).font(.footnote) }
                            ForEach(OwnerChapterText.waiting(in: chapter), id: \.self) { (line: String) in
                                PaperStatus(.waiting, line).font(.footnote)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: PhoneMetrics.control, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .listRowBackground(Paper.well)
                    .accessibilityIdentifier("owner-chapters.\(chapter.id)")
                    .sheet(isPresented: Binding<Bool>(
                        get: { opened == chapter.id },
                        set: { (shown: Bool) -> Void in if !shown { opened = nil } }
                    )) { PhoneOwnerChapterSheet(chapterID: chapter.libraryChapterID ?? "", sharedID: chapter.id) }
                }
            } header: {
                Text("Shared with friends", tableName: "ChapterFriends")
            }
        }
    }
}

/// The chapter as everybody in it reads it, over the owner's page. It has its
/// own router: what it opens belongs here, not under the sheet.
private struct PhoneOwnerReading: View {
    let chapterID: FriendChapter.ID
    @Environment(\.dismiss) private var dismiss
    @State private var router = PhoneRouter()

    var body: some View {
        NavigationStack(path: $router.rootPath) {
            FriendChapterPage(chapterID: chapterID)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(role: .close) { dismiss() }
                            .accessibilityIdentifier("owner-chapter.read.close")
                    }
                }
        }
        .environment(router)
    }
}
