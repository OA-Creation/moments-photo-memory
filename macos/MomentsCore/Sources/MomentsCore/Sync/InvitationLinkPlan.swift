// high-risk: sharing: which link an invitation hands out, and so who can join
import Foundation

/// Which link "Invite" hands out for the partner share.
///
/// The share is private: only participants the owner added can open it. A
/// link that works for someone whose Apple Account is not known yet needs a
/// participant of its own, whose one-time link the first person to open it
/// claims. Two people share, so at most one such participant ever waits.
public enum InvitationLinkPlan: Equatable, Sendable {
    /// The partner has joined: the share's own link, which lets nobody new in.
    case shareLink
    /// This participant's one-time link was handed out and nobody used it
    /// yet: the same link again, so an earlier message still works.
    case sendAgain(participantID: String)
    /// Nobody waits with a one-time link: add a participant with one.
    case makeOneTimeLink

    /// One participant of the share, as CloudKit reports it.
    public struct Participant: Equatable, Sendable {
        public var id: String
        public var isOwner: Bool
        public var hasAccepted: Bool
        /// Waits for an answer and has a one-time link. Someone added by
        /// email or phone number has none.
        public var waitsWithOneTimeLink: Bool

        public init(id: String, isOwner: Bool, hasAccepted: Bool, waitsWithOneTimeLink: Bool) {
            self.id = id
            self.isOwner = isOwner
            self.hasAccepted = hasAccepted
            self.waitsWithOneTimeLink = waitsWithOneTimeLink
        }
    }

    public static func plan(for participants: [Participant]) -> InvitationLinkPlan {
        let guests = participants.filter { !$0.isOwner }
        if guests.contains(where: \.hasAccepted) { return .shareLink }
        if let waiting = guests.first(where: \.waitsWithOneTimeLink) {
            return .sendAgain(participantID: waiting.id)
        }
        return .makeOneTimeLink
    }
}
