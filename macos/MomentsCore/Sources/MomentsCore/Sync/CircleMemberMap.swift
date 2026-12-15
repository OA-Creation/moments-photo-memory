// high-risk: sharing: multi-member identity, self-reported names and edit permissions for a daily circle
import Foundation

/// How a circle view classifies an account ID on a daily record.
public enum CircleMemberRole: String, Equatable, Hashable, Sendable, Codable {
    case me
    case owner
    case member
    /// An account no longer listed in the circle (for example a member who
    /// left or was removed). Their existing posts remain readable; display
    /// falls back to the record's own `authorDisplayName`.
    case unknown
}

/// One member inside a multi-person daily sharing circle.
public struct CircleMember: Equatable, Hashable, Sendable, Codable {
    public let accountID: String
    public var displayName: String
    public var isOwner: Bool

    public init(accountID: String, displayName: String, isOwner: Bool = false) {
        self.accountID = accountID
        self.displayName = displayName
        self.isOwner = isOwner
    }
}

/// Multi-member account map for a `.circle` zone (`moments-circle-<uuid>`).
///
/// While ``SyncAccountMap`` models the two-person couple share (`me` /
/// `partner`), a daily circle can hold multiple friends or family members.
/// `CircleMemberMap` translates `local-me` to and from this device's CloudKit
/// account ID, resolves display names from the owner-maintained
/// `CircleMeta.memberNamesJSON` (populated from observed member
/// `DailyMoment`/`DailyReply.authorDisplayName` values, since CloudKit's
/// anonymous user record IDs often carry no name), and enforces per-author
/// write ownership.
///
/// `activeMemberIDs` (authoritative membership from `CKShare.participants` /
/// explicit member list) is kept strictly separate from `memberNames` so
/// historical display names can never resurrect a removed member into the
/// active roster.
public struct CircleMemberMap: Equatable, Sendable {
    public static let localAlias = SyncAccountMap.localAlias

    /// This device's CloudKit user record name.
    public let currentAccountID: String
    /// The circle creator's CloudKit user record name.
    public let ownerAccountID: String
    /// Self-reported display names keyed by wire account ID.
    public private(set) var memberNames: [String: String]
    /// Active circle member wire account IDs (always includes `ownerAccountID`).
    public private(set) var activeMemberIDs: Set<String>

    public init(
        currentAccountID: String,
        ownerAccountID: String,
        memberNames: [String: String] = [:],
        activeMemberIDs: Set<String> = []
    ) {
        precondition(currentAccountID != Self.localAlias, "the wire account must be a real account ID")
        let resolvedOwner = ownerAccountID == Self.localAlias ? currentAccountID : ownerAccountID
        self.currentAccountID = currentAccountID
        self.ownerAccountID = resolvedOwner

        var normalizedNames: [String: String] = [:]
        for (rawID, rawName) in memberNames {
            let wireID = rawID == Self.localAlias ? currentAccountID : rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !wireID.isEmpty, !name.isEmpty else { continue }
            normalizedNames[wireID] = name
        }
        self.memberNames = normalizedNames

        var members = Set(activeMemberIDs.compactMap { raw -> String? in
            let wire = raw == Self.localAlias ? currentAccountID : raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return wire.isEmpty ? nil : wire
        })
        members.insert(resolvedOwner)
        self.activeMemberIDs = members
    }

    public func toWire(_ local: String) -> String {
        local == Self.localAlias ? currentAccountID : local
    }

    public func fromWire(_ wire: String) -> String {
        wire == currentAccountID ? Self.localAlias : wire
    }

    public func isCurrentUser(_ accountID: String?) -> Bool {
        guard let accountID else { return true }
        return accountID == Self.localAlias || accountID == currentAccountID
    }

    public func isOwner(_ accountID: String?) -> Bool {
        guard let accountID else { return currentAccountID == ownerAccountID }
        return toWire(accountID) == ownerAccountID
    }

    public func role(of localOrWireID: String?) -> CircleMemberRole {
        guard let localOrWireID else { return .me }
        let wire = toWire(localOrWireID)
        if wire == currentAccountID { return .me }
        if wire == ownerAccountID { return .owner }
        if activeMemberIDs.contains(wire) { return .member }
        return .unknown
    }

    /// Whether this device's person is allowed to edit or delete `record`.
    /// Matches ``SyncAccountMap/canEdit(_:)``: only the record's own author (or
    /// the account on a `.perAccount` record) may modify it.
    public func canEdit(_ record: SyncRecord) -> Bool {
        switch record.type.spec.ownership {
        case .shared:
            return true
        case .appendOnly:
            return record.editor.map { role(of: $0) == .me } ?? true
        case .perAccount(let field), .authored(let field):
            let owner = record.fields[field]?.stringValue
            let nilMeansLocal = record.type.spec.field(field)?.nilMeansLocal ?? false
            if owner == nil { return nilMeansLocal }
            return role(of: owner) == .me
        }
    }

    /// Only the circle owner can remove another member, and never themselves.
    public func canRemoveMember(_ accountID: String) -> Bool {
        guard currentAccountID == ownerAccountID else { return false }
        let wire = toWire(accountID)
        return wire != ownerAccountID && activeMemberIDs.contains(wire)
    }

    /// Resolves the best display name for `accountID`: prefers the self-reported
    /// entry in `memberNames`, falling back to `fallback` (such as a record's
    /// `authorDisplayName`).
    public func displayName(for accountID: String?, fallback: String? = nil) -> String? {
        if let accountID {
            let wire = toWire(accountID)
            if let known = memberNames[wire], !known.isEmpty {
                return known
            }
        }
        if let fallback {
            let trimmed = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    /// Ordered snapshot of active circle members: owner first, then the rest
    /// sorted by display name (case-insensitive) and account ID.
    public var orderedMembers: [CircleMember] {
        activeMemberIDs.map { id in
            CircleMember(
                accountID: id,
                displayName: memberNames[id] ?? "",
                isOwner: id == ownerAccountID
            )
        }.sorted { lhs, rhs in
            if lhs.isOwner != rhs.isOwner { return lhs.isOwner }
            let leftName = lhs.displayName.lowercased()
            let rightName = rhs.displayName.lowercased()
            if leftName != rightName { return leftName < rightName }
            return lhs.accountID < rhs.accountID
        }
    }

    public mutating func setDisplayName(_ name: String, for accountID: String) {
        let wire = toWire(accountID).trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wire.isEmpty, !trimmed.isEmpty else { return }
        memberNames[wire] = trimmed
    }

    public mutating func removeMember(_ accountID: String) {
        let wire = toWire(accountID)
        guard wire != ownerAccountID else { return }
        activeMemberIDs.remove(wire)
        memberNames.removeValue(forKey: wire)
    }

    /// Builds a ``SyncAccountMap`` for plugging a `.circle` zone into
    /// ``SyncCoordinator`` and ``PhoneWriteRule`` without mislabeling any
    /// circle member as the couple partner.
    public func asSyncAccountMap() -> SyncAccountMap {
        SyncAccountMap(currentAccountID: currentAccountID, partnerAccountID: nil)
    }

    // MARK: - `CircleMeta.memberNamesJSON` codec & merge

    /// Encodes `names` deterministically (sorted keys, trimmed non-empty keys
    /// and values) for storage in `CircleMeta.memberNamesJSON`.
    public static func encodeMemberNames(_ names: [String: String]) -> String {
        var clean: [String: String] = [:]
        for (rawKey, rawValue) in names {
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !value.isEmpty else { continue }
            clean[key] = value
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(clean),
              let json = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return json
    }

    /// Decodes `CircleMeta.memberNamesJSON`, returning an empty map on nil or
    /// malformed input rather than throwing.
    public static func decodeMemberNames(_ json: String?) -> [String: String] {
        guard let json, let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        var clean: [String: String] = [:]
        for (rawKey, rawValue) in decoded {
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !value.isEmpty else { continue }
            clean[key] = value
        }
        return clean
    }

    /// Three-way merge of `CircleMeta.memberNamesJSON` across the circle
    /// owner's devices.
    ///
    /// - When `baseJSON` is provided, deletions relative to `base` propagate
    ///   cleanly so a removed member never resurrects when another device had
    ///   an older snapshot; disjoint additions on both sides both survive.
    /// - When both sides modified the same account entry relative to `base`,
    ///   the later stamp wins; exact timestamp ties are broken symmetrically
    ///   (removal wins over rename; otherwise the lexicographically smaller
    ///   display name wins) so every device converges identically.
    /// - When `baseJSON` is `nil` (no common ancestor yet), disjoint additions
    ///   are preserved and same-key conflicts follow the same stamp / tie rule.
    public static func mergeMemberNames(
        baseJSON: String?,
        localJSON: String?,
        serverJSON: String?,
        localStamp: Date?,
        serverStamp: Date?
    ) -> String {
        let hasBase = baseJSON != nil
        let base = decodeMemberNames(baseJSON)
        let local = decodeMemberNames(localJSON)
        let server = decodeMemberNames(serverJSON)

        let stampOrder: Int = {
            switch (localStamp, serverStamp) {
            case (.some(let l), .some(let s)):
                let lTime = l.timeIntervalSinceReferenceDate
                let sTime = s.timeIntervalSinceReferenceDate
                if lTime > sTime { return 1 }
                if lTime < sTime { return -1 }
                return 0
            case (.some, nil):
                return 1
            case (nil, .some):
                return -1
            case (nil, nil):
                return 0
            }
        }()

        let allKeys = Set(base.keys).union(local.keys).union(server.keys)
        var merged: [String: String] = [:]
        for account in allKeys {
            let b = base[account]
            let l = local[account]
            let s = server[account]

            if l == s {
                if let value = l { merged[account] = value }
                continue
            }
            if hasBase {
                if l == b {
                    if let value = s { merged[account] = value }
                } else if s == b {
                    if let value = l { merged[account] = value }
                } else if stampOrder > 0 {
                    if let value = l { merged[account] = value }
                } else if stampOrder < 0 {
                    if let value = s { merged[account] = value }
                } else if let lv = l, let sv = s {
                    merged[account] = min(lv, sv)
                }
            } else {
                switch (l, s) {
                case (.some(let lv), nil):
                    merged[account] = lv
                case (nil, .some(let sv)):
                    merged[account] = sv
                case (.some(let lv), .some(let sv)):
                    if stampOrder > 0 {
                        merged[account] = lv
                    } else if stampOrder < 0 {
                        merged[account] = sv
                    } else {
                        merged[account] = min(lv, sv)
                    }
                case (nil, nil):
                    break
                }
            }
        }
        return encodeMemberNames(merged)
    }
}
