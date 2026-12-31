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
    /// Goes on with one of `notes`. For an approval, and for a removal whose
    /// answer was lost, it only finds out.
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
