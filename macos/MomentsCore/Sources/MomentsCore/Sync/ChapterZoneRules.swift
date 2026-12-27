// high-risk: sharing: what of a chapter may go to friends, and what one pass changes in its zone
import Foundation

/// The zone of one chapter shared with friends, `moments-chapter-<uuid>-<digest>`,
/// in its owner's private database. The digest says to the owner's devices which
/// chapter it is, where no friend can change it.
public enum ChapterZone {
    public static let prefix = "moments-chapter-"

    public static func newName(for chapterID: String) -> String { name(UUID().uuidString.lowercased(), chapterID) }
    static func isName(_ zoneName: String, of chapterID: String) -> Bool {
        isName(zoneName) && zoneName == name(String(zoneName.dropFirst(prefix.count).prefix(36)), chapterID)
    }
    private static func name(_ random: String, _ chapterID: String) -> String {
        prefix + random + "-" + recordName(.trip, chapterID, in: random).dropFirst(SyncRecordType.trip.rawValue.count + 1).prefix(32)
    }

    public static func isName(_ zoneName: String) -> Bool { zoneName.hasPrefix(prefix) }

    /// The record's name in this zone. A library ID can hold an Apple Photos
    /// identifier, a file's checksum or a place, so it never goes out, and one
    /// photo in two chapters has two names. A preview is named as its photo.
    public static func recordName(_ type: SyncRecordType, _ id: String, in zoneName: String) -> String {
        let kind: SyncRecordType = type == .previewAsset ? .mediaItem : type
        let digest = OwnZoneRecordName.sha256(Data([zoneName, kind.rawValue, id].joined(separator: "\u{1E}").utf8))
        return type.rawValue + "-" + digest.map { String($0 >> 4, radix: 16) + String($0 & 15, radix: 16) }.joined()
    }

    static func preview(ofPhoto name: String) -> String {
        SyncRecordType.previewAsset.rawValue + name.dropFirst(SyncRecordType.mediaItem.rawValue.count)
    }
}

/// The one way out of the library into a chapter's zone.
public enum ChapterAllowList {
    /// Everything that may ever be written; a type that is not here never goes.
    public static let fields: [SyncRecordType: Set<String>] = [
        .trip: ["name", "updatedAt"],
        .mediaItem: ["captureDate", "localTimeZoneOffsetMinutes", "latitude", "longitude", "updatedAt", "deletedAt"],
        .previewAsset: ["mediaID", "preview", "updatedAt"],
        .memory: ["mediaID", "text", "createdAt", "updatedAt"],
        .collectionMemory: ["text", "createdAt", "updatedAt"]
    ]

    /// A photo of this person's own, in this chapter and not deleted. Somebody
    /// else's daily photo saved into a chapter counts as one's own in the
    /// library; only its source says whose it is.
    static func photo(_ record: SyncRecord, chapterID: String) -> [String: SyncValue]? {
        guard record.type == .mediaItem, record.string("ownerAccountID") == SyncAccountMap.localAlias,
              (record.string("dailySourceJSON") ?? "").isEmpty,
              record.fields["deletedAt"] == nil, record.string("tripID") == chapterID else { return nil }
        var out = record.fields.filter { ["localTimeZoneOffsetMinutes", "latitude", "longitude", "updatedAt"].contains($0.key) }
        out["captureDate"] = record.fields["userCorrectedCaptureDateUTC"] ?? record.fields["captureDate"]
        return out
    }

    /// Words this person typed on a photo or on the chapter itself. Not: words
    /// to be opened together, and a chapter's text that AI made from a note,
    /// rewritten or not (``SourceNotes``).
    static func words(_ record: SyncRecord, chapterID: String, zoneName: String) -> [String: SyncValue]? {
        guard record.string("authorAccountID") == SyncAccountMap.localAlias, let text = record.string("text"),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var out = record.fields.filter { ["text", "createdAt", "updatedAt"].contains($0.key) }
        switch record.type {
        case .memory:
            guard record.fields["sealedUntilBothWritten"] != .bool(true), let photo = record.string("mediaID") else { return nil }
            out["mediaID"] = .reference(ChapterZone.recordName(.mediaItem, photo, in: zoneName))
        case .collectionMemory:
            guard record.string("scopeRaw") == "trip", record.string("scopeKey") == chapterID,
                  record.string("sourceNoteID") == nil else { return nil }
        default:
            return nil
        }
        return out
    }
}

/// One record as the zone holds it. Who made it and who changed it last are
/// what iCloud says, never a field: everybody in the chapter can write fields.
public struct ChapterZoneRecord: Equatable, Sendable {
    public var name: String
    /// Nil for a type a chapter does not have: a friend can make any record,
    /// also under a name of mine, where it has to give way.
    public var type: SyncRecordType?
    public var fields: [String: SyncValue]
    public var isMadeByMe: Bool
    public var isLastChangedByMe: Bool
    /// The server's bookkeeping, so that a save fails if it changed since.
    public var systemFields: Data?

    public init(
        name: String, type: SyncRecordType?, fields: [String: SyncValue],
        isMadeByMe: Bool, isLastChangedByMe: Bool, systemFields: Data? = nil
    ) {
        self.name = name
        self.type = type
        self.fields = fields
        self.isMadeByMe = isMadeByMe
        self.isLastChangedByMe = isLastChangedByMe
        self.systemFields = systemFields
    }

    var isAltered: Bool { isMadeByMe && !isLastChangedByMe }
    /// A photo that was taken out leaves this mark, another one each time, and
    /// nothing else. It is only ever compared for being the same: two devices'
    /// clocks say nothing about what came first.
    var mark: Date? { type == .mediaItem ? fields["deletedAt"]?.dateValue : nil }

    var normalized: ChapterZoneRecord {
        var copy = self
        copy.fields = fields.mapValues { if case .date(let date) = $0 { .date(SyncRecord.normalizedDate(date)) } else { $0 } }
        return copy
    }
}

public enum ChapterZoneWrite: Equatable, Sendable {
    /// Replaces every field: what `fields` does not hold is cleared. For a
    /// preview, `photoID` says whose file goes along.
    case save(name: String, type: SyncRecordType, fields: [String: SyncValue], photoID: String?, systemFields: Data?)
    /// iCloud does not check a deletion against what was read, so nothing that
    /// another device may have changed meanwhile is deleted for good by it: my
    /// photos never, and words come back from the library.
    case delete(name: String)

    var name: String { switch self { case .save(let name, _, _, _, _), .delete(let name): name } }
}

/// A photo the person put into a shared chapter or took out by hand. Only this
/// ever adds a photo to a zone.
public struct ChapterAct: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case add, takeOut }
    public var kind: Kind
    public var photoID: String
    public var at: Date
    public var number: Int
    /// For an add: the photo's marks this device knew of. If the zone has
    /// another one by then, somebody took the photo out meanwhile.
    public var sawMarks: [Date] = []
}

/// The library as it was at one moment.
public struct ChapterLibraryCopy: Sendable {
    /// All trips, photos and words, nothing left out.
    public var records: [SyncRecord]
    /// Records that may not go to friends yet: words somebody is still writing
    /// (``UnfinishedWords/holds(_:now:)``), and whatever this person's own zone
    /// has not confirmed in this version.
    public var notYet: Set<SyncRecordKey>
    /// What was changed or deleted here and the own zone has not confirmed, in
    /// the version it still has. Another device may still send that to friends.
    public var stillInOwnZone: [SyncRecord]
    /// Chapters the person deleted by hand on this device, and only those: their
    /// zones go, with what friends wrote. Not one that went by merging, undoing,
    /// regrouping or a restore, nor one that another device, or an own zone that
    /// was emptied, took away: iCloud does not say why, so that is only missing
    /// here. Kept until the chapter is in the library again.
    public var deletedChapters: Set<String>

    public init(records: [SyncRecord], notYet: Set<SyncRecordKey>, stillInOwnZone: [SyncRecord], deletedChapters: Set<String>) {
        self.records = records
        self.notYet = notYet
        self.stillInOwnZone = stillInOwnZone
        self.deletedChapters = deletedChapters
    }

    func hasChapter(_ id: String) -> Bool { records.contains { $0.type == .trip && $0.id == id } }
}

/// What one pass writes into one zone: worked out from the zone as it was
/// just read, the library and the acts, and from nothing else.
///
/// Nothing goes to friends before the person's own zone has it, and the
/// library is copied after the chapter's zone and then the own zone were read
/// to their ends. So the library is never older than the chapter: what it does
/// not allow leaves, and what differs is sent. No two times are compared.
///
/// Words need no act: the person's own words on a photo in the zone, and on
/// the chapter, are in the zone once they are finished, and nothing else is.
struct ChapterPlan {
    /// Each inner list succeeds or fails as one. What leaves is sent first and
    /// by itself, then small changes, then new photos with their words, so
    /// that a full iCloud never keeps anything in.
    private(set) var removals: [[ChapterZoneWrite]] = []
    private(set) var updates: [[ChapterZoneWrite]] = []
    private(set) var additions: [[ChapterZoneWrite]] = []
    /// Acts that are settled once `removals`, or everything, is confirmed.
    private(set) var settledByRemovals: Set<Int> = []
    private(set) var settled: Set<Int> = []
    /// Adds that end before anything is sent: see ``planPhotos``.
    private(set) var refused: Set<Int> = []
    /// Records somebody else changed or deleted, put right now.
    private(set) var altered = 0
    /// The photos of settled adds that did not come in: taken out meanwhile, or
    /// no longer in the chapter.
    private(set) var notAdded: Set<String> = []
    /// The marks in the zone after this.
    var marks: [String: Date] { zone.compactMapValues(\.mark) }

    private let zoneName: String
    private let now: Date
    private let firstUnseen: Int
    private var zone: [String: ChapterZoneRecord]

    /// `title` is the name this device's person gave it and iCloud does not have
    /// yet; nil leaves it alone, also if a friend changed it: this device may
    /// not know the newest name.
    /// `library` is nil while this person's own zone was not read to its end:
    /// then things only leave. `library` was read after every act below
    /// `firstUnseen` was noted; an add from there on waits for the next pass.
    init(
        zoneName: String, chapterID: String, title: String?, acts: [ChapterAct], firstUnseen: Int = .max,
        zone records: [ChapterZoneRecord], library: ChapterLibraryCopy?, previews: [String: SyncAssetRef], now: Date
    ) {
        self.zoneName = zoneName
        self.now = SyncRecord.normalizedDate(now)
        self.firstUnseen = firstUnseen
        zone = Dictionary(records.map { ($0.name, $0.normalized) }, uniquingKeysWith: { first, _ in first })
        // The last thing done to a photo on this device is what counts.
        var last: [String: ChapterAct] = [:]
        for act in acts.sorted(by: { $0.number < $1.number }) { last[act.photoID] = act }
        if library != nil, let title { planTitle(title, chapterID: chapterID) }
        var known: [String: SyncRecord] = [:]
        for record in (library?.records ?? []).map(\.normalized) where [.mediaItem, .memory, .collectionMemory].contains(record.type) {
            known[ChapterZone.recordName(record.type, record.id, in: zoneName)] = record
        }
        let notYet = Set((library?.notYet ?? []).map { ChapterZone.recordName($0.type, $0.id, in: zoneName) })
        let live = planPhotos(last, known: known, notYet: notYet, isRead: library != nil, chapterID: chapterID, previews: previews)
        planWords(known, notYet: notYet, isRead: library != nil, chapterID: chapterID, live: live.names, added: live.added)
        settledByRemovals = Self.numbers(settledByRemovals, last, acts)
        settled = Self.numbers(settled, last, acts)
        refused = Self.numbers(refused, last, acts)
    }

    /// Older acts on the same photo are settled with its last one.
    private static func numbers(_ settled: Set<Int>, _ last: [String: ChapterAct], _ acts: [ChapterAct]) -> Set<Int> {
        Set(acts.filter { act in last[act.photoID].map { settled.contains($0.number) } ?? false }.map(\.number))
    }

    // MARK: Writing

    private mutating func save(_ name: String, _ type: SyncRecordType, _ fields: [String: SyncValue], photoID: String? = nil) -> ChapterZoneWrite {
        let allowed: Set<String> = ChapterAllowList.fields[type] ?? []
        let clean = fields.filter { allowed.contains($0.key) }
        let before = zone[name]
        zone[name] = ChapterZoneRecord(name: name, type: type, fields: clean, isMadeByMe: true, isLastChangedByMe: true, systemFields: before?.systemFields)
        return .save(name: name, type: type, fields: clean, photoID: photoID, systemFields: before?.systemFields)
    }

    private mutating func delete(_ names: String...) {
        let there = names.filter { zone.removeValue(forKey: $0) != nil }
        if !there.isEmpty { removals.append(there.map { .delete(name: $0) }) }
    }

    /// Takes a photo out and leaves a mark that is not the one before.
    private mutating func takeOut(_ name: String, mark: Date) {
        let new = zone[name]?.mark == mark ? mark.addingTimeInterval(0.001) : mark
        var group = [save(name, .mediaItem, ["deletedAt": .date(SyncRecord.normalizedDate(new))])]
        let preview = ChapterZone.preview(ofPhoto: name)
        if zone.removeValue(forKey: preview) != nil { group.append(.delete(name: preview)) }
        removals.append(group)
    }

    /// A record somebody else made under a name of mine goes first; what was
    /// to be written there waits for the next pass.
    private mutating func isTaken(_ name: String) -> Bool {
        guard let record = zone[name], !record.isMadeByMe else { return false }
        delete(name)
        return true
    }

    // MARK: The three kinds of content

    private mutating func planTitle(_ title: String, chapterID: String) {
        let name = ChapterZone.recordName(.trip, chapterID, in: zoneName)
        _ = isTaken(name)
        if let there = zone[name], !there.isAltered, there.fields["name"] == .string(title) { return }
        updates.append([save(name, .trip, ["name": .string(title), "updatedAt": .date(now)])])
    }

    private mutating func planPhotos(
        _ acts: [String: ChapterAct], known: [String: SyncRecord], notYet: Set<String>, isRead: Bool, chapterID: String, previews: [String: SyncAssetRef]
    ) -> (names: Set<String>, added: Set<String>) {
        var wishes: [String: ChapterAct] = [:]
        for act in acts.values { wishes[ChapterZone.recordName(.mediaItem, act.photoID, in: zoneName)] = act }
        var names = Set(wishes.keys)
        for record in zone.values where record.isMadeByMe {
            if record.type == .mediaItem { names.insert(record.name) }
            if record.type == .previewAsset {
                names.insert(SyncRecordType.mediaItem.rawValue + record.name.dropFirst(SyncRecordType.previewAsset.rawValue.count))
            }
        }
        var added = Set<String>()
        for name in names.sorted() {
            let wish = wishes[name]
            // Added while the library was being read: all about it waits.
            if let wish, wish.kind == .add, wish.number >= firstUnseen { continue }
            let previewName = ChapterZone.preview(ofPhoto: name)
            if isTaken(name) {
                delete(previewName)
                // The deletion could hit a mark another device wrote meanwhile:
                // no add of this device may be left that would not see it.
                if let wish, wish.kind == .add {
                    refused.insert(wish.number)
                    notAdded.insert(name)
                }
                continue
            }
            _ = isTaken(previewName)
            let record = zone[name], picture = zone[previewName]
            if let wish, wish.kind == .takeOut {
                // Marked even if it is not there, or out already: another
                // device's add may still be on its way.
                if record?.isAltered != false || picture != nil || record?.mark != wish.at { takeOut(name, mark: wish.at) }
                settledByRemovals.insert(wish.number)
                continue
            }
            let isLive = record.map { $0.mark == nil } ?? false
            // Changed or half deleted by somebody else. Put back only by a hand
            // that added it.
            let isBroken = record?.isAltered == true || picture?.isAltered == true || isLive != (picture != nil)
            if isBroken { altered += 1 }
            if isBroken, record == nil { delete(previewName) }
            if isBroken, record?.mark != nil || (isLive && wish == nil) { takeOut(name, mark: now) }
            guard isRead, zone[name]?.mark == nil || wish != nil else { continue }
            let content = known[name].flatMap { ChapterAllowList.photo($0, chapterID: chapterID) }
            if let record, isLive, content == nil || !isBroken {
                if let wish { settled.insert(wish.number) }
                if let content {
                    if content != record.fields, !notYet.contains(name) { updates.append([save(name, .mediaItem, content)]) }
                } else {
                    takeOut(name, mark: now)
                    if wish != nil { notAdded.insert(name) }
                }
                continue
            }
            guard let wish else { continue }
            guard let content, zone[name]?.mark.map(wish.sawMarks.contains) ?? true else {
                settled.insert(wish.number)
                notAdded.insert(name)
                continue
            }
            guard !notYet.contains(name), let preview = previews[wish.photoID] else { continue }
            settled.insert(wish.number)
            let fields: [String: SyncValue] = ["mediaID": .reference(name), "preview": .asset(preview), "updatedAt": .date(now)]
            additions.append([save(name, .mediaItem, content), save(previewName, .previewAsset, fields, photoID: wish.photoID)])
            added.insert(name)
        }
        return (Set(zone.values.filter { $0.type == .mediaItem && $0.isMadeByMe && $0.mark == nil }.map(\.name)), added)
    }

    private mutating func planWords(
        _ known: [String: SyncRecord], notYet: Set<String>, isRead: Bool, chapterID: String, live: Set<String>, added: Set<String>
    ) {
        let words = zone.values.filter { ($0.type == .memory || $0.type == .collectionMemory) && $0.isMadeByMe }.map(\.name)
        for name in Set(words).union(known.filter { $0.value.type != .mediaItem }.keys).sorted() {
            if isTaken(name) { continue }
            let record = zone[name]
            guard isRead else {
                if let record, record.type == .memory, !live.contains(record.fields["mediaID"]?.stringValue ?? "") { delete(name) }
                continue
            }
            if record?.isAltered == true { altered += 1 }
            let mine = known[name]
            guard let mine, let content = ChapterAllowList.words(mine, chapterID: chapterID, zoneName: zoneName),
                  content["mediaID"]?.stringValue.map(live.contains) ?? true else {
                delete(name)
                continue
            }
            if notYet.contains(name) || (record?.isAltered == false && record?.fields == content) { continue }
            let group = [save(name, mine.type, content)]
            if let photo = content["mediaID"]?.stringValue, added.contains(photo) { additions.append(group) } else { updates.append(group) }
        }
    }
}
