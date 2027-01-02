// high-risk: sharing: how two versions of a record are merged
import Foundation

/// The outcome of merging this device's version of a record with the one
/// CloudKit already holds (a `serverRecordChanged` conflict).
public struct SyncMergeResult: Equatable, Sendable {
    /// What both devices should end up with. Save it locally.
    public var merged: SyncRecord
    /// Words that lost a conflict, kept as ``SyncRecordType/memoryRevision``
    /// records so nothing a person wrote disappears. Save and upload them.
    public var keptRevisions: [SyncRecord]
    /// The merged record differs from the server's, so it must be sent again.
    public var needsUpload: Bool
    /// Fields both sides changed to different values.
    public var conflictingFields: [String]
}

/// Three-way merge of one record.
///
/// `base` is the last version this device saw from the server (nil when the
/// device never saw one, for example the same favorite made on two devices).
/// A field only one side changed takes that side's value; a field both sides
/// changed takes the value of the side with the later change time. Ties are
/// broken by the editor's account ID and then by the record's content, the
/// same way on every device, so both devices converge.
public enum SyncMerger {
    public static let conflictReason = "conflict"
    public static let deleteConflictReason = "deleteConflict"
    public static let restoreReason = "restore"
    /// `LocalDecision` key storing the current user's opened time-capsule IDs,
    /// synced per person through encrypted `OwnPeopleGroup` behind ``CoupleRitualsFlag``.
    public static let capsuleOpenedIDsDecisionKey = "moments.capsule.openedIDs"
    public static let capsuleOpenedIDsRecordID = "moments.decision:moments.capsule.openedIDs"
    public static let ownerSharingScopeDecisionKey = "moments.sharing.ownerScope"
    public static let ownerSharingScopeRecordID = "moments.decision:moments.sharing.ownerScope"
    public static let privateChapterNamesDecisionKey = "moments.chapter.privateNames"
    public static let privateChapterNamesRecordID = "moments.decision:moments.chapter.privateNames"

    public static func encodeOwnerSharingScope(_ ledger: OwnerSharingScopeLedger) -> String? { encodeLedger(ledger) }
    public static func decodeOwnerSharingScope(_ text: String?) -> OwnerSharingScopeLedger? { decodeLedger(OwnerSharingScopeLedger.self, from: text) }
    public static func encodePrivateChapterNames(_ ledger: PrivateChapterNameLedger) -> String? { encodeLedger(ledger) }
    public static func decodePrivateChapterNames(_ text: String?) -> PrivateChapterNameLedger? { decodeLedger(PrivateChapterNameLedger.self, from: text) }

    private static func encodeLedger<T: Encodable>(_ ledger: T) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        guard let data = try? encoder.encode(ledger) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func decodeLedger<T: Decodable>(_ type: T.Type, from text: String?) -> T? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8) else { return nil }
        let msDecoder = JSONDecoder()
        msDecoder.dateDecodingStrategy = .millisecondsSince1970
        if let decoded = try? msDecoder.decode(type, from: data) { return decoded }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// Canonical `MemoryRevision.reason` for a concurrent edit conflict on `type`.
    /// An earlier version of a text about a day, a place or a chapter also says
    /// where its words come from (`source`, ``SourceNotes``): its text may be
    /// deleted, and come back from a copy that never had these words.
    public static func conflictReason(for type: SyncRecordType, source: String? = SourceNotes.unknown) -> String {
        reason(conflictReason, for: type, source: source)
    }

    /// Canonical `MemoryRevision.reason` for unsynced local edits rescued when the
    /// server deleted `type`.
    public static func deleteConflictReason(for type: SyncRecordType, source: String? = SourceNotes.unknown) -> String {
        reason(deleteConflictReason, for: type, source: source)
    }

    /// Canonical `MemoryRevision.reason` when preserving the previous live text
    /// before restoring an earlier version onto `type`.
    public static func restoreReason(for type: SyncRecordType, source: String? = SourceNotes.unknown) -> String {
        reason(restoreReason, for: type, source: source)
    }

    private static func reason(_ kind: String, for type: SyncRecordType, source: String?) -> String {
        if type == .memory { return kind }
        return SourceNotes.isText(type) ? "\(kind):\(type.rawValue):\(source ?? "")" : "\(kind):\(type.rawValue)"
    }

    /// Where the words of an earlier version come from, empty for a text that
    /// named no source. Nil when `reason` does not say: up to 1.2.3 none did.
    public static func source(ofRevisionReason reason: String?) -> String? {
        guard let parts = reason?.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false), parts.count == 3 else { return nil }
        return String(parts[2])
    }

    /// Whether `reason` marks a revision produced by a sync conflict (including
    /// `CollectionMemory`, `PhotoNote`, `PlaceNote`, `Comment`, and delete-vs-edit
    /// rescues).
    public static func isConflictReason(_ reason: String?) -> Bool {
        guard let reason, !reason.isEmpty else { return false }
        return reason == conflictReason
            || reason.hasPrefix(conflictReason + ":")
            || reason == deleteConflictReason
            || reason.hasPrefix(deleteConflictReason + ":")
    }

    /// The record type a conflict or restore revision belongs to, if `reason`
    /// identifies one. Bare `"conflict"` / `"deleteConflict"` / `"restore"`
    /// belong to `.memory`.
    public static func targetType(ofRevisionReason reason: String?) -> SyncRecordType? {
        guard let reason, !reason.isEmpty else { return nil }
        for prefix in [conflictReason, deleteConflictReason, restoreReason] {
            if reason == prefix { return .memory }
            if reason.hasPrefix(prefix + ":") {
                let raw = reason.dropFirst(prefix.count + 1).prefix { $0 != ":" }
                return SyncRecordType(rawValue: String(raw))
            }
        }
        return nil
    }

    public static func merge(base: SyncRecord?, local: SyncRecord, server: SyncRecord) -> SyncMergeResult {
        precondition(local.key == server.key, "merging two different records")
        let spec = local.type.spec
        let localWins = wins(local, over: server)
        var merged = SyncRecord(type: server.type, id: server.id)
        var conflicts: [String] = []
        var revisions: [SyncRecord] = []

        var names = Set(local.fields.keys).union(server.fields.keys)
        if let base { names.formUnion(base.fields.keys) }

        for name in names.sorted() {
            let localValue = local.fields[name]
            let serverValue = server.fields[name]
            let baseValue = base?.fields[name]
            let merge = spec.field(name)?.merge ?? .latestWins
            let value: SyncValue?
            switch merge {
            case .immutable:
                value = serverValue ?? localValue
            case .stamp:
                value = later(localValue, serverValue)
            case .maximum:
                value = larger(localValue, serverValue)
            case .latestWins:
                if localValue == serverValue {
                    value = localValue
                } else if localValue == nil, baseValue == nil, spec.field(name)?.isAddedLater == true {
                    // Maybe never read here, so it says nothing (``SyncFieldSpec/isAddedLater``).
                    value = serverValue
                } else if local.type == .peopleGroup,
                          (local.id == "moments.decision:moments.recent.readActivityIDs"
                              || local.id == Self.capsuleOpenedIDsRecordID),
                          name == "memberPersonIDs",
                          let unioned = unionStringIDs(localValue, serverValue) {
                    value = unioned
                } else if local.type == .peopleGroup,
                          local.id == PersonRecipientBindings.syncedRecordID,
                          name == "memberPersonIDs" {
                    let baseJSON = base != nil ? (baseValue?.stringValue ?? "[]") : nil
                    value = .string(
                        PersonRecipientBindings.mergeSyncedJSON(
                            baseJSON: baseJSON,
                            localJSON: localValue?.stringValue,
                            serverJSON: serverValue?.stringValue,
                            localStamp: local.stamp,
                            serverStamp: server.stamp
                        )
                    )
                } else if local.type == .peopleGroup,
                          local.id == Self.ownerSharingScopeRecordID,
                          name == "memberPersonIDs",
                          let merged = mergeOwnerSharingScope(localValue, serverValue) {
                    value = merged
                } else if local.type == .peopleGroup,
                          local.id == Self.privateChapterNamesRecordID,
                          name == "memberPersonIDs",
                          let merged = mergePrivateChapterNames(localValue, serverValue) {
                    value = merged
                } else if local.type == .circleMeta, name == "memberNamesJSON" {
                    let baseJSON = base != nil ? (baseValue?.stringValue ?? "{}") : nil
                    value = .string(
                        CircleMemberMap.mergeMemberNames(
                            baseJSON: baseJSON,
                            localJSON: localValue?.stringValue,
                            serverJSON: serverValue?.stringValue,
                            localStamp: local.stamp,
                            serverStamp: server.stamp
                        )
                    )
                } else if name == "sourceNoteID", SourceNotes.isText(local.type) {
                    // Whichever text wins, it names what both name: below.
                    value = nil
                } else if base != nil && localValue == baseValue {
                    value = serverValue
                } else if base != nil && serverValue == baseValue {
                    value = localValue
                } else {
                    conflicts.append(name)
                    value = localWins ? localValue : serverValue
                    if spec.field(name)?.isAuthoredText == true {
                        let loser = localWins ? server : local
                        let loserValue = localWins ? serverValue : localValue
                        if let text = loserValue?.stringValue, !text.isEmpty {
                            revisions.append(keptRevision(of: loser, text: text))
                        }
                    }
                }
            }
            merged.fields[name] = value
        }

        // The editor follows the side whose change time the merge kept, so
        // "last changed by" stays truthful.
        if let editorField = spec.editorField, spec.field(editorField)?.merge != .immutable {
            merged.fields[editorField] = (localWins ? local : server).fields[editorField]
                ?? (localWins ? server : local).fields[editorField]
        }

        merged = SourceNotes.keeping(server, in: SourceNotes.keeping(local, in: merged))

        return SyncMergeResult(
            merged: merged,
            keptRevisions: revisions,
            needsUpload: merged.digest != server.digest,
            conflictingFields: conflicts
        )
    }

    /// Whether `a` beats `b` when both changed the same field.
    public static func wins(_ a: SyncRecord, over b: SyncRecord) -> Bool {
        let aStamp = a.stamp ?? .distantPast
        let bStamp = b.stamp ?? .distantPast
        if aStamp != bStamp { return aStamp > bStamp }
        let aEditor = a.editor ?? ""
        let bEditor = b.editor ?? ""
        if aEditor != bEditor { return aEditor < bEditor }
        return a.digest < b.digest
    }

    /// A revision holding words that lost a conflict. Its ID comes from the
    /// record and the words, so retrying the same merge never adds a copy.
    public static func keptRevision(of loser: SyncRecord, text: String) -> SyncRecord {
        let reason = conflictReason(for: loser.type, source: loser.string("sourceNoteID"))
        var revision = SyncRecord(
            type: .memoryRevision,
            id: loser.id + ":conflict:" + SyncDigest.hex(text)
        )
        revision["memoryID"] = .reference(loser.id)
        revision["text"] = .string(text)
        if let editor = loser.editor { revision["editedBy"] = .string(editor) }
        revision["editedAt"] = .date(loser.stamp ?? Date(timeIntervalSince1970: 0))
        revision["baseRevision"] = .int(loser.fields["revision"]?.intValue ?? 0)
        revision["reason"] = .string(reason)
        return revision
    }

    /// A revision holding unsynced local authored words rescued when the
    /// server deleted the record (`fetchedDeletion` or `unknownItem`). Stored
    /// locally so offline edits to a deleted record never disappear silently.
    public static func deletedEditRevision(of local: SyncRecord, text: String) -> SyncRecord {
        let reason = deleteConflictReason(for: local.type, source: local.string("sourceNoteID"))
        var revision = SyncRecord(
            type: .memoryRevision,
            id: local.id + ":deleteConflict:" + SyncDigest.hex(text)
        )
        revision["memoryID"] = .reference(local.id)
        revision["text"] = .string(text)
        if let editor = local.editor { revision["editedBy"] = .string(editor) }
        revision["editedAt"] = .date(local.stamp ?? Date(timeIntervalSince1970: 0))
        revision["baseRevision"] = .int(local.fields["revision"]?.intValue ?? 0)
        revision["reason"] = .string(reason)
        return revision
    }

    /// Deterministic ID for a backup revision saved before restoring an earlier
    /// version onto `recordID`, so restoring is always non-destructive.
    public static func restoreBackupRevisionID(forRecordID recordID: String, text: String, at date: Date) -> String {
        let stampMs = Int64((SyncRecord.normalizedDate(date).timeIntervalSince1970 * 1000).rounded())
        return "\(recordID):restore:\(SyncDigest.hex(text)):\(stampMs)"
    }

    private static func later(_ a: SyncValue?, _ b: SyncValue?) -> SyncValue? {
        guard let aDate = a?.dateValue else { return b ?? a }
        guard let bDate = b?.dateValue else { return a }
        // `<` only: some macOS 27.2 seeds lack Date.>= (see scripts/check_date_operators.py).
        return aDate < bDate ? b : a
    }

    private static func larger(_ a: SyncValue?, _ b: SyncValue?) -> SyncValue? {
        guard let aInt = a?.intValue else { return b ?? a }
        guard let bInt = b?.intValue else { return a }
        return aInt >= bInt ? a : b
    }

    /// Monotonically unions synced string-ID arrays (read activity IDs, opened
    /// time-capsule IDs) during a concurrent merge so marking item A on Mac and
    /// item B on iPhone keeps both across devices.
    private static func unionStringIDs(_ a: SyncValue?, _ b: SyncValue?) -> SyncValue? {
        func parse(_ value: SyncValue?) -> Set<String> {
            guard let raw = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return [] }
            if raw.hasPrefix("["), let data = raw.data(using: .utf8),
               let decoded = try? JSONDecoder().decode([String].self, from: data) {
                return Set(decoded.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
            }
            return Set(
                raw.split(separator: ",")
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            )
        }
        let merged = parse(a).union(parse(b)).sorted()
        guard !merged.isEmpty,
              let data = try? JSONEncoder().encode(merged) else { return nil }
        return .string(String(decoding: data, as: UTF8.self))
    }

    /// Merges concurrent owner sharing scope ledgers per trip (LWW by entry timestamp,
    /// epoch-isolated) so offline Mac and iPhone edits never clobber each other.
    private static func mergeOwnerSharingScope(_ a: SyncValue?, _ b: SyncValue?) -> SyncValue? {
        let lhs = decodeOwnerSharingScope(a?.stringValue)
        let rhs = decodeOwnerSharingScope(b?.stringValue)
        let merged: OwnerSharingScopeLedger?
        switch (lhs, rhs) {
        case let (l?, r?): merged = OwnerSharingScopeLedger.merge(l, r)
        case let (l?, nil): merged = l
        case let (nil, r?): merged = r
        case (nil, nil): merged = nil
        }
        guard let encoded = merged.flatMap(encodeOwnerSharingScope) else { return nil }
        return .string(encoded)
    }

    /// Merges concurrent private chapter name ledgers per trip (LWW; restore wins ties).
    private static func mergePrivateChapterNames(_ a: SyncValue?, _ b: SyncValue?) -> SyncValue? {
        let lhs = decodePrivateChapterNames(a?.stringValue), rhs = decodePrivateChapterNames(b?.stringValue)
        let merged = lhs.map { l in rhs.map { PrivateChapterNameLedger.merge(l, $0) } ?? l } ?? rhs
        return merged.flatMap(encodePrivateChapterNames).map { .string($0) }
    }
}
