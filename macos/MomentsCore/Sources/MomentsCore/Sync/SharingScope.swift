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
            return record.anchorKeys().contains { (key: SyncRecordKey) -> Bool in
                guard key.type == .placeNote || key.type == .collectionMemory, let text = find(key) else { return false }
                return waitsForItsSource(
                    text, unsourcedWaits: unsourcedWaits, find: find, photoIsShared: photoIsShared, tripIsShared: tripIsShared
                )
            }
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

/// What `sourceNoteID` of a text about a day, a place or a chapter holds: the
/// photo note AI made it from, or, once that note can't take the text back
/// (the person rewrote it, or it has words of several notes), `kept:` and the
/// IDs of all its notes. Words typed about a day name the chapter they were
/// typed in the same way, as `kept:trip:` and its ID. The source says who may
/// read the text (``SharingScopeResolver/waitsForItsSource``), so it outlives
/// the AI mark.
public enum SourceNotes {
    private static let prefix = "kept:"
    private static let tripPrefix = "trip:"
    /// In place of a chapter its owner deleted.
    private static let deleted = "deleted"

    /// For words that may come from a photo nobody can name any more: no note
    /// has this ID, so the partner gets nothing of them.
    public static let unknown = "kept:unknown"

    /// For words typed about a day in these chapters' pages: the partner gets
    /// them only while all of the chapters are shared.
    public static func chapters(_ tripIDs: some Sequence<String>) -> String {
        let ids = Array(tripIDs)
        guard !ids.isEmpty, !ids.contains(where: { $0.isEmpty || $0.contains(",") }) else { return unknown }
        return kept(ids.map { tripPrefix + $0 }) ?? unknown
    }

    /// `source` after the chapter `old` became part of `new`, or was deleted
    /// (`new` is nil): then the words leave the share as it does. Nil when
    /// the source does not name `old`.
    public static func moved(_ source: String?, from old: String, to new: String?) -> String? {
        let all = ids(source)
        guard all.contains(tripPrefix + old) else { return nil }
        return kept(all.map { $0 == tripPrefix + old ? new.map { tripPrefix + $0 } ?? deleted : $0 })
    }

    /// The source of a text about a day once its writer changed it on the
    /// page of the chapter `tripID`, or on a page of no chapter (nil). A page
    /// shows every text of the day, so the new words may be about another
    /// chapter than the old ones: they wait for both. A text that never named
    /// its source goes on waiting for all of them.
    public static func rewritten(_ source: String?, inChapter tripID: String?) -> String? {
        let all = ids(source)
        return all.isEmpty ? nil : kept(all + ids(tripID.map { chapters([$0]) } ?? unknown))
    }

    /// The source of a text whose source two devices changed since `base`:
    /// what either added, and what neither took away.
    static func merged(_ mine: String, _ theirs: String, base: String?) -> String? {
        let mine = Set(ids(mine)), theirs = Set(ids(theirs)), before = Set(ids(base))
        let all = mine.union(theirs)
        let left = all.filter { !before.contains($0) || (mine.contains($0) && theirs.contains($0)) }
        return kept(left.isEmpty ? all : left)
    }

    /// The chapters the words were typed in.
    public static func trips(_ source: String?) -> [String] {
        ids(source).filter { $0.hasPrefix(tripPrefix) }.map { String($0.dropFirst(tripPrefix.count)) }
    }

    public static func ids(_ source: String?) -> [String] {
        guard let source, !source.isEmpty else { return [] }
        guard source.hasPrefix(prefix) else { return [source] }
        return source.dropFirst(prefix.count).split(separator: ",").map(String.init)
    }

    /// The source without its AI mark; nil for no notes.
    public static func kept(_ ids: some Sequence<String>) -> String? {
        let all = Set(ids).sorted()
        return all.isEmpty ? nil : prefix + all.joined(separator: ",")
    }

    /// The note whose Undo takes the text back.
    public static func undoable(_ source: String?) -> String? {
        source.flatMap { $0.hasPrefix(prefix) ? nil : $0 }
    }

    static func keys(of record: SyncRecord) -> [SyncRecordKey] {
        ids(record.string("sourceNoteID")).filter { !$0.hasPrefix(tripPrefix) }.map { SyncRecordKey(.photoNote, $0) }
    }

    static func trips(of record: SyncRecord) -> [String] { trips(record.string("sourceNoteID")) }

    /// Whether `record` names a source that `other` does not.
    static func names(_ record: SyncRecord, missingIn other: SyncRecord) -> Bool {
        !Set(ids(record.string("sourceNoteID"))).isSubset(of: ids(other.string("sourceNoteID")))
    }

    /// Whether words about a day were typed only in chapters that are not
    /// shared: they leave the zone although it has photos of that day. A
    /// chapter that is not here, and not deleted here, says nothing: it may
    /// not have arrived, or be the other person's, who still has it.
    static func isOfAnotherChapter(_ record: SyncRecord, isShared: (String) -> Bool, isKnown: (String) -> Bool) -> Bool {
        let trips = trips(of: record)
        return (trips.contains(where: isKnown) || ids(record.string("sourceNoteID")).contains(deleted)) && !trips.contains(where: isShared)
    }

    /// `result`, with the source `other` names when `result` names none: the
    /// zone can hold a copy from before its source was named, and up to 1.2.1
    /// an edit on another device cleared it. Other words than AI wrote have
    /// no mark.
    static func keeping(_ other: SyncRecord, in result: SyncRecord) -> SyncRecord {
        guard result.type == .placeNote || result.type == .collectionMemory, result.string("sourceNoteID") == nil,
              let source = other.string("sourceNoteID") else { return result }
        var named = result
        named.setReference("sourceNoteID", other.string("text") == result.string("text") ? source : kept(ids(source)))
        return named
    }
}
