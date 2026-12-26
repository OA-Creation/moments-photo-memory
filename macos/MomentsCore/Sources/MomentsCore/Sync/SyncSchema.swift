// high-risk: sharing: the fields of each synced record (macos/Config/CloudKitSchema.ckdb is generated from it)
import Foundation

public enum SyncFieldKind: String, Sendable, Codable, Equatable {
    case string, int, double, bool, date, data, reference, asset
}

/// How a field behaves when two versions of a record meet.
public enum SyncFieldMerge: Sendable, Equatable {
    /// Each side may change it; when both did, the later change wins.
    case latestWins
    /// Set once when the record is created (an author, a creation date).
    /// The server's value is kept.
    case immutable
    /// The record's change time: the merged record takes the later one.
    case stamp
    /// A counter that only grows (a memory's revision number).
    case maximum
}

public struct SyncFieldSpec: Sendable, Equatable {
    public let name: String
    public let kind: SyncFieldKind
    public let merge: SyncFieldMerge
    /// The record type a `.reference` field points at.
    public let target: SyncRecordType?
    /// The field holds an account ID, so it is translated between `local-me`
    /// and the iCloud user record name.
    public let isAccount: Bool
    /// The field is long text a person wrote. When both sides changed it, the
    /// losing words are kept as a ``SyncRecordType/memoryRevision``.
    public let isAuthoredText: Bool
    /// A nil account here means "this device's person" (records made before
    /// sharing existed), so it goes out as the current account.
    public let nilMeansLocal: Bool

    init(
        _ name: String,
        _ kind: SyncFieldKind,
        _ merge: SyncFieldMerge = .latestWins,
        target: SyncRecordType? = nil,
        account: Bool = false,
        text: Bool = false,
        nilMeansLocal: Bool = false
    ) {
        self.name = name
        self.kind = kind
        self.merge = merge
        self.target = target
        self.isAccount = account
        self.isAuthoredText = text
        self.nilMeansLocal = nilMeansLocal
    }
}

/// Who may change a record.
public enum SyncOwnership: Sendable, Equatable {
    /// Both people may edit (trips, photos, places, tags, chapters).
    case shared
    /// One record per person; only that person writes it (favorites,
    /// personal place names). The named field holds the account.
    case perAccount(field: String)
    /// Only the author edits it (memories and notes). The named field holds
    /// the author.
    case authored(field: String)
    /// Never changes after it is written (kept revisions, previews).
    case appendOnly
}

public struct SyncTypeSpec: Sendable {
    public let fields: [SyncFieldSpec]
    public let ownership: SyncOwnership
    public let stampField: String
    public let editorField: String?

    public func field(_ name: String) -> SyncFieldSpec? {
        fields.first { $0.name == name }
    }

    public var fieldNames: Set<String> { Set(fields.map(\.name)) }

    public var references: [SyncFieldSpec] { fields.filter { $0.kind == .reference } }

    public var accountFields: [SyncFieldSpec] { fields.filter(\.isAccount) }
}

/// Every record type that leaves the device. Records whose
/// ``SyncRecordType/spaces`` lists only `.own` (people, people groups,
/// known places and face metadata) stay in this person's encrypted own zone
/// and never enter the shared zone. Raw face embeddings, face crops, scan
/// markers (`FaceScanRecord`) and import sources never leave the Mac.
public enum SyncRecordType: String, CaseIterable, Sendable, Codable {
    case place = "Place"
    case tag = "Tag"
    case trip = "Trip"
    case mediaItem = "MediaItem"
    case previewAsset = "PreviewAsset"
    case memory = "Memory"
    case memoryRevision = "MemoryRevision"
    case mediaTag = "MediaTag"
    case favorite = "Favorite"
    case placeOverride = "PlaceOverride"
    case userGroup = "UserGroup"
    case userGroupItem = "UserGroupItem"
    case photoNote = "PhotoNote"
    case placeNote = "PlaceNote"
    case collectionMemory = "CollectionMemory"
    case comment = "Comment"
    case person = "Person"
    case peopleGroup = "PeopleGroup"
    case knownPlaceBook = "KnownPlaceBook"
    case faceObservation = "FaceObservation"
    case circleMeta = "CircleMeta"
    case dailyMoment = "DailyMoment"
    case dailyReply = "DailyReply"
    case dailyReaction = "DailyReaction"
    case memoryStamp = "MemoryStamp"
    case timeCapsule = "TimeCapsule"
    case milestoneDate = "MilestoneDate"
    case wishlistPlace = "WishlistPlace"
    case voiceMemory = "VoiceMemory"

    /// Whether this record type belongs to V13 couple rituals gated by ``CoupleRitualsFlag``.
    public var isCoupleRitualType: Bool {
        switch self {
        case .memoryStamp, .timeCapsule, .milestoneDate, .wishlistPlace: return true
        default: return false
        }
    }

    /// Whether this record type belongs to V14 voice memories gated by ``VoiceMemoriesFlag``.
    public var isVoiceMemoryType: Bool {
        self == .voiceMemory
    }

    /// Parents go up before children so a partner never receives a child
    /// whose parent is still missing for long; deletes go the other way.
    public var uploadRank: Int {
        switch self {
        case .place, .tag, .userGroup, .person, .knownPlaceBook, .circleMeta: return 0
        case .trip, .peopleGroup: return 1
        case .mediaItem, .dailyMoment, .milestoneDate, .wishlistPlace: return 2
        case .previewAsset, .memory, .mediaTag, .favorite, .placeOverride, .userGroupItem, .photoNote, .faceObservation,
             .dailyReply, .dailyReaction, .timeCapsule, .voiceMemory: return 3
        case .memoryRevision, .placeNote, .collectionMemory, .comment, .memoryStamp: return 4
        }
    }

    public var spec: SyncTypeSpec { SyncSchema.specs[self]! }
}

public enum SyncSchema {
    /// The field every record carries with its Moments ID, so an ID that is
    /// not a valid CloudKit record name still round-trips.
    public static let idField = "mid"

    /// The field every record carries with the sync format it was written in
    /// (``SyncFormat``), so a device that cannot read that format stops
    /// instead of misreading it. Like ``idField`` it exists only on the
    /// wire: it is added as a record leaves and dropped as one arrives
    /// (``sanitized(_:)``), never kept in a local record or a merge base.
    public static let formatField = "fmt"

    /// The field that says whom this person's words rest on (``WordMark``),
    /// in the own zone alone: no other zone has it, and no code writes it
    /// there. Like ``formatField`` it exists only on the wire.
    public static let restsOnField = "restsOn"

    /// Whether Production has ``restsOnField``. Until it does, the app writes
    /// and reads none and `scripts/cloudkit_schema.py` asks for none. The owner
    /// agrees to that deploy; ``GuestSharingFlag/unfinished`` waits for it.
    public static let hasRestsOnField = false

    /// The record type of the zone's device list (``SyncDeviceRegistration``).
    /// It is not a ``SyncRecordType``: it is bookkeeping about the zone, not
    /// part of anyone's library, so it never goes through the scope, the
    /// merge or the pending queue. Versions that do not know it skip it.
    public static let deviceRecordType = "SyncDevice"

    /// What a device says about itself in each zone it syncs. Nothing about
    /// the person or their library: a random ID (the record name), the
    /// platform, the app version, the formats, and when it last synced.
    public static let deviceFields: [SyncFieldSpec] = [
        SyncFieldSpec("platform", .string),
        SyncFieldSpec("appVersion", .string),
        SyncFieldSpec("reads", .int),
        SyncFieldSpec("writes", .int),
        SyncFieldSpec("lastSeenAt", .date, .stamp)
    ]

    static let specs: [SyncRecordType: SyncTypeSpec] = [
        .place: SyncTypeSpec(
            fields: [
                SyncFieldSpec("name", .string),
                SyncFieldSpec("kindRaw", .string),
                SyncFieldSpec("latitude", .double),
                SyncFieldSpec("longitude", .double),
                SyncFieldSpec("mapLink", .string),
                SyncFieldSpec("parentID", .reference, target: .place),
                SyncFieldSpec("updatedAt", .date, .stamp),
                SyncFieldSpec("updatedBy", .string, account: true)
            ],
            ownership: .shared, stampField: "updatedAt", editorField: "updatedBy"
        ),
        .tag: SyncTypeSpec(
            fields: [
                SyncFieldSpec("normalizedName", .string),
                SyncFieldSpec("displayName", .string),
                SyncFieldSpec("updatedAt", .date, .stamp),
                SyncFieldSpec("updatedBy", .string, account: true)
            ],
            ownership: .shared, stampField: "updatedAt", editorField: "updatedBy"
        ),
        .trip: SyncTypeSpec(
            fields: [
                SyncFieldSpec("name", .string),
                SyncFieldSpec("startDate", .date),
                SyncFieldSpec("endDate", .date),
                SyncFieldSpec("overrideName", .string),
                SyncFieldSpec("mergeOverrideID", .string),
                SyncFieldSpec("splitOverrideDayKeys", .string),
                SyncFieldSpec("suggestionStatusRaw", .string),
                SyncFieldSpec("confirmedAt", .date),
                SyncFieldSpec("updatedAt", .date, .stamp),
                SyncFieldSpec("updatedBy", .string, account: true)
            ],
            ownership: .shared, stampField: "updatedAt", editorField: "updatedBy"
        ),
        // Bookmarks, file names, Apple Photos identifiers, import review state
        // and import sources are this Mac's business and are not listed.
        .mediaItem: SyncTypeSpec(
            fields: [
                SyncFieldSpec("captureDate", .date),
                SyncFieldSpec("latitude", .double),
                SyncFieldSpec("longitude", .double),
                SyncFieldSpec("kindRaw", .string),
                SyncFieldSpec("width", .int),
                SyncFieldSpec("height", .int),
                SyncFieldSpec("isScreenshot", .bool),
                // No title: for imported photos it is the original file
                // name, which stays on this Mac.
                SyncFieldSpec("tripID", .reference, target: .trip),
                SyncFieldSpec("placeID", .reference, target: .place),
                SyncFieldSpec("originalContentHash", .string, .immutable),
                SyncFieldSpec("perceptualHash", .string),
                SyncFieldSpec("localTimeZoneOffsetMinutes", .int),
                SyncFieldSpec("localDayKey", .string),
                SyncFieldSpec("timeZoneIdentifier", .string),
                SyncFieldSpec("timeConfidenceRaw", .string),
                SyncFieldSpec("userCorrectedCaptureDateUTC", .date),
                SyncFieldSpec("duration", .double),
                SyncFieldSpec("deletedAt", .date),
                SyncFieldSpec("deletedBy", .string, account: true),
                SyncFieldSpec("ownerAccountID", .string, .immutable, account: true, nilMeansLocal: true),
                SyncFieldSpec("dailySourceJSON", .string, .immutable),
                SyncFieldSpec("updatedAt", .date, .stamp),
                SyncFieldSpec("updatedBy", .string, account: true)
            ],
            ownership: .shared, stampField: "updatedAt", editorField: "updatedBy"
        ),
        .previewAsset: SyncTypeSpec(
            fields: [
                SyncFieldSpec("mediaID", .reference, .immutable, target: .mediaItem),
                SyncFieldSpec("preview", .asset),
                SyncFieldSpec("updatedAt", .date, .stamp),
                SyncFieldSpec("updatedBy", .string, account: true)
            ],
            ownership: .shared, stampField: "updatedAt", editorField: "updatedBy"
        ),
        // `authorRaw` (me / partner) is a display label each device derives
        // from `authorAccountID`; it is never synced.
        .memory: SyncTypeSpec(
            fields: [
                SyncFieldSpec("mediaID", .reference, .immutable, target: .mediaItem),
                SyncFieldSpec("text", .string, text: true),
                SyncFieldSpec("authorAccountID", .string, .immutable, account: true, nilMeansLocal: true),
                SyncFieldSpec("createdAt", .date, .immutable),
                SyncFieldSpec("revision", .int, .maximum),
                SyncFieldSpec("sealedUntilBothWritten", .bool, .latestWins),
                SyncFieldSpec("updatedAt", .date, .stamp),
                SyncFieldSpec("updatedBy", .string, account: true)
            ],
            ownership: .authored(field: "authorAccountID"), stampField: "updatedAt", editorField: "updatedBy"
        ),
        .memoryRevision: SyncTypeSpec(
            fields: [
                SyncFieldSpec("memoryID", .reference, .immutable, target: .memory),
                SyncFieldSpec("text", .string, .immutable),
                SyncFieldSpec("editedBy", .string, .immutable, account: true),
                SyncFieldSpec("editedAt", .date, .stamp),
                SyncFieldSpec("baseRevision", .int, .immutable),
                SyncFieldSpec("reason", .string, .immutable)
            ],
            ownership: .appendOnly, stampField: "editedAt", editorField: "editedBy"
        ),
        .mediaTag: SyncTypeSpec(
            fields: [
                SyncFieldSpec("mediaID", .reference, .immutable, target: .mediaItem),
                SyncFieldSpec("tagID", .reference, .immutable, target: .tag),
                SyncFieldSpec("updatedAt", .date, .stamp),
                SyncFieldSpec("updatedBy", .string, account: true)
            ],
            ownership: .shared, stampField: "updatedAt", editorField: "updatedBy"
        ),
        .favorite: SyncTypeSpec(
            fields: [
                SyncFieldSpec("mediaID", .reference, .immutable, target: .mediaItem),
                SyncFieldSpec("accountID", .string, .immutable, account: true),
                SyncFieldSpec("isFavorite", .bool),
                SyncFieldSpec("changedAt", .date, .stamp)
            ],
            ownership: .perAccount(field: "accountID"), stampField: "changedAt", editorField: "accountID"
        ),
        .placeOverride: SyncTypeSpec(
            fields: [
                SyncFieldSpec("placeID", .reference, .immutable, target: .place),
                SyncFieldSpec("mediaID", .reference, .immutable, target: .mediaItem),
                SyncFieldSpec("accountID", .string, .immutable, account: true),
                SyncFieldSpec("nameOverride", .string),
                SyncFieldSpec("mapLinkOverride", .string),
                SyncFieldSpec("latitude", .double),
                SyncFieldSpec("longitude", .double),
                SyncFieldSpec("updatedAt", .date, .stamp),
                SyncFieldSpec("updatedBy", .string, account: true)
            ],
            ownership: .perAccount(field: "accountID"), stampField: "updatedAt", editorField: "updatedBy"
        ),
        .userGroup: SyncTypeSpec(
            fields: [
                SyncFieldSpec("name", .string),
                SyncFieldSpec("kindRaw", .string),
                SyncFieldSpec("rulesData", .data),
                SyncFieldSpec("ownerAccountID", .string, .immutable, account: true),
                SyncFieldSpec("createdAt", .date, .immutable),
                SyncFieldSpec("updatedAt", .date, .stamp)
            ],
            ownership: .shared, stampField: "updatedAt", editorField: nil
        ),
        .userGroupItem: SyncTypeSpec(
            fields: [
                SyncFieldSpec("groupID", .reference, .immutable, target: .userGroup),
                SyncFieldSpec("mediaID", .reference, .immutable, target: .mediaItem),
                SyncFieldSpec("addedBy", .string, account: true),
                SyncFieldSpec("excluded", .bool),
                SyncFieldSpec("addedAt", .date, .stamp)
            ],
            ownership: .shared, stampField: "addedAt", editorField: "addedBy"
        ),
        // The AI suggestions, undo record and status are the author's working
        // state on their own Mac; only the words travel.
        .photoNote: SyncTypeSpec(
            fields: [
                SyncFieldSpec("mediaID", .reference, .immutable, target: .mediaItem),
                SyncFieldSpec("authorAccountID", .string, .immutable, account: true),
                SyncFieldSpec("text", .string, text: true),
                SyncFieldSpec("createdAt", .date, .immutable),
                SyncFieldSpec("updatedAt", .date, .stamp)
            ],
            ownership: .authored(field: "authorAccountID"), stampField: "updatedAt", editorField: "authorAccountID"
        ),
        .placeNote: SyncTypeSpec(
            fields: [
                SyncFieldSpec("placeKey", .string),
                SyncFieldSpec("placeName", .string),
                SyncFieldSpec("text", .string, text: true),
                SyncFieldSpec("authorAccountID", .string, .immutable, account: true),
                SyncFieldSpec("sourceNoteID", .reference, target: .photoNote),
                SyncFieldSpec("updatedAt", .date, .stamp)
            ],
            ownership: .authored(field: "authorAccountID"), stampField: "updatedAt", editorField: "authorAccountID"
        ),
        .collectionMemory: SyncTypeSpec(
            fields: [
                SyncFieldSpec("scopeRaw", .string, .immutable),
                SyncFieldSpec("scopeKey", .string, .immutable),
                SyncFieldSpec("text", .string, text: true),
                SyncFieldSpec("authorAccountID", .string, .immutable, account: true),
                SyncFieldSpec("createdAt", .date, .immutable),
                SyncFieldSpec("sourceNoteID", .reference, target: .photoNote),
                SyncFieldSpec("updatedAt", .date, .stamp)
            ],
            ownership: .authored(field: "authorAccountID"), stampField: "updatedAt", editorField: "authorAccountID"
        ),
        // A comment under a memory, or a reply to a comment. Both people
        // comment on any memory; each edits and deletes only their own.
        .comment: SyncTypeSpec(
            fields: [
                SyncFieldSpec("memoryID", .reference, .immutable, target: .memory),
                SyncFieldSpec("parentCommentID", .reference, .immutable, target: .comment),
                SyncFieldSpec("text", .string, text: true),
                SyncFieldSpec("authorAccountID", .string, .immutable, account: true, nilMeansLocal: true),
                SyncFieldSpec("createdAt", .date, .immutable),
                SyncFieldSpec("updatedAt", .date, .stamp)
            ],
            ownership: .authored(field: "authorAccountID"), stampField: "updatedAt", editorField: "authorAccountID"
        ),
        // Own-zone only: named people, their relation, key face and <=256 px
        // metadata-free JPEG avatar. Never enters the shared zone.
        .person: SyncTypeSpec(
            fields: [
                SyncFieldSpec("name", .string),
                SyncFieldSpec("hidden", .bool),
                SyncFieldSpec("relation", .string),
                SyncFieldSpec("keyFaceID", .string),
                SyncFieldSpec("avatar", .asset),
                SyncFieldSpec("ownerAccountID", .string, .immutable, account: true, nilMeansLocal: true),
                SyncFieldSpec("createdAt", .date, .immutable),
                SyncFieldSpec("updatedAt", .date, .stamp)
            ],
            ownership: .authored(field: "ownerAccountID"), stampField: "updatedAt", editorField: "ownerAccountID"
        ),
        // Own-zone only: the person's named groups of people (Family, Friends…).
        .peopleGroup: SyncTypeSpec(
            fields: [
                SyncFieldSpec("name", .string),
                SyncFieldSpec("memberPersonIDs", .string),
                SyncFieldSpec("sortOrder", .int),
                SyncFieldSpec("ownerAccountID", .string, .immutable, account: true, nilMeansLocal: true),
                SyncFieldSpec("updatedAt", .date, .stamp)
            ],
            ownership: .authored(field: "ownerAccountID"), stampField: "updatedAt", editorField: "ownerAccountID"
        ),
        // Own-zone only: home, home town, work and "not a trip" places.
        .knownPlaceBook: SyncTypeSpec(
            fields: [
                SyncFieldSpec("payloadData", .data),
                SyncFieldSpec("ownerAccountID", .string, .immutable, account: true, nilMeansLocal: true),
                SyncFieldSpec("updatedAt", .date, .stamp)
            ],
            ownership: .authored(field: "ownerAccountID"), stampField: "updatedAt", editorField: "ownerAccountID"
        ),
        // Own-zone only: face metadata on this person's own photos. Never
        // carries embeddings or raw crop bytes, and rests on `mediaID` so
        // faces on the partner's photos never enter this person's own zone.
        .faceObservation: SyncTypeSpec(
            fields: [
                SyncFieldSpec("mediaID", .reference, .immutable, target: .mediaItem),
                SyncFieldSpec("personID", .reference, target: .person),
                SyncFieldSpec("clusterID", .string),
                SyncFieldSpec("rectX", .double),
                SyncFieldSpec("rectY", .double),
                SyncFieldSpec("rectWidth", .double),
                SyncFieldSpec("rectHeight", .double),
                SyncFieldSpec("quality", .double),
                SyncFieldSpec("confirmed", .bool),
                SyncFieldSpec("rejectedPersonIDs", .string),
                SyncFieldSpec("assignmentSource", .string),
                SyncFieldSpec("ownerAccountID", .string, .immutable, account: true, nilMeansLocal: true),
                SyncFieldSpec("createdAt", .date, .immutable),
                SyncFieldSpec("updatedAt", .date, .stamp)
            ],
            ownership: .authored(field: "ownerAccountID"), stampField: "updatedAt", editorField: "ownerAccountID"
        ),
        // Circle-only metadata (`moments-circle-<uuid>`): never enters `.shared`
        // or `.own`. Written exclusively by the circle owner (`ownerAccountID`),
        // protecting circle name, icon, and member removal authority; non-owner
        // display names arrive on each member's `DailyMoment`/`DailyReply`
        // (`authorDisplayName`) and are folded into `memberNamesJSON` by the
        // owner's devices.
        .circleMeta: SyncTypeSpec(
            fields: [
                SyncFieldSpec("name", .string),
                SyncFieldSpec("kindRaw", .string),
                SyncFieldSpec("iconGlyph", .string),
                SyncFieldSpec("ownerAccountID", .string, .immutable, account: true, nilMeansLocal: true),
                SyncFieldSpec("memberNamesJSON", .string),
                SyncFieldSpec("createdAt", .date, .immutable),
                SyncFieldSpec("updatedAt", .date, .stamp)
            ],
            ownership: .authored(field: "ownerAccountID"), stampField: "updatedAt", editorField: "ownerAccountID"
        ),
        // Daily photo share in `.shared` (couple) or `.circle` (friends/group).
        // Carries only scrubbed preview assets and coarse place names: never
        // exact GPS coordinates, EXIF, person IDs, or face metadata.
        .dailyMoment: SyncTypeSpec(
            fields: [
                SyncFieldSpec("authorAccountID", .string, .immutable, account: true, nilMeansLocal: true),
                SyncFieldSpec("authorDisplayName", .string),
                SyncFieldSpec("captureDate", .date),
                SyncFieldSpec("createdAt", .date, .immutable),
                SyncFieldSpec("updatedAt", .date, .stamp),
                SyncFieldSpec("preview", .asset),
                SyncFieldSpec("mediaKindRaw", .string),
                SyncFieldSpec("motionClip", .asset),
                SyncFieldSpec("originalContentHash", .string, .immutable),
                SyncFieldSpec("placeName", .string),
                SyncFieldSpec("remarkText", .string),
                SyncFieldSpec("aiPlaceName", .string),
                SyncFieldSpec("aiPlaceNote", .string),
                SyncFieldSpec("deletedAt", .date)
            ],
            ownership: .authored(field: "authorAccountID"), stampField: "updatedAt", editorField: "authorAccountID"
        ),
        // Reply under a daily moment, or threaded reply to another daily reply.
        .dailyReply: SyncTypeSpec(
            fields: [
                SyncFieldSpec("dailyMomentID", .reference, .immutable, target: .dailyMoment),
                SyncFieldSpec("parentReplyID", .reference, .immutable, target: .dailyReply),
                SyncFieldSpec("authorAccountID", .string, .immutable, account: true, nilMeansLocal: true),
                SyncFieldSpec("authorDisplayName", .string),
                SyncFieldSpec("text", .string),
                SyncFieldSpec("createdAt", .date, .immutable),
                SyncFieldSpec("updatedAt", .date, .stamp)
            ],
            ownership: .authored(field: "authorAccountID"), stampField: "updatedAt", editorField: "authorAccountID"
        ),
        // One reaction record per account per daily moment.
        .dailyReaction: SyncTypeSpec(
            fields: [
                SyncFieldSpec("dailyMomentID", .reference, .immutable, target: .dailyMoment),
                SyncFieldSpec("accountID", .string, .immutable, account: true),
                SyncFieldSpec("isLiked", .bool),
                SyncFieldSpec("changedAt", .date, .stamp)
            ],
            ownership: .perAccount(field: "accountID"), stampField: "changedAt", editorField: "accountID"
        ),
        // Quiet per-account stamp on a memory (soft-cleared via nil `stampKindRaw`).
        // Synced only in `[.shared, .own]`; never enters `.circle`.
        .memoryStamp: SyncTypeSpec(
            fields: [
                SyncFieldSpec("memoryID", .reference, .immutable, target: .memory),
                SyncFieldSpec("accountID", .string, .immutable, account: true, nilMeansLocal: true),
                SyncFieldSpec("stampKindRaw", .string, .latestWins),
                SyncFieldSpec("changedAt", .date, .stamp)
            ],
            ownership: .perAccount(field: "accountID"), stampField: "changedAt", editorField: "accountID"
        ),
        // Sealed letter to the future, standalone (`mediaID == nil`) or attached
        // to a photo (`mediaID != nil`). `text: false` prevents sealed words from
        // entering `MemoryRevision`. Synced only in `[.shared, .own]`.
        .timeCapsule: SyncTypeSpec(
            fields: [
                SyncFieldSpec("groupID", .string, .immutable),
                SyncFieldSpec("mediaID", .reference, .immutable, target: .mediaItem),
                SyncFieldSpec("tripID", .reference, .latestWins, target: .trip),
                SyncFieldSpec("authorAccountID", .string, .immutable, account: true, nilMeansLocal: true),
                SyncFieldSpec("title", .string, .latestWins),
                SyncFieldSpec("text", .string, .latestWins, text: false),
                SyncFieldSpec("unlockDayKey", .string, .latestWins),
                SyncFieldSpec("sealedAt", .date, .latestWins),
                SyncFieldSpec("createdAt", .date, .immutable),
                SyncFieldSpec("updatedAt", .date, .stamp)
            ],
            ownership: .authored(field: "authorAccountID"), stampField: "updatedAt", editorField: "authorAccountID"
        ),
        // Shared couple milestone date (singleton `"couple:together-start"` for
        // together-since, UUID for other dates). Reminder toggles stay local-only.
        // Synced only in `[.shared, .own]`; never enters `.circle`.
        .milestoneDate: SyncTypeSpec(
            fields: [
                SyncFieldSpec("title", .string, .latestWins),
                SyncFieldSpec("kindRaw", .string, .latestWins),
                SyncFieldSpec("dayKey", .string, .latestWins),
                SyncFieldSpec("repeatsYearly", .bool, .latestWins),
                SyncFieldSpec("note", .string, .latestWins),
                SyncFieldSpec("linkedTripID", .reference, .latestWins, target: .trip),
                SyncFieldSpec("createdByAccountID", .string, .immutable, account: true, nilMeansLocal: true),
                SyncFieldSpec("createdAt", .date, .immutable),
                SyncFieldSpec("updatedAt", .date, .stamp),
                SyncFieldSpec("updatedBy", .string, .latestWins, account: true)
            ],
            ownership: .shared, stampField: "updatedAt", editorField: "updatedBy"
        ),
        // Shared couple wishlist place (3 inputs: place, proposer, optional reason,
        // plus visited archive fields). Synced only in `[.shared, .own]`.
        .wishlistPlace: SyncTypeSpec(
            fields: [
                SyncFieldSpec("displayName", .string, .latestWins),
                SyncFieldSpec("cityName", .string, .latestWins),
                SyncFieldSpec("countryCode", .string, .latestWins),
                SyncFieldSpec("latitude", .double, .latestWins),
                SyncFieldSpec("longitude", .double, .latestWins),
                SyncFieldSpec("proposedByAccountID", .string, .immutable, account: true, nilMeansLocal: true),
                SyncFieldSpec("reason", .string, .latestWins),
                SyncFieldSpec("visitedAt", .date, .latestWins),
                SyncFieldSpec("visitedTripID", .reference, .latestWins, target: .trip),
                SyncFieldSpec("createdAt", .date, .immutable),
                SyncFieldSpec("updatedAt", .date, .stamp),
                SyncFieldSpec("updatedBy", .string, .latestWins, account: true)
            ],
            ownership: .shared, stampField: "updatedAt", editorField: "updatedBy"
        ),
        // Voice memory attached to a photo (`mediaID`). Synced only in
        // `[.shared, .own]`; never enters `.circle`. `audio` is an immutable
        // `CKAsset` guarded by `CloudKitRecordCoding` so transcript edits never
        // wipe or re-upload server audio after local cache eviction.
        // `transcriptStatusRaw` stays local-only.
        .voiceMemory: SyncTypeSpec(
            fields: [
                SyncFieldSpec("mediaID", .reference, .immutable, target: .mediaItem),
                SyncFieldSpec("authorAccountID", .string, .immutable, account: true, nilMeansLocal: true),
                SyncFieldSpec("durationSeconds", .double, .immutable),
                SyncFieldSpec("codecRaw", .string, .immutable),
                SyncFieldSpec("byteCount", .int, .immutable),
                SyncFieldSpec("audioSHA256", .string, .immutable),
                SyncFieldSpec("waveformBins", .data, .immutable),
                SyncFieldSpec("audio", .asset, .immutable),
                SyncFieldSpec("transcript", .string, .latestWins, text: false),
                SyncFieldSpec("transcriptLocale", .string, .latestWins),
                SyncFieldSpec("createdAt", .date, .immutable),
                SyncFieldSpec("updatedAt", .date, .stamp)
            ],
            ownership: .authored(field: "authorAccountID"), stampField: "updatedAt", editorField: "authorAccountID"
        )
    ]

    /// Drops fields the schema does not list and fields whose value has the
    /// wrong kind, so a record from a newer or broken client cannot write
    /// local-only or mistyped data.
    public static func sanitized(_ record: SyncRecord) -> SyncRecord {
        let spec = record.type.spec
        var clean = SyncRecord(type: record.type, id: record.id)
        for (name, value) in record.fields {
            guard let field = spec.field(name), field.kind == value.kind else { continue }
            clean.fields[name] = value
        }
        return clean
    }

    /// Fields the schema does not list: the app-side coder tests assert this
    /// is empty for every encoded record.
    public static func unknownFields(in record: SyncRecord) -> [String] {
        let known = record.type.spec.fieldNames
        return record.fields.keys.filter { !known.contains($0) }.sorted()
    }
}
