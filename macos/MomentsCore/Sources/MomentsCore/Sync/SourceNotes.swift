// high-risk: sharing: which photo notes and chapters a text comes from, so who may read it
import Foundation

/// What `sourceNoteID` of a text about a day, a place or a chapter holds: the
/// photo note AI made it from, or, once that note can't take the text back
/// (the person rewrote it, or it has words of several notes), `kept:` and the
/// IDs of all its notes. Words typed about a day name the chapter they were
/// typed in the same way, as `kept:trip:` and its ID. The source says who may
/// read the text (``SharingScopeResolver/waitsForItsSource``), so it outlives
/// the AI mark.
///
/// **Names only add up.** Each entry says where words came from, and never
/// goes. When that chapter became part of another one, was split or deleted,
/// the entry says where its words are now and counts the change:
/// `2*trip:a>trip:b`, `2*trip:a>deleted`, and `3*trip:a` once that was undone.
/// Two copies of a text meet entry by entry: the higher count wins, and with
/// the same count both places stay. So it needs no common version and no
/// times, and the order in which copies meet does not matter. (A state-based
/// set as in "causal-length sets", Yu and Rostad, 2020.)
/// Anything here that makes a source from another one keeps all its entries:
/// never build one from ``ids(_:)`` alone.
public enum SourceNotes {
    private static let prefix = "kept:"
    private static let tripPrefix = "trip:"
    /// In place of a chapter its owner deleted.
    private static let deleted = "deleted"
    /// Signs an entry is written with; no ID in one may have them.
    private static let signs = CharacterSet(charactersIn: ",*>|~")

    /// For words that may come from a photo nobody can name any more: no note
    /// has this ID, so the partner gets nothing of them.
    public static let unknown = "kept:unknown"

    /// Where the words of one origin are now, and how often that changed.
    private struct Place: Equatable {
        var count = 1
        var names: Set<String>
    }

    // MARK: Reading

    /// The notes and chapters the text's words belong to now.
    public static func ids(_ source: String?) -> [String] {
        Set(entries(source).values.flatMap(\.names)).sorted()
    }

    /// The chapters the words were typed in.
    public static func trips(_ source: String?) -> [String] {
        ids(source).filter { $0.hasPrefix(tripPrefix) }.map { String($0.dropFirst(tripPrefix.count)) }
    }

    /// The note whose Undo takes the text back.
    public static func undoable(_ source: String?) -> String? {
        source.flatMap { $0.hasPrefix(prefix) ? nil : $0 }
    }

    /// Whether both name the same notes and chapters, and neither has an AI
    /// mark, whatever happened to those chapters before.
    public static func nameTheSame(_ a: String?, _ b: String?) -> Bool {
        undoable(a) == nil && undoable(b) == nil && ids(a) == ids(b)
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

    // MARK: Changing

    /// For words typed about a day in these chapters' pages: the partner gets
    /// them only while all of the chapters are shared.
    public static func chapters(_ tripIDs: some Sequence<String>) -> String {
        let ids = Array(tripIDs)
        return ids.allSatisfy(isID) ? kept(ids.map { tripPrefix + $0 }) ?? unknown : unknown
    }

    /// The source without its AI mark; nil for no notes.
    public static func kept(_ ids: some Sequence<String>) -> String? { adding(ids, to: nil) }

    /// The same source without its AI mark.
    public static func withoutMark(_ source: String?) -> String? { encoded(entries(source)) }

    /// `source` with these notes and chapters too, without an AI mark. Words
    /// of a chapter get an entry of their own beside words that only moved
    /// there: those may move back.
    public static func adding(_ names: some Sequence<String>, to source: String?) -> String? {
        var all = entries(source)
        for name in names {
            var origin = name, copy = 1
            while let place = all[origin], place.names != [name] {
                copy += 1
                origin = "\(name)~\(copy)"
            }
            if all[origin] == nil { all[origin] = Place(names: [name]) }
        }
        return encoded(all)
    }

    /// `source` after the chapter `old` became part of `new`, or was deleted
    /// (`new` is nil): then the words leave the share as it does. Nil when
    /// the source does not name `old`.
    public static func moved(_ source: String?, from old: String, to new: String?) -> String? {
        var all = entries(source)
        let next = new.map { isID($0) ? tripPrefix + $0 : "unknown" } ?? deleted
        var isNamed = false
        for (origin, place) in all where place.names.contains(tripPrefix + old) {
            all[origin] = Place(count: place.count + 1, names: place.names.subtracting([tripPrefix + old]).union([next]))
            isNamed = true
        }
        return isNamed ? encoded(all) : nil
    }

    /// `source` once a merge, split or delete was undone: the words it had
    /// `before` are where they were, and words typed since stay where they
    /// were typed.
    public static func restored(_ before: String?, over source: String?) -> String? {
        let now = entries(source)
        guard before != source, !now.isEmpty else { return before }
        var all = now
        for (origin, place) in entries(before) where now[origin] != place {
            all[origin] = Place(count: max(now[origin]?.count ?? 0, place.count) + 1, names: place.names)
        }
        return encoded(all)
    }

    /// The source of a text about a day once its writer changed it on the
    /// page of the chapter `tripID`, or on a page of no chapter (nil). A page
    /// shows every text of the day, so the new words may be about another
    /// chapter than the old ones: they wait for both. A text that never named
    /// its source goes on waiting for all of them.
    public static func rewritten(_ source: String?, inChapter tripID: String?) -> String? {
        ids(source).isEmpty ? nil : adding(ids(tripID.map { chapters([$0]) } ?? unknown), to: source)
    }

    // MARK: Two copies of one text

    /// The source of a text of which two copies meet. `sameText`: only then an
    /// AI mark that just one of them has stays.
    static func joined(_ a: String?, _ b: String?, sameText: Bool) -> String? {
        guard let a, let b else { return sameText ? a ?? b : withoutMark(a ?? b) }
        return a == b ? a : encoded(entries(a).merging(entries(b)) { mine, theirs in
            guard mine.count == theirs.count else { return mine.count < theirs.count ? theirs : mine }
            return Place(count: mine.count, names: mine.names.union(theirs.names))
        })
    }

    /// `result`, with every name `other` has too.
    static func keeping(_ other: SyncRecord, in result: SyncRecord) -> SyncRecord {
        guard isText(result.type), let source = other.string("sourceNoteID") else { return result }
        var named = result
        named.setReference("sourceNoteID", joined(result.string("sourceNoteID"), source, sameText: other.string("text") == result.string("text")))
        return named
    }

    /// `text`, with the names of `source`, words that were in it before.
    static func keeping(_ source: String, in text: SyncRecord) -> SyncRecord {
        var named = text
        named.setReference("sourceNoteID", including(source, in: text.string("sourceNoteID")))
        return named
    }

    /// The source of a text that takes back the words of an earlier version,
    /// which came from `earlier`. Nil for `earlier`: nobody knows from where.
    public static func including(_ earlier: String?, in source: String?) -> String? {
        let earlier = earlier ?? unknown
        return earlier.isEmpty ? withoutMark(source) : joined(earlier, source, sameText: false)
    }

    /// The texts that name a source.
    static func isText(_ type: SyncRecordType) -> Bool { type == .placeNote || type == .collectionMemory }

    // MARK: Written form

    private static func isID(_ id: String) -> Bool { !id.isEmpty && id.rangeOfCharacter(from: signs) == nil }

    private static func entries(_ source: String?) -> [String: Place] {
        guard let source, !source.isEmpty else { return [:] }
        guard source.hasPrefix(prefix) else { return [source: Place(names: [source])] }
        var all: [String: Place] = [:]
        for entry in source.dropFirst(prefix.count).split(separator: ",") {
            let counted = entry.split(separator: "*", maxSplits: 1)
            let count = counted.count == 2 ? Int(counted[0]) ?? 1 : 1
            let halves = (counted.last ?? entry).split(separator: ">", maxSplits: 1)
            guard let origin = halves.first.map(String.init) else { continue }
            let names = halves.count == 2 ? halves[1].split(separator: "|").map(String.init) : [ownName(of: origin)]
            all[origin] = Place(count: count, names: Set(names))
        }
        return all
    }

    private static func encoded(_ all: [String: Place]) -> String? {
        guard !all.isEmpty else { return nil }
        return prefix + all.sorted { $0.key < $1.key }.map { origin, place -> String in
            let count = place.count == 1 ? "" : "\(place.count)*"
            return count + origin + (place.names == [ownName(of: origin)] ? "" : ">" + place.names.sorted().joined(separator: "|"))
        }.joined(separator: ",")
    }

    /// The note or chapter an entry began as.
    private static func ownName(of origin: String) -> String {
        origin.split(separator: "~").first.map(String.init) ?? origin
    }
}
