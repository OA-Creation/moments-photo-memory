// high-risk: sharing: private per-account chapter names synced in moments-own
import Foundation

/// Per-trip LWW ledger for a partner's private chapter names, synced only in
/// `moments-own` (`OwnPeopleGroup`, zero CloudKit schema change). Restoring
/// writes a `nil` tombstone so merges clear the key across the partner's devices.
public struct PrivateChapterNameLedger: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var alias: String?
        public var updatedAt: Date
        public init(alias: String?, updatedAt: Date) {
            let t = alias?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.alias = (t?.isEmpty == false) ? t : nil
            self.updatedAt = SyncRecord.normalizedDate(updatedAt)
        }
        private enum CodingKeys: String, CodingKey { case alias, updatedAt }
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                alias: try c.decodeIfPresent(String.self, forKey: .alias),
                updatedAt: try c.decode(Date.self, forKey: .updatedAt)
            )
        }
    }

    public var entries: [String: Entry]
    public init(entries: [String: Entry] = [:]) { self.entries = entries }
    private static func normalizedAlias(_ raw: String?) -> String? {
        guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }
    public var activeNames: [String: String] {
        Dictionary(uniqueKeysWithValues: entries.compactMap { id, e in Self.normalizedAlias(e.alias).map { (id, $0) } })
    }
    public var isEmpty: Bool { activeNames.isEmpty }
    public func alias(for tripID: String) -> String? { Self.normalizedAlias(entries[tripID]?.alias) }

    /// Sets or restores a private name. Refuses when `viewerIsOwner == true`.
    @discardableResult
    public mutating func setAlias(
        _ rawAlias: String?, for tripID: String, realName: String? = nil, viewerIsOwner: Bool, at updatedAt: Date
    ) -> Bool {
        guard !viewerIsOwner, !tripID.isEmpty else { return false }
        let trimmed = rawAlias?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedReal = realName?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let normalized = trimmed, !normalized.isEmpty, normalized != normalizedReal else {
            return restore(tripID: tripID, viewerIsOwner: viewerIsOwner, at: updatedAt)
        }
        let stamp = SyncRecord.normalizedDate(updatedAt)
        if let existing = entries[tripID] {
            if Self.normalizedAlias(existing.alias) == normalized { return false }
            entries[tripID] = Entry(alias: normalized, updatedAt: existing.updatedAt < stamp ? stamp : existing.updatedAt.addingTimeInterval(0.001))
        } else { entries[tripID] = Entry(alias: normalized, updatedAt: stamp) }
        return true
    }

    /// Restores the real name via a `nil` tombstone so `activeNames` drops `tripID` and merges clear it on other devices.
    @discardableResult
    public mutating func restore(tripID: String, viewerIsOwner: Bool = false, at updatedAt: Date) -> Bool {
        guard !viewerIsOwner, let existing = entries[tripID], Self.normalizedAlias(existing.alias) != nil else { return false }
        let stamp = SyncRecord.normalizedDate(updatedAt)
        entries[tripID] = Entry(alias: nil, updatedAt: existing.updatedAt < stamp ? stamp : existing.updatedAt.addingTimeInterval(0.001))
        return true
    }

    /// Restores every active alias via `nil` tombstones (e.g. on share exit) so merges clear them across devices.
    @discardableResult
    public mutating func restoreAll(at updatedAt: Date) -> Bool {
        var changed = false
        for tripID in entries.keys where Self.normalizedAlias(entries[tripID]?.alias) != nil {
            if restore(tripID: tripID, viewerIsOwner: false, at: updatedAt) { changed = true }
        }
        return changed
    }

    /// Commutative, associative, idempotent per-trip LWW merge; restore (`nil`) wins ties.
    public static func merge(_ lhs: PrivateChapterNameLedger, _ rhs: PrivateChapterNameLedger) -> PrivateChapterNameLedger {
        var merged = lhs.entries
        for (tripID, rhsEntry) in rhs.entries { merged[tripID] = merged[tripID].map { preferred($0, rhsEntry) } ?? rhsEntry }
        return PrivateChapterNameLedger(entries: merged)
    }
    public func merged(with other: PrivateChapterNameLedger) -> PrivateChapterNameLedger { Self.merge(self, other) }

    private static func preferred(_ a: Entry, _ b: Entry) -> Entry {
        // `<` only: avoid Foundation's `Date.>=` / `Date.<=` (check_date_operators.py).
        if a.updatedAt < b.updatedAt { return b }
        if b.updatedAt < a.updatedAt { return a }
        if a.alias == nil { return a }
        if b.alias == nil { return b }
        return a.alias! <= b.alias! ? a : b
    }
}

public struct ChapterTitleTarget: Equatable, Sendable {
    public let tripID: String
    public let realTitle: String
    public init(tripID: String, realTitle: String) { self.tripID = tripID; self.realTitle = realTitle }
}

public enum ChapterTitleViewer: Equatable, Sendable {
    case owner
    case partner(PrivateChapterNameLedger)
    public var isOwner: Bool { if case .owner = self { return true }; return false }
}

public struct OwnerGreyLine: Equatable, Sendable {
    public let localizationKey: String
    public let arguments: [String]
    public let fallbackText: String
    public init(localizationKey: String, arguments: [String], fallbackText: String) {
        self.localizationKey = localizationKey; self.arguments = arguments; self.fallbackText = fallbackText
    }
}

/// Resolves display titles, owner grey-line labels, and sharing-safe real titles.
public enum ChapterDisplayTitleResolver {
    public static let namedByOwnerKey = "Named by %@: %@"
    public static let sharedChapterNameKey = "Shared chapter name: %@"
    public static let localizationTable = "MainWindow"

    public static func displayTitle(for trip: ChapterTitleTarget, viewer: ChapterTitleViewer) -> String {
        if case .partner(let ledger) = viewer, let alias = ledger.alias(for: trip.tripID) { return alias }
        return trip.realTitle
    }

    public static func ownerGreyLine(real: String, ownerDisplayName: String?) -> OwnerGreyLine? {
        let trimmedReal = real.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedReal.isEmpty else { return nil }
        let trimmedOwner = ownerDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedOwner.isEmpty {
            return OwnerGreyLine(localizationKey: namedByOwnerKey, arguments: [trimmedOwner, trimmedReal], fallbackText: "Named by \(trimmedOwner): \(trimmedReal)")
        }
        return OwnerGreyLine(localizationKey: sharedChapterNameKey, arguments: [trimmedReal], fallbackText: "Shared chapter name: \(trimmedReal)")
    }

    public static func ownerGreyLine(for trip: ChapterTitleTarget, viewer: ChapterTitleViewer, ownerDisplayName: String?) -> OwnerGreyLine? {
        guard case .partner(let ledger) = viewer,
              let alias = ledger.alias(for: trip.tripID),
              alias != trip.realTitle.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return ownerGreyLine(real: trip.realTitle, ownerDisplayName: ownerDisplayName)
    }

    /// Explicit real title for every path that sends or shares — never a private alias.
    public static func realTitleForSharing(_ trip: ChapterTitleTarget) -> String { trip.realTitle }
}
