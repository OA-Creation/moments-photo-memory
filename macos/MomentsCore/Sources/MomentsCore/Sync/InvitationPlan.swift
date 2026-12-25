// high-risk: sharing: whom an invitation lets in, and which earlier ones end
import Foundation

/// The email address or phone number of the partner's Apple Account, as typed
/// beside the Invite button. It is only looked up at Apple: never saved,
/// logged or synced, so it has no description that would print it.
public enum InvitationAddress: Equatable, Sendable {
    case email(String)
    /// "+" and digits, with the country code.
    case phone(String)

    /// Nil when the text is neither. A phone number without its country code
    /// is refused, because Apple could take it for one of another country.
    public init?(_ typed: String) {
        // A Chinese keyboard can type ＠, ＋ and digits at full width.
        let halfWidth = String(String.UnicodeScalarView(typed.unicodeScalars.map { (scalar: Unicode.Scalar) -> Unicode.Scalar in
            guard (0xFF01...0xFF5E).contains(scalar.value) else { return scalar }
            return Unicode.Scalar(scalar.value - 0xFEE0) ?? scalar
        }))
        let text = halfWidth.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains("@") {
            let parts = text.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty,
                  !text.contains(where: { (character: Character) -> Bool in character.isWhitespace || ",;<>".contains(character) }),
                  parts[1].contains("."), !parts[1].hasPrefix("."), !parts[1].hasSuffix(".")
            else { return nil }
            self = .email(text.lowercased())
            return
        }
        // Contacts copies a number between invisible direction marks.
        let shown = String(String.UnicodeScalarView(text.unicodeScalars.filter { (scalar: Unicode.Scalar) -> Bool in
            scalar.properties.generalCategory != .format
        }))
        let compact = shown.filter { (character: Character) -> Bool in !character.isWhitespace && !"-‑–().·/".contains(character) }
        let digits: Substring
        if compact.hasPrefix("+") {
            digits = compact.dropFirst()
        } else if compact.hasPrefix("00") {
            digits = compact.dropFirst(2)
        } else {
            return nil
        }
        guard (7...15).contains(digits.count), digits.first != "0",
              digits.allSatisfy({ (character: Character) -> Bool in ("0"..."9").contains(character) })
        else { return nil }
        self = .phone("+" + digits)
    }
}

extension InvitationAddress: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "<address>" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [Mirror.Child]()) }
}

/// What "Invite" does with the people already in the partner share.
///
/// Two people share, so only one invitation may be open at a time: a second
/// one would let a third person in after the partner joined.
public struct InvitationPlan: Equatable, Sendable {
    public enum Step: Equatable, Sendable {
        /// The partner is in: nobody new is invited.
        case alreadyJoined
        /// Nobody is invited yet and no address was given.
        case needsAddress
        /// The person meant is invited already: the same link again.
        case sendAgain
        /// Invite the account at the address.
        case name
    }

    public var step: Step
    /// Everyone else who is not in, to take out of the share: invited and
    /// not joined, or joined and left, whose link might work again.
    public var ended: [String]

    /// One participant of the share, as CloudKit reports it.
    public struct Participant: Equatable, Sendable {
        public var id: String
        public var isOwner: Bool
        public var hasAccepted: Bool
        /// Invited and not answered yet.
        public var isWaiting: Bool
        /// How they were invited, as far as Apple says.
        public var addresses: [InvitationAddress]

        public init(id: String, isOwner: Bool, hasAccepted: Bool, isWaiting: Bool, addresses: [InvitationAddress]) {
            self.id = id
            self.isOwner = isOwner
            self.hasAccepted = hasAccepted
            self.isWaiting = isWaiting
            self.addresses = addresses
        }
    }

    public init(for participants: [Participant], address: InvitationAddress?) {
        let guests = participants.filter { !$0.isOwner }
        let out = guests.filter { !$0.hasAccepted }
        if guests.contains(where: \.hasAccepted) {
            step = .alreadyJoined
            ended = out.map(\.id)
            return
        }
        let waiting = out.filter(\.isWaiting)
        let meant: Participant?
        if let address {
            meant = waiting.first { $0.addresses.contains(address) }
        } else {
            meant = waiting.count == 1 ? waiting.first : nil
        }
        if let meant {
            step = .sendAgain
            ended = out.map(\.id).filter { $0 != meant.id }
        } else {
            step = address == nil ? .needsAddress : .name
            // Without an address nothing is decided, so nobody is taken out.
            ended = address == nil ? [] : out.map(\.id)
        }
    }
}
