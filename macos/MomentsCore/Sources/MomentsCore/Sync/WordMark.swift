// high-risk: sharing: whom this person's own words rest on, as the device noted that they were written on
import Foundation

/// Everybody but this person whom something of theirs rests on: whose copy of
/// the photo, whose words it answers, whose photo the note it was made from
/// was on. The device it is written on notes that when it is saved. Others are
/// told through this person's own zone alone (``SyncSchema/restsOnField``) and
/// never work it out: without a mark it is in doubt, and goes to nobody new.
struct WordMark: Codable, Equatable {
    var on = Set<String>()
    /// False while in doubt: it came without a mark, or was here before marks were.
    var isSure = true
    /// Of what an edit can put on something new: the edits this holds for, and
    /// those that came without a mark. A version of the app that knows no
    /// marks can edit words, and leave a mark that is too short.
    var edits = Set<Int64>(), unknownEdits = Set<Int64>()
    /// Edits made here to words that may hold one of ``unknownEdits``: what
    /// they add is known. And by person the edits their zone has had: those
    /// are no news to them, whatever they rest on.
    var written = Set<Int64>(), had: [String: Set<Int64>] = [:]
    /// This person's own things in doubt that it rests on: it is no more in
    /// doubt than they are.
    var over = Set<SyncRecordKey>()
    /// What the own zone's record says, nil for none.
    var inOwnZone: Set<String>?

    /// The own zone has less than is known here.
    func isOwed(for record: SyncRecord) -> Bool { holds(for: record) && inOwnZone != on }

    func holds(for record: SyncRecord) -> Bool {
        isSure && over.isEmpty && (!Self.followsEdits(record.type) || edits.contains(Self.edit(record)))
    }

    /// In doubt, and yet nothing in it is new to a person whose zone has `there`.
    func isKnown(_ record: SyncRecord, to person: String, whoHas there: SyncRecord) -> Bool {
        guard Self.followsEdits(record.type) else { return true }
        let edit = Self.edit(record), theirs = had[person, default: []].union([Self.edit(there)])
        return (written.contains(edit) || edits.contains(edit) || theirs.contains(edit)) && unknownEdits.isSubset(of: theirs)
    }

    /// Words are on what they were first written on, whatever is there when
    /// they are changed. A heart or a tag can be taken off and put on anew.
    static func isWrittenOnce(_ type: SyncRecordType) -> Bool { !followsEdits(type) && ![.favorite, .mediaTag, .userGroupItem].contains(type) }

    /// Types whose records rest on something. Of places, tags and albums,
    /// dates and wishes only the maker counts.
    static func isMarked(_ type: SyncRecordType) -> Bool {
        switch type {
        case .memory, .memoryRevision, .mediaTag, .favorite, .placeOverride, .userGroupItem, .photoNote, .placeNote,
             .collectionMemory, .comment, .memoryStamp, .timeCapsule, .voiceMemory: return true
        case .place, .tag, .trip, .mediaItem, .previewAsset, .userGroup, .person, .peopleGroup, .knownPlaceBook, .faceObservation,
             .circleMeta, .dailyMoment, .dailyReply, .dailyReaction, .milestoneDate, .wishlistPlace: return false
        }
    }

    /// A description of a place or a chapter grows from note to note. All else
    /// names what it is on once and for good (a test walks the schema).
    static func followsEdits(_ type: SyncRecordType) -> Bool { type == .placeNote || type == .collectionMemory }

    /// Only ever compared for being the same: clocks differ.
    static func edit(_ record: SyncRecord) -> Int64 {
        record.stamp.map { Int64((SyncRecord.normalizedDate($0).timeIntervalSince1970 * 1000).rounded()) } ?? 0
    }

    // MARK: In the own zone

    private struct Wire: Codable {
        var on: [String], edit: Int64?
    }

    private static func read(_ wire: String?) -> Wire? { wire.flatMap { try? JSONDecoder().decode(Wire.self, from: Data($0.utf8)) } }
    static func people(in wire: String?) -> Set<String>? { read(wire).map { Set($0.on) } }

    func wire(for record: SyncRecord) -> String? {
        guard holds(for: record) else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(Wire(on: on.sorted(), edit: Self.followsEdits(record.type) ? Self.edit(record) : nil))).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Takes in a version of the record that this device did not write, with
    /// the mark it came with. Marks are joined, never shortened.
    mutating func take(_ record: SyncRecord, _ wire: String?, fromOwnZone: Bool, from person: String? = nil) {
        let found = Self.read(wire)
        if fromOwnZone { inOwnZone = found.map { Set($0.on) } }
        if let found {
            on.formUnion(found.on)
            (isSure, over) = (true, [])
            if let edit = found.edit { edits.insert(edit) }
        }
        if Self.followsEdits(record.type), !edits.contains(Self.edit(record)), !written.contains(Self.edit(record)) { unknownEdits.insert(Self.edit(record)) }
        unknownEdits.subtract(edits)
        if let person, Self.followsEdits(record.type) { had[person, default: []].insert(Self.edit(record)) }
    }
}
