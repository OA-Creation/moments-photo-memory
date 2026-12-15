// high-risk: the stored data schema as it was at version 11, which V11-to-V12 migrations start from
import Foundation
import SwiftData

/// Frozen V11 schema: the exact 20-entity schema that shipped before V12 added
/// the daily circle and daily sharing tables (`DailyCircle`, `DailyMoment`,
/// `DailyReply`, `DailyReaction`).
///
/// V12 adds four standalone tables without altering any V11 entity's stored
/// properties, relationships, `#Index` definitions, or `"v11-indexes"` hash
/// modifiers, so `SchemaV11` shares those 20 unchanged top-level model classes
/// with `SchemaV12`. This guarantees the `SchemaV11` version checksum matches
/// existing V11 stores byte-for-byte. If a future schema version (V13+) alters
/// any of these 20 entities, freeze that entity's V11 shape in an `extension
/// SchemaV11` here before changing the top-level class.
public enum SchemaV11: VersionedSchema {
    public static let versionIdentifier = Schema.Version(11, 0, 0)
    public static let models: [any PersistentModel.Type] = [
        MediaItem.self,
        Memory.self,
        MemoryRevision.self,
        Place.self,
        PlaceOverride.self,
        Trip.self,
        Tag.self,
        MediaTag.self,
        Favorite.self,
        UserGroup.self,
        UserGroupItem.self,
        Person.self,
        FaceObservation.self,
        FaceScanRecord.self,
        PhotoNote.self,
        PlaceNote.self,
        CollectionMemory.self,
        ImportSource.self,
        LocalDecision.self,
        Comment.self
    ]
}
