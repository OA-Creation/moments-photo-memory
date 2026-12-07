// high-risk: the photo replica's launch snapshot: the library's own values in a file beside the store
import Foundation
import SwiftData

/// The photo replica's photo records as a file next to the store, so the
/// next launch can answer from them within a fraction of a second instead
/// of after a full read of every photo (seconds at 50,000 photos).
///
/// Only the photos' own values are in it, never rows: a `PersistentIdentifier`
/// read back from a file is not `==` to the store's own (not even to the
/// same row listed by another container), so rows are matched by position.
/// The photos are written in the order the store lists them by id, and at
/// launch the same listing gives each its row. That holds only while no
/// photo was added or removed since, which the history since `token` tells.
/// Everything else the replica keeps (places, chapters, tags, memories) is
/// small and read again at launch; faces wait for the full read that
/// follows. Anything that does not fit drops the file and the replica
/// reads everything, as without one.
///
/// It holds the library's own values (titles, places, dates), so it lives
/// only beside the store in Application Support and goes nowhere else.
struct ReplicaSnapshotFile: Codable, Sendable {
    /// Moves whenever what a photo record holds, or how it is read, changes.
    static let formatVersion = 1

    let format: Int
    /// The app build that wrote it (see `PhotoReplica.buildStamp`): another
    /// build may read photos differently, or have moved the store.
    let build: String
    /// The store it was written from (`PersistentIdentifier.storeIdentifier`).
    let store: String
    /// The newest history transaction the photos are current as of.
    let token: DefaultHistoryToken
    /// One per photo row, deleted ones included, in the order the store
    /// lists the rows by id.
    let photos: [StoredPhoto]

    private enum CodingKeys: String, CodingKey {
        case format = "f"
        case build = "b"
        case store = "s"
        case token = "t"
        case photos = "p"
    }
}

/// A photo record's values, without its rows. The keys are one letter, and
/// the four flags one number: the keys were most of the file's bytes.
struct StoredPhoto: Codable, Sendable, Equatable {
    let id: String
    let kindRaw: String
    let title: String
    let width: Int
    let height: Int
    let duration: Double?
    let updatedAt: Date
    let deletedAt: Date?
    let captureDate: Date?
    let effectiveCaptureDate: Date?
    let localDayKey: String?
    let latitude: Double?
    let longitude: Double?
    let placeID: String?
    let placeOverrideName: String?
    let tripID: String?
    let tripRelationID: String?
    let perceptualHash: String?
    let sourceRaw: String
    let ownerAccountID: String?
    let timeZoneIdentifier: String?
    let localTimeZoneOffsetMinutes: Int?
    /// Nil when it has none.
    let tagIDs: [String]?
    /// `isScreenshot`, `dateWasCorrected`, `isFavorite`, `hasWrittenMemory`.
    let flags: Int

    private static let screenshot = 1
    private static let corrected = 2
    private static let favorite = 4
    private static let written = 8

    private enum CodingKeys: String, CodingKey {
        case id = "i"
        case kindRaw = "k"
        case title = "n"
        case width = "w"
        case height = "h"
        case duration = "d"
        case updatedAt = "u"
        case deletedAt = "x"
        case captureDate = "c"
        case effectiveCaptureDate = "e"
        case localDayKey = "l"
        case latitude = "a"
        case longitude = "o"
        case placeID = "p"
        case placeOverrideName = "q"
        case tripID = "t"
        case tripRelationID = "r"
        case perceptualHash = "y"
        case sourceRaw = "s"
        case ownerAccountID = "m"
        case timeZoneIdentifier = "z"
        case localTimeZoneOffsetMinutes = "v"
        case tagIDs = "g"
        case flags = "f"
    }

    init(_ record: PhotoRecord) {
        id = record.id
        kindRaw = record.kindRaw
        title = record.title
        width = record.width
        height = record.height
        duration = record.duration
        updatedAt = record.updatedAt
        deletedAt = record.deletedAt
        captureDate = record.captureDate
        effectiveCaptureDate = record.effectiveCaptureDate
        localDayKey = record.localDayKey
        latitude = record.latitude
        longitude = record.longitude
        placeID = record.placeID
        placeOverrideName = record.placeOverrideName
        tripID = record.tripID
        tripRelationID = record.tripRelationID
        perceptualHash = record.perceptualHash
        sourceRaw = record.sourceRaw
        ownerAccountID = record.ownerAccountID
        timeZoneIdentifier = record.timeZoneIdentifier
        localTimeZoneOffsetMinutes = record.localTimeZoneOffsetMinutes
        tagIDs = record.tagIDs.isEmpty ? nil : record.tagIDs
        var flags = 0
        if record.isScreenshot { flags |= Self.screenshot }
        if record.dateWasCorrected { flags |= Self.corrected }
        if record.isFavorite { flags |= Self.favorite }
        if record.hasWrittenMemory { flags |= Self.written }
        self.flags = flags
    }

    var isScreenshot: Bool { flags & Self.screenshot != 0 }
    var dateWasCorrected: Bool { flags & Self.corrected != 0 }
    var isFavorite: Bool { flags & Self.favorite != 0 }
    var hasWrittenMemory: Bool { flags & Self.written != 0 }
}

extension PhotoRecord {
    /// A record from a snapshot, with the row of its place as the store
    /// lists it now. The other rows it would have been read with are not
    /// known: until a full read is in, the replica treats a save to any of
    /// them as touching any photo.
    init(_ stored: StoredPhoto, placeRow: PersistentIdentifier?, strings: inout ReplicaStrings) {
        id = stored.id
        kindRaw = stored.kindRaw
        title = stored.title
        width = stored.width
        height = stored.height
        duration = stored.duration
        isScreenshot = stored.isScreenshot
        updatedAt = stored.updatedAt
        deletedAt = stored.deletedAt
        captureDate = stored.captureDate
        effectiveCaptureDate = stored.effectiveCaptureDate
        localDayKey = stored.localDayKey
        dateWasCorrected = stored.dateWasCorrected
        latitude = stored.latitude
        longitude = stored.longitude
        placeID = stored.placeID
        self.placeRow = placeRow
        placeOverrideName = stored.placeOverrideName
        tripID = stored.tripID
        tripRelationID = stored.tripRelationID
        isFavorite = stored.isFavorite
        hasWrittenMemory = stored.hasWrittenMemory
        perceptualHash = stored.perceptualHash
        sourceRaw = stored.sourceRaw
        ownerAccountID = strings.shared(stored.ownerAccountID)
        timeZoneIdentifier = strings.shared(stored.timeZoneIdentifier)
        localTimeZoneOffsetMinutes = stored.localTimeZoneOffsetMinutes
        tagIDs = stored.tagIDs ?? []
        relatedRows = []
    }

    /// Every value a page reads is the same; the rows it was read with may
    /// differ (a record from a snapshot has none).
    func sameValues(as other: PhotoRecord) -> Bool {
        placeRow == other.placeRow && sameValuesApartFromRows(as: other)
    }

    /// As `sameValues(as:)` for records read in two containers: their place
    /// rows are never equal, even on one store, so only whether there is
    /// one is compared (its place is named by `placeID`).
    func sameValuesApartFromRows(as other: PhotoRecord) -> Bool {
        let identity: Bool = id == other.id && kindRaw == other.kindRaw && title == other.title
        let size: Bool = width == other.width && height == other.height && duration == other.duration
        let state: Bool = isScreenshot == other.isScreenshot && updatedAt == other.updatedAt && deletedAt == other.deletedAt
        let time: Bool = captureDate == other.captureDate && effectiveCaptureDate == other.effectiveCaptureDate
        let day: Bool = localDayKey == other.localDayKey && dateWasCorrected == other.dateWasCorrected
        let position: Bool = latitude == other.latitude && longitude == other.longitude
        let place: Bool = placeID == other.placeID && (placeRow == nil) == (other.placeRow == nil) && placeOverrideName == other.placeOverrideName
        let chapter: Bool = tripID == other.tripID && tripRelationID == other.tripRelationID
        let marks: Bool = isFavorite == other.isFavorite && hasWrittenMemory == other.hasWrittenMemory
        let source: Bool = perceptualHash == other.perceptualHash && sourceRaw == other.sourceRaw && ownerAccountID == other.ownerAccountID
        let zone: Bool = timeZoneIdentifier == other.timeZoneIdentifier && localTimeZoneOffsetMinutes == other.localTimeZoneOffsetMinutes
        let tags: Bool = tagIDs == other.tagIDs
        return identity && size && state && time && day && position && place && chapter && marks && source && zone && tags
    }
}
