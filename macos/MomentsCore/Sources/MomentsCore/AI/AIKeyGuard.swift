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

    /// Whether the key tied to `keyHost` may go to `address`: only to the
    /// host it was typed for. Nil while the key is tied to nothing yet (a
    /// key kept from before keys were tied, until the app ties it at launch).
    public static func fits(keyHost: String?, address: String) -> Bool {
        guard let keyHost else { return true }
        return tie(for: address) == keyHost
    }

    /// What Settings' key box shows for `address`: the kept key where it
    /// would go with that address, otherwise nothing.
    public static func keyShown(kept key: String?, keyHost: String?, address: String) -> String {
        guard let key, fits(keyHost: keyHost, address: address) else { return "" }
        return key
    }

    /// Whether Settings asks the model now, with the key it keeps: when the
    /// person clicked Test connection; when they turned AI on or chose the
    /// custom model (the setup as it was, its key still with the host it
    /// was typed for); or when they filled in the address, the model and
    /// the key again while Settings was open. Never after a change to only
    /// one or two of them.
    public static func testsConnection(asked: Bool, switched: Bool, edited: Set<Field>) -> Bool {
        asked || switched || edited.isSuperset(of: Field.allCases)
    }
}
