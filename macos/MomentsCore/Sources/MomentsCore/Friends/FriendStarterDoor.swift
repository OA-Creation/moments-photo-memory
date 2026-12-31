// high-risk: sharing: what the page about a chapter's people may ask of iCloud, for whoever started it
import Foundation

/// Who is in a chapter and who asks, as it was seen in one look. To show,
/// never to store, log or send on.
public struct FriendPeopleLook {
    public let askers: [FriendAsker]
    public let members: [FriendMember]
    public let chapter: FriendChapterReading
    /// Those who left without the app.
    public let gone: [FriendGone]
    /// What the answers quote.
    let view: Any

    init<Share>(_ view: FriendDoorView<Share>, gone: [FriendGone]) {
        askers = view.people.askers
        members = view.people.members
        chapter = view.chapter.reading
        self.gone = gone
        self.view = view
    }

    /// Nil unless iCloud names everybody who is in.
    var inside: Set<String>? {
        let inside = members.filter(\.isIn)
        return inside.contains { $0.account == nil } ? nil : Set(inside.compactMap(\.account))
    }

    /// The photos of somebody's present or last stay.
    func photos(of person: String) -> Set<String> {
        chapter.writers[person].map { Set(chapter.photosToTakeOut(of: person, period: $0.period).names) } ?? []
    }

    /// What this look says of an ending that is still in the journal.
    enum Standing: Equatable {
        /// It isn't there, but may still arrive.
        case mayArrive
        /// It isn't there, and nothing needs it: they are out already, or
        /// they left before and are in again. If it arrives after all, the
        /// next look says so.
        case neverCame
        /// It arrived, and this many photos are still there.
        case photosLeft(Int)
        /// Only the last step is missing; no photo goes with it.
        case toEnd
        /// Something else came of it.
        case over
    }

    /// Nil for an approval, and if this look can't tell.
    func standing(of note: FriendAction) -> Standing? {
        guard [.remove, .leave].contains(note.kind) else { return nil }
        if case .clearing(let left) = note.phase { return left.isEmpty ? .toEnd : .photosLeft(left.count) }
        guard note.phase == .unanswered else { return .toEnd }
        guard let before = note.writer?.writing, let now = chapter.writers[note.person] else { return nil }
        guard now.period == before.period else { return .over }
        let reason: FriendWriting.Reason
        switch now.state {
        case .open:
            guard now.mark == before.mark else { return .over }
            let isOut = inside.map { !$0.contains(note.person) } ?? false
            return note.kind == .leave || isOut ? .neverCame : .mayArrive
        case .closing(let why), .closed(let why): reason = why
        }
        guard note.kind != .remove || reason == .removed else { return .over }
        let left = photos(of: note.person).count
        if left > 0 { return .photosLeft(left) }
        // One that couldn't be read may be theirs.
        guard !chapter.unavailable.contains(where: { $0.reason == .notRead }) else { return nil }
        if case .closed = now.state { return .over }
        return .toEnd
    }
}

/// `FriendDoor` and `FriendDeparture` of a chapter that this person started,
/// as its page uses them. Each look is good for one answer. When something
/// throws, nothing was sent.
@MainActor
public protocol FriendStarterDoor: AnyObject {
    /// This chapter's notes about others: approvals, removals, clean-ups.
    func notes() throws -> [FriendAction]
    func look() async throws -> FriendPeopleLook
    func approve(_ asker: FriendAsker, seen look: FriendPeopleLook) async throws -> FriendDoorOutcome
    func refuse(_ asker: FriendAsker, seen look: FriendPeopleLook) async throws -> FriendDoorOutcome
    func remove(_ member: FriendMember, seen look: FriendPeopleLook) async throws -> FriendDepartureOutcome
    /// Looks again first, and takes out exactly what was shown or nothing.
    func takeOutPhotos(of person: FriendGone, seen look: FriendPeopleLook) async throws -> FriendDepartureOutcome
    /// Goes on with a stay that was ended on another device.
    func tidy(after person: String, seen look: FriendPeopleLook) async throws -> FriendDepartureOutcome
    /// Goes on with one of `notes`. For an approval it only finds out. An
    /// ending that arrived unheard is finished: its photos go. See
    /// `FriendPeopleLook.standing` first.
    /// - Returns: nil for an approval; the next look tells.
    @discardableResult
    func finish(_ note: FriendAction) async -> FriendDepartureOutcome?
}

@MainActor
public final class FriendStarterCloudDoor<Source: FriendChapterSource, Cloud: FriendDoorCloud, Sink: FriendChapterSink>: FriendStarterDoor {
    private typealias View = FriendDoorView<Cloud.Share>
    private let door: FriendDoor<Source, Cloud>
    private let departure: FriendDeparture<Source, Sink>

    /// One in the whole app for a chapter.
    /// - Parameter account: the verified account that `journal` was opened for.
    public init(zone: FriendChapterZone, account: String, journal: FriendJournal, source: Source, cloud: Cloud, sink: Sink) {
        door = FriendDoor(zone: zone, account: account, journal: journal, source: source, cloud: cloud)
        departure = FriendDeparture(zone: zone, account: account, journal: journal, source: source, sink: sink)
    }

    public func notes() throws -> [FriendAction] {
        try door.journal.contents().actions.filter {
            $0.zone == door.zone && $0.person != door.account && [.approve, .remove, .leave].contains($0.kind)
        }
    }

    /// Whoever was let in before iCloud said who they are gets their record
    /// here: that is part of the yes they had.
    public func look() async throws -> FriendPeopleLook {
        var view = try await door.look()
        if door.hasToAdmit(in: view) {
            _ = try? await door.admitMembers(seen: view)
            view = try await door.look()
        }
        // Whom it can't say this time, it says the next.
        return FriendPeopleLook(view, gone: (try? await door.gone(in: view)) ?? [])
    }

    private func view(_ look: FriendPeopleLook) throws -> View {
        guard let view = look.view as? View else { throw FriendNotAnswered.lookAgain }
        return view
    }

    public func approve(_ asker: FriendAsker, seen look: FriendPeopleLook) async throws -> FriendDoorOutcome {
        try await door.approve(asker, seen: view(look))
    }

    public func refuse(_ asker: FriendAsker, seen look: FriendPeopleLook) async throws -> FriendDoorOutcome {
        try await door.refuse(asker, seen: view(look))
    }

    public func remove(_ member: FriendMember, seen look: FriendPeopleLook) async throws -> FriendDepartureOutcome {
        try await door.remove(member, seen: view(look), then: departure)
    }

    public func takeOutPhotos(of person: FriendGone, seen look: FriendPeopleLook) async throws -> FriendDepartureOutcome {
        try await door.takeOutPhotos(ofGone: person, seen: view(look), then: departure)
    }

    public func tidy(after person: String, seen look: FriendPeopleLook) async throws -> FriendDepartureOutcome {
        try await departure.tidy(after: person, seen: view(look).chapter)
    }

    public func finish(_ note: FriendAction) async -> FriendDepartureOutcome? {
        guard note.kind == .approve else { return await departure.finish(note) }
        _ = await door.finish(note)
        return nil
    }
}
