import Foundation
import MomentsCore

/// Photos someone put in a trip (or took out of one) by hand. Changing a
/// trip's dates re-sorts photos automatically, but never these. A library
/// decision (`LibraryDecisions`), kept in the local store.
enum TripAssignmentLocks {
    static let defaultsKey = "moments.trip.lockedItemIDs"

    /// Where locks and covers live: the library's own store. UI tests open an
    /// in-memory store, so running them never touches this Mac's choices.
    static var store: any DecisionStore { LibraryDecisions.shared }

    static func lock(_ itemID: String, defaults: any DecisionStore = TripAssignmentLocks.store) {
        var ids = lockedIDs(defaults: defaults)
        guard ids.insert(itemID).inserted else { return }
        defaults.set(Array(ids).sorted(), forKey: defaultsKey)
    }

    /// Replaces the whole set in one write; a bulk edit locks its photos
    /// with this rather than `lock` once a photo.
    static func setLocked(_ ids: Set<String>, defaults: any DecisionStore = TripAssignmentLocks.store) {
        defaults.set(Array(ids).sorted(), forKey: defaultsKey)
    }

    static func isLocked(_ itemID: String, defaults: any DecisionStore = TripAssignmentLocks.store) -> Bool {
        lockedIDs(defaults: defaults).contains(itemID)
    }

    static func lockedIDs(defaults: any DecisionStore = TripAssignmentLocks.store) -> Set<String> {
        Set(defaults.stringArray(forKey: defaultsKey) ?? [])
    }
}

/// The chapter names the person typed on this device (`TypedChapterNames`): what
/// tells their own name from the partner's before one goes to an AI. A library
/// decision, like the locks above: it travels with backups and never syncs.
enum TypedChapterNameStore {
    static let defaultsKey = "moments.trip.typedNames"

    static func names(defaults: any DecisionStore = TripAssignmentLocks.store) -> TypedChapterNames {
        TypedChapterNames(stored: defaults.string(forKey: defaultsKey))
    }

    /// Every place where the person names a chapter calls this; nil when
    /// they took the name away.
    static func note(_ name: String?, for chapterID: String, defaults: any DecisionStore = TripAssignmentLocks.store) {
        var known: TypedChapterNames = names(defaults: defaults)
        known.note(name, for: chapterID)
        // Not written, the older names stay; an older name is not the new one.
        if let encoded = known.encoded() { defaults.set(encoded, forKey: defaultsKey) }
    }
}

/// The photo chosen as a trip's cover, by trip id, as JSON. A library
/// decision, like the locks above.
enum TripCoverChoice {
    static let defaultsKey = "moments.trip.coverItemIDs"

    static func decode(_ stored: String) -> [String: String] {
        guard let data = stored.data(using: .utf8),
              let value = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return value
    }

    static func encode(_ choices: [String: String]) -> String {
        guard let data = try? JSONEncoder().encode(choices) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Manual cover framing overrides (`CoverFocus`), keyed by chapter id then
/// photo id, stored as JSON in `LibraryDecisions` (`LocalDecision`).
/// Local-only like `TripCoverChoice`: travels with backups, zero schema
/// migration, and clears cleanly when the person resets to an automatic cover.
enum TripCoverFocusChoice {
    static let defaultsKey = "moments.trip.coverFocus"

    static func decode(_ stored: String?) -> [String: [String: CoverFocus]] {
        guard let data = stored?.data(using: .utf8),
              let value = try? JSONDecoder().decode([String: [String: CoverFocus]].self, from: data) else { return [:] }
        return value
    }

    static func encode(_ choices: [String: [String: CoverFocus]]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(choices) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func focus(for chapterID: String, itemID: String, in stored: String?) -> CoverFocus? {
        decode(stored)[chapterID]?[itemID]
    }

    static func focus(for chapterID: String, itemID: String, defaults: any DecisionStore = TripAssignmentLocks.store) -> CoverFocus? {
        focus(for: chapterID, itemID: itemID, in: defaults.string(forKey: defaultsKey))
    }

    static func hasOverride(for chapterID: String, in stored: String?) -> Bool {
        !(decode(stored)[chapterID]?.isEmpty ?? true)
    }

    @discardableResult
    static func set(
        _ focus: CoverFocus?,
        for chapterID: String,
        itemID: String,
        defaults: any DecisionStore = TripAssignmentLocks.store
    ) -> String {
        var map = decode(defaults.string(forKey: defaultsKey))
        if let focus {
            var chapter = map[chapterID] ?? [:]
            chapter[itemID] = CoverFocus(x: focus.x, y: focus.y)
            map[chapterID] = chapter
        } else {
            map[chapterID]?.removeValue(forKey: itemID)
            if map[chapterID]?.isEmpty == true {
                map.removeValue(forKey: chapterID)
            }
        }
        let encoded = encode(map)
        defaults.set(encoded, forKey: defaultsKey)
        return encoded
    }

    @discardableResult
    static func clearChapter(
        _ chapterID: String,
        defaults: any DecisionStore = TripAssignmentLocks.store
    ) -> String {
        var map = decode(defaults.string(forKey: defaultsKey))
        guard map.removeValue(forKey: chapterID) != nil else {
            return defaults.string(forKey: defaultsKey) ?? ""
        }
        let encoded = encode(map)
        defaults.set(encoded, forKey: defaultsKey)
        return encoded
    }
}
