// high-risk: sharing: the only way from a person's own zone to a guest
import Foundation

/// Which chapters one guest has. Lies in the owner's own zone.
public struct GuestChapters: Equatable, Sendable, Codable {
    public struct Entry: Equatable, Sendable, Codable {
        public var isShared: Bool
        public var changedAt: Date
    }

    public private(set) var entries: [String: Entry] = [:]

    public init() {}

    public func has(_ tripID: String) -> Bool { entries[tripID]?.isShared == true }

    public mutating func set(_ tripID: String, shared: Bool, at date: Date) {
        var stamp: Date = SyncRecord.normalizedDate(date)
        if let old = entries[tripID]?.changedAt, stamp <= old { stamp = SyncRecord.normalizedDate(old.addingTimeInterval(0.001)) }
        entries[tripID] = Entry(isShared: shared, changedAt: stamp)
    }

    /// The later choice wins for each chapter; at the same time, "no" wins.
    public mutating func merge(_ other: GuestChapters) {
        for (tripID, theirs) in other.entries {
            guard let mine = entries[tripID] else { entries[tripID] = theirs; continue }
            if theirs.changedAt > mine.changedAt || (theirs.changedAt == mine.changedAt && !theirs.isShared) {
                entries[tripID] = theirs
            }
        }
    }
}

/// The owner's own zone as iCloud confirmed it on this device, never the
/// library: a guest's things and the partner's photos aren't in it.
public struct ConfirmedOwnZone: Sendable {
    public struct Row: Equatable, Sendable {
        public var record: SyncRecord
        public var mark: OnMineMark?

        public init(_ record: SyncRecord, mark: OnMineMark? = nil) {
            self.record = record
            self.mark = mark
        }

        var isMarked: Bool { mark?.fits(record) == true }
    }

    public private(set) var rows: [SyncRecordKey: Row] = [:]
    /// What iCloud said is deleted. A record in neither is not known, which
    /// is never taken for a deletion.
    public private(set) var gone: Set<SyncRecordKey> = []
    /// By guest zone. A zone without an entry waits.
    public var chapters: [String: GuestChapters] = [:]
    /// The zone was lost and is filled again: what is missing says nothing.
    public var isBeingRebuilt = false

    public init() {}

    public mutating func confirm(_ row: Row) {
        rows[row.record.key] = row
        gone.remove(row.record.key)
    }

    public mutating func confirmGone(_ key: SyncRecordKey) {
        rows[key] = nil
        gone.insert(key)
    }
}

/// Everything of the owner's that one guest gets, worked out from the
/// owner's own zone alone.
///
/// Left out by not being listed: texts about a day, chapter or place (most
/// are made by the AI from a photo's words), notes, earlier versions, tags,
/// albums, a photo's own place name (the AI writes it too), stamps, dates,
/// wishes, letters, faces, and every field not copied below.
public struct Projection: Sendable {
    enum Answer: Equatable {
        case goes
        /// Known not to go: the record is here and doesn't qualify, or
        /// iCloud says it is gone.
        case out
        /// This record isn't here and iCloud hasn't said it is gone.
        case unknown(SyncRecordKey)
    }

    public private(set) var records: [GuestName: GuestRecord] = [:]
    /// Places that a photo names and that are neither here nor known gone.
    private(set) var missingPlaces: Set<SyncRecordKey> = []
    let own: ConfirmedOwnZone
    let shared: GuestChapters
    private let accounts: SyncAccountMap
    private let naming: GuestNaming
    private var answers: [SyncRecordKey: Answer] = [:]

    /// Nil while the zone has to wait: its chapters aren't known, or the own
    /// zone is being filled again.
    public init?(of own: ConfirmedOwnZone, for zone: String, accounts: SyncAccountMap, naming: GuestNaming) {
        guard !own.isBeingRebuilt, let shared = own.chapters[zone] else { return nil }
        self.own = own
        self.shared = shared
        self.accounts = accounts
        self.naming = naming
        for row in own.rows.values where answer(for: row.record.key) == .goes {
            guard let content = content(of: row.record) else { answers[row.record.key] = .out; continue }
            add(row.record.key, content)
            if row.record.type == .mediaItem {
                add(SyncRecordKey(.previewAsset, row.record.id), .picture(photo: naming.name(row.record.key)))
                addPlaces(from: row.record.string("placeID"))
            }
        }
    }

    private mutating func add(_ key: SyncRecordKey, _ content: GuestContent) {
        let name: GuestName = naming.name(key)
        records[name] = GuestRecord(name: name, content: content, made: nil)
    }

    /// A photo's place with the places it lies in.
    private mutating func addPlaces(from id: String?) {
        var next = id
        while let id = next {
            let key = SyncRecordKey(.place, id)
            guard records[naming.name(key)] == nil else { return }
            guard let place = own.rows[key]?.record else {
                if !own.gone.contains(key) { missingPlaces.insert(key) }
                return
            }
            add(key, .place(
                name: place.string("name") ?? "", kind: place.string("kindRaw"),
                latitude: place.double("latitude"), longitude: place.double("longitude"),
                parent: placeName(place.string("parentID"))
            ))
            next = place.string("parentID")
        }
    }

    private func placeName(_ id: String?) -> GuestName? {
        guard let id, own.rows[SyncRecordKey(.place, id)] != nil else { return nil }
        return naming.name(SyncRecordKey(.place, id))
    }

    // MARK: What goes

    /// Whether a record qualifies. Walks up a chain of replies without
    /// recursion, however long it is.
    mutating func answer(for key: SyncRecordKey) -> Answer {
        var chain: [SyncRecordKey] = []
        var walked = Set<SyncRecordKey>()
        var result: Answer = .goes
        var next: SyncRecordKey? = key
        while let key = next {
            if let known = answers[key] { result = known; break }
            // Replies that answer each other in a circle.
            guard walked.insert(key).inserted else { result = .out; break }
            chain.append(key)
            next = nil
            guard let row = own.rows[key] else {
                result = own.gone.contains(key) ? .out : .unknown(key)
                break
            }
            guard qualifies(row) else { result = .out; break }
            if key.type == .comment, let parent = row.record.string("parentCommentID") {
                result = answerAbove(row.record)
                if result == .goes { next = SyncRecordKey(.comment, parent) }
            } else {
                result = answerAbove(row.record)
            }
        }
        // What the last one says holds for all that hang on it.
        for key in chain { answers[key] = result }
        return result
    }

    /// The record alone, before what it hangs on.
    private func qualifies(_ row: ConfirmedOwnZone.Row) -> Bool {
        let record: SyncRecord = row.record
        switch record.type {
        case .trip:
            return shared.has(record.id)
        case .mediaItem:
            return accounts.isOwnPhoto(record) && record["deletedAt"] == nil
        case .memory:
            // To be opened together with the partner.
            return accounts.wrote(record) && row.isMarked && says(record) && record.bool("sealedUntilBothWritten") != true
        case .comment:
            return accounts.wrote(record) && row.isMarked && says(record)
        case .voiceMemory:
            return accounts.wrote(record) && row.isMarked && record["audio"]?.kind == .asset
        case .favorite:
            return accounts.wrote(record) && row.isMarked && record.bool("isFavorite") == true
        default:
            return false
        }
    }

    private func says(_ record: SyncRecord) -> Bool { record.string("text")?.isEmpty == false }

    /// What the record hangs on: its chapter, photo or memory.
    private func answerAbove(_ record: SyncRecord) -> Answer {
        var record = record
        while record.type != .trip {
            guard let key = record.anchorKeys().first else { return .out }
            // Not shared is an answer also when the chapter isn't here.
            if key.type == .trip, !shared.has(key.id) { return .out }
            guard let row = own.rows[key] else { return own.gone.contains(key) ? .out : .unknown(key) }
            guard qualifies(row) else { return .out }
            record = row.record
        }
        return .goes
    }

    private func content(of record: SyncRecord) -> GuestContent? {
        func name(_ type: SyncRecordType, _ field: String) -> GuestName? {
            record.string(field).map { naming.name(SyncRecordKey(type, $0)) }
        }
        switch record.type {
        case .trip:
            return .chapter(name: record.string("overrideName") ?? record.string("name") ?? "", start: record.date("startDate"), end: record.date("endDate"))
        case .mediaItem:
            guard let chapter = name(.trip, "tripID") else { return nil }
            var photo = GuestPhoto(chapter: chapter, takenAt: record.date("userCorrectedCaptureDateUTC") ?? record.date("captureDate"))
            photo.place = placeName(record.string("placeID"))
            photo.kind = record.string("kindRaw")
            photo.dayKey = record.string("localDayKey")
            photo.timeZone = record.string("timeZoneIdentifier")
            photo.latitude = record.double("latitude")
            photo.longitude = record.double("longitude")
            photo.width = record.int("width")
            photo.height = record.int("height")
            photo.duration = record.double("duration")
            return .photo(photo)
        case .memory:
            guard let photo = name(.mediaItem, "mediaID"), let text = record.string("text") else { return nil }
            return .words(photo: photo, text: text, writtenAt: record.date("createdAt"))
        case .comment:
            guard let words = name(.memory, "memoryID"), let text = record.string("text") else { return nil }
            return .reply(words: words, parent: name(.comment, "parentCommentID"), text: text, writtenAt: record.date("createdAt"))
        case .favorite:
            return name(.mediaItem, "mediaID").map { .heart(photo: $0, at: record.date("changedAt")) }
        case .voiceMemory:
            guard let photo = name(.mediaItem, "mediaID"), case .asset(let audio)? = record["audio"] else { return nil }
            return .voice(photo: photo, GuestVoice(
                audio: audio, seconds: record.double("durationSeconds"), waveform: record.data("waveformBins"),
                transcript: record.string("transcript"), locale: record.string("transcriptLocale"), recordedAt: record.date("createdAt")
            ))
        default:
            return nil
        }
    }

    // MARK: For the store

    /// Changes when the record, something it hangs on or the choice to share
    /// its chapter does.
    func version(of key: SyncRecordKey) -> String {
        var parts: [String] = []
        var next: SyncRecordKey? = key.type == .previewAsset ? SyncRecordKey(.mediaItem, key.id) : key
        while let key = next, let row = own.rows[key] {
            parts.append(row.record.digest + (row.mark?.digest ?? "-"))
            if key.type == .trip { parts.append(String(shared.entries[key.id]?.changedAt.timeIntervalSince1970 ?? 0)) }
            next = row.record.anchorKeys().first
        }
        return SyncDigest.hex(parts.joined(separator: " "))
    }
}
