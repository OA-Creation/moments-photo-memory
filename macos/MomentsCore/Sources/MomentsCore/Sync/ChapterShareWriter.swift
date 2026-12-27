// high-risk: sharing: which chapters this device shares with friends, and what still has to go to their zones
import Foundation

/// Thrown by ``ChapterZoneCloud/create(zone:)`` if the zone was surely not made:
/// iCloud was not reached or refused.
public struct ChapterZoneNotMade: Error { public init() {} }

/// The owner's private database, as the writer needs it.
public protocol ChapterZoneCloud: Sendable {
    func zoneNames() async throws -> [String]
    /// Throws ``ChapterZoneNotMade``, or anything else if it may have been made.
    func create(zone: String) async throws
    /// Returns once iCloud has confirmed that the zone is gone, or was.
    func delete(zone: String) async throws
    /// Every record of the zone, or nil if the zone is gone. Throws when it
    /// could not be read to its end. Friends can write anything, and that is
    /// never a reason to throw: a record of a type not in
    /// ``ChapterAllowList/fields`` comes with no type and no fields, and a
    /// field that cannot be understood is left out.
    func readAll(zone: String) async throws -> [ChapterZoneRecord]?
    /// All or nothing, and nothing if one of the saved records changed since it
    /// was read; a deletion is not checked. Returns once iCloud has confirmed.
    func save(_ writes: [ChapterZoneWrite], in zone: String) async throws
}

/// This device's library, as the writer needs it. An author or owner that is
/// this person must be spelled `local-me`.
public protocol ChapterLibrary: Sendable {
    /// Copied after this person's own zone was read to its end in this call;
    /// nil if it could not be, or if something read there could not be put into
    /// the library. After a backup was put back: nil until the own zone was
    /// read again from its start.
    func copy() async throws -> ChapterLibraryCopy?
    /// The small picture that may go out, without metadata; nil if this device
    /// has none yet.
    func preview(photoID: String) async -> SyncAssetRef?
}

/// Writes the chapters this person shares with friends into their zones, and
/// never reads anything from there into the library.
///
/// Plain requests, not `CKSyncEngine`: nothing goes out later by itself, and
/// an act is done when a pass has settled it, which is when iCloud confirmed.
/// Words need no act and no call: a pass brings what was typed, changed or
/// deleted in the library, so nothing is forgotten if the app is killed.
public actor ChapterShareWriter {
    public enum Failure: Error, Equatable { case off, unreadable, unknownZone, alreadyShared }

    /// What one device keeps, never part of a backup. `acts` are saved before anything is sent and
    /// leave only once iCloud confirmed. It holds IDs and never words.
    struct State: Codable, Equatable {
        struct Chapter: Codable, Equatable {
            /// Nil for a zone this device could not match to a chapter.
            var chapterID: String?
            var name: String
            /// False from naming it here until iCloud has the name.
            var isNameSent = false
            /// iCloud was asked to make the zone.
            var isCreated = false
            var isStopping = false
            /// The person deleted the chapter here, so its sharing ends, unless
            /// the chapter is back before iCloud confirmed that.
            var isDeleted = false
            /// Not in the library, and not known to be deleted.
            var isMissing = false
            var acts: [ChapterAct] = []
            /// The marks of photos taken out, as this device knows them.
            var marks: [String: [Date]] = [:]
            /// My records the others may see: those of the last read, and what
            /// this device sent, or tried to, since then.
            var mayBeSeen: Set<String> = []
        }
        var chapters: [String: Chapter] = [:]
        var nextNumber = 1
    }

    public struct Report: Equatable, Sendable {
        /// Each zone that was read, as it is after what iCloud confirmed in this
        /// pass. Keep it: ``unconfirmed(in:lastRead:library:)`` needs it later.
        public var zones: [String: [ChapterZoneRecord]] = [:]
        /// Zones that are gone: stopped here, on another device or in iCloud, or
        /// asked for without an answer and not there afterwards.
        public var gone: [String] = []
        /// Zones that could not be read or written: nothing of theirs is settled.
        public var failed: [String] = []
        /// Zones whose chapter is no longer in the library, though nobody is
        /// known to have deleted it by hand here. Nothing of the library goes in or out until
        /// the person stops the sharing or the chapter is back: ask them.
        public var missing: [String] = []
        /// Records other people had changed, put right now, by zone. Not the
        /// chapter's name: only naming it again changes that.
        public var altered: [String: Int] = [:]
        /// Photos added here that did not come in, by zone: taken out on
        /// another device meanwhile, or no longer in the chapter.
        public var notAdded: [String: Set<String>] = [:]
        /// False if this person's own zone was not read to its end.
        public var readLibrary = true
    }

    private let file: URL
    private let cloud: any ChapterZoneCloud
    private let library: any ChapterLibrary
    private let isEnabled: @Sendable () -> Bool
    private var isPassing = false
    /// iCloud takes at most 400 records at once.
    private static let batch = 200

    public init(
        accountFolder: URL, cloud: any ChapterZoneCloud, library: any ChapterLibrary,
        isEnabled: @escaping @Sendable () -> Bool = { ChapterFriendsFlag.isEnabled() }
    ) {
        file = accountFolder.appendingPathComponent("chapters-with-friends.json")
        self.cloud = cloud
        self.library = library
        self.isEnabled = isEnabled
    }

    // MARK: What the person does

    /// Starts sharing a chapter with the photos the page showed. The person's
    /// own words on them and on the chapter come along, so the page must show
    /// those too and ask again if the library has others by now.
    public func start(chapterID: String, name: String, photoIDs: [String], at date: Date = .now) throws -> String {
        let zone = ChapterZone.newName(for: chapterID)
        try change { state in
            guard !state.chapters.values.contains(where: { $0.chapterID == chapterID && !$0.isStopping }) else { throw Failure.alreadyShared }
            state.chapters[zone] = State.Chapter(chapterID: chapterID, name: name)
            try Self.note(.add, photoIDs, at: date, zone: zone, in: &state)
        }
        return zone
    }

    public func add(photoIDs: [String], to zone: String, at date: Date = .now) throws {
        try change { try Self.note(.add, photoIDs, at: date, zone: zone, in: &$0) }
    }

    /// Done only when ``waiting(in:)`` no longer has the photos.
    public func takeOut(photoIDs: [String], from zone: String, at date: Date = .now) throws {
        try change { try Self.note(.takeOut, photoIDs, at: date, zone: zone, in: &$0) }
    }

    public func rename(_ zone: String, to name: String) throws {
        try change { state in
            guard state.chapters[zone] != nil else { throw Failure.unknownZone }
            state.chapters[zone]?.name = name
            state.chapters[zone]?.isNameSent = false
        }
    }

    /// Stops sharing with everybody: the whole zone goes at once, with what
    /// friends wrote in it. Works for every zone of a chapter, known here or
    /// not. Done only when ``zones()`` no longer has it.
    public func stop(_ zone: String) throws {
        guard ChapterZone.isName(zone) else { throw Failure.unknownZone }
        try change { $0.chapters[zone, default: State.Chapter(name: "", isNameSent: true)].isStopping = true }
    }

    // MARK: What the page asks

    public struct SharedZone: Equatable, Sendable {
        /// Nil if this device could not tell which chapter it is.
        public var chapterID: String?
        public var name: String
        public var isStopping: Bool
        /// See ``Report/missing``.
        public var isMissing: Bool
    }

    /// Every zone this device knows of; one that is being stopped stays until
    /// iCloud confirmed.
    public func zones() throws -> [String: SharedZone] {
        try load().chapters.mapValues { SharedZone(chapterID: $0.chapterID, name: $0.name, isStopping: $0.isStopping || $0.isDeleted, isMissing: $0.isMissing) }
    }

    /// The photos whose adding or taking out iCloud has not confirmed yet.
    public func waiting(in zone: String) throws -> [ChapterAct] { try load().chapters[zone]?.acts ?? [] }

    /// What the others do not see yet, and what they still see although it was
    /// taken out, deleted, moved or sealed here: names of records of the zone
    /// as the last pass left it (``Report/zones``), against the library now.
    /// Works offline.
    /// Words that were deleted or sealed here count as not removed until this
    /// person's other devices can know: until then one of them may send them.
    public func unconfirmed(
        in zone: String, lastRead: [ChapterZoneRecord], library: ChapterLibraryCopy
    ) throws -> (notSent: Set<String>, notRemoved: Set<String>) {
        guard let chapter = try load().chapters[zone] else { throw Failure.unknownZone }
        let shown = chapter.mayBeSeen
        guard let chapterID = chapter.chapterID, library.hasChapter(chapterID) else { return ([], shown) }
        let picture = SyncAssetRef(sha256: "", byteCount: 0, pixelWidth: 0, pixelHeight: 0)
        let plan = ChapterPlan(
            zoneName: zone, chapterID: chapterID, title: nil, acts: chapter.acts, zone: lastRead,
            library: ChapterLibraryCopy(records: library.records, notYet: [], stillInOwnZone: [], deletedChapters: []),
            previews: Dictionary(chapter.acts.map { ($0.photoID, picture) }, uniquingKeysWith: { first, _ in first }), now: .now
        )
        func names(_ groups: [[ChapterZoneWrite]]) -> Set<String> {
            Set(groups.joined().map(\.name))
        }
        /// The names of what may be shown of these records, next to these photos.
        func allowed(_ records: [SyncRecord], beside photos: Set<String>) -> Set<String> {
            Set(records.compactMap { record in
                let words = ChapterAllowList.words(record, chapterID: chapterID, zoneName: zone)
                guard let words, words["mediaID"]?.stringValue.map(photos.contains) ?? true else { return nil }
                return ChapterZone.recordName(record.type, record.id, in: zone)
            })
        }
        let photos = Set(library.records.filter { ChapterAllowList.photo($0, chapterID: chapterID) != nil }.map {
            ChapterZone.recordName(.mediaItem, $0.id, in: zone)
        })
        let now = allowed(library.records, beside: photos).union(photos).union([ChapterZone.recordName(.trip, chapterID, in: zone)])
        let unknownElsewhere = allowed(library.stillInOwnZone, beside: shown).subtracting(allowed(library.records, beside: shown))
        return (
            names(plan.updates + plan.additions),
            names(plan.removals).intersection(shown).union(shown.subtracting(now)).union(unknownElsewhere)
        )
    }

    // MARK: One pass

    /// Reads every zone, then the library, and brings the zones up to date.
    /// Safe to stop anywhere: the next pass starts from the zones again. Nil if
    /// a pass is running; the acts it did not see wait for the next.
    public func pass(now: @Sendable () -> Date = { .now }) async throws -> Report? {
        guard isEnabled() else { throw Failure.off }
        guard !isPassing else { return nil }
        isPassing = true
        defer { isPassing = false }
        var report = Report()
        let firstUnseen = try load().nextNumber
        for (zone, chapter) in try load().chapters where chapter.isStopping { await end(zone, report: &report) }
        let listed = try await cloud.zoneNames().filter(ChapterZone.isName)
        try change { state in
            for zone in listed { state.chapters[zone, default: State.Chapter(name: "", isNameSent: true)].isCreated = true }
        }
        var read: [String: [ChapterZoneRecord]] = [:]
        for zone in try load().chapters.filter({ $0.value.isCreated && !$0.value.isStopping }).keys.sorted() {
            do {
                if let records = try await cloud.readAll(zone: zone) {
                    read[zone] = records
                } else {
                    try change { $0.chapters[zone] = nil }
                    report.gone.append(zone)
                }
            } catch {
                report.failed.append(zone)
            }
        }
        let new = try load().chapters.filter { !$0.value.isCreated && !$0.value.isStopping }
        if read.isEmpty, new.isEmpty { return report }
        let copy = try? await library.copy()
        report.readLibrary = copy != nil
        for (zone, chapter) in new {
            // Made only once the own zone has the chapter, so that no other
            // device can find a zone whose chapter it can't know. Asked for
            // once: if the answer is lost and the zone is not there later,
            // somebody may have stopped it, so it stays gone.
            guard let copy, let id = chapter.chapterID else { continue }
            if !copy.hasChapter(id) {
                if copy.deletedChapters.contains(id) {
                    try change { $0.chapters[zone] = nil }
                } else {
                    try change { $0.chapters[zone]?.isMissing = true }
                    report.missing.append(zone)
                }
            } else if !copy.notYet.contains(SyncRecordKey(.trip, id)) {
                do {
                    try change { state in
                        state.chapters[zone]?.isCreated = true
                        state.chapters[zone]?.isMissing = false
                    }
                    try await cloud.create(zone: zone)
                    read[zone] = []
                } catch is ChapterZoneNotMade {
                    try change { $0.chapters[zone]?.isCreated = false }
                    report.failed.append(zone)
                } catch {
                    report.failed.append(zone)
                }
            }
        }
        for zone in read.keys.sorted() {
            do {
                guard let chapter = try learn(zone, from: read[zone] ?? [], library: copy) else { continue }
                report.zones[zone] = read[zone]
                if chapter.isStopping || chapter.isDeleted {
                    await end(zone, report: &report)
                } else {
                    if chapter.isMissing { report.missing.append(zone) }
                    try await write(
                        zone, read: read[zone] ?? [], library: chapter.isMissing ? nil : copy, firstUnseen: firstUnseen, now: now(), report: &report
                    )
                }
            } catch {
                report.failed.append(zone)
            }
        }
        return report
    }

    /// Deletes a zone that is being stopped, or tries again in the next pass.
    private func end(_ zone: String, report: inout Report) async {
        do {
            try await cloud.delete(zone: zone)
            try change { $0.chapters[zone] = nil }
            report.zones[zone] = nil
            report.gone.append(zone)
        } catch {
            report.failed.append(zone)
        }
    }

    /// Which chapter the zone is of, what it is called and which marks it has.
    /// If the chapter was deleted, its sharing stops.
    private func learn(_ zone: String, from records: [ChapterZoneRecord], library: ChapterLibraryCopy?) throws -> State.Chapter? {
        guard var chapter = try load().chapters[zone] else { return nil }
        if let library {
            let trips = library.records.filter { $0.type == .trip }
            chapter.chapterID = chapter.chapterID ?? library.deletedChapters.union(trips.map(\.id)).first { ChapterZone.isName(zone, of: $0) }
            let trip = trips.first { $0.id == chapter.chapterID }
            if chapter.name.isEmpty { chapter.name = trip?.string("name") ?? "" }
            chapter.isMissing = trip == nil
            chapter.isDeleted = trip == nil && chapter.chapterID.map(library.deletedChapters.contains) == true
            if chapter.isDeleted { chapter.isMissing = false }
        }
        let title = chapter.chapterID.map { ChapterZone.recordName(.trip, $0, in: zone) }
        if chapter.isNameSent, let name = records.first(where: { $0.name == title && $0.isMadeByMe && !$0.isAltered })?.fields["name"]?.stringValue {
            chapter.name = name
        }
        chapter.marks = records.map(\.normalized).reduce(into: [:]) { marks, record in marks[record.name] = record.mark.map { [$0] } }
        chapter.mayBeSeen = Set(records.filter { $0.isMadeByMe && $0.mark == nil && $0.type != .previewAsset }.map(\.name))
        let learned = chapter
        try change { $0.chapters[zone] = learned }
        return learned
    }

    private func write(
        _ zone: String, read: [ChapterZoneRecord], library copy: ChapterLibraryCopy?, firstUnseen: Int, now: Date, report: inout Report
    ) async throws {
        var previews: [String: SyncAssetRef] = [:]
        for act in try load().chapters[zone]?.acts ?? [] where act.kind == .add && copy != nil {
            previews[act.photoID] = await library.preview(photoID: act.photoID)
        }
        // Loaded after the last wait, so a photo taken out meanwhile stays in.
        guard let chapter = try load().chapters[zone], !chapter.isStopping else { return }
        let plan = ChapterPlan(
            zoneName: zone, chapterID: chapter.chapterID ?? "", title: chapter.isNameSent ? nil : chapter.name, acts: chapter.acts,
            firstUnseen: firstUnseen, zone: read, library: copy, previews: previews, now: now
        )
        if plan.altered > 0 { report.altered[zone] = plan.altered }
        if !plan.notAdded.isEmpty { report.notAdded[zone] = plan.notAdded }
        // Before sending, because the answer may be lost: which marks an add
        // made here afterwards knows of, and what the others may see.
        try change { state in
            state.chapters[zone]?.acts.removeAll { plan.refused.contains($0.number) }
            for (name, mark) in plan.marks where chapter.marks[name]?.contains(mark) != true { state.chapters[zone]?.marks[name, default: []].append(mark) }
            for case .save(let name, let type, _, _, _) in (plan.updates + plan.additions).joined() where type != .previewAsset {
                state.chapters[zone]?.mayBeSeen.insert(name)
            }
        }
        try await save(plan.removals, in: zone, report: &report)
        try change { state in
            state.chapters[zone]?.acts.removeAll { plan.settledByRemovals.contains($0.number) }
            state.chapters[zone]?.mayBeSeen.subtract(plan.removals.joined().map(\.name))
        }
        try await save(plan.updates, in: zone, report: &report)
        try await save(plan.additions, in: zone, report: &report)
        try change { state in
            state.chapters[zone]?.acts.removeAll { plan.settled.contains($0.number) }
            if copy != nil, state.chapters[zone]?.name == chapter.name { state.chapters[zone]?.isNameSent = true }
        }
    }

    private func save(_ groups: [[ChapterZoneWrite]], in zone: String, report: inout Report) async throws {
        var batches: [[ChapterZoneWrite]] = [], batch: [ChapterZoneWrite] = []
        for group in groups {
            if !batch.isEmpty, batch.count + group.count > Self.batch {
                batches.append(batch)
                batch = []
            }
            batch += group
        }
        if !batch.isEmpty { batches.append(batch) }
        for batch in batches {
            try await cloud.save(batch, in: zone)
            var there = Dictionary((report.zones[zone] ?? []).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            for write in batch {
                switch write {
                case .save(let name, let type, let fields, _, let system):
                    there[name] = ChapterZoneRecord(name: name, type: type, fields: fields, isMadeByMe: true, isLastChangedByMe: true, systemFields: system)
                case .delete(let name): there[name] = nil
                }
            }
            report.zones[zone] = Array(there.values)
        }
    }

    // MARK: On disk

    private static func note(_ kind: ChapterAct.Kind, _ photoIDs: [String], at date: Date, zone: String, in state: inout State) throws {
        guard var chapter = state.chapters[zone] else { throw Failure.unknownZone }
        for id in photoIDs {
            let sawMarks = kind == .add ? chapter.marks[ChapterZone.recordName(.mediaItem, id, in: zone)] : nil
            chapter.acts.append(ChapterAct(
                kind: kind, photoID: id, at: SyncRecord.normalizedDate(date), number: state.nextNumber, sawMarks: sawMarks ?? []
            ))
            state.nextNumber += 1
        }
        state.chapters[zone] = chapter
    }

    /// A file that cannot be read is never replaced: nothing is sent, and the
    /// person's acts are refused instead of forgotten.
    private func load() throws -> State {
        guard isEnabled() else { throw Failure.off }
        guard FileManager.default.fileExists(atPath: file.path) else { return State() }
        guard let data = try? Data(contentsOf: file), let state = try? JSONDecoder().decode(State.self, from: data) else { throw Failure.unreadable }
        return state
    }

    private func change(_ body: (inout State) throws -> Void) throws {
        let before = try load()
        var state = before
        try body(&state)
        guard state != before else { return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: file, options: .atomic)
    }
}
