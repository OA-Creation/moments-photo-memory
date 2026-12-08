import Foundation

/// Keeps an API key with the service it was typed for (12-05 review, item 25).
/// Settings used to test the connection 1.5 seconds after any change, with
/// the key it kept: a half-typed or mistyped address got the old key, and
/// an address that is someone else's server would have kept it. Now the key
/// is tied to the host of the address it was typed for and goes nowhere
/// else (Settings shows an empty key box for another host, and the key
/// again when the address is put back), and Settings asks the model by
/// itself only when the person filled in every field again.
public enum AIKeyGuard {
    /// The fields of a custom model in Settings › AI.
    public enum Field: Hashable, CaseIterable, Sendable {
        case address
        case model
        case key
    }

    /// The address's host, lower-cased, without its scheme, port or path:
    /// whose service it is. Nil while it has none (empty, half-typed, or
    /// without `https://`).
    public static func host(of address: String) -> String? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let host = URL(string: trimmed)?.host, !host.isEmpty else { return nil }
        return host.lowercased()
    }

    /// What a key typed while the address was `address` is tied to: its
    /// host, or "" when it had none.
    public static func tie(for address: String) -> String {
        host(of: address) ?? ""
    }

    /// True when the address moved to another host, or to none or from
    /// none: a key typed for one is not for the other. A new path or port
    /// on the same host is the same service.
    public static func changesHost(from old: String, to new: String) -> Bool {
        host(of: old) != host(of: new)
    }

    /// The tie while a new key goes into the keychain: no address has it,
    /// so a key caught between the two (the app stopped in the middle) goes
    /// nowhere and shows nowhere until a key is typed again. A host has no
    /// spaces or brackets.
    public static let keyBeingKept = "(a key being kept)"

    /// Whether the key tied to `keyHost` may go to `address`: only to an
    /// address with a host, and only the host it was typed for. Nil while
    /// the key is tied to nothing yet (a key kept from before keys were
    /// tied, until the app ties it at launch).
    public static func fits(keyHost: String?, address: String) -> Bool {
        host(of: address) != nil && isFor(keyHost: keyHost, address: address)
    }

    /// Whether the key tied to `keyHost` was typed for `address`: the same
    /// host, or none for both (a key typed before any address).
    public static func isFor(keyHost: String?, address: String) -> Bool {
        guard let keyHost else { return true }
        return tie(for: address) == keyHost
    }

    /// What Settings' key box shows for `address`: the kept key where it
    /// was typed for that address, otherwise nothing.
    public static func keyShown(kept key: String?, keyHost: String?, address: String) -> String {
        guard let key, isFor(keyHost: keyHost, address: address) else { return "" }
        return key
    }

    /// Whether Settings asks the model now, with the key it keeps: when the
    /// person clicked Test connection; when they turned AI on or chose the
    /// custom model (the setup as it was, its key still with the host it
    /// was typed for); or when they filled in the address, the model and
    /// the key again since Settings opened or last asked. Never after a
    /// change to only one or two of them.
    public static func testsConnection(asked: Bool, switched: Bool, edited: Set<Field>) -> Bool {
        asked || switched || edited.isSuperset(of: Field.allCases)
    }

    /// What Settings › AI saw the person change since it opened or last
    /// asked the model, and so whether it asks by itself now.
    public struct Edits: Equatable, Sendable {
        /// The fields changed by hand.
        public private(set) var fields: Set<Field> = []
        /// AI was turned on or the custom model chosen, and the setup is to
        /// be tested as it was.
        public private(set) var switchWaiting = false

        public init() {}

        /// Settings opened: nothing changed yet.
        public mutating func appeared() {
            self = Edits()
        }

        /// The person changed `field`. An address on another host empties
        /// the key box, so the key no longer counts as filled in again. A
        /// switch waiting is settled: from now on the fields say when.
        public mutating func changed(_ field: Field, toAnotherHost: Bool = false) {
            if toAnotherHost { fields.remove(.key) }
            fields.insert(field)
            switchWaiting = false
        }

        /// AI turned on or the custom model chosen, once typing settled.
        public mutating func switched() {
            switchWaiting = true
        }

        /// Nothing to test as it was: the setup is not filled in, or the
        /// custom model is not the one in use.
        public mutating func settleSwitch() {
            switchWaiting = false
        }

        /// The model is asked now: from here on, a change to one or two
        /// fields waits for Test connection again.
        public mutating func asked() {
            self = Edits()
        }

        /// Whether Settings asks the model by itself now.
        public var asksByItself: Bool {
            AIKeyGuard.testsConnection(asked: false, switched: switchWaiting, edited: fields)
        }
    }
}
