// high-risk: sharing: what is shared with the partner
import Foundation

/// What the owner shares with the partner.
///
/// The owner picks trips (the owner's choice, 2026-11-26): only those trips,
/// their photos' previews and everything written about them go into the
/// shared zone. `wholeLibrary` stays available for tests and a later option.
public enum SharingScope: Equatable, Sendable, Codable {
    case wholeLibrary
    case selectedTrips(Set<String>)

    public func adding(tripID: String) -> SharingScope {
        switch self {
        case .wholeLibrary: return self
        case .selectedTrips(let ids): return .selectedTrips(ids.union([tripID]))
        }
    }

    public func removing(tripID: String) -> SharingScope {
        switch self {
        case .wholeLibrary: return self
        case .selectedTrips(let ids): return .selectedTrips(ids.subtracting([tripID]))
        }
    }

    public func contains(tripID: String) -> Bool {
        switch self {
        case .wholeLibrary: return true
        case .selectedTrips(let ids): return ids.contains(tripID)
        }
    }
}

/// Which records belong in the shared zone for a scope.
///
/// Photos belong when their trip is shared. Everything hanging off a photo
/// (memories, notes, favorites, tags on it, its preview) follows the photo.
/// Places, tags and chapters are pulled in when a shared record points at
/// them, and only then, so a place the partner never sees a photo of is
/// never shared.
public enum SharingScopeResolver {
    /// Computes every record key belonging in `moments-shared`.
    ///
    /// - Parameters:
    ///   - scope: Which chapters/trips are shared with the partner.
    ///   - records: Candidate records from the local library.
    ///   - sharedDailyMomentIDs: Explicit allowlist of `DailyMoment` IDs that
    ///     belong to the couple `moments-shared` stream (as opposed to friend
    ///     circles). Fail-closed (defaults to empty) so friend-circle daily
    ///     moments can never be swept into `moments-shared`.
    public static func includedKeys(
        scope: SharingScope,
        records: [SyncRecord],
        sharedDailyMomentIDs: Set<String> = [],
        coupleRitualsEnabled: Bool = false,
        voiceMemoriesEnabled: Bool = false
    ) -> Set<SyncRecordKey> {
        let records = records.filter {
            $0.type.spaces.contains(.shared)
                && (!$0.type.isCoupleRitualType || coupleRitualsEnabled)
                && (!$0.type.isVoiceMemoryType || voiceMemoriesEnabled)
        }
        func dailyKeys(in source: [SyncRecord]) -> Set<SyncRecordKey> {
            guard !sharedDailyMomentIDs.isEmpty else { return [] }
            var found = Set<SyncRecordKey>()
            var momentIDs = Set<String>()
            for record in source where record.type == .dailyMoment && sharedDailyMomentIDs.contains(record.id) {
                found.insert(record.key)
                momentIDs.insert(record.id)
            }
            for record in source where record.type == .dailyReply || record.type == .dailyReaction {
                if let momentID = record.fields["dailyMomentID"]?.stringValue,
                   momentIDs.contains(momentID) || sharedDailyMomentIDs.contains(momentID) {
                    found.insert(record.key)
                }
            }
            return found
        }
        if case .wholeLibrary = scope {
            let nonDaily = records.filter {
                $0.type != .dailyMoment && $0.type != .dailyReply && $0.type != .dailyReaction
            }
            return Set(nonDaily.map(\.key)).union(dailyKeys(in: records))
        }
        guard case .selectedTrips(let tripIDs) = scope else { return [] }

        var byType: [SyncRecordType: [SyncRecord]] = [:]
        for record in records { byType[record.type, default: []].append(record) }
        func all(_ type: SyncRecordType) -> [SyncRecord] { byType[type] ?? [] }
        func ref(_ record: SyncRecord, _ field: String) -> String? { record.fields[field]?.stringValue }
        func isIn(_ id: String?, _ set: Set<String>) -> Bool {
            guard let id else { return false }
            return set.contains(id)
        }

        var included = Set<SyncRecordKey>()
        let trips = Set(all(.trip).map(\.id).filter { tripIDs.contains($0) })
        for id in trips { included.insert(SyncRecordKey(.trip, id)) }

        var media = Set<String>()
        var dayKeys = Set<String>()
        var places = Set<String>()
        for item in all(.mediaItem) {
            guard let tripID = ref(item, "tripID"), trips.contains(tripID) else { continue }
            media.insert(item.id)
            if let day = ref(item, "localDayKey") { dayKeys.insert(day) }
            if let placeID = ref(item, "placeID") { places.insert(placeID) }
        }
        for id in media { included.insert(SyncRecordKey(.mediaItem, id)) }

        // Places and their parents (a spot's area and city).
        let placeRecords = Dictionary(all(.place).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var frontier = Array(places)
        places = []
        while let id = frontier.popLast() {
            guard let place = placeRecords[id], !places.contains(id) else { continue }
            places.insert(id)
            if let parent = ref(place, "parentID") { frontier.append(parent) }
        }
        for id in places { included.insert(SyncRecordKey(.place, id)) }

        let mediaAnchored: [SyncRecordType] = [.previewAsset, .memory, .mediaTag, .favorite, .userGroupItem, .photoNote, .voiceMemory]
        for type in mediaAnchored {
            for record in all(type) where isIn(ref(record, "mediaID"), media) {
                included.insert(record.key)
            }
        }
        for record in all(.placeOverride) {
            let mediaID = ref(record, "mediaID")
            let belongs = mediaID != nil ? isIn(mediaID, media) : isIn(ref(record, "placeID"), places)
            if belongs { included.insert(record.key) }
        }

        var tags = Set<String>()
        var groups = Set<String>()
        var notes = Set<String>()
        var memories = Set<String>()
        for key in included {
            switch key.type {
            case .memory: memories.insert(key.id)
            case .photoNote: notes.insert(key.id)
            default: break
            }
        }
        for record in all(.mediaTag) where included.contains(record.key) {
            if let tag = ref(record, "tagID") { tags.insert(tag) }
        }
        for record in all(.userGroupItem) where included.contains(record.key) {
            if let group = ref(record, "groupID") { groups.insert(group) }
        }
        for record in all(.tag) where tags.contains(record.id) { included.insert(record.key) }
        for record in all(.userGroup) where groups.contains(record.id) { included.insert(record.key) }

        var placeKeys = Set<String>()
        for id in places {
            if let place = placeRecords[id], let name = ref(place, "name") { placeKeys.insert(placeNoteKey(name)) }
        }
        var writtenAbout = memories.union(notes)
        for record in all(.placeNote) {
            let bySource = SourceNotes.ids(ref(record, "sourceNoteID")).contains(where: notes.contains)
            let byPlace = isIn(ref(record, "placeKey"), placeKeys)
            if bySource || byPlace {
                included.insert(record.key)
                writtenAbout.insert(record.id)
            }
        }
        let known = Set(all(.trip).map(\.id))
        for record in all(.collectionMemory) {
            let key = ref(record, "scopeKey") ?? ""
            let belongs: Bool
            switch ref(record, "scopeRaw") {
            case "trip": belongs = trips.contains(key)
            case "day":
                belongs = dayKeys.contains(key)
                    && !SourceNotes.isOfAnotherChapter(record, isShared: trips.contains, isKnown: { known.contains($0) })
            default: belongs = SourceNotes.ids(ref(record, "sourceNoteID")).contains(where: notes.contains)
            }
            if belongs {
                included.insert(record.key)
                writtenAbout.insert(record.id)
            }
        }
        // Comments and replies follow their memory; kept revisions follow
        // whatever authored record (including comments) they were kept for.
        for record in all(.comment) where isIn(ref(record, "memoryID"), memories) {
            included.insert(record.key)
            writtenAbout.insert(record.id)
        }
        for record in all(.memoryRevision) where isIn(ref(record, "memoryID"), writtenAbout) {
            included.insert(record.key)
        }
        if coupleRitualsEnabled {
            for record in all(.memoryStamp) where isIn(ref(record, "memoryID"), memories) {
                included.insert(record.key)
            }
            for record in all(.timeCapsule) {
                if let mediaID = ref(record, "mediaID") {
                    if media.contains(mediaID) { included.insert(record.key) }
                } else {
                    included.insert(record.key)
                }
            }
            for record in all(.milestoneDate) { included.insert(record.key) }
            for record in all(.wishlistPlace) { included.insert(record.key) }
        }
        // Couple daily stream records live in `moments-shared` independently of
        // shared trips, strictly filtered by `sharedDailyMomentIDs` so friend
        // circle posts never cross into `moments-shared`.
        included.formUnion(dailyKeys(in: records))
        return included
    }

    /// ``includedKeys(scope:records:sharedDailyMomentIDs:coupleRitualsEnabled:voiceMemoriesEnabled:)``
    /// for the person who shares: a chapter shares their own photos. Somebody
    /// else's goes only if `mayGo` says so, with what hangs on it. Whatever
    /// the zone holds already (`isInZone`) stays in it.
    public static func ownerKeys(
        scope: SharingScope,
        records: [SyncRecord],
        sharedDailyMomentIDs: Set<String> = [],
        coupleRitualsEnabled: Bool = false,
        voiceMemoriesEnabled: Bool = false,
        isInZone: (SyncRecordKey) -> Bool,
        mayGo: (_ photo: SyncRecord, _ owner: String) -> Bool
    ) -> Set<SyncRecordKey> {
        func keys(_ records: [SyncRecord]) -> Set<SyncRecordKey> {
            includedKeys(
                scope: scope, records: records, sharedDailyMomentIDs: sharedDailyMomentIDs,
                coupleRitualsEnabled: coupleRitualsEnabled, voiceMemoriesEnabled: voiceMemoriesEnabled
            )
        }
        let all: Set<SyncRecordKey> = keys(records)
        var staying = Set<String>()
        for record in records where record.type == .mediaItem && all.contains(record.key) {
            guard let owner = record.string("ownerAccountID"), owner != SyncAccountMap.localAlias,
                  !isInZone(record.key), !mayGo(record, owner) else { continue }
            staying.insert(record.id)
        }
        guard !staying.isEmpty else { return all }
        let others: [SyncRecord] = records.filter { (record: SyncRecord) -> Bool in
            if record.type == .mediaItem { return !staying.contains(record.id) }
            return record.string("mediaID").map { !staying.contains($0) } ?? true
        }
        return keys(others).union(all.filter(isInZone))
    }

    /// Whether this person's text waits because where it was written is not
    /// shared. A text about a day, a place or a chapter that names its sources
    /// (``SourceNotes``) is new to the partner only when the photos of all its
    /// notes and all its chapters are shared, whatever else is shared of the
    /// day or place; so is an earlier version of it. A source this device does
    /// not know (not read yet, or gone) counts as not shared. What the zone
    /// already has stays there: only new words wait. Without a source, words
    /// about a chapter or a place follow it, and words about a day wait
    /// (`unsourcedWaits`): they may be from a chapter that is not shared.
    ///
    /// The one rule for the Mac (`SyncCoordinator`) and the iPhone
    /// (``PhoneWriteRule``); each says what it knows as shared.
    static func waitsForItsSource(
        _ record: SyncRecord, unsourcedWaits: Bool = true, find: (SyncRecordKey) -> SyncRecord?,
        photoIsShared: (SyncRecordKey) -> Bool, tripIsShared: (SyncRecordKey) -> Bool
    ) -> Bool {
        switch record.type {
        case .placeNote, .collectionMemory:
            if SourceNotes.ids(record.string("sourceNoteID")).isEmpty {
                return unsourcedWaits && record.type == .collectionMemory && record.string("scopeRaw") == "day"
            }
            if SourceNotes.trips(of: record).contains(where: { !tripIsShared(SyncRecordKey(.trip, $0)) }) { return true }
            return SourceNotes.keys(of: record).contains { (source: SyncRecordKey) -> Bool in
                guard let photo = find(source)?.string("mediaID") else { return true }
                return !photoIsShared(SyncRecordKey(.mediaItem, photo))
            }
        case .memoryRevision:
            // An earlier version waits for its own sources and for its text's,
            // which know what became of a chapter since. When it does not say
            // where its words come from, or its text is not here, nobody can tell.
            let named = SyncMerger.targetType(ofRevisionReason: record.string("reason")).flatMap { SourceNotes.isText($0) ? $0 : nil }
            guard let type = named ?? record.anchorKeys().first(where: { SourceNotes.isText($0.type) && find($0) != nil })?.type else { return false }
            guard let source = SyncMerger.source(ofRevisionReason: record.string("reason")),
                  let text = record.string("memoryID").flatMap({ find(SyncRecordKey(type, $0)) }) else { return true }
            return waitsForItsSource(
                SourceNotes.keeping(source, in: text), unsourcedWaits: unsourcedWaits, find: find, photoIsShared: photoIsShared, tripIsShared: tripIsShared
            )
        default:
            return false
        }
    }

    /// The same normalization as `PlaceNote.key(for:)` in the app.
    public static func placeNoteKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// What to change in the shared zone when the scope or the library moved
    /// from `old` to `new`: records that left are deleted from the zone (never
    /// from this device), records that joined are uploaded.
    public static func difference(old: Set<SyncRecordKey>, new: Set<SyncRecordKey>) -> (upload: [SyncRecordKey], removeFromZone: [SyncRecordKey]) {
        (new.subtracting(old).sorted(), old.subtracting(new).sorted())
    }
}
