// high-risk: sharing: which chapters this device shares with friends, and what still has to go to their zones
import Foundation

/// The owner's private database, as the writer needs it.
public protocol ChapterZoneCloud: Sendable {
    func zoneNames() async throws -> [String]
    func create(zone: String) async throws
    /// Returns once iCloud has confirmed that the zone is gone, or was.
    func delete(zone: String) async throws
    /// Every record of the zone, or nil if the zone is gone. Throws when it
    /// could not be read to its end. Friends can write anything, and that is
    /// never a reason to throw: a record of a type not in
    /// ``ChapterAllowList/fields`` comes with no type and no fields, and a
    /// field that cannot be understood is left out.
    func readAll(zone: String) async throws -> [ChapterZoneRecord]?
    /// All or nothing, and nothing if one of the records changed since it was
    /// read. Returns once iCloud has confirmed.
    func save(_ writes: [ChapterZoneWrite], in zone: String) async throws
}

/// This device's library, as the writer needs it. An author or owner that is
/// this person must be spelled `local-me`.
public protocol ChapterLibrary: Sendable {
    /// Copied after this person's own zone was read to its end in this call;
    /// nil if it could not be, or if something read there could not be put into
    /// the library.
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

    /// What one device keeps. `acts` are saved before anything is sent and
    /// leave only once iCloud confirmed. It holds IDs and never words.
    struct State: Codable, Equatable {
        struct Chapter: Codable, Equatable {
            var chapterID: String
            var name: String
            /// False from naming it here until iCloud has the name.
            var isNameSent = false
            var isCreated = false
            var isStopping = false
            var acts: [ChapterAct] = []
            /// The marks of photos taken out, as this device knows them.
            var marks: [String: Date] = [:]
        }
        var chapters: [String: Chapter] = [:]
        var nextNumber = 1
    }

    public struct Report: Equatable, Sendable {
        /// Zones that are gone, deleted on another device or in iCloud.
        public var gone: [String] = []
        /// Zones that could not be read or written: nothing of theirs is settled.
        public var failed: [String] = []
        /// Records other people had changed, emptied now, by zone.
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
        let zone = ChapterZone.newName()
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

    /// Stops sharing the chapter with everybody. Done only when ``zones()`` no
    /// longer has it.
    public func stop(_ zone: String) throws {
        try change { state in
            guard state.chapters[zone] != nil else { throw Failure.unknownZone }
            state.chapters[zone]?.isStopping = true
        }
    }

    // MARK: What the page asks

    /// The chapters this device knows as shared, by zone; one that is being
    /// stopped stays until iCloud confirmed.
    public func zones() throws -> [String: String] { try load().chapters.mapValues(\.chapterID) }

    /// The photos whose adding or taking out iCloud has not confirmed yet.
    public func waiting(in zone: String) throws -> [ChapterAct] { try load().chapters[zone]?.acts ?? [] }

    /// What the others do not see yet, and what they still see although it was
    /// taken out, deleted, moved or sealed here: names of records of the zone
    /// as this device last read it, against the library now. Works offline.
    /// Words of this chapter that were deleted or sealed here count as not
    /// removed until this person's other devices can know: until then one of
    /// them may still send them.
    public func unconfirmed(
        in zone: String, lastRead: [ChapterZoneRecord], library: ChapterLibraryCopy
    ) throws -> (notSent: Set<String>, notRemoved: Set<String>) {
        guard let chapter = try load().chapters[zone] else { throw Failure.unknownZone }
        let picture = SyncAssetRef(sha256: "", byteCount: 0, pixelWidth: 0, pixelHeight: 0)
        let plan = ChapterPlan(
            zoneName: zone, chapterID: chapter.chapterID, title: nil, acts: chapter.acts, zone: lastRead,
            library: ChapterLibraryCopy(records: library.records, notYet: [], stillDeleting: []),
            previews: Dictionary(chapter.acts.map { ($0.photoID, picture) }, uniquingKeysWith: { first, _ in first }), now: .now
        )
        func names(_ groups: [[ChapterZoneWrite]]) -> Set<String> {
            Set(groups.joined().map { switch $0 { case .save(let name, _, _, _, _), .delete(let name): name } })
        }
        let mine = lastRead.filter { $0.isMadeByMe && $0.mark == nil && $0.type != .previewAsset }
        let photos = Set(mine.filter { $0.type == .mediaItem }.map(\.name))
        let withdrawn = library.stillDeleting + library.records.filter { record in
            library.notYet.contains(record.key) && ChapterAllowList.words(record, chapterID: chapter.chapterID, zoneName: zone) == nil
        }
        let unknownElsewhere = withdrawn.filter { record in
            guard record.string("authorAccountID") == SyncAccountMap.localAlias else { return false }
            switch record.type {
            case .memory: return record.string("mediaID").map { photos.contains(ChapterZone.recordName(.mediaItem, $0, in: zone)) } ?? false
            case .collectionMemory: return record.string("scopeRaw") == "trip" && record.string("scopeKey") == chapter.chapterID
            default: return false
            }
        }.map { ChapterZone.recordName($0.type, $0.id, in: zone) }
        return (names(plan.updates + plan.additions), names(plan.removals).intersection(mine.map(\.name)).union(unknownElsewhere))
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
        for (zone, chapter) in try load().chapters where chapter.isStopping || !chapter.isCreated {
            do {
                if chapter.isStopping {
                    try await cloud.delete(zone: zone)
                    try change { $0.chapters[zone] = nil }
                } else {
                    // Only a zone this device never had is made; one that is
                    // gone later was stopped somewhere and stays gone.
                    try await cloud.create(zone: zone)
                    try change { $0.chapters[zone]?.isCreated = true }
                }
            } catch {
                report.failed.append(zone)
            }
        }
        let listed = Set(try await cloud.zoneNames().filter(ChapterZone.isName))
        var read: [String: [ChapterZoneRecord]] = [:]
        for zone in listed.union(try load().chapters.filter(\.value.isCreated).keys).sorted() where !report.failed.contains(zone) {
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
        let copy = read.isEmpty ? ChapterLibraryCopy(records: [], notYet: [], stillDeleting: []) : try? await library.copy()
        report.readLibrary = copy != nil
        for zone in read.keys.sorted() {
            do {
                try learn(zone, from: read[zone] ?? [], library: copy?.records ?? [])
                try await write(zone, read: read[zone] ?? [], library: copy, firstUnseen: firstUnseen, now: now(), report: &report)
            } catch {
                report.failed.append(zone)
            }
        }
        return report
    }

    /// A zone this person's other device made: which chapter it is of, by the
    /// name of its title record, and its name.
    private func learn(_ zone: String, from records: [ChapterZoneRecord], library: [SyncRecord]) throws {
        let titles = records.filter { $0.type == .trip && $0.isMadeByMe && !$0.isAltered }
        var known = try load().chapters[zone]
        if known == nil {
            guard let trip = library.first(where: { trip in
                trip.type == .trip && titles.contains { $0.name == ChapterZone.recordName(.trip, trip.id, in: zone) }
            }) else { throw Failure.unknownZone }
            known = State.Chapter(chapterID: trip.id, name: "", isNameSent: true, isCreated: true)
        }
        guard var chapter = known else { return }
        let own = ChapterZone.recordName(.trip, chapter.chapterID, in: zone)
        if chapter.isNameSent, let name = titles.first(where: { $0.name == own })?.fields["name"]?.stringValue { chapter.name = name }
        chapter.marks = records.map(\.normalized).reduce(into: [:]) { $0[$1.name] = $1.mark }
        let learned = chapter
        try change { $0.chapters[zone] = learned }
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
            zoneName: zone, chapterID: chapter.chapterID, title: chapter.name, acts: chapter.acts, firstUnseen: firstUnseen,
            zone: read, library: copy, previews: previews, now: now
        )
        if plan.altered > 0 { report.altered[zone] = plan.altered }
        // Before sending: if the answer is lost, an add made here afterwards
        // still knows which mark it saw.
        try change { $0.chapters[zone]?.marks = plan.marks }
        try await save(plan.removals, in: zone)
        try change { $0.chapters[zone]?.acts.removeAll { plan.settledByRemovals.contains($0.number) } }
        try await save(plan.updates, in: zone)
        try await save(plan.additions, in: zone)
        try change { state in
            state.chapters[zone]?.acts.removeAll { plan.settled.contains($0.number) }
            if copy != nil, state.chapters[zone]?.name == chapter.name { state.chapters[zone]?.isNameSent = true }
        }
        if !plan.notAdded.isEmpty { report.notAdded[zone] = plan.notAdded }
    }

    private func save(_ groups: [[ChapterZoneWrite]], in zone: String) async throws {
        var batch: [ChapterZoneWrite] = []
        for group in groups {
            if !batch.isEmpty, batch.count + group.count > Self.batch {
                try await cloud.save(batch, in: zone)
                batch = []
            }
            batch += group
        }
        if !batch.isEmpty { try await cloud.save(batch, in: zone) }
    }

    // MARK: On disk

    private static func note(_ kind: ChapterAct.Kind, _ photoIDs: [String], at date: Date, zone: String, in state: inout State) throws {
        guard var chapter = state.chapters[zone] else { throw Failure.unknownZone }
        for id in photoIDs {
            let sawMark = kind == .add ? chapter.marks[ChapterZone.recordName(.mediaItem, id, in: zone)] : nil
            chapter.acts.append(ChapterAct(
                kind: kind, photoID: id, at: SyncRecord.normalizedDate(date), number: state.nextNumber, sawMark: sawMark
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
