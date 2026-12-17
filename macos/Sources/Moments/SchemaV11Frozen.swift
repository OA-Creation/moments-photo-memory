// high-risk: the stored data schema as it was at version 11, which V11-to-V12 migrations start from
import Foundation
import SwiftData

/// Frozen V11 schema: the exact 20-entity schema that shipped before V12 added
/// the daily circle and daily sharing tables (`DailyCircle`, `DailyMoment`,
/// `DailyReply`, `DailyReaction`).
///
/// The 9 relationship-graph entities (`MediaItem`, `Memory`, `MemoryRevision`,
/// `Place`, `PlaceOverride`, `Trip`, `Tag`, `MediaTag`, `Favorite`) are frozen
/// verbatim in `extension SchemaV11` below with every stored property,
/// `@Relationship`, `#Index`, and `@Attribute(hashModifier: "v11-indexes")`
/// exactly as stored in V11/V12. The remaining 11 standalone V11 entities carry
/// no cross-entity `@Relationship` pointers and continue to share their
/// unchanged top-level classes. Do not edit these frozen shapes, or stores
/// written by V11/V12 stop matching their schema checksum.
public enum SchemaV11: VersionedSchema {
    public static let versionIdentifier = Schema.Version(11, 0, 0)
    public static let models: [any PersistentModel.Type] = [
        SchemaV11.MediaItem.self,
        SchemaV11.Memory.self,
        SchemaV11.MemoryRevision.self,
        SchemaV11.Place.self,
        SchemaV11.PlaceOverride.self,
        SchemaV11.Trip.self,
        SchemaV11.Tag.self,
        SchemaV11.MediaTag.self,
        SchemaV11.Favorite.self,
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

extension SchemaV11 {
    @Model
    public final class MediaItem {
        #Index<MediaItem>([\.id], [\.deletedAt], [\.tripID], [\.localDayKey])

        @Attribute(hashModifier: "v11-indexes") public var id: String
        public var captureDate: Date?
        public var latitude: Double?
        public var longitude: Double?
        public var kindRaw: String
        public var width: Int
        public var height: Int
        public var isScreenshot: Bool
        public var sourceRaw: String
        public var title: String
        public var tripID: String?
        public var updatedAt: Date
        public var updatedBy: String?
        public var originalBookmarkData: Data?
        public var originalFileName: String?
        public var originalContentHash: String?
        public var captureDateSourceRaw: String?
        public var localTimeZoneOffsetMinutes: Int?
        public var localDayKey: String?
        public var duration: Double?
        public var importReviewReasonsRaw: String?
        public var importedAt: Date?
        public var originalCaptureDateUTC: Date?
        public var captureDateHintUTC: Date?
        public var userCorrectedCaptureDateUTC: Date?
        public var timeZoneIdentifier: String?
        public var timeConfidenceRaw: String?
        public var sourceReferencesRaw: String?
        public var pairedVideoContentHash: String?
        public var pairedVideoBookmarkData: Data?
        public var photosLocalIdentifier: String?
        public var photosCloudIdentifier: String?
        public var photosAlbumIdentifiersRaw: String?
        public var photosMediaSubtypesRaw: Int?
        public var photosAssetMissing: Bool?
        public var perceptualHash: String?
        public var reviewDecisionRaw: String?
        public var reviewOverridePlaceID: String?
        public var reviewOverrideDateUTC: Date?
        public var reviewMemoryDraft: String?
        public var deletedAt: Date?
        public var deletedBy: String?
        public var ownerAccountID: String?
        public var importSourceIDsRaw: String?

        @Relationship(inverse: \Place.items)
        public var place: Place?
        @Relationship(inverse: \Trip.items)
        public var trip: Trip?
        @Relationship(deleteRule: .cascade, inverse: \Memory.mediaItem)
        public var memories: [Memory] = []
        @Relationship(inverse: \MediaTag.mediaItem)
        public var mediaTags: [MediaTag] = []
        @Relationship(inverse: \Favorite.mediaItem)
        public var favorites: [Favorite] = []
        @Relationship(inverse: \PlaceOverride.mediaItem)
        public var placeOverrides: [PlaceOverride] = []

        public init(
            id: String = UUID().uuidString,
            captureDate: Date? = nil,
            latitude: Double? = nil,
            longitude: Double? = nil,
            kind: MediaKind = .photo,
            width: Int = 0,
            height: Int = 0,
            isScreenshot: Bool = false,
            source: MediaSource = .file,
            title: String = "",
            tripID: String? = nil,
            tripKey: String? = nil,
            place: Place? = nil,
            trip: Trip? = nil,
            updatedAt: Date = .now,
            updatedBy: String? = nil,
            originalContentHash: String? = nil,
            localDayKey: String? = nil,
            deletedAt: Date? = nil,
            ownerAccountID: String? = nil
        ) {
            self.id = id
            self.captureDate = captureDate
            self.latitude = latitude
            self.longitude = longitude
            self.kindRaw = kind.rawValue
            self.width = width
            self.height = height
            self.isScreenshot = isScreenshot
            self.sourceRaw = source.rawValue
            self.title = title
            self.tripID = trip?.id ?? tripID ?? tripKey
            self.updatedAt = updatedAt
            self.updatedBy = updatedBy
            self.originalContentHash = originalContentHash
            self.localDayKey = localDayKey
            self.deletedAt = deletedAt
            self.ownerAccountID = ownerAccountID
            self.place = place
            self.trip = trip
        }
    }

    @Model
    public final class Memory {
        #Index<Memory>([\.id], [\.mediaID])

        @Attribute(hashModifier: "v11-indexes") public var id: String
        public var mediaID: String?
        public var text: String
        public var authorRaw: String
        public var authorAccountID: String?
        public var createdAt: Date
        public var updatedAt: Date
        public var revision: Int
        public var updatedBy: String?
        public var mediaItem: MediaItem?
        @Relationship(deleteRule: .cascade, inverse: \MemoryRevision.memory)
        public var revisions: [MemoryRevision] = []

        public init(
            id: String = UUID().uuidString,
            text: String,
            author: MemoryAuthor = .me,
            authorAccountID: String? = nil,
            createdAt: Date = .now,
            updatedAt: Date = .now,
            revision: Int = 1,
            updatedBy: String? = nil,
            mediaItem: MediaItem? = nil,
            mediaID: String? = nil
        ) {
            self.id = id
            self.mediaID = mediaItem?.id ?? mediaID
            self.text = text
            self.authorRaw = author.rawValue
            self.authorAccountID = authorAccountID
            self.createdAt = createdAt
            self.updatedAt = updatedAt
            self.revision = revision
            self.updatedBy = updatedBy
            self.mediaItem = mediaItem
        }
    }

    @Model
    public final class MemoryRevision {
        #Index<MemoryRevision>([\.id])

        @Attribute(hashModifier: "v11-indexes") public var id: String
        public var memoryID: String?
        public var text: String
        public var editedBy: String?
        public var editedAt: Date
        public var baseRevision: Int
        public var reason: String?
        public var memory: Memory?

        public init(
            id: String = UUID().uuidString,
            memoryID: String? = nil,
            text: String,
            editedBy: String? = nil,
            editedAt: Date = .now,
            baseRevision: Int,
            reason: String? = nil,
            memory: Memory? = nil
        ) {
            self.id = id
            self.memoryID = memory?.id ?? memoryID
            self.text = text
            self.editedBy = editedBy
            self.editedAt = editedAt
            self.baseRevision = baseRevision
            self.reason = reason
            self.memory = memory
        }
    }

    @Model
    public final class Place {
        #Index<Place>([\.id])

        @Attribute(hashModifier: "v11-indexes") public var id: String
        public var name: String
        public var kindRaw: String
        public var latitude: Double?
        public var longitude: Double?
        public var mapLink: String?
        public var updatedAt: Date
        public var updatedBy: String?
        public var parent: Place?
        @Relationship(inverse: \Place.parent)
        public var children: [Place] = []
        public var items: [MediaItem] = []
        public var overrides: [PlaceOverride] = []

        public init(
            id: String = UUID().uuidString,
            name: String,
            kind: PlaceKind = .spot,
            latitude: Double? = nil,
            longitude: Double? = nil,
            mapLink: String? = nil,
            parent: Place? = nil,
            updatedAt: Date = .now,
            updatedBy: String? = nil
        ) {
            self.id = id
            self.name = name
            self.kindRaw = kind.rawValue
            self.latitude = latitude
            self.longitude = longitude
            self.mapLink = mapLink
            self.updatedAt = updatedAt
            self.updatedBy = updatedBy
            self.parent = parent
        }
    }

    @Model
    public final class PlaceOverride {
        #Index<PlaceOverride>([\.id], [\.mediaID])

        @Attribute(hashModifier: "v11-indexes") public var id: String
        public var placeID: String?
        public var mediaID: String?
        public var accountID: String
        public var nameOverride: String?
        public var mapLinkOverride: String?
        public var latitude: Double?
        public var longitude: Double?
        public var updatedAt: Date
        public var updatedBy: String?
        @Relationship(inverse: \Place.overrides)
        public var place: Place?
        public var mediaItem: MediaItem?

        public init(
            id: String? = nil,
            placeID: String? = nil,
            mediaID: String? = nil,
            accountID: String = MomentsAccount.localID,
            nameOverride: String? = nil,
            mapLinkOverride: String? = nil,
            latitude: Double? = nil,
            longitude: Double? = nil,
            updatedAt: Date = .now,
            updatedBy: String? = nil,
            place: Place? = nil,
            mediaItem: MediaItem? = nil
        ) {
            let ownerID = mediaItem?.id ?? mediaID ?? place?.id ?? placeID ?? UUID().uuidString
            self.id = id ?? "\(ownerID):\(accountID)"
            self.placeID = place?.id ?? placeID
            self.mediaID = mediaItem?.id ?? mediaID
            self.accountID = accountID
            self.nameOverride = nameOverride
            self.mapLinkOverride = mapLinkOverride
            self.latitude = latitude
            self.longitude = longitude
            self.updatedAt = updatedAt
            self.updatedBy = updatedBy
            self.place = place
            self.mediaItem = mediaItem
        }
    }

    @Model
    public final class Trip {
        #Index<Trip>([\.id])

        @Attribute(hashModifier: "v11-indexes") public var id: String
        public var name: String
        public var startDate: Date?
        public var endDate: Date?
        public var updatedAt: Date
        public var updatedBy: String?
        public var overrideName: String?
        public var mergeOverrideID: String?
        public var splitOverrideDayKeys: String?
        public var suggestionStatusRaw: String?
        public var confirmedAt: Date?
        public var items: [MediaItem] = []

        public init(
            id: String = UUID().uuidString,
            name: String,
            startDate: Date? = nil,
            endDate: Date? = nil,
            items: [MediaItem] = [],
            updatedAt: Date = .now,
            updatedBy: String? = nil,
            overrideName: String? = nil,
            mergeOverrideID: String? = nil,
            splitOverrideDayKeys: String? = nil,
            suggestionStatusRaw: String? = nil,
            confirmedAt: Date? = nil
        ) {
            self.id = id
            self.name = name
            self.startDate = startDate
            self.endDate = endDate
            self.updatedAt = updatedAt
            self.updatedBy = updatedBy
            self.overrideName = overrideName
            self.mergeOverrideID = mergeOverrideID
            self.splitOverrideDayKeys = splitOverrideDayKeys
            self.suggestionStatusRaw = suggestionStatusRaw
            self.confirmedAt = confirmedAt
            self.items = items
        }
    }

    @Model
    public final class Tag {
        #Index<Tag>([\.id])

        @Attribute(hashModifier: "v11-indexes") public var id: String
        public var normalizedName: String
        public var displayName: String
        public var updatedAt: Date
        public var updatedBy: String?
        public var mediaTags: [MediaTag] = []

        public init(
            id: String = UUID().uuidString,
            displayName: String,
            normalizedName: String? = nil,
            updatedAt: Date = .now,
            updatedBy: String? = nil
        ) {
            self.id = id
            self.displayName = displayName
            self.normalizedName = normalizedName ?? Self.normalize(displayName)
            self.updatedAt = updatedAt
            self.updatedBy = updatedBy
        }

        public static func normalize(_ name: String) -> String {
            name
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .precomposedStringWithCanonicalMapping
                .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        }
    }

    @Model
    public final class MediaTag {
        #Index<MediaTag>([\.id], [\.mediaID])

        @Attribute(hashModifier: "v11-indexes") public var id: String
        public var mediaID: String?
        public var tagID: String?
        public var updatedAt: Date
        public var updatedBy: String?
        public var mediaItem: MediaItem?
        @Relationship(inverse: \Tag.mediaTags)
        public var tag: Tag?

        public init(
            id: String = UUID().uuidString,
            mediaID: String? = nil,
            tagID: String? = nil,
            updatedAt: Date = .now,
            updatedBy: String? = nil,
            mediaItem: MediaItem? = nil,
            tag: Tag? = nil
        ) {
            self.id = id
            self.mediaID = mediaItem?.id ?? mediaID
            self.tagID = tag?.id ?? tagID
            self.updatedAt = updatedAt
            self.updatedBy = updatedBy
            self.mediaItem = mediaItem
            self.tag = tag
        }
    }

    @Model
    public final class Favorite {
        #Index<Favorite>([\.id], [\.mediaID])

        @Attribute(hashModifier: "v11-indexes") public var id: String
        public var mediaID: String?
        public var accountID: String
        public var isFavorite: Bool
        public var changedAt: Date
        public var mediaItem: MediaItem?

        public init(
            id: String? = nil,
            mediaID: String? = nil,
            accountID: String = MomentsAccount.localID,
            isFavorite: Bool,
            changedAt: Date = .now,
            mediaItem: MediaItem? = nil
        ) {
            let resolvedMediaID = mediaItem?.id ?? mediaID ?? UUID().uuidString
            self.id = id ?? "\(resolvedMediaID):\(accountID)"
            self.mediaID = mediaItem?.id ?? mediaID
            self.accountID = accountID
            self.isFavorite = isFavorite
            self.changedAt = changedAt
            self.mediaItem = mediaItem
        }
    }
}
