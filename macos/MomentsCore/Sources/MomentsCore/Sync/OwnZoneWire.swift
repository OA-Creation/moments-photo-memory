// high-risk: the own zone: the CloudKit record type each record takes in each space
import Foundation

/// How a record is spelled in CloudKit in each space.
///
/// The shared zone keeps today's record types and plain fields: CloudKit can
/// encrypt only fields that are new to the schema, and the Production schema
/// already has those types with plain fields. The own zones get record types
/// of their own (`Own` in front of the name) whose every field is an
/// encrypted one, so with Advanced Data Protection on, what a person keeps in
/// their own zone (words, places, coordinates, and later face data) is
/// readable only on their own devices. Assets are always encrypted by
/// CloudKit; record names never are. ``SyncRecordName`` writes a safe ID
/// out as it is (a trip's ID can come from a place name) and its digests can
/// be reversed for short names, so own-zone record names must be keyed
/// hashes, with the key in iCloud Keychain: the package that builds the own
/// zone (M2) adds them (own-zone design note, section 4).
///
/// Decided in the own-zone design (iPhone plan package M1). The schema file
/// and the CloudKit coder pick these up when the own zone is built.
public enum SyncWireNames {
    public static let ownPrefix = "Own"

    /// The CloudKit record type for `type` in `space`, or nil when the type
    /// never goes there.
    public static func recordTypeName(_ type: SyncRecordType, in space: SyncSpace) -> String? {
        guard type.spaces.contains(space) else { return nil }
        switch space {
        case .shared: return type.rawValue
        case .own, .ownPreviews: return ownPrefix + type.rawValue
        }
    }

    /// The type and space a CloudKit record type name stands for.
    public static func decode(recordTypeName name: String) -> (type: SyncRecordType, space: SyncSpace)? {
        if let type = SyncRecordType(rawValue: name), type.spaces.contains(.shared) {
            return (type, .shared)
        }
        guard name.hasPrefix(ownPrefix), let type = SyncRecordType(rawValue: String(name.dropFirst(ownPrefix.count))) else {
            return nil
        }
        if type.spaces.contains(.own) { return (type, .own) }
        if type.spaces.contains(.ownPreviews) { return (type, .ownPreviews) }
        return nil
    }

    /// The fields CloudKit encrypts on the device for `type` in `space`
    /// (`CKRecord.encryptedValues`, `ENCRYPTED` types in the schema). In the
    /// own zones that is every field except assets, which CloudKit encrypts
    /// anyway, plus the wire-only Moments ID and sync format; in the shared
    /// zone none.
    public static func encryptedFields(_ type: SyncRecordType, in space: SyncSpace) -> Set<String> {
        guard space != .shared, type.spaces.contains(space) else { return [] }
        var names: Set<String> = [SyncSchema.idField, SyncSchema.formatField]
        for field in type.spec.fields where field.kind != .asset {
            names.insert(field.name)
        }
        return names
    }
}
