// high-risk: sharing: what the owner chose to share with friends, and what the page may say was done
import Foundation
import Observation

/// Which photos and words of an offer the owner's page has ticked. Only what
/// was on the page can be in here.
public struct ChapterShareChoice: Equatable, Sendable {
    /// One memory and the photo it goes with.
    public struct PhotoWords: Equatable, Sendable, Identifiable {
        public let photoID: String
        public let words: ChapterOffer.Text
        public var id: String { photoID + "/" + words.id }
    }

    public let offer: ChapterOffer
    /// The offer's photos that can be chosen, in its order.
    public let photoIDs: [String]
    public private(set) var chosenPhotos: Set<String>
    public private(set) var chosenWords: Set<String>

    /// For sharing a chapter: everything in the offer starts chosen.
    public init(sharing offer: ChapterOffer) {
        self.offer = offer
        photoIDs = offer.photoIDs
        chosenPhotos = Set(offer.photoIDs)
        chosenWords = Set(offer.chapterWords.map(\.id))
    }

    /// For adding to a shared chapter: only photos that are not in it, none
    /// chosen. One being taken out is still in it until iCloud confirmed.
    public init(addingTo chapter: FriendChapter, from offer: ChapterOffer) {
        self.offer = offer
        let there: Set<String> = Set(chapter.photos.compactMap(\.libraryID))
        photoIDs = offer.photoIDs.filter { (id: String) -> Bool in !there.contains(id) }
        chosenPhotos = []
        chosenWords = []
    }

    /// The same page with what is there now. What was ticked stays ticked if it
    /// is still there; anything new starts unticked. `chapter`: the shared one
    /// the photos are added to.
    public func renewed(with offer: ChapterOffer, addingTo chapter: FriendChapter?) -> ChapterShareChoice {
        var new: ChapterShareChoice = chapter.map { ChapterShareChoice(addingTo: $0, from: offer) } ?? ChapterShareChoice(sharing: offer)
        new.chosenPhotos = chosenPhotos.intersection(new.photoIDs)
        new.chosenWords = chosenWords.intersection(offer.chapterWords.map(\.id))
        return new
    }

    /// In the page's order.
    public var photosToSend: [String] { photoIDs.filter(chosenPhotos.contains) }
    public var wordsToSend: [String] { offer.chapterWords.map(\.id).filter(chosenWords.contains) }
    /// The words under the photos chosen now: they go with their photo.
    public var wordsWithPhotos: [PhotoWords] {
        photosToSend.flatMap { (id: String) -> [PhotoWords] in
            (offer.photoWords[id] ?? []).map { PhotoWords(photoID: id, words: $0) }
        }
    }
    public var hasEveryPhoto: Bool { chosenPhotos.count == photoIDs.count }

    public mutating func togglePhoto(_ id: String) {
        guard photoIDs.contains(id) else { return }
        if chosenPhotos.remove(id) == nil { chosenPhotos.insert(id) }
    }

    public mutating func toggleWords(_ id: String) {
        guard offer.chapterWords.contains(where: { $0.id == id }) else { return }
        if chosenWords.remove(id) == nil { chosenWords.insert(id) }
    }

    public mutating func toggleEveryPhoto() {
        chosenPhotos = hasEveryPhoto ? [] : Set(photoIDs)
    }
}

/// One act of the owner at a time, and why the last one was not done. Pages
/// read what still waits from the chapter itself, so it is also right after
/// the page was closed and opened again.
@MainActor
@Observable
public final class OwnerChapterSteps {
    public enum Step: Equatable, Sendable {
        case look, share, add, takeOut, invite, stop
        /// The name is kept: they may be gone from the list when it is told.
        case remove(name: String?)
        case withdraw
        /// Not withdrawn: somebody had just used the link.
        case withdrawTooLate
    }

    public struct Problem: Equatable, Sendable {
        public var step: Step
        public var error: ChapterFriendsError
    }

    public private(set) var running: Step?
    public private(set) var problem: Problem?
    /// The last link made here, and the open invitation it belongs to. Only
    /// with that invitation can the page know that the link still works.
    private var made: (link: URL, chapterID: FriendChapter.ID, personID: String)?
    /// Something is being done that closing the page would leave untold.
    public var isActing: Bool { running != nil && running != .look }

    public init() {}

    public func forgetProblem() { problem = nil }

    /// The link to hand out: gone once somebody used it or it was withdrawn.
    public func link(in chapter: FriendChapter) -> URL? {
        guard let made, made.chapterID == chapter.id, chapter.state != .stopping else { return nil }
        return chapter.people.contains { $0.id == made.personID && !$0.hasJoined } ? made.link : nil
    }

    public func offer(of chapterID: String, with friends: any ChapterFriends) async -> ChapterOffer? {
        await run(.look) { try await friends.offer(chapterID: chapterID) }
    }

    /// The shared chapter's ID, or nil if it was not shared.
    public func share(_ choice: ChapterShareChoice, chapterID: String, with friends: any ChapterFriends) async -> FriendChapter.ID? {
        guard !choice.photosToSend.isEmpty else { return nil }
        return await run(.share) {
            try await friends.share(
                chapterID: chapterID, name: choice.offer.name, photoIDs: choice.photosToSend, chapterWordIDs: choice.wordsToSend
            ).id
        }
    }

    public func add(_ choice: ChapterShareChoice, to id: FriendChapter.ID, with friends: any ChapterFriends) async -> Bool {
        guard !choice.photosToSend.isEmpty, !isEnding(id, friends) else { return false }
        return await run(.add) { try await friends.add(photoIDs: choice.photosToSend, to: id) } != nil
    }

    /// What the page shows after ``share`` or ``add`` was refused because
    /// something had changed, or nil if it can stay as it is. The problem is
    /// still told: only another tap sends anything.
    public func lookAgain(at choice: ChapterShareChoice, of chapterID: String, with friends: any ChapterFriends) async -> ChapterShareChoice? {
        guard running == nil, let told = problem else { return nil }
        switch told.error {
        case .takenOut:
            // The others were added, so what is left is what was taken out.
            return friends.sharedChapter(of: chapterID).map { ChapterShareChoice(addingTo: $0, from: choice.offer) }
        case .changed:
            guard let offer = await run(told.step, { try await friends.offer(chapterID: chapterID) }) else { return nil }
            let chapter: FriendChapter? = friends.sharedChapter(of: chapterID)
            // Shared or ended on another device meanwhile: this page is over.
            guard (told.step == .add) == (chapter != nil), chapter?.state != .stopping else { return nil }
            problem = told
            return choice.renewed(with: offer, addingTo: chapter)
        default:
            return nil
        }
    }

    public func takeOut(_ photoIDs: Set<String>, from chapter: FriendChapter, with friends: any ChapterFriends) async -> Bool {
        let ids: [String] = chapter.photos.map(\.id).filter(photoIDs.contains)
        guard !ids.isEmpty, !isEnding(chapter.id, friends) else { return false }
        return await run(.takeOut) { try await friends.takeOut(photoIDs: ids, from: chapter.id) } != nil
    }

    public func invite(to id: FriendChapter.ID, with friends: any ChapterFriends) async -> URL? {
        guard !isEnding(id, friends) else { return nil }
        let before: Set<String> = Set(people(id, friends).map(\.id))
        guard let link = await run(.invite, { try await friends.invite(to: id) }) else { return nil }
        let new: [FriendChapter.Person] = people(id, friends).filter { !$0.hasJoined && !before.contains($0.id) }
        made = new.count == 1 ? (link, id, new[0].id) : nil
        return link
    }

    public func remove(_ person: FriendChapter.Person, from id: FriendChapter.ID, with friends: any ChapterFriends) async -> Bool {
        guard running == nil, !isEnding(id, friends) else { return false }
        problem = nil
        // The answer was given to what the page showed when it asked.
        guard let now = people(id, friends).first(where: { $0.id == person.id }) else { return true }
        if now.hasJoined, !person.hasJoined {
            problem = Problem(step: .withdrawTooLate, error: .notAllowed)
            return false
        }
        let step: Step = person.hasJoined ? .remove(name: person.name) : .withdraw
        if await run(step, { try await friends.remove(personID: person.id, from: id) }) != nil { return true }
        guard let after = people(id, friends).first(where: { $0.id == person.id }) else {
            // They left by themselves meanwhile: nobody is left to remove.
            problem = nil
            return true
        }
        if after.hasJoined, !person.hasJoined { problem = Problem(step: .withdrawTooLate, error: .notAllowed) }
        return false
    }

    public func stop(_ id: FriendChapter.ID, with friends: any ChapterFriends) async -> Bool {
        guard !isEnding(id, friends) else { return false }
        return await run(.stop) { try await friends.stop(id) } != nil
    }

    /// For what may only follow once the chapter is no longer shared. Also true
    /// when it ended by itself or on another device meanwhile.
    public func end(_ id: FriendChapter.ID, with friends: any ChapterFriends) async -> Bool {
        guard running == nil else { return false }
        if await stop(id, with: friends) { return true }
        guard friends.chapters.first(where: { $0.id == id }).map({ $0.state == .stopping }) ?? true else { return false }
        problem = nil
        return true
    }

    private func run<Result>(_ step: Step, _ act: () async throws -> Result) async -> Result? {
        // A second press while the first is on its way does nothing.
        guard running == nil else { return nil }
        running = step
        problem = nil
        defer { running = nil }
        do {
            return try await act()
        } catch {
            problem = Problem(step: step, error: error as? ChapterFriendsError ?? .failed)
            return nil
        }
    }

    /// Ended, perhaps on another device while the page asked: nothing in it
    /// can be changed any more.
    private func isEnding(_ id: FriendChapter.ID, _ friends: any ChapterFriends) -> Bool {
        friends.chapters.first { $0.id == id }?.state == .stopping
    }

    private func people(_ id: FriendChapter.ID, _ friends: any ChapterFriends) -> [FriendChapter.Person] {
        friends.chapters.first { $0.id == id }?.people ?? []
    }
}

extension ChapterFriends {
    /// The shared chapter made from this chapter of the library. While an old
    /// one is still ending there is no new one: this is the one ending.
    public func sharedChapter(of chapterID: String) -> FriendChapter? {
        let own: [FriendChapter] = chapters.filter { $0.role == .owner(chapterID: chapterID) }
        return own.first { $0.state != .stopping } ?? own.first
    }

    /// Friends can be in it, so it does not leave the library unasked.
    public func isShared(chapterID: String) -> Bool {
        guard isEnabled, let chapter = sharedChapter(of: chapterID) else { return false }
        return chapter.state != .stopping
    }

    /// The library's chapters friends can be in: nothing takes them away by itself.
    public var sharedChapterIDs: Set<String> {
        guard isEnabled else { return [] }
        return Set(ownChapters.filter { $0.state != .stopping }.compactMap(\.libraryChapterID))
    }

    /// Own chapters friends are still in that are gone from the library.
    public var missingChapters: [FriendChapter] {
        isEnabled ? ownChapters.filter(\.isMissing) : []
    }

    public var ownChapters: [FriendChapter] {
        chapters.filter { $0.role != .guest }
    }
}

extension FriendChapter {
    /// Gone from the library and not ending yet: the owner is asked.
    public var isMissing: Bool { isMissingFromLibrary && role != .guest && state != .stopping }

    /// The chapter in the owner's library it was made from; nil too when this
    /// device never knew it.
    public var libraryChapterID: String? {
        if case .owner(let chapterID) = role, !chapterID.isEmpty { return chapterID }
        return nil
    }

    /// Friends who are in, without the owner.
    public var friendsInside: [Person] { people.filter { $0.hasJoined && !$0.isOwner } }
    public var openInvitations: [Person] { people.filter { !$0.hasJoined } }
    /// Photos the others don't have yet.
    public var photosOnTheirWay: Int { photos.filter { $0.delivery == .notSentYet }.count }
    /// Photos taken out here that the others can still see.
    public var photosStillSeen: Int { photos.filter { $0.delivery == .notRemovedYet }.count }
    /// Shown as shared: what is being taken out is counted apart.
    public var photosKept: [Photo] { photos.filter { $0.delivery != .notRemovedYet } }

    public var isOffline: Bool {
        if case .offline = state { return true }
        return false
    }
}
