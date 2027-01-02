// high-risk: sharing: a guest's photos and words, kept apart from the library
import Foundation

/// One guest's zone on this device: what lies in it, and what this device
/// still has to send or take out. One file for each account and zone.
///
/// Two things can be sent, and only by a ``Plan`` that this store makes: the
/// owner's ``Projection``, and what this person made in this same zone
/// (``write(_:id:at:)``). The library and other guests' stores can't be
/// handed in. What the zone brings stays here.
///
/// One pass, in this order: read the zone to its end (``receive(_:token:)``),
/// read the own zone to its end, make the plan, ``save()``, then take out and
/// send with the zone's change tags, telling the store after each.
public final class GuestStore {
    public enum Role: String, Sendable, Codable { case owner, guest }

    public struct Row: Equatable, Sendable, Codable {
        public var record: GuestRecord
        /// iCloud's change tag. Nil: not in the zone yet.
        public var tag: Data?
    }

    public enum Change: Equatable, Sendable {
        case saved(GuestRecord, tag: Data)
        case gone(GuestName)
    }

    public enum Refusal: Error, Equatable {
        /// What it hangs on isn't in this zone.
        case notInThisZone
        /// Words on the owner's own photo belong in the owner's library.
        case belongsInTheLibrary
        case notOnesOwn
        case closed
    }

    /// What one pass does. Only the store makes one.
    public struct Plan: Equatable, Sendable {
        public fileprivate(set) var takeOut: [GuestName] = []
        public fileprivate(set) var send: [Row] = []
        /// Ask iCloud's own zone for these by name, confirm the answers and
        /// plan again: they are missing here, which is no proof of anything.
        public fileprivate(set) var ask: [SyncRecordKey] = []
    }

    private struct State: Codable, Equatable {
        var account: String
        var zone: String
        var role: Role
        var token: Data?
        var isClosed = false
        var rows: [GuestName: Row] = [:]
        /// This person's own, not in the zone yet in this form.
        var unsent: Set<GuestName> = []
        /// On their way out, until iCloud confirms.
        var takingOut: Set<GuestName> = []
        /// When the words deleted here were last changed: later ones are kept.
        var deletedAt: [GuestName: Date] = [:]
        /// Taken out by somebody else, not yet compared with the projection.
        var seenGone: Set<GuestName> = []
        /// Not sent again while the owner's record is still this version.
        var held: [GuestName: String] = [:]
        /// Taken out by hand on this device; counts before iCloud knows. The
        /// date: until the own zone has a version as late. None: until gone.
        var byHand: [SyncRecordKey: Date?] = [:]
        /// Chapters taken from the guest by hand on this device.
        var unshared: [String: Date] = [:]
        /// Words that lost against a later version or a deletion.
        var older: [GuestRecord] = []
    }

    private var state: State
    private let file: URL
    private let naming: GuestNaming?
    /// Where a file that couldn't be read was put. The store starts empty
    /// and the zone is read from its beginning.
    public private(set) var setAside: URL?

    /// `naming` on the owner's devices only. Throws when the file is there
    /// but can't be opened or put aside: it is never taken for an empty one.
    public init(folder: URL, account: String, zone: String, naming: GuestNaming?, now: Date = .now) throws {
        let role: Role = naming == nil ? .guest : .owner
        file = folder.appendingPathComponent(SyncDigest.hex(account + "\u{0}" + zone) + ".json")
        self.naming = naming
        state = State(account: account, zone: zone, role: role)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let data = try Data(contentsOf: file)
        if let kept = try? JSONDecoder().decode(State.self, from: data),
           kept.account == account, kept.zone == zone, kept.role == role {
            state = kept
        } else {
            let stamp = String(Int(now.timeIntervalSince1970 * 1000))
            let aside = file.appendingPathExtension("unreadable-" + stamp + "-" + UUID().uuidString)
            try FileManager.default.moveItem(at: file, to: aside)
            setAside = aside
        }
    }

    public func save() throws {
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try JSONEncoder().encode(state).write(to: file, options: options)
    }

    // MARK: Reading

    public var records: [GuestName: GuestRecord] { state.rows.mapValues(\.record) }
    public var older: [GuestRecord] { state.older }
    public var token: Data? { state.token }
    public var isClosed: Bool { state.isClosed }

    /// Nothing is sent from a closed store; it can still be read.
    public func close() { state.isClosed = true }

    // MARK: Writing in the zone

    /// Something this person makes in this zone. Never a chapter, and never
    /// the owner's words on the owner's own photo.
    @discardableResult
    public func write(_ content: GuestContent, id: String, at date: Date) throws -> GuestRecord {
        guard !state.isClosed else { throw Refusal.closed }
        if case .chapter = content { throw Refusal.belongsInTheLibrary }
        guard content.rests.allSatisfy({ state.rows[$0] != nil }) else { throw Refusal.notInThisZone }
        if state.role == .owner, content.rank > 1, content.rests.allSatisfy({ $0.side == .owner }) {
            throw Refusal.belongsInTheLibrary
        }
        let name = GuestName(.made, id)
        var stamp = date
        if let old = state.rows[name]?.record.made {
            guard old.by == state.account else { throw Refusal.notOnesOwn }
            stamp = max(date, old.at.addingTimeInterval(0.001))
        }
        let record = GuestRecord(name: name, content: content, made: GuestRecord.Made(by: state.account, at: stamp))
        state.rows[name] = Row(record: record, tag: state.rows[name]?.tag)
        state.unsent.insert(name)
        state.takingOut.remove(name)
        state.deletedAt[name] = nil
        return record
    }

    /// Deletes something this person made in this zone.
    public func delete(_ name: GuestName) throws {
        guard name.side == .made, let made = state.rows[name]?.record.made, made.by == state.account else {
            throw Refusal.notOnesOwn
        }
        state.deletedAt[name] = made.at
        state.rows[name] = nil
        state.unsent.remove(name)
        state.takingOut.insert(name)
    }

    // MARK: Taken out by hand, on the owner's device where it happens

    /// The owner deleted this record in the library.
    public func noteDeleted(_ key: SyncRecordKey) { state.byHand[key] = .some(nil) }

    /// The owner moved this photo to a chapter the guest doesn't have. The
    /// record as it was written.
    public func noteMovedAway(_ record: SyncRecord) { state.byHand[record.key] = record.normalized.stamp }

    /// The owner took a chapter from the guest. The choices as written.
    public func noteUnshared(_ tripID: String, in chapters: GuestChapters) {
        state.unshared[tripID] = chapters.entries[tripID]?.changedAt
    }

    /// The record is back in the library: the owner put it back, or iCloud
    /// brought it (another device wrote it after the deletion went out).
    public func notePutBack(_ key: SyncRecordKey) { state.byHand[key] = nil }

    public func noteSharedAgain(_ tripID: String) { state.unshared[tripID] = nil }

    // MARK: What the zone brings

    public func receive(_ changes: [Change], token: Data?) {
        for change in changes {
            switch change {
            case .saved(let record, let tag): receive(record, tag: tag)
            case .gone(let name): receiveGone(name)
            }
        }
        state.token = token
    }

    private func receive(_ record: GuestRecord, tag: Data) {
        let name: GuestName = record.name
        state.seenGone.remove(name)
        state.held[name] = nil
        // Deleted here: that stays, whatever another device wrote before.
        if name.side == .made, state.takingOut.contains(name) {
            if let made = record.made, let deleted = state.deletedAt[name], made.at > deleted { keep(record) }
            return
        }
        if state.unsent.contains(name), let mine = state.rows[name]?.record, mine != record {
            let isLater: Bool = (mine.made?.at ?? .distantPast) > (record.made?.at ?? .distantPast)
            keep(isLater ? record : mine)
            if isLater {
                state.rows[name] = Row(record: mine, tag: tag)
                return
            }
        }
        state.unsent.remove(name)
        state.rows[name] = Row(record: record, tag: tag)
    }

    private func receiveGone(_ name: GuestName) {
        if state.unsent.contains(name), let mine = state.rows[name]?.record { keep(mine) }
        // Not by this device: the owner's other device, or the guest.
        if name.side == .owner, state.rows[name] != nil, !state.takingOut.contains(name) { state.seenGone.insert(name) }
        state.rows[name] = nil
        state.unsent.remove(name)
        state.takingOut.remove(name)
        state.deletedAt[name] = nil
    }

    private func keep(_ record: GuestRecord) {
        guard record.made?.by == state.account, !state.older.contains(record) else { return }
        state.older.append(record)
    }

    // MARK: One pass

    /// Works out what to take out and what to send. Save the store before
    /// acting on it. `projection` is nil on a guest's device and while the
    /// owner's own zone can't answer; what was taken out by hand goes even
    /// then.
    public func plan(_ projection: Projection?) -> Plan {
        var plan = Plan()
        guard !state.isClosed else { return plan }
        var takeOut = state.takingOut.filter { $0.side == .made }
        var send: [GuestRecord] = state.unsent.compactMap { state.rows[$0]?.record }
        if state.role == .owner, let naming {
            if let projection { settle(projection, naming) }
            let byHand: Set<GuestName> = takenByHand(naming)
            takeOut.formUnion(byHand.filter { state.rows[$0] != nil })
            if let projection {
                let wanted = wanted(projection.records, without: byHand.union(state.held.keys))
                let checked = check(projection, naming, wanted: wanted)
                takeOut.formUnion(checked.out)
                plan.ask = checked.ask
                send += wanted.values.filter { state.rows[$0.name]?.record != $0 }
            }
        }
        state.takingOut = takeOut
        plan.takeOut = takeOut.sorted { (a: GuestName, b: GuestName) -> Bool in
            let first: Int = state.rows[a]?.record.content.rank ?? 9
            let second: Int = state.rows[b]?.record.content.rank ?? 9
            return first == second ? a < b : first > second
        }
        plan.send = inOrder(send, without: takeOut)
        return plan
    }

    /// Lets go of what the own zone has caught up with.
    private func settle(_ projection: Projection, _ naming: GuestNaming) {
        state.byHand = state.byHand.filter { (key: SyncRecordKey, until: Date?) -> Bool in
            if projection.own.gone.contains(key) { return false }
            guard let until, let stamp = projection.own.rows[key]?.record.stamp else { return true }
            return stamp < until
        }
        state.unshared = state.unshared.filter { (tripID: String, at: Date) -> Bool in
            (projection.shared.entries[tripID]?.changedAt ?? .distantPast) < at
        }
        for name in state.seenGone where projection.records[name] != nil {
            state.held[name] = naming.key(name).map { projection.version(of: $0) }
        }
        state.seenGone = []
        state.held = state.held.filter { (name: GuestName, version: String) -> Bool in
            naming.key(name).map { projection.version(of: $0) } == version
        }
    }

    /// What the owner took out here, with all that hangs on it.
    private func takenByHand(_ naming: GuestNaming) -> Set<GuestName> {
        var out = Set(state.byHand.keys.map { naming.name($0) })
        out.formUnion(state.unshared.keys.map { naming.name(SyncRecordKey(.trip, $0)) })
        let theirs = state.rows.values.map(\.record).filter { $0.name.side == .owner }
        for _ in 0 ..< max(1, theirs.count) {
            let more = theirs.filter { !out.contains($0.name) && $0.content.rests.contains(where: out.contains) }
            if more.isEmpty { break }
            out.formUnion(more.map(\.name))
        }
        return out
    }

    /// The projection without what stays out, what hangs on it, and the
    /// places that only such photos name.
    private func wanted(_ records: [GuestName: GuestRecord], without out: Set<GuestName>) -> [GuestName: GuestRecord] {
        var wanted: [GuestName: GuestRecord] = [:]
        var places: [GuestName] = []
        for record in records.values.sorted(by: { $0.content.rank < $1.content.rank }) where !out.contains(record.name) {
            if case .place = record.content { continue }
            guard case .photo(let photo) = record.content else {
                // A reply to a reply that stays out waits in `inOrder`.
                if record.content.rests.allSatisfy({ wanted[$0] != nil || records[$0]?.content.rank == record.content.rank }) {
                    wanted[record.name] = record
                }
                continue
            }
            guard wanted[photo.chapter] != nil else { continue }
            wanted[record.name] = record
            if let place = photo.place { places.append(place) }
        }
        while let name = places.popLast() {
            guard wanted[name] == nil, let place = records[name] else { continue }
            wanted[name] = place
            places += place.content.rests
        }
        return wanted
    }

    /// The owner's records in the zone that aren't wanted there: out if that
    /// is proven, else asked for.
    private func check(
        _ projection: Projection, _ naming: GuestNaming, wanted: [GuestName: GuestRecord]
    ) -> (out: Set<GuestName>, ask: [SyncRecordKey]) {
        var projection = projection
        var out = Set<GuestName>()
        var places = Set<GuestName>()
        var ask: Set<SyncRecordKey> = projection.missingPlaces
        for name in state.rows.keys where name.side == .owner && wanted[name] == nil {
            // Not named by one of the owner's devices: no record to go by.
            guard let key = naming.key(name) else { continue }
            if key.type == .place { places.insert(name); continue }
            let subject = key.type == .previewAsset ? SyncRecordKey(.mediaItem, key.id) : key
            switch projection.answer(for: subject) {
            case .goes: break
            case .out: out.insert(name)
            case .unknown(let missing): ask.insert(missing)
            }
        }
        // No photo names the place any more, once all of them are known.
        if ask.isEmpty { out.formUnion(places) }
        return (out, ask.sorted())
    }

    /// Parents first; nothing without what it hangs on.
    private func inOrder(_ records: [GuestRecord], without takeOut: Set<GuestName>) -> [Row] {
        var there = Set(state.rows.keys.filter { state.rows[$0]?.tag != nil }).subtracting(takeOut)
        var waiting = records.sorted { ($0.content.rank, $0.name) < ($1.content.rank, $1.name) }
        var result: [Row] = []
        while true {
            var left: [GuestRecord] = []
            for record in waiting {
                guard record.content.rests.allSatisfy(there.contains) else { left.append(record); continue }
                there.insert(record.name)
                result.append(Row(record: record, tag: state.rows[record.name]?.tag))
            }
            if left.count == waiting.count { return result }
            waiting = left
        }
    }

    /// iCloud took it.
    public func sent(_ record: GuestRecord, tag: Data) {
        if state.unsent.contains(record.name), state.rows[record.name]?.record != record {
            // Changed again meanwhile: that version still has to go.
            state.rows[record.name]?.tag = tag
            return
        }
        guard !state.takingOut.contains(record.name) else { return }
        state.rows[record.name] = Row(record: record, tag: tag)
        state.unsent.remove(record.name)
    }

    /// iCloud took it out, or didn't have it.
    public func tookOut(_ name: GuestName) {
        state.takingOut.remove(name)
        state.deletedAt[name] = nil
        if name.side == .owner { state.rows[name] = nil }
    }
}
