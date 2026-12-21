// high-risk: sharing: the library as sync records, kept between reconciles
import Foundation
import MomentsCore
import SwiftData

/// The library as sync records, kept between reconciles.
///
/// Sharing compares the whole library with what the server holds a moment
/// after every save. It used to read all fifteen kinds of record again each
/// time, so one memory written with sharing on read every photo, place and
/// memory in the library. This copy is read whole once (at start, and
/// whenever it cannot be sure it is current) and afterwards re-reads only the
/// rows a save named.
///
/// It reads whole again when:
/// - it was never read, or ``invalidate()`` was called (for example after a
///   failed apply or save, a missing `didSave` notice, or a read against a
///   context with unsaved changes);
/// - the context currently has unsaved changes (`context.hasChanges`), in
///   which case the whole read is returned without caching uncommitted row
///   identifiers;
/// - a save could not say what it changed;
/// - a save deleted a place, a trip, or a local decision: other rows that
///   pointed at it may lose that link or cached decision without being named;
/// - a query for named rows found none of them (the fetch did not work).
///
/// Records come back kind by kind, in the order `SyncModelCoding.allRecords(in:)`
/// uses, and by id within a kind.
final class SyncLibrarySnapshot {
    /// What one read gave back.
    struct Read {
        var records: [SyncRecord]
        /// True when every row was read.
        var wasWhole: Bool
        /// Photo ids whose rows were re-read or removed by a partial read.
        var touchedMediaIDs: Set<String>
    }

    /// Kinds in the order of a whole read.
    static let typeOrder: [SyncRecordType] = [
        .place, .tag, .userGroup, .trip, .mediaItem, .memory, .memoryRevision, .comment,
        .mediaTag, .favorite, .placeOverride, .userGroupItem, .photoNote, .placeNote, .collectionMemory,
        .person, .peopleGroup, .knownPlaceBook, .faceObservation,
        .circleMeta, .dailyMoment, .dailyReply, .dailyReaction,
        .memoryStamp, .timeCapsule, .milestoneDate, .wishlistPlace, .voiceMemory
    ]

    /// Deleting one of these can change rows a save does not name (a photo's
    /// place, a place's parent, or a person's relation/group/known-places
    /// decision), so it means a whole read.
    static let deletionsReadWhole: Set<String> = [
        String(describing: Place.self),
        String(describing: Trip.self),
        String(describing: LocalDecision.self)
    ]

    private let dailyCirclesEnabled: @Sendable () -> Bool
    private let coupleRitualsEnabled: @Sendable () -> Bool
    private let scaleEnabled: @Sendable () -> Bool

    init(
        dailyCirclesEnabled: @escaping @Sendable () -> Bool = { DailyCirclesFlag.isEnabled },
        coupleRitualsEnabled: @escaping @Sendable () -> Bool = { CoupleRitualsFlag.isEnabled },
        scaleEnabled: @escaping @Sendable () -> Bool = { SyncScaleFlag.isEnabled }
    ) {
        self.dailyCirclesEnabled = dailyCirclesEnabled
        self.coupleRitualsEnabled = coupleRitualsEnabled
        self.scaleEnabled = scaleEnabled
    }

    private var rows: [SyncRecordType: [PersistentIdentifier: SyncRecord]] = [:]
    /// Decision-backed records (`.peopleGroup`, `.knownPlaceBook`), keyed by
    /// record ID rather than a single SwiftData row.
    private var decisionRecords: [SyncRecordType: [String: SyncRecord]] = [:]
    /// Cached `Person` and `Trip` decision fields from `LocalDecision`, kept
    /// in step with `rows[.person]` and `rows[.trip]`.
    private var relationsByPerson: [String: String] = [:]
    private var keyFacesByPerson: [String: String] = [:]
    private var coverChoicesByTrip: [String: String] = [:]
    private var coverFocusesByTrip: [String: [String: CoverFocus]] = [:]
    // Only a consecutive read of named memory/photo rows can use the
    // previous comparison. A whole read, intervening flush or phone lookup
    // breaks the chain, including when a read fails partway through.
    private(set) var readID = UUID()
    private(set) var memoryDelta: (previous: UUID, keys: Set<SyncRecordKey>)?

    private func breakReadChain() {
        readID = UUID()
        memoryDelta = nil
    }

    private var isLoaded = false
    private var cachedDailyCirclesEnabled: Bool?
    private var cachedCoupleRitualsEnabled: Bool?
    private var pending = SyncLocalChanges()

    private var flagsChanged: Bool {
        cachedDailyCirclesEnabled != dailyCirclesEnabled()
            || cachedCoupleRitualsEnabled != coupleRitualsEnabled()
    }

    /// Whole reads and rows re-read, for tests and the page probe.
    private(set) var wholeReads = 0
    private(set) var rowsReread = 0
    #if DEBUG
    private(set) var orderedRebuildCount = 0
    #endif

    /// The next read is a whole one.
    func invalidate() {
        breakReadChain()
        isLoaded = false
        cachedDailyCirclesEnabled = nil
        cachedCoupleRitualsEnabled = nil
        pending = SyncLocalChanges()
        rows.removeAll(keepingCapacity: false)
        decisionRecords.removeAll(keepingCapacity: false)
        orderedMemo = nil
    }

    /// Rows saved or deleted since the last read. Dropped while there is no
    /// copy yet: the next read is a whole one anyway. Unknown saves and
    /// deletions in ``deletionsReadWhole`` invalidate immediately so a later
    /// out-of-order merge can never hide them.
    func note(_ changes: SyncLocalChanges) {
        guard isLoaded else { return }
        if !changes.isKnown || changes.deleted.contains(where: { Self.deletionsReadWhole.contains($0.entityName) }) {
            invalidate()
            return
        }
        pending.merge(changes)
    }

    /// Applies queued `pending` changes into the cached rows without building
    /// the sorted `ordered()` array. Falls back to `invalidate()` if the
    /// context has unsaved edits, a whole-read deletion arrived, or `reread`
    /// fails, so flushing after `save()` never forces an eager whole read.
    @discardableResult
    func flushPending(in context: ModelContext) -> Set<String> {
        breakReadChain()
        guard isLoaded else { return [] }
        if context.hasChanges || flagsChanged {
            invalidate()
            return []
        }
        let changes = pending
        pending = SyncLocalChanges()
        guard !changes.isEmpty else { return [] }
        if !changes.isKnown || changes.deleted.contains(where: { Self.deletionsReadWhole.contains($0.entityName) }) {
            invalidate()
            return []
        }
        orderedMemo = nil
        var touched = Set<String>()
        do {
            guard try reread(changes, in: context, touched: &touched) else {
                invalidate()
                return []
            }
        } catch {
            invalidate()
            return []
        }
        return touched
    }

    func read(in context: ModelContext) throws -> Read {
        let previous = readID
        breakReadChain()
        if context.hasChanges {
            invalidate()
            let whole = try readWhole(in: context)
            invalidate()
            return whole
        }
        let changes = pending
        pending = SyncLocalChanges()
        if !isLoaded || flagsChanged || !changes.isKnown || changes.deleted.contains(where: { Self.deletionsReadWhole.contains($0.entityName) }) {
            return try readWhole(in: context)
        }
        var touched = Set<String>()
        if !changes.isEmpty {
            orderedMemo = nil
            do {
                guard try reread(changes, in: context, touched: &touched) else { return try readWhole(in: context) }
            } catch {
                // Half re-read: the copy is no longer known to be right.
                invalidate()
                throw error
            }
        }
        if changes.deleted.isEmpty, !changes.saved.isEmpty {
            var keys = Set<SyncRecordKey>()
            for id in changes.saved {
                guard let type = Self.recordType(of: id.entityName),
                      type == .memory || type == .mediaItem,
                      let row = rows[type]?[id] else {
                    keys.removeAll()
                    break
                }
                keys.insert(row.key)
            }
            if keys.contains(where: { $0.type == .memory }) {
                memoryDelta = (previous, keys)
            }
        }
        return Read(records: ordered(), wasWhole: false, touchedMediaIDs: touched)
    }

    // MARK: Whole read

    private func readWhole(in context: ModelContext) throws -> Read {
        isLoaded = false
        var fresh: [SyncRecordType: [PersistentIdentifier: SyncRecord]] = [:]
        func add<M: PersistentModel>(_ type: SyncRecordType, _ models: [M], _ encode: (M) -> SyncRecord) {
            var byRow: [PersistentIdentifier: SyncRecord] = [:]
            byRow.reserveCapacity(models.count)
            for model in models { byRow[model.persistentModelID] = encode(model) }
            fresh[type] = byRow
        }
        let dailyEnabled = dailyCirclesEnabled()
        let ritualsEnabled = coupleRitualsEnabled()
        let decisions = try SyncModelCoding.decisionSnapshot(
            in: context,
            dailyCirclesEnabled: dailyEnabled,
            coupleRitualsEnabled: ritualsEnabled
        )
        add(.place, try context.fetch(FetchDescriptor<Place>())) { SyncModelCoding.record($0) }
        add(.tag, try context.fetch(FetchDescriptor<Tag>())) { SyncModelCoding.record($0) }
        add(.userGroup, try context.fetch(FetchDescriptor<UserGroup>())) { SyncModelCoding.record($0) }
        add(.trip, try context.fetch(FetchDescriptor<Trip>())) { trip in
            SyncModelCoding.record(trip, coverChoices: decisions.coverChoices, coverFocuses: decisions.coverFocuses)
        }
        add(.mediaItem, try context.fetch(FetchDescriptor<MediaItem>())) { SyncModelCoding.record($0) }
        add(.memory, try context.fetch(FetchDescriptor<Memory>())) { SyncModelCoding.record($0) }
        add(.memoryRevision, try context.fetch(FetchDescriptor<MemoryRevision>())) { SyncModelCoding.record($0) }
        add(.comment, try context.fetch(FetchDescriptor<Comment>())) { SyncModelCoding.record($0) }
        add(.mediaTag, try context.fetch(FetchDescriptor<MediaTag>())) { SyncModelCoding.record($0) }
        add(.favorite, try context.fetch(FetchDescriptor<Favorite>())) { SyncModelCoding.record($0) }
        add(.placeOverride, try context.fetch(FetchDescriptor<PlaceOverride>())) { SyncModelCoding.record($0) }
        add(.userGroupItem, try context.fetch(FetchDescriptor<UserGroupItem>())) { SyncModelCoding.record($0) }
        add(.photoNote, try context.fetch(FetchDescriptor<PhotoNote>())) { SyncModelCoding.record($0) }
        add(.placeNote, try context.fetch(FetchDescriptor<PlaceNote>())) { SyncModelCoding.record($0) }
        add(.collectionMemory, try context.fetch(FetchDescriptor<CollectionMemory>())) { SyncModelCoding.record($0) }
        add(.person, try context.fetch(FetchDescriptor<Person>())) { person in
            SyncModelCoding.record(person, relation: decisions.relations[person.id], keyFaceID: decisions.keyFaces[person.id])
        }
        add(.faceObservation, try context.fetch(FetchDescriptor<FaceObservation>())) { SyncModelCoding.record($0) }
        add(.circleMeta, try context.fetch(FetchDescriptor<DailyCircle>())) { SyncModelCoding.record($0) }
        add(.dailyMoment, try context.fetch(FetchDescriptor<DailyMoment>())) { SyncModelCoding.record($0) }
        add(.dailyReply, try context.fetch(FetchDescriptor<DailyReply>())) { SyncModelCoding.record($0) }
        add(.dailyReaction, try context.fetch(FetchDescriptor<DailyReaction>())) { SyncModelCoding.record($0) }
        add(.memoryStamp, try context.fetch(FetchDescriptor<MemoryStamp>())) { SyncModelCoding.record($0) }
        add(.timeCapsule, try context.fetch(FetchDescriptor<TimeCapsule>())) { SyncModelCoding.record($0) }
        add(.milestoneDate, try context.fetch(FetchDescriptor<MilestoneDate>())) { SyncModelCoding.record($0) }
        add(.wishlistPlace, try context.fetch(FetchDescriptor<WishlistPlace>())) { SyncModelCoding.record($0) }
        add(.voiceMemory, try context.fetch(FetchDescriptor<VoiceMemory>())) { SyncModelCoding.record($0) }
        var freshDecisions: [SyncRecordType: [String: SyncRecord]] = [:]
        if !decisions.peopleGroups.isEmpty {
            freshDecisions[.peopleGroup] = Dictionary(uniqueKeysWithValues: decisions.peopleGroups.map { ($0.id, $0) })
        }
        if let book = decisions.knownPlaceBook {
            freshDecisions[.knownPlaceBook] = [book.id: book]
        }
        rows = fresh
        decisionRecords = freshDecisions
        relationsByPerson = decisions.relations
        keyFacesByPerson = decisions.keyFaces
        coverChoicesByTrip = decisions.coverChoices
        coverFocusesByTrip = decisions.coverFocuses
        orderedMemo = nil
        cachedDailyCirclesEnabled = dailyEnabled
        cachedCoupleRitualsEnabled = ritualsEnabled
        isLoaded = true
        wholeReads += 1
        return Read(records: ordered(), wasWhole: true, touchedMediaIDs: [])
    }

    /// Kind by kind, and within a kind by id (then by content, for two rows
    /// that share an id), so the order is the same from pass to pass: the
    /// scope keeps the first of two places with one id, and must keep the
    /// same one each time. Built again only after rows changed.
    private var orderedMemo: [SyncRecord]?

    private func ordered() -> [SyncRecord] {
        if let orderedMemo { return orderedMemo }
        #if DEBUG
        orderedRebuildCount += 1
        #endif
        var records: [SyncRecord] = []
        let total = rows.values.reduce(0) { $0 + $1.count } + decisionRecords.values.reduce(0) { $0 + $1.count }
        records.reserveCapacity(total)
        for type in Self.typeOrder {
            if let byRow = rows[type] {
                let sorted: [SyncRecord] = byRow.values.sorted { (left: SyncRecord, right: SyncRecord) -> Bool in
                    left.id != right.id ? left.id < right.id : left.digest < right.digest
                }
                records.append(contentsOf: sorted)
            } else if let byID = decisionRecords[type] {
                let sorted: [SyncRecord] = byID.values.sorted { (left: SyncRecord, right: SyncRecord) -> Bool in
                    left.id != right.id ? left.id < right.id : left.digest < right.digest
                }
                records.append(contentsOf: sorted)
            }
        }
        orderedMemo = records
        return records
    }

    // MARK: Re-reading named rows

    /// False when the rows could not be read (the caller reads whole).
    private func reread(_ changes: SyncLocalChanges, in context: ModelContext, touched: inout Set<String>) throws -> Bool {
        for id in changes.deleted {
            guard let type = Self.recordType(of: id.entityName) else { continue }
            if let removed = rows[type]?.removeValue(forKey: id), type == .mediaItem { touched.insert(removed.id) }
        }
        let byEntity = Dictionary(grouping: changes.saved, by: \.entityName)
        let decisionSaved = byEntity[String(describing: LocalDecision.self)] != nil
        var personDecisionsChanged = false
        var tripDecisionsChanged = false
        if decisionSaved {
            let decisions = try SyncModelCoding.decisionSnapshot(
                in: context,
                dailyCirclesEnabled: dailyCirclesEnabled(),
                coupleRitualsEnabled: coupleRitualsEnabled()
            )
            personDecisionsChanged = decisions.relations != relationsByPerson || decisions.keyFaces != keyFacesByPerson
            tripDecisionsChanged = decisions.coverChoices != coverChoicesByTrip || decisions.coverFocuses != coverFocusesByTrip
            relationsByPerson = decisions.relations
            keyFacesByPerson = decisions.keyFaces
            coverChoicesByTrip = decisions.coverChoices
            coverFocusesByTrip = decisions.coverFocuses
            if decisions.peopleGroups.isEmpty {
                decisionRecords.removeValue(forKey: .peopleGroup)
            } else {
                decisionRecords[.peopleGroup] = Dictionary(uniqueKeysWithValues: decisions.peopleGroups.map { ($0.id, $0) })
            }
            if let book = decisions.knownPlaceBook {
                decisionRecords[.knownPlaceBook] = [book.id: book]
            } else {
                decisionRecords.removeValue(forKey: .knownPlaceBook)
            }
            if personDecisionsChanged {
                try reencodePeople(in: context)
            }
            if tripDecisionsChanged {
                try reencodeTrips(in: context)
            }
        }
        for (entity, ids) in byEntity {
            let found: Bool
            switch entity {
            case String(describing: Place.self): found = try reread(Place.self, .place, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: Tag.self): found = try reread(Tag.self, .tag, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: UserGroup.self): found = try reread(UserGroup.self, .userGroup, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: Trip.self):
                if tripDecisionsChanged {
                    found = true
                } else {
                    let coverChoices = coverChoicesByTrip
                    let coverFocuses = coverFocusesByTrip
                    found = try reread(Trip.self, .trip, ids, in: context, touched: &touched) {
                        SyncModelCoding.record($0, coverChoices: coverChoices, coverFocuses: coverFocuses)
                    }
                }
            case String(describing: MediaItem.self): found = try reread(MediaItem.self, .mediaItem, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: Memory.self): found = try reread(Memory.self, .memory, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: MemoryRevision.self): found = try reread(MemoryRevision.self, .memoryRevision, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: Comment.self): found = try reread(Comment.self, .comment, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: MediaTag.self): found = try reread(MediaTag.self, .mediaTag, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: Favorite.self): found = try reread(Favorite.self, .favorite, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: PlaceOverride.self): found = try reread(PlaceOverride.self, .placeOverride, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: UserGroupItem.self): found = try reread(UserGroupItem.self, .userGroupItem, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: PhotoNote.self): found = try reread(PhotoNote.self, .photoNote, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: PlaceNote.self): found = try reread(PlaceNote.self, .placeNote, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: CollectionMemory.self): found = try reread(CollectionMemory.self, .collectionMemory, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: Person.self):
                if personDecisionsChanged {
                    found = true
                } else {
                    let relations = relationsByPerson
                    let keyFaces = keyFacesByPerson
                    found = try reread(Person.self, .person, ids, in: context, touched: &touched) {
                        SyncModelCoding.record($0, relation: relations[$0.id], keyFaceID: keyFaces[$0.id])
                    }
                }
            case String(describing: FaceObservation.self): found = try reread(FaceObservation.self, .faceObservation, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: DailyCircle.self): found = try reread(DailyCircle.self, .circleMeta, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: DailyMoment.self): found = try reread(DailyMoment.self, .dailyMoment, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: DailyReply.self): found = try reread(DailyReply.self, .dailyReply, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: DailyReaction.self): found = try reread(DailyReaction.self, .dailyReaction, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: MemoryStamp.self): found = try reread(MemoryStamp.self, .memoryStamp, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: TimeCapsule.self): found = try reread(TimeCapsule.self, .timeCapsule, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: MilestoneDate.self): found = try reread(MilestoneDate.self, .milestoneDate, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: WishlistPlace.self): found = try reread(WishlistPlace.self, .wishlistPlace, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: VoiceMemory.self): found = try reread(VoiceMemory.self, .voiceMemory, ids, in: context, touched: &touched) { SyncModelCoding.record($0) }
            case String(describing: LocalDecision.self): found = true
            default: found = true
            }
            if !found { return false }
        }
        return true
    }

    /// The named rows by persistent id, a chunk to a query. A fetch gives
    /// the values another context saved; `model(for:)` alone could hand
    /// back a model this context read earlier, with its old values. A row a
    /// query that found others did not return was deleted since: removed.
    private func reread<M: PersistentModel>(
        _ model: M.Type,
        _ type: SyncRecordType,
        _ ids: [PersistentIdentifier],
        in context: ModelContext,
        touched: inout Set<String>,
        encode: (M) -> SyncRecord
    ) throws -> Bool {
        for start in stride(from: 0, to: ids.count, by: 200) {
            let chunk: [PersistentIdentifier] = Array(ids[start..<min(start + 200, ids.count)])
            let descriptor = FetchDescriptor<M>(predicate: #Predicate<M> { chunk.contains($0.persistentModelID) })
            let found: [M] = try context.fetch(descriptor)
            // Nothing back for rows just saved means the fetch did not work.
            if found.isEmpty { return false }
            var missing = Set(chunk)
            for row in found {
                let id = row.persistentModelID
                missing.remove(id)
                let record = encode(row)
                rows[type, default: [:]][id] = record
                if type == .mediaItem { touched.insert(record.id) }
            }
            for id in missing {
                if let removed = rows[type]?.removeValue(forKey: id), type == .mediaItem { touched.insert(removed.id) }
            }
            rowsReread += found.count
        }
        return true
    }

    static func recordType(of entityName: String) -> SyncRecordType? {
        if entityName == String(describing: DailyCircle.self) { return .circleMeta }
        return SyncRecordType(rawValue: entityName)
    }

    private func reencodePeople(in context: ModelContext) throws {
        let people = try context.fetch(FetchDescriptor<Person>())
        var byRow: [PersistentIdentifier: SyncRecord] = [:]
        byRow.reserveCapacity(people.count)
        for person in people {
            byRow[person.persistentModelID] = SyncModelCoding.record(
                person,
                relation: relationsByPerson[person.id],
                keyFaceID: keyFacesByPerson[person.id]
            )
        }
        rows[.person] = byRow
        rowsReread += people.count
    }

    private func reencodeTrips(in context: ModelContext) throws {
        let trips = try context.fetch(FetchDescriptor<Trip>())
        var byRow: [PersistentIdentifier: SyncRecord] = [:]
        byRow.reserveCapacity(trips.count)
        for trip in trips {
            byRow[trip.persistentModelID] = SyncModelCoding.record(
                trip,
                coverChoices: coverChoicesByTrip,
                coverFocuses: coverFocusesByTrip
            )
        }
        rows[.trip] = byRow
        rowsReread += trips.count
    }

    /// Resolves `changes` (row identifiers from `ModelContext.didSave`) into
    /// sync record keys for the iPhone's push-only sync path, updating the
    /// kept snapshot when it is already loaded. Never infers deletions from
    /// missing rows.
    func resolveKeys(
        for changes: SyncLocalChanges,
        in context: ModelContext
    ) throws -> (saved: Set<SyncRecordKey>, deleted: Set<SyncRecordKey>, unknownRows: Bool) {
        breakReadChain()
        guard changes.isKnown else {
            invalidate()
            return ([], [], true)
        }
        if context.hasChanges {
            invalidate()
        } else if isLoaded && !pending.isEmpty {
            if scaleEnabled() {
                _ = flushPending(in: context)
            } else {
                _ = try read(in: context)
            }
        }
        var savedKeys = Set<SyncRecordKey>()
        var deletedKeys = Set<SyncRecordKey>()
        var unknownRows = false

        do {
            let localDecisionEntity = String(describing: LocalDecision.self)
            let deletedLocalDecision = changes.deleted.contains { $0.entityName == localDecisionEntity }
            if dailyCirclesEnabled(), deletedLocalDecision {
                let bindingRecordID = CrossDeviceSyncKeys.personRecipientBindingsRecordID
                let hadBinding = !isLoaded || decisionRecords[.peopleGroup]?[bindingRecordID] != nil
                if hadBinding {
                    let bindingKeyName = PeopleDecisionKeys.recipientBindings
                    let stillPresent = try SyncModelCoding.find(
                        LocalDecision.self,
                        #Predicate { $0.key == bindingKeyName },
                        in: context
                    ) != nil
                    if !stillPresent {
                        deletedKeys.insert(SyncRecordKey(.peopleGroup, bindingRecordID))
                    }
                }
            }
            if isLoaded {
                if changes.deleted.contains(where: { Self.deletionsReadWhole.contains($0.entityName) }) {
                    for id in changes.deleted {
                        if let type = Self.recordType(of: id.entityName), let removed = rows[type]?[id] {
                            deletedKeys.insert(removed.key)
                        }
                    }
                    invalidate()
                } else {
                    for id in changes.deleted {
                        guard let type = Self.recordType(of: id.entityName) else { continue }
                        if let removed = rows[type]?.removeValue(forKey: id) {
                            deletedKeys.insert(removed.key)
                        }
                    }
                    if !changes.deleted.isEmpty { orderedMemo = nil }
                }
            }

            let byEntity = Dictionary(grouping: changes.saved, by: \.entityName)
            let needsDecisions = byEntity[String(describing: Person.self)] != nil
                || byEntity[String(describing: Trip.self)] != nil
                || byEntity[localDecisionEntity] != nil
            let decisions: SyncModelCoding.DecisionSnapshot? =
                needsDecisions ? try SyncModelCoding.decisionSnapshot(
                    in: context,
                    dailyCirclesEnabled: dailyCirclesEnabled(),
                    coupleRitualsEnabled: coupleRitualsEnabled()
                ) : nil
            if let decisions, byEntity[localDecisionEntity] != nil {
                for group in decisions.peopleGroups { savedKeys.insert(group.key) }
                if let book = decisions.knownPlaceBook { savedKeys.insert(book.key) }
                if isLoaded {
                    let previousRelations = relationsByPerson
                    let previousKeyFaces = keyFacesByPerson
                    let previousCoverChoices = coverChoicesByTrip
                    let previousCoverFocuses = coverFocusesByTrip
                    for personID in Set(previousRelations.keys).union(decisions.relations.keys) where previousRelations[personID] != decisions.relations[personID] {
                        savedKeys.insert(SyncRecordKey(.person, personID))
                    }
                    for personID in Set(previousKeyFaces.keys).union(decisions.keyFaces.keys) where previousKeyFaces[personID] != decisions.keyFaces[personID] {
                        savedKeys.insert(SyncRecordKey(.person, personID))
                    }
                    let previousGroups = Set(decisionRecords[.peopleGroup]?.keys ?? Dictionary<String, SyncRecord>().keys)
                    let currentGroups = Set(decisions.peopleGroups.map(\.id))
                    for removed in previousGroups.subtracting(currentGroups) {
                        deletedKeys.insert(SyncRecordKey(.peopleGroup, removed))
                    }
                    if decisionRecords[.knownPlaceBook] != nil, decisions.knownPlaceBook == nil {
                        deletedKeys.insert(SyncRecordKey(.knownPlaceBook, OwnZonePeopleCodec.knownPlaceBookRecordID))
                    }
                    let personDecisionsChanged = decisions.relations != previousRelations || decisions.keyFaces != previousKeyFaces
                    let tripDecisionsChanged = decisions.coverChoices != previousCoverChoices || decisions.coverFocuses != previousCoverFocuses
                    relationsByPerson = decisions.relations
                    keyFacesByPerson = decisions.keyFaces
                    coverChoicesByTrip = decisions.coverChoices
                    coverFocusesByTrip = decisions.coverFocuses
                    decisionRecords[.peopleGroup] = decisions.peopleGroups.isEmpty
                        ? nil
                        : Dictionary(uniqueKeysWithValues: decisions.peopleGroups.map { ($0.id, $0) })
                    decisionRecords[.knownPlaceBook] = decisions.knownPlaceBook.map { [$0.id: $0] }
                    orderedMemo = nil
                    if personDecisionsChanged {
                        try reencodePeople(in: context)
                    }
                    if tripDecisionsChanged {
                        try reencodeTrips(in: context)
                    }
                }
            }
            for (entity, ids) in byEntity {
                let fetched: [(PersistentIdentifier, SyncRecord)]?
                switch entity {
                case String(describing: Place.self): fetched = try fetchRows(Place.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: Tag.self): fetched = try fetchRows(Tag.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: UserGroup.self): fetched = try fetchRows(UserGroup.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: Trip.self):
                    let coverChoices = decisions?.coverChoices ?? coverChoicesByTrip
                    let coverFocuses = decisions?.coverFocuses ?? coverFocusesByTrip
                    fetched = try fetchRows(Trip.self, ids, in: context) {
                        SyncModelCoding.record($0, coverChoices: coverChoices, coverFocuses: coverFocuses)
                    }
                case String(describing: MediaItem.self): fetched = try fetchRows(MediaItem.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: Memory.self): fetched = try fetchRows(Memory.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: MemoryRevision.self): fetched = try fetchRows(MemoryRevision.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: Comment.self): fetched = try fetchRows(Comment.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: MediaTag.self): fetched = try fetchRows(MediaTag.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: Favorite.self): fetched = try fetchRows(Favorite.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: PlaceOverride.self): fetched = try fetchRows(PlaceOverride.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: UserGroupItem.self): fetched = try fetchRows(UserGroupItem.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: PhotoNote.self): fetched = try fetchRows(PhotoNote.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: PlaceNote.self): fetched = try fetchRows(PlaceNote.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: CollectionMemory.self): fetched = try fetchRows(CollectionMemory.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: Person.self):
                    let relations = decisions?.relations ?? relationsByPerson
                    let keyFaces = decisions?.keyFaces ?? keyFacesByPerson
                    fetched = try fetchRows(Person.self, ids, in: context) {
                        SyncModelCoding.record($0, relation: relations[$0.id], keyFaceID: keyFaces[$0.id])
                    }
                case String(describing: FaceObservation.self): fetched = try fetchRows(FaceObservation.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: DailyCircle.self): fetched = try fetchRows(DailyCircle.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: DailyMoment.self): fetched = try fetchRows(DailyMoment.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: DailyReply.self): fetched = try fetchRows(DailyReply.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: DailyReaction.self): fetched = try fetchRows(DailyReaction.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: MemoryStamp.self): fetched = try fetchRows(MemoryStamp.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: TimeCapsule.self): fetched = try fetchRows(TimeCapsule.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: MilestoneDate.self): fetched = try fetchRows(MilestoneDate.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: WishlistPlace.self): fetched = try fetchRows(WishlistPlace.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: VoiceMemory.self): fetched = try fetchRows(VoiceMemory.self, ids, in: context) { SyncModelCoding.record($0) }
                case String(describing: LocalDecision.self): fetched = []
                default: fetched = []
                }
                if let fetched {
                    for (id, record) in fetched {
                        savedKeys.insert(record.key)
                        if isLoaded {
                            rows[record.type, default: [:]][id] = record
                            orderedMemo = nil
                        }
                    }
                } else {
                    unknownRows = true
                    if isLoaded { invalidate() }
                }
            }
        } catch {
            invalidate()
            throw error
        }
        return (savedKeys, deletedKeys, unknownRows)
    }

    private func fetchRows<M: PersistentModel>(
        _ model: M.Type,
        _ ids: [PersistentIdentifier],
        in context: ModelContext,
        encode: (M) -> SyncRecord
    ) throws -> [(PersistentIdentifier, SyncRecord)]? {
        var result: [(PersistentIdentifier, SyncRecord)] = []
        for start in stride(from: 0, to: ids.count, by: 200) {
            let chunk: [PersistentIdentifier] = Array(ids[start..<min(start + 200, ids.count)])
            let descriptor = FetchDescriptor<M>(predicate: #Predicate<M> { chunk.contains($0.persistentModelID) })
            let found: [M] = try context.fetch(descriptor)
            if found.isEmpty { return nil }
            for row in found {
                result.append((row.persistentModelID, encode(row)))
            }
        }
        return result
    }
}
