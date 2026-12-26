// high-risk: sharing: whom this person's own words rest on, as the device noted that they were written on
import Foundation

/// Everybody but this person whom something of theirs rests on: whose copy of
/// the photo, whose words it answers, whose photo the note it was made from
/// was on. The device it is written on notes that when it is saved. Others are
/// told through this person's own zone alone (``SyncSchema/restsOnField``) and
/// never work it out.
///
/// Most things name what they are on once and for good. Two kinds do not:
/// - **Texts that grow** (``grows(_:)``). Theirs is one state for the record,
///   whatever it says now: joined, never lowered by an edit, a new name or an
///   earlier version. They go to no guest at all (``GuestZoneView``); it only
///   says whether today's partner may have them.
/// - **What comes off and is put on anew** (``isPutOn(_:)``). The copy it was
///   put on last counts.
struct WordMark: Codable, Equatable {
    var on = Set<String>()
    /// False while in doubt.
    var isSure = true
    /// The words of a text that grows were not those of the own zone while
    /// they were in doubt. Nothing there can say any more what is under them.
    var isStuck: Bool?
    /// This person's own things in doubt that it rests on: it is no more in
    /// doubt than they are.
    var over = Set<SyncRecordKey>()
    /// Of a text that grows, the note it was last made from; of an earlier
    /// version, what it is a version of.
    var source: String?
    /// When a heart or a tag was put on: the record's own date.
    var put: Int64?
    /// What the own zone's record says, nil for nothing.
    var inOwnZone: String?

    var isKnown: Bool { isSure && over.isEmpty }

    /// Of places, tags and albums, dates and wishes only the maker counts.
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
    static func grows(_ type: SyncRecordType) -> Bool { type == .placeNote || type == .collectionMemory }
    static func isPutOn(_ type: SyncRecordType) -> Bool { [.favorite, .mediaTag, .userGroupItem].contains(type) }

    static func stamp(_ record: SyncRecord) -> Int64? {
        isPutOn(record.type) ? record.stamp.map { Int64((SyncRecord.normalizedDate($0).timeIntervalSince1970 * 1000).rounded()) } ?? 0 : nil
    }

    static func source(_ record: SyncRecord) -> String? {
        record.type == .memoryRevision ? record.string("memoryID") : grows(record.type) ? record.string("sourceNoteID") : nil
    }

    // MARK: In the own zone

    private struct Wire: Codable {
        var on: [String], put: Int64?, unsure: Bool?
    }

    /// In doubt, a text that grows says so. Of all else any mark that is there is right.
    func wire(for record: SyncRecord) -> String? {
        guard isKnown || Self.grows(record.type) else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(Wire(on: on.sorted(), put: put, unsure: isKnown ? nil : true))).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Where a version of the record came from that this device did not write.
    enum Origin { case ownZone(format: Int), partner, guest }

    /// Takes it in, with the mark it came with. `here`: the library's record.
    mutating func take(_ record: SyncRecord, _ wire: String?, from origin: Origin, here: SyncRecord?, isNew: Bool) {
        var found = wire.flatMap { try? JSONDecoder().decode(Wire.self, from: Data($0.utf8)) }
        if case .ownZone = origin { inOwnZone = found == nil ? nil : wire }
        var isNew = isNew
        if let stamp = Self.stamp(record) {
            // A version that knows no marks put it on anew, and left the old mark.
            if found?.put != stamp { found = nil }
            if !isNew, let put, put > stamp { return }
            // Put on anew elsewhere: what was known is of the one before.
            if isNew || put != stamp { self = WordMark(inOwnZone: inOwnZone); isNew = true }
            put = stamp
        }
        if Self.grows(record.type) { source = record.string("sourceNoteID") } else if isNew { source = Self.source(record) }
        let isSame = here.map { $0.string("text") == record.string("text") } ?? true
        if let found {
            on = on.subtracting([BroughtByOthers.old]).union(found.on)
            if found.unsure == true { isSure = false } else { settle(record, isSame) }
            return
        }
        // Without a mark: no version of the app that knows none ever had
        // anything of a guest's. This one writes a newer format wherever there
        // may be something (``SyncFormat/guests``).
        var isFree = false
        switch origin {
        case .ownZone(let format): isFree = format < SyncFormat.guests
        case .partner: isFree = isNew
        case .guest: break
        }
        if isFree {
            if isNew || !isKnown { on.insert(BroughtByOthers.old) }
            settle(record, isSame)
        } else if isNew { isSure = false }
    }

    private mutating func settle(_ record: SyncRecord, _ isSame: Bool) {
        guard !isKnown else { return }
        if Self.grows(record.type), !isSame { isStuck = true }
        if isStuck != true { (isSure, over) = (true, []) }
    }
}
