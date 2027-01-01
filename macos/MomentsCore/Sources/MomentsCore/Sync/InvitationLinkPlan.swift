// high-risk: sharing: which link an invitation hands out, and so who can join
import Foundation

/// Which link "Invite" hands out for the partner share, and which earlier
/// invitations end with it.
///
/// The share is private: only participants the owner added can open it. A
/// link that works for someone whose Apple Account is not known yet needs a
/// participant of its own, whose one-time link the first person to open it
/// claims. Two people share, so only one invitation may be open at a time:
/// a second one would let a third person in after the partner joined.
public struct InvitationLinkPlan: Equatable, Sendable {
    public enum Link: Equatable, Sendable {
        /// The partner has joined: the share's own link, which lets nobody new in.
        case share
        /// This participant's one-time link was handed out and nobody used it
        /// yet: the same link again, so an earlier message still works.
        case sentBefore(participantID: String)
        /// Nobody waits with a one-time link: add a participant with one.
        case new
    }

    public var link: Link
    /// Everyone else who is not in, to take out of the share: invited and
    /// not joined, or joined and left, whose old link might work again.
    public var ended: [String]

    /// One participant of the share, as CloudKit reports it.
    public struct Participant: Equatable, Sendable {
        public var id: String
        public var isOwner: Bool
        public var hasAccepted: Bool
        /// Invited and not answered yet.
        public var isWaiting: Bool
        /// Someone added by email or phone number has no one-time link.
        public var hasOneTimeLink: Bool
        /// Someone has taken this place. After they leave, iCloud reports it
        /// as waiting again and its link still lets them in.
        public var wasTaken: Bool

        public init(
            id: String, isOwner: Bool, hasAccepted: Bool, isWaiting: Bool, hasOneTimeLink: Bool, wasTaken: Bool = false
        ) {
            self.id = id
            self.isOwner = isOwner
            self.hasAccepted = hasAccepted
            self.isWaiting = isWaiting
            self.hasOneTimeLink = hasOneTimeLink
            self.wasTaken = wasTaken
        }
    }

    public init(for participants: [Participant]) {
        let guests = participants.filter { !$0.isOwner }
        let out = guests.filter { !$0.hasAccepted }
        if guests.contains(where: \.hasAccepted) {
            link = .share
            ended = out.map(\.id)
        } else if let sent = out.first(where: { $0.isWaiting && $0.hasOneTimeLink && !$0.wasTaken }) {
            link = .sentBefore(participantID: sent.id)
            ended = out.map(\.id).filter { $0 != sent.id }
        } else {
            link = .new
            ended = out.map(\.id)
        }
    }

    /// Whether whoever was in the share has left it, and nobody can be joining:
    /// only what iCloud reports as waiting again after it was taken counts as
    /// left, and a place nobody took is an open invitation.
    public static func everybodyLeft(_ participants: [Participant], joinedBefore: [String], somebodyWasIn: Bool) -> Bool {
        let guests = participants.filter { !$0.isOwner }
        guard !guests.isEmpty else { return somebodyWasIn }
        return guests.allSatisfy { guest in
            !guest.hasAccepted && guest.isWaiting
                && (joinedBefore.contains(guest.id) || (guest.hasOneTimeLink && guest.wasTaken))
        }
    }

    /// Who joined, kept from one read of the share to the next.
    public struct Joined: Equatable, Sendable {
        /// Everyone still on the share who has joined, now or before.
        public var ids: [String]
        /// Of them, who has left: to take out of the share, so that the link
        /// they used lets nobody in. Only one iCloud reports as waiting again:
        /// another answer must never put out someone who is still in.
        public var left: [String]

        public init(before: [String], participants: [Participant]) {
            let guests = participants.filter { !$0.isOwner }
            ids = guests.filter { $0.hasAccepted || before.contains($0.id) }.map(\.id)
            left = guests.filter { !$0.hasAccepted && $0.isWaiting && before.contains($0.id) }.map(\.id)
        }
    }
}
