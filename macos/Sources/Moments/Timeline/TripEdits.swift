import Foundation
import MomentsCore
import SwiftData

/// Changes to which photos a trip holds: new dates, a day added or taken
/// out, a trip split in two or two trips merged. Every change can be undone
/// in one step.
///
/// Changing the dates re-sorts photos on its own:
/// - photos in the new dates that belong to no trip join;
/// - the trip's photos outside the new dates leave ("Not in a chapter");
/// - photos in the new dates that another trip holds stay there and are
///   offered afterwards;
/// - photos someone placed by hand (`TripAssignmentLocks`) and photos
///   without a date never move.
/// Adding or removing a day, splitting and merging are done by hand, so
/// they move what was asked for and lock it.
enum TripEdits {
    struct Member: Equatable {
        let id: String
        /// The photo's own `yyyy-MM-dd`, the day the Trips page shows it under.
        let dayKey: String?
        let tripID: String?
        let isLocked: Bool
    }

    struct Plan: Equatable {
        var joining: [String] = []
        var leaving: [String] = []
        /// Photos in the new dates that another trip holds, by that trip's id.
        var elsewhere: [String: [String]] = [:]
    }

    /// From the start day's midnight to the end day's last second.
    static func range(start: Date, end: Date, calendar: Calendar) -> ClosedRange<Date> {
        let first = calendar.startOfDay(for: min(start, end))
        return first...endOfDay(max(start, end), calendar: calendar)
    }

    static func endOfDay(_ date: Date, calendar: Calendar) -> Date {
        let day = calendar.startOfDay(for: date)
        let next = calendar.date(byAdding: .day, value: 1, to: day) ?? day
        return next.addingTimeInterval(-1)
    }

    /// The photo's own day, as the Trips page groups it: its local day from
    /// import, so a trip abroad keeps its days whatever the Mac's time zone.
    static func dayKey(_ item: MediaItem) -> String? { PhotoNoteDay.key(for: item) }

    static func dayKey(_ date: Date, calendar: Calendar) -> String { PhotoNoteDay.key(for: date, calendar: calendar) }

    /// Midnight of a `yyyy-MM-dd` day in `calendar`.
    static func dayStart(_ key: String, calendar: Calendar) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    /// `first` and `last` are `yyyy-MM-dd`, both included.
    static func plan(tripID: String, first: String, last: String, members: [Member]) -> Plan {
        var plan = Plan()
        for member in members where !member.isLocked {
            guard let key = member.dayKey else { continue }
            let inside = key >= first && key <= last
            if member.tripID == tripID {
                if !inside { plan.leaving.append(member.id) }
            } else if let other = member.tripID {
                if inside { plan.elsewhere[other, default: []].append(member.id) }
            } else if inside {
                plan.joining.append(member.id)
            }
        }
        return plan
    }

    // MARK: Undo

    struct TripState: Sendable {
        let name: String
        let overrideName: String?
        let startDate: Date?
        let endDate: Date?
        let suggestionStatusRaw: String?
        let confirmedAt: Date?
        let mergeOverrideID: String?
        let splitOverrideDayKeys: String?
        let updatedBy: String?

        init(_ trip: Trip) {
            mergeOverrideID = trip.mergeOverrideID
            splitOverrideDayKeys = trip.splitOverrideDayKeys
            updatedBy = trip.updatedBy
            name = trip.name
            overrideName = trip.overrideName
            startDate = trip.startDate
            endDate = trip.endDate
            suggestionStatusRaw = trip.suggestionStatusRaw
            confirmedAt = trip.confirmedAt
        }
    }

    /// Everything one change touched, as it was before.
    struct Undo: Sendable {
        /// `nil` for a trip the change created.
        fileprivate(set) var trips: [String: TripState?] = [:]
        /// Each moved photo and the trip it was in.
        fileprivate(set) var items: [String: String?] = [:]
        fileprivate(set) var memoryKeys: [String: String] = [:]
        /// The sources of words about a day that named a chapter merged, split
        /// or deleted, as they were.
        fileprivate(set) var memorySources: [String: String] = [:]
        fileprivate(set) var newLocks: Set<String> = []
        /// Chapters that are not trips; `nil` for one the change created.
        fileprivate(set) var groups: [String: GroupState?] = [:]
        /// Chapter memberships by id; `nil` for one the change created.
        fileprivate(set) var memberships: [String: MembershipState?] = [:]
        /// Correction log entries this change wrote, oldest first, so an undo
        /// can point back at the entry it reverses.
        fileprivate(set) var correctionEntryIDs: [UUID] = []
        /// Trips whose dates this change was the first to set by hand.
        fileprivate(set) var newDatesByHand: Set<String> = []

        var isEmpty: Bool { trips.isEmpty && items.isEmpty && memoryKeys.isEmpty && groups.isEmpty && memberships.isEmpty }
    }

    struct GroupState: Sendable {
        let name: String
        let rulesData: Data
        let kindRaw: String
        let ownerAccountID: String
        let createdAt: Date

        init(_ group: UserGroup) {
            name = group.name
            rulesData = group.rulesData
            kindRaw = group.kindRaw
            ownerAccountID = group.ownerAccountID
            createdAt = group.createdAt
        }
    }

    struct MembershipState: Sendable {
        let groupID: String
        let mediaID: String
        let excluded: Bool
        let addedBy: String
        let addedAt: Date

        init(_ membership: UserGroupItem) {
            groupID = membership.groupID
            mediaID = membership.mediaID
            excluded = membership.excluded
            addedBy = membership.addedBy
            addedAt = membership.addedAt
        }
    }

    /// Records each thing before it changes, then saves.
    final class Session {
        let context: ModelContext
        let now: Date
        let calendar: Calendar
        private(set) var undo: Undo
        let defaults: any DecisionStore
        /// A change that hands off to another one (a new trip also sets its
        /// dates) logs only its own action.
        private var correctionLogPaused = false

        init(context: ModelContext, now: Date = .now, calendar: Calendar = .current, defaults: any DecisionStore = TripAssignmentLocks.store, continuing undo: Undo = Undo()) {
            self.context = context
            self.now = now
            self.calendar = calendar
            self.defaults = defaults
            self.undo = undo
        }

        func record(_ trip: Trip) {
            if undo.trips[trip.id] == nil { undo.trips[trip.id] = .some(TripState(trip)) }
        }

        func created(_ trip: Trip) {
            if undo.trips[trip.id] == nil { undo.trips[trip.id] = .some(nil) }
        }

        func record(_ group: UserGroup) {
            if undo.groups[group.id] == nil { undo.groups[group.id] = .some(GroupState(group)) }
        }

        func created(_ group: UserGroup) {
            if undo.groups[group.id] == nil { undo.groups[group.id] = .some(nil) }
        }

        func record(_ membership: UserGroupItem) {
            if undo.memberships[membership.id] == nil { undo.memberships[membership.id] = .some(MembershipState(membership)) }
        }

        func created(_ membership: UserGroupItem) {
            if undo.memberships[membership.id] == nil { undo.memberships[membership.id] = .some(nil) }
        }

        func move(_ item: MediaItem, to trip: Trip?, lock: Bool = false) {
            if undo.items[item.id] == nil { undo.items[item.id] = .some(item.trip?.id ?? item.tripID) }
            item.trip = trip
            item.tripID = trip?.id
            item.updatedAt = .edited(after: item.updatedAt, now: now)
            item.updatedBy = MomentsAccount.localID
            if lock, !TripAssignmentLocks.isLocked(item.id, defaults: defaults) {
                TripAssignmentLocks.lock(item.id, defaults: defaults)
                undo.newLocks.insert(item.id)
            }
        }

        /// `move(_:to:lock:)` for many photos at once: the locks are read
        /// and written once, not once a photo.
        func move(_ items: [MediaItem], to trip: Trip?, lock: Bool) {
            for item in items where undo.items[item.id] == nil {
                undo.items[item.id] = .some(item.trip?.id ?? item.tripID)
            }
            TripEdits.relink(items, to: trip)
            for item in items {
                item.tripID = trip?.id
                item.updatedAt = .edited(after: item.updatedAt, now: now)
                item.updatedBy = MomentsAccount.localID
            }
            guard lock else { return }
            var locked = TripAssignmentLocks.lockedIDs(defaults: defaults)
            var added = false
            for item in items where locked.insert(item.id).inserted {
                undo.newLocks.insert(item.id)
                added = true
            }
            if added { TripAssignmentLocks.setLocked(locked, defaults: defaults) }
        }

        /// Marks photos as placed by hand where they are, so no later
        /// regrouping moves them; Undo takes the new marks back.
        func lock(_ itemIDs: Set<String>) {
            var locked = TripAssignmentLocks.lockedIDs(defaults: defaults)
            let added = itemIDs.subtracting(locked)
            guard !added.isEmpty else { return }
            locked.formUnion(added)
            undo.newLocks.formUnion(added)
            TripAssignmentLocks.setLocked(locked, defaults: defaults)
        }

        func rekey(_ memory: CollectionMemory, to key: String) {
            if undo.memoryKeys[memory.id] == nil { undo.memoryKeys[memory.id] = memory.scopeKey }
            memory.scopeKey = key
            memory.updatedAt = .edited(after: memory.updatedAt, now: now)
        }

        /// Words typed about a day in `old` follow it into `new`, or leave the
        /// share when it is deleted (nil). `days`: only words about these.
        func moveSources(from old: String, to new: String?, days: (String) -> Bool = { _ in true }) {
            let scope = NoteMemoryScope.day.rawValue
            let words = (try? context.fetch(FetchDescriptor<CollectionMemory>(predicate: #Predicate { $0.scopeRaw == scope && $0.sourceNoteID != nil }))) ?? []
            for memory in words where AuthorNames.isLocal(memory.authorAccountID) && days(memory.scopeKey) {
                moveSource(of: memory, from: old, to: new)
            }
        }

        private func moveSource(of memory: CollectionMemory, from old: String, to new: String?) {
            guard let moved = SourceNotes.moved(memory.sourceNoteID, from: old, to: new) else { return }
            if undo.memorySources[memory.id] == nil { undo.memorySources[memory.id] = memory.sourceNoteID }
            memory.sourceNoteID = moved
            memory.updatedAt = .edited(after: memory.updatedAt, now: now)
        }

        func touch(_ trip: Trip) {
            trip.updatedAt = .edited(after: trip.updatedAt, now: now)
            trip.updatedBy = MomentsAccount.localID
        }

        /// The person set the trip's dates: an import later asks it only
        /// about photos inside them (`SameTripImport`).
        func setDatesByHand(_ trip: Trip) {
            var ids: Set<String> = SameTripImport.datesByHand(defaults: defaults)
            guard ids.insert(trip.id).inserted else { return }
            SameTripImport.setDatesByHand(ids, defaults: defaults)
            undo.newDatesByHand.insert(trip.id)
        }

        /// A save failed in this session (`TripEditWorker` then makes the
        /// change on the main context instead).
        private(set) var saveFailed = false

        func save() {
            if !context.saveOrReport() { saveFailed = true }
        }

        // MARK: Correction log

        var logsCorrections: Bool { !correctionLogPaused }

        func pauseCorrectionLog() { correctionLogPaused = true }

        func resumeCorrectionLog() { correctionLogPaused = false }

        /// One line in the local correction log; nothing about the edit waits
        /// for it. `before` and `after` are snapshots taken by the caller.
        func noteCorrection(
            _ action: TripCorrectionLog.Entry.Action,
            before: [TripCorrectionSnapshot],
            after: [TripCorrectionSnapshot],
            movedPhotoIDs: [String] = [],
            note: String? = nil
        ) {
            guard logsCorrections else { return }
            let id = TripCorrectionRecorder.record(
                action,
                before: before,
                after: after,
                movedPhotoIDs: movedPhotoIDs,
                note: note
            )
            undo.correctionEntryIDs.append(id)
        }

        /// Deferred correction log entry: snapshots are assembled off the edit's
        /// critical path in `TripCorrectionRecorder`'s background queue.
        func noteCorrectionDeferred(
            _ action: TripCorrectionLog.Entry.Action,
            before: [TripCorrectionDraft],
            after: [TripCorrectionDraft],
            movedPhotoIDs: [String] = [],
            note: String? = nil,
            outsideDelta: OutsideTripDelta = OutsideTripDelta()
        ) {
            guard logsCorrections else { return }
            let id = TripCorrectionRecorder.recordDeferred(
                action,
                before: before,
                after: after,
                movedPhotoIDs: movedPhotoIDs,
                note: note,
                outsideDelta: outsideDelta,
                container: context.container,
                calendar: calendar,
                now: now
            )
            undo.correctionEntryIDs.append(id)
        }

        /// Every photo an edit may count or move. Screenshots imported before
        /// they were skipped on import are shown nowhere, so no edit touches
        /// them or counts them.
        var allItems: [MediaItem] {
            (try? context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.isScreenshot == false }))) ?? []
        }
        var allTrips: [Trip] { (try? context.fetch(FetchDescriptor<Trip>())) ?? [] }

        /// The photos of `allItems` with these ids, read by id rather than
        /// the whole table.
        func items<S: Sequence>(withIDs ids: S) -> [MediaItem] where S.Element == String {
            ChunkedFetch.items(withIDs: ids, context: context).filter { (item: MediaItem) -> Bool in !item.isScreenshot }
        }

        /// The photos of `allItems` whose trip id is `tripID`, unsaved moves
        /// included (a fetch matches the context's pending changes).
        func items(inTrip tripID: String) -> [MediaItem] {
            let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.tripID == tripID && $0.isScreenshot == false })
            return (try? context.fetch(descriptor)) ?? []
        }
    }

    /// Points the photos' trip relation at `trip` (nil: no trip), a trip's
    /// list at a time: each trip they leave drops them in one change and
    /// `trip` takes them in one, instead of one list change a photo, which
    /// reads the whole list of a big trip each time. `tripID` is the
    /// caller's to set.
    static func relink(_ items: [MediaItem], to trip: Trip?) {
        let moving = items.filter { (item: MediaItem) -> Bool in item.trip?.persistentModelID != trip?.persistentModelID }
        guard !moving.isEmpty else { return }
        var leaving: [PersistentIdentifier: (trip: Trip, ids: Set<PersistentIdentifier>)] = [:]
        for item in moving {
            guard let old = item.trip else { continue }
            leaving[old.persistentModelID, default: (old, [])].ids.insert(item.persistentModelID)
        }
        for (_, entry) in leaving {
            entry.trip.items.removeAll { (item: MediaItem) -> Bool in entry.ids.contains(item.persistentModelID) }
        }
        guard let trip else {
            // Dropped from their old lists; the relation itself says so too.
            for item in moving where item.trip != nil { item.trip = nil }
            return
        }
        trip.items.append(contentsOf: moving)
        // The list and the relation are one in the store; this makes sure
        // in memory too, should a photo still name another trip.
        for item in moving where item.trip?.persistentModelID != trip.persistentModelID { item.trip = trip }
    }

    /// Puts back the dates, names, photos and memories one change touched.
    static func undo(_ undo: Undo, context: ModelContext, defaults: any DecisionStore = TripAssignmentLocks.store, now: Date = .now) {
        let reverses: UUID? = undo.correctionEntryIDs.last
        let log: TripCorrectionSnapshotBuilder? = reverses != nil ? TripCorrectionSnapshotBuilder(context: context) : nil
        let tripIDs: [String] = undo.trips.keys.sorted()
        let chapterIDs: [String] = undo.groups.keys.sorted()
        var tripByID = Dictionary(
            ((try? context.fetch(FetchDescriptor<Trip>())) ?? []).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var groupByID: [String: UserGroup] = undo.groups.isEmpty
            ? [:]
            : Dictionary(
                ((try? context.fetch(FetchDescriptor<UserGroup>())) ?? []).map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
        let beforeDrafts: [TripCorrectionDraft] = TripEditTimings.step("undo: snapshots before") {
            guard let log else { return [] }
            let tripDrafts: [TripCorrectionDraft] = tripIDs.compactMap { tripByID[$0].map { log.draft(trip: $0) } }
            let chapterDrafts: [TripCorrectionDraft] = chapterIDs.compactMap { groupByID[$0].map { log.draft(chapter: $0) } }
            return tripDrafts + chapterDrafts
        }
        for (id, state) in undo.trips {
            if let state {
                let trip: Trip
                if let existing = tripByID[id] {
                    trip = existing
                } else {
                    // A trip merged away comes back under its own id.
                    trip = Trip(id: id, name: state.name)
                    context.insert(trip)
                    tripByID[id] = trip
                }
                trip.name = state.name
                trip.overrideName = state.overrideName
                trip.startDate = state.startDate
                trip.endDate = state.endDate
                trip.suggestionStatusRaw = state.suggestionStatusRaw
                trip.confirmedAt = state.confirmedAt
                trip.mergeOverrideID = state.mergeOverrideID
                trip.splitOverrideDayKeys = state.splitOverrideDayKeys
                trip.updatedBy = state.updatedBy
                trip.updatedAt = .edited(after: trip.updatedAt, now: now)
            }
        }
        let returning: [MediaItem] = TripEditTimings.step("undo: read photos") {
            ChunkedFetch.items(withIDs: undo.items.keys, context: context)
        }
        var outsideDelta = OutsideTripDelta()
        TripEditTimings.step("undo: put photos back") {
            // Grouped by the trip each goes back to, so each trip's photos
            // are relinked at once (`relink`).
            var back: [String: [MediaItem]] = [:]
            for item in returning {
                guard let previous = undo.items[item.id] else { continue }
                let trip = previous.flatMap { tripByID[$0] }
                if let log {
                    let wasOutside = item.trip == nil && item.tripID == nil
                    let becomesOutside = trip == nil
                    if wasOutside && !becomesOutside, let entry = log.outsideEntry(for: item) {
                        outsideDelta.leftDailyLife.append(entry)
                    } else if !wasOutside && becomesOutside {
                        outsideDelta.enteredDailyLifeIDs.insert(item.id)
                    }
                }
                back[trip?.id ?? "", default: []].append(item)
                item.tripID = trip?.id
                item.updatedAt = .edited(after: item.updatedAt, now: now)
            }
            for (id, items) in back { relink(items, to: id.isEmpty ? nil : tripByID[id]) }
        }
        if !undo.memoryKeys.isEmpty || !undo.memorySources.isEmpty {
            let memories = (try? context.fetch(FetchDescriptor<CollectionMemory>())) ?? []
            for memory in memories {
                let key = undo.memoryKeys[memory.id], source = undo.memorySources[memory.id]
                guard key != nil || source != nil else { continue }
                if let key { memory.scopeKey = key }
                // Words written since may be about the chapter that goes now,
                // so they wait for that one too.
                if let source { memory.sourceNoteID = SourceNotes.restored(source, over: memory.sourceNoteID) }
                memory.updatedAt = .edited(after: memory.updatedAt, now: now)
            }
        }
        // Chapters that are not trips, and their photos.
        for (id, state) in undo.groups {
            guard let state else { continue }
            let group: UserGroup
            if let existing = groupByID[id] {
                group = existing
            } else {
                group = UserGroup(id: id, name: state.name, ownerAccountID: state.ownerAccountID, createdAt: state.createdAt)
                context.insert(group)
                groupByID[id] = group
            }
            group.name = state.name
            group.kindRaw = state.kindRaw
            group.rulesData = state.rulesData
            group.updatedAt = .edited(after: group.updatedAt, now: now)
        }
        if !undo.memberships.isEmpty {
            let memberships = Dictionary(
                ChunkedFetch.memberships(withIDs: undo.memberships.keys, context: context).map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            for (id, state) in undo.memberships {
                if let state {
                    let membership = memberships[id] ?? {
                        let restored = UserGroupItem(id: id, groupID: state.groupID, mediaID: state.mediaID, addedBy: state.addedBy, addedAt: state.addedAt)
                        context.insert(restored)
                        return restored
                    }()
                    membership.excluded = state.excluded
                } else if let membership = memberships[id] {
                    context.delete(membership)
                }
            }
        }
        let createdGroups = Set(undo.groups.filter { $0.value == nil }.map(\.key))
        if !createdGroups.isEmpty {
            // Rows added to a created chapter after it was made go with it.
            for membership in ChunkedFetch.memberships(inGroups: createdGroups, context: context) {
                context.delete(membership)
            }
        }
        for id in createdGroups {
            if let group = groupByID[id] {
                context.delete(group)
                groupByID[id] = nil
            }
        }

        // Trips the change created go last, once their photos have left and
        // that is saved, so deleting them cannot take the photos' trip along.
        TripEditTimings.step("undo: save") { context.saveOrReport() }
        var deletedCreatedTrip = false
        for (id, state) in undo.trips where state == nil {
            if let trip = tripByID[id] {
                context.delete(trip)
                tripByID[id] = nil
                deletedCreatedTrip = true
            }
        }
        if !undo.newLocks.isEmpty {
            TripEditTimings.step("undo: locks") {
                let kept = TripAssignmentLocks.lockedIDs(defaults: defaults).subtracting(undo.newLocks)
                defaults.set(Array(kept).sorted(), forKey: TripAssignmentLocks.defaultsKey)
            }
        }
        if !undo.newDatesByHand.isEmpty {
            SameTripImport.setDatesByHand(SameTripImport.datesByHand(defaults: defaults).subtracting(undo.newDatesByHand), defaults: defaults)
        }
        if deletedCreatedTrip || context.hasChanges {
            TripEditTimings.step("undo: save again") { context.saveOrReport() }
        }
        if let reverses, let log {
            let afterDrafts: [TripCorrectionDraft] = TripEditTimings.step("undo: snapshots after") {
                let tripDrafts: [TripCorrectionDraft] = tripIDs.compactMap { tripByID[$0].map { log.draft(trip: $0) } }
                let chapterDrafts: [TripCorrectionDraft] = chapterIDs.compactMap { groupByID[$0].map { log.draft(chapter: $0) } }
                return tripDrafts + chapterDrafts
            }
            TripCorrectionRecorder.recordDeferred(
                .undo,
                before: beforeDrafts,
                after: afterDrafts,
                movedPhotoIDs: undo.items.keys.sorted(),
                reverses: reverses,
                outsideDelta: outsideDelta,
                container: context.container,
                now: now
            )
        }
    }

    // MARK: Dates

    /// Members gathered once, for a preview that follows the date pickers.
    static func members(context: ModelContext, locked: Set<String> = TripAssignmentLocks.lockedIDs()) -> [Member] {
        // Photos in Recently Deleted keep their trip but don't count in it;
        // neither do old screenshots, which are shown nowhere.
        let items = (try? context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.deletedAt == nil && $0.isScreenshot == false }))) ?? []
        let trips = (try? context.fetch(FetchDescriptor<Trip>())) ?? []
        return members(items, trips: trips, locked: locked)
    }

    static func plan(for trip: Trip, start: Date, end: Date, members: [Member], calendar: Calendar) -> Plan {
        plan(
            tripID: trip.id,
            first: dayKey(min(start, end), calendar: calendar),
            last: dayKey(max(start, end), calendar: calendar),
            members: members
        )
    }

    struct DatesOutcome {
        var undo: Undo
        let joined: Int
        let left: Int
        /// Other trips holding photos in the new dates, most photos first.
        let elsewhere: [(tripID: String, name: String, itemIDs: [String])]
    }

    static func changeDates(of trip: Trip, start: Date, end: Date, session: Session, locked: Set<String> = TripAssignmentLocks.lockedIDs()) -> DatesOutcome {
        let items = session.allItems
        let range = Self.range(start: start, end: end, calendar: session.calendar)
        let plan = Self.plan(for: trip, start: start, end: end, members: members(items, trips: session.allTrips, locked: locked), calendar: session.calendar)
        let itemByID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let oldStart = firstDay(of: trip)
        let log = TripCorrectionSnapshotBuilder(context: session.context, calendar: session.calendar)
        let before = session.logsCorrections ? [log.draft(trip: trip)] : []
        var outsideDelta = OutsideTripDelta()

        session.record(trip)
        trip.startDate = range.lowerBound
        trip.endDate = range.upperBound
        session.setDatesByHand(trip)
        let leavingItems = plan.leaving.compactMap { itemByID[$0] }
        let joiningItems = plan.joining.compactMap { itemByID[$0] }
        if session.logsCorrections {
            for item in leavingItems { outsideDelta.enteredDailyLifeIDs.insert(item.id) }
            for item in joiningItems where item.trip == nil && item.tripID == nil {
                if let entry = log.outsideEntry(for: item) { outsideDelta.leftDailyLife.append(entry) }
            }
        }
        session.move(leavingItems, to: nil, lock: false)
        session.move(joiningItems, to: trip, lock: false)
        rename(trip, start: range.lowerBound, oldStart: oldStart, session: session)
        session.touch(trip)
        session.save()

        if session.logsCorrections {
            session.noteCorrectionDeferred(
                .changeDates,
                before: before,
                after: [log.draft(trip: trip)],
                movedPhotoIDs: (plan.joining + plan.leaving).sorted(),
                outsideDelta: outsideDelta
            )
        }

        let names = Dictionary(session.allTrips.map { ($0.id, $0.effectiveName) }, uniquingKeysWith: { first, _ in first })
        let elsewhere = plan.elsewhere
            .map { (tripID: $0.key, name: names[$0.key] ?? "", itemIDs: $0.value) }
            .sorted { $0.itemIDs.count > $1.itemIDs.count }
        return DatesOutcome(undo: session.undo, joined: plan.joining.count, left: plan.leaving.count, elsewhere: elsewhere)
    }

    /// A new trip over these dates. Photos in them that belong to no trip
    /// join, as when a trip's dates change. A typed name is kept as the
    /// trip's own; without one the trip is named after its places.
    static func create(named name: String, start: Date, end: Date, session: Session, locked: Set<String> = TripAssignmentLocks.lockedIDs()) -> (trip: Trip, outcome: DatesOutcome) {
        let range = Self.range(start: start, end: end, calendar: session.calendar)
        let trip = Trip(
            name: TripNaming.name(cities: [], countries: [], start: range.lowerBound, index: 1, calendar: session.calendar),
            startDate: range.lowerBound,
            endDate: range.upperBound,
            updatedAt: session.now,
            updatedBy: MomentsAccount.localID
        )
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { trip.overrideName = typed }
        session.context.insert(trip)
        session.created(trip)
        // The dates this trip takes are part of `create`, not a second entry.
        session.pauseCorrectionLog()
        let outcome = changeDates(of: trip, start: start, end: end, session: session, locked: locked)
        session.resumeCorrectionLog()
        let log = TripCorrectionSnapshotBuilder(context: session.context, calendar: session.calendar)
        if session.logsCorrections {
            session.noteCorrectionDeferred(.create, before: [], after: [log.draft(trip: trip)], movedPhotoIDs: outcome.undo.items.keys.sorted())
        }
        return (trip, outcome)
    }

    // MARK: By hand

    /// Photos join the trip, and its dates stretch to hold them.
    /// `keepsTarget`: the trip is the other person's, so its dates and name
    /// stay theirs, and Undo leaves them alone too.
    static func add(_ itemIDs: [String], to trip: Trip, session: Session, keepsTarget: Bool = false) {
        let items = TripEditTimings.step("add: read photos") { session.items(withIDs: itemIDs) }
        guard !items.isEmpty else { return }
        let oldStart = firstDay(of: trip)
        let log: TripCorrectionSnapshotBuilder? = session.logsCorrections ? TripCorrectionSnapshotBuilder(context: session.context, calendar: session.calendar) : nil
        let before: [TripCorrectionDraft] = TripEditTimings.step("add: snapshot before") {
            log.map { [$0.draft(trip: trip)] } ?? []
        }
        var outsideDelta = OutsideTripDelta()
        if let log {
            for item in items where item.trip == nil && item.tripID == nil {
                if let entry = log.outsideEntry(for: item) { outsideDelta.leftDailyLife.append(entry) }
            }
        }
        if !keepsTarget { session.record(trip) }
        TripEditTimings.step("add: move photos") { session.move(items, to: trip, lock: true) }
        if !keepsTarget {
            TripEditTimings.step("add: dates and name") {
                stretchDates(of: trip, toHold: items.compactMap { dayKey($0) }, calendar: session.calendar)
                rename(trip, start: trip.startDate ?? oldStart, oldStart: oldStart, session: session)
                session.touch(trip)
            }
        }
        TripEditTimings.step("add: save") { session.save() }
        if let log {
            let after = TripEditTimings.step("add: snapshot after") { [log.draft(trip: trip)] }
            session.noteCorrectionDeferred(
                .addPhotos,
                before: before,
                after: after,
                movedPhotoIDs: items.map(\.id).sorted(),
                outsideDelta: outsideDelta
            )
        }
    }

    /// One day's photos leave the trip; a first or last day also leaves its
    /// dates. `keepsTarget`: the trip is the other person's, so only this
    /// person's photos leave and its dates and name stay.
    static func removeDay(_ key: String, from trip: Trip, session: Session, keepsTarget: Bool = false) {
        let calendar = session.calendar
        // The other person's photos of that day stay: only they move them.
        let leaving = trip.items.filter { dayKey($0) == key && !SharedTripJoining.isOthers($0) }
        guard !leaving.isEmpty else { return }
        let oldStart = firstDay(of: trip)
        let log: TripCorrectionSnapshotBuilder? = session.logsCorrections ? TripCorrectionSnapshotBuilder(context: session.context, calendar: session.calendar) : nil
        let before = log.map { [$0.draft(trip: trip)] } ?? []
        var outsideDelta = OutsideTripDelta()
        if log != nil {
            for item in leaving { outsideDelta.enteredDailyLifeIDs.insert(item.id) }
        }
        if !keepsTarget { session.record(trip) }
        session.move(leaving, to: nil, lock: true)
        let gone = Set(leaving.map(\.id))
        let remaining = trip.items.filter { $0.tripID == trip.id && !gone.contains($0.id) }.compactMap { dayKey($0) }
        if !keepsTarget, let first = remaining.min(), let last = remaining.max() {
            if let start = trip.startDate, dayKey(start, calendar: calendar) == key || dayKey(start, calendar: calendar) > first,
               let day = dayStart(first, calendar: calendar) {
                trip.startDate = day
            }
            if let end = trip.endDate, dayKey(end, calendar: calendar) == key || dayKey(end, calendar: calendar) < last,
               let day = dayStart(last, calendar: calendar) {
                trip.endDate = endOfDay(day, calendar: calendar)
            }
        }
        if !keepsTarget {
            rename(trip, start: trip.startDate ?? oldStart, oldStart: oldStart, session: session)
            session.touch(trip)
        }
        session.save()
        if let log {
            session.noteCorrectionDeferred(.removeDay, before: before, after: [log.draft(trip: trip)], movedPhotoIDs: leaving.map(\.id).sorted(), note: key, outsideDelta: outsideDelta)
        }
    }

    /// The trip ends the day before `day`; a new trip starts on it with the
    /// photos and the words about the days from that day on. The trip's
    /// memories stay with the first part.
    @discardableResult
    static func split(_ trip: Trip, at key: String, session: Session) -> Trip? {
        let calendar = session.calendar
        guard let cut = dayStart(key, calendar: calendar) else { return nil }
        // Only the other person moves their photos: a cut with any of theirs
        // on or after it would leave them outside the first part's dates.
        let later = trip.items.filter { (dayKey($0) ?? "") >= key }
        guard !later.contains(where: SharedTripJoining.isOthers) else { return nil }
        let earlier = trip.items.filter { dayKey($0).map { $0 < key } ?? false }
        guard !later.isEmpty, !earlier.isEmpty else { return nil }
        let oldStart = firstDay(of: trip)
        let oldEnd = trip.endDate
        let log: TripCorrectionSnapshotBuilder? = session.logsCorrections ? TripCorrectionSnapshotBuilder(context: session.context, calendar: session.calendar) : nil
        let before = log.map { [$0.draft(trip: trip)] } ?? []

        session.record(trip)
        let part = Trip(name: "", startDate: cut, endDate: oldEnd, updatedAt: session.now, updatedBy: MomentsAccount.localID)
        session.context.insert(part)
        session.created(part)
        session.move(later, to: part, lock: true)
        session.moveSources(from: trip.id, to: part.id) { $0 >= key }
        if let last = earlier.compactMap { dayKey($0) }.max(), let day = dayStart(last, calendar: calendar) {
            trip.endDate = endOfDay(day, calendar: calendar)
        }
        if let last = later.compactMap { dayKey($0) }.max(), let day = dayStart(last, calendar: calendar),
           part.endDate.map({ dayKey($0, calendar: calendar) < last }) ?? true {
            part.endDate = endOfDay(day, calendar: calendar)
        }
        rename(trip, start: oldStart, oldStart: oldStart, session: session)
        part.name = defaultName(items: later, start: cut, calendar: calendar)
            ?? TripNaming.name(cities: [], countries: [], start: cut, index: 1, calendar: calendar)
        session.touch(trip)
        session.save()
        if let log {
            session.noteCorrectionDeferred(
                .split,
                before: before,
                after: [log.draft(trip: trip), log.draft(trip: part)],
                movedPhotoIDs: later.map(\.id).sorted(),
                note: key
            )
        }
        return part
    }

    /// `other`'s photos and trip memories move into `trip`, its dates widen
    /// to hold both, and `other` goes away. `keepsTarget`: `trip` is the
    /// other person's, so its dates and name stay theirs, and Undo leaves
    /// them alone too.
    static func merge(_ other: Trip, into trip: Trip, session: Session, keepsTarget: Bool = false) {
        guard other.id != trip.id else { return }
        let oldStart = firstDay(of: trip)
        let log: TripCorrectionSnapshotBuilder? = session.logsCorrections ? TripCorrectionSnapshotBuilder(context: session.context, calendar: session.calendar) : nil
        let before = log.map { [$0.draft(trip: trip), $0.draft(trip: other)] } ?? []
        if !keepsTarget { session.record(trip) }
        session.record(other)
        let moving = other.items
        session.move(moving, to: trip, lock: true)
        let memories = (try? session.context.fetch(FetchDescriptor<CollectionMemory>())) ?? []
        for memory in memories where memory.scope == .trip && memory.scopeKey == other.id {
            session.rekey(memory, to: trip.id)
        }
        session.moveSources(from: other.id, to: trip.id)
        if !keepsTarget {
            let starts = [trip.startDate, other.startDate].compactMap { $0 }
            let ends = [trip.endDate, other.endDate].compactMap { $0 }
            if let first = starts.min() { trip.startDate = first }
            if let last = ends.max() { trip.endDate = last }
            stretchDates(of: trip, toHold: moving.compactMap { dayKey($0) }, calendar: session.calendar)
            rename(trip, start: trip.startDate ?? oldStart, oldStart: oldStart, session: session)
            session.touch(trip)
        }
        // Saved before the delete, so it cannot take the photos' new trip along.
        session.save()
        session.context.delete(other)
        session.save()
        if let log {
            session.noteCorrectionDeferred(
                .merge,
                before: before,
                after: [log.draft(trip: trip)],
                movedPhotoIDs: moving.map(\.id).sorted()
            )
        }
    }

    /// These photos leave the trip and become a trip of their own, named
    /// after their places, the way a split names its second part. The trip
    /// they leave is not changed otherwise, and Undo leaves it alone.
    @discardableResult
    static func takeOut(_ items: [MediaItem], from trip: Trip, session: Session) -> Trip? {
        let calendar = session.calendar
        let keys = items.compactMap { dayKey($0) }.sorted()
        guard let first = keys.first, let last = keys.last,
              let start = dayStart(first, calendar: calendar), let end = dayStart(last, calendar: calendar) else { return nil }
        let log: TripCorrectionSnapshotBuilder? = session.logsCorrections ? TripCorrectionSnapshotBuilder(context: session.context, calendar: session.calendar) : nil
        let before = log.map { [$0.draft(trip: trip)] } ?? []
        let own = Trip(name: "", startDate: start, endDate: endOfDay(end, calendar: calendar), updatedAt: session.now, updatedBy: MomentsAccount.localID)
        session.context.insert(own)
        session.created(own)
        session.move(items, to: own, lock: true)
        own.name = defaultName(items: items, start: start, calendar: calendar)
            ?? TripNaming.name(cities: [], countries: [], start: start, index: 1, calendar: calendar)
        session.save()
        if let log {
            session.noteCorrectionDeferred(
                .split,
                before: before,
                after: [log.draft(trip: trip), log.draft(trip: own)],
                movedPhotoIDs: items.map(\.id).sorted()
            )
        }
        return own
    }

    // MARK: Helpers

    /// A photo pointing at a trip that no longer exists counts as in no trip,
    /// as it shows on the Trips page.
    private static func members(_ items: [MediaItem], trips: [Trip], locked: Set<String>) -> [Member] {
        let known = Set(trips.map(\.id))
        return items.map { item in
            let tripID = (item.trip?.id ?? item.tripID).flatMap { known.contains($0) ? $0 : nil }
            // The other person's photos move only on their Mac.
            let isLocked = locked.contains(item.id) || SharedTripJoining.isOthers(item)
            return Member(id: item.id, dayKey: dayKey(item), tripID: tripID, isLocked: isLocked)
        }
    }

    private static func firstDay(of trip: Trip) -> Date? {
        trip.startDate ?? trip.items.compactMap(\.effectiveCaptureDate).min()
    }

    private static func stretchDates(of trip: Trip, toHold keys: [String], calendar: Calendar) {
        guard let first = keys.min(), let last = keys.max() else { return }
        if trip.startDate.map({ first < dayKey($0, calendar: calendar) }) ?? true, let day = dayStart(first, calendar: calendar) {
            trip.startDate = day
        }
        if trip.endDate.map({ last > dayKey($0, calendar: calendar) }) ?? true, let day = dayStart(last, calendar: calendar) {
            trip.endDate = endOfDay(day, calendar: calendar)
        }
    }

    /// A name the app gave follows the trip's photos and month; a name
    /// someone typed (`overrideName`) stays.
    private static func rename(_ trip: Trip, start: Date?, oldStart: Date?, session: Session) {
        guard trip.overrideName == nil, let start else { return }
        // `relink` and `session.move` keep `trip.items` current in memory, so
        // reading it directly avoids an unindexed full-table `tripID` scan.
        let items = trip.items.filter { !$0.isScreenshot && $0.deletedAt == nil && $0.tripID == trip.id }
        if let name = defaultName(items: items, start: start, calendar: session.calendar) {
            trip.name = name
            return
        }
        // A long trip is named after its country, which needs a lookup:
        // keep the place and change only the month.
        guard let oldStart else { return }
        let oldMonth = TripNaming.month(oldStart, calendar: session.calendar)
        if trip.name.hasSuffix(oldMonth) {
            trip.name = String(trip.name.dropLast(oldMonth.count)) + TripNaming.month(start, calendar: session.calendar)
        }
    }

    /// "Lisbon · Porto April 2026" when the photos reach at most three
    /// named cities; `nil` when a name needs the country.
    private static func defaultName(items: [MediaItem], start: Date, calendar: Calendar) -> String? {
        let cities = TripNameBackfill.orderedCities(of: items).map(\.name)
        guard !cities.isEmpty, Set(cities).count <= 3 else { return nil }
        return TripNaming.name(cities: cities, countries: [], start: start, index: 1, calendar: calendar)
    }
}

// MARK: - Chapters that are not trips

/// Events, celebrations, stretches of time and custom chapters keep their
/// photos as `UserGroupItem` rows, so a photo can be in a trip and in any
/// number of them. A photo taken out by hand stays as an `excluded` row, so
/// new dates never bring it back.
extension TripEdits {
    static func memberships(of group: UserGroup, context: ModelContext) -> [UserGroupItem] {
        let groupID = group.id
        let predicate = #Predicate<UserGroupItem> { $0.groupID == groupID }
        return (try? context.fetch(FetchDescriptor<UserGroupItem>(predicate: predicate))) ?? []
    }

    /// Photos in the chapter now, by id.
    static func memberIDs(of group: UserGroup, context: ModelContext) -> Set<String> {
        Set(memberships(of: group, context: context).filter { !$0.excluded }.map(\.mediaID))
    }

    /// The chapter's members in the shape `plan` reads: in the chapter, or
    /// not; photos taken out by hand are locked.
    static func members(of group: UserGroup, context: ModelContext) -> [Member] {
        let rows = memberships(of: group, context: context)
        let inside = Set(rows.filter { !$0.excluded }.map(\.mediaID))
        let excluded = Set(rows.filter(\.excluded).map(\.mediaID))
        let items = (try? context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.deletedAt == nil && $0.isScreenshot == false }))) ?? []
        return items.map { item in
            Member(id: item.id, dayKey: dayKey(item), tripID: inside.contains(item.id) ? group.id : nil, isLocked: excluded.contains(item.id))
        }
    }

    /// A new chapter over these dates holding every dated photo in them,
    /// whatever trip or chapter they are also in.
    @discardableResult
    static func createChapter(named name: String, type: ChapterType, symbol: String?, start: Date, end: Date, session: Session) -> UserGroup {
        let range = Self.range(start: start, end: end, calendar: session.calendar)
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let group = UserGroup(
            name: typed.isEmpty ? type.label + " " + TripNaming.month(range.lowerBound, calendar: session.calendar) : typed,
            kind: .chapter,
            createdAt: session.now,
            updatedAt: session.now
        )
        group.chapterInfo = ChapterInfo(type: type.raw, symbol: symbol, startDate: range.lowerBound, endDate: range.upperBound)
        session.context.insert(group)
        session.created(group)
        let first = dayKey(range.lowerBound, calendar: session.calendar)
        let last = dayKey(range.upperBound, calendar: session.calendar)
        for item in session.allItems {
            guard let key = dayKey(item), key >= first, key <= last else { continue }
            let membership = UserGroupItem(groupID: group.id, mediaID: item.id, addedAt: session.now)
            session.context.insert(membership)
            session.created(membership)
        }
        session.save()
        let log = TripCorrectionSnapshotBuilder(context: session.context, calendar: session.calendar)
        session.noteCorrection(.create, before: [], after: [log.chapter(group)])
        return group
    }

    /// New dates: photos in them join, the chapter's photos outside leave.
    /// Photos taken out by hand stay out.
    @discardableResult
    static func changeDates(of group: UserGroup, start: Date, end: Date, session: Session) -> (joined: Int, left: Int) {
        let range = Self.range(start: start, end: end, calendar: session.calendar)
        let plan = Self.plan(for: group.id, start: start, end: end, members: members(of: group, context: session.context), calendar: session.calendar)
        let rows = memberships(of: group, context: session.context)
        let log = TripCorrectionSnapshotBuilder(context: session.context, calendar: session.calendar)
        let before = [log.chapter(group)]
        session.record(group)
        var info = group.chapterInfo
        info.startDate = range.lowerBound
        info.endDate = range.upperBound
        group.chapterInfo = info
        let leaving = Set(plan.leaving)
        for row in rows where !row.excluded && leaving.contains(row.mediaID) {
            session.record(row)
            session.context.delete(row)
        }
        for id in plan.joining {
            let membership = UserGroupItem(groupID: group.id, mediaID: id, addedAt: session.now)
            session.context.insert(membership)
            session.created(membership)
        }
        group.updatedAt = .edited(after: group.updatedAt, now: session.now)
        session.save()
        session.noteCorrection(
            .changeDates,
            before: before,
            after: [log.chapter(group)],
            movedPhotoIDs: (plan.joining + plan.leaving).sorted()
        )
        return (plan.joining.count, plan.leaving.count)
    }

    /// Photos join the chapter by hand; its dates stretch to hold them.
    static func add(_ itemIDs: [String], to group: UserGroup, session: Session) {
        let wanted = Set(itemIDs)
        let rows = memberships(of: group, context: session.context)
        let rowByMediaID = Dictionary(rows.map { ($0.mediaID, $0) }, uniquingKeysWith: { first, _ in first })
        let log = TripCorrectionSnapshotBuilder(context: session.context, calendar: session.calendar)
        let before = [log.chapter(group)]
        session.record(group)
        for id in wanted {
            if let row = rowByMediaID[id] {
                guard row.excluded else { continue }
                session.record(row)
                row.excluded = false
            } else {
                let membership = UserGroupItem(groupID: group.id, mediaID: id, addedAt: session.now)
                session.context.insert(membership)
                session.created(membership)
            }
        }
        let keys = session.items(withIDs: wanted).compactMap { dayKey($0) }
        stretchChapter(group, toHold: keys, calendar: session.calendar)
        group.updatedAt = .edited(after: group.updatedAt, now: session.now)
        session.save()
        session.noteCorrection(.addPhotos, before: before, after: [log.chapter(group)], movedPhotoIDs: wanted.sorted())
    }

    /// One day's photos leave the chapter and stay out; a first or last day
    /// also leaves its dates.
    static func removeDay(_ key: String, from group: UserGroup, session: Session) {
        let calendar = session.calendar
        let rows = memberships(of: group, context: session.context).filter { !$0.excluded }
        let keyByID = Dictionary(session.allItems.map { ($0.id, dayKey($0)) }, uniquingKeysWith: { first, _ in first })
        let leaving = rows.filter { keyByID[$0.mediaID] == .some(key) }
        guard !leaving.isEmpty else { return }
        let log = TripCorrectionSnapshotBuilder(context: session.context, calendar: session.calendar)
        let before = [log.chapter(group)]
        session.record(group)
        for row in leaving {
            session.record(row)
            row.excluded = true
        }
        let remaining = rows.filter { keyByID[$0.mediaID] != .some(key) }.compactMap { keyByID[$0.mediaID] ?? nil }
        var info = group.chapterInfo
        if let first = remaining.min(), let last = remaining.max() {
            if let start = info.startDate, dayKey(start, calendar: calendar) == key, let day = dayStart(first, calendar: calendar) {
                info.startDate = day
            }
            if let end = info.endDate, dayKey(end, calendar: calendar) == key, let day = dayStart(last, calendar: calendar) {
                info.endDate = endOfDay(day, calendar: calendar)
            }
        }
        group.chapterInfo = info
        group.updatedAt = .edited(after: group.updatedAt, now: session.now)
        session.save()
        session.noteCorrection(.removeDay, before: before, after: [log.chapter(group)], movedPhotoIDs: leaving.map(\.mediaID).sorted(), note: key)
    }

    /// The chapter goes away; its photos stay in the Library and any trip.
    static func delete(_ group: UserGroup, session: Session) {
        let log = TripCorrectionSnapshotBuilder(context: session.context, calendar: session.calendar)
        let before = [log.chapter(group)]
        session.record(group)
        for row in memberships(of: group, context: session.context) {
            session.record(row)
            session.context.delete(row)
        }
        session.save()
        session.context.delete(group)
        session.save()
        // Nothing is left to snapshot after the delete.
        session.noteCorrection(.delete, before: before, after: [])
    }

    /// The trip goes away; its photos become "Not in a chapter" and its trip
    /// memories stay stored under its id, back if undone.
    static func delete(_ trip: Trip, session: Session) {
        let log: TripCorrectionSnapshotBuilder? = session.logsCorrections ? TripCorrectionSnapshotBuilder(context: session.context, calendar: session.calendar) : nil
        let before = log.map { [$0.draft(trip: trip)] } ?? []
        let members = trip.items
        let moved = members.map(\.id).sorted()
        var outsideDelta = OutsideTripDelta()
        if log != nil {
            for item in members { outsideDelta.enteredDailyLifeIDs.insert(item.id) }
        }
        session.record(trip)
        session.moveSources(from: trip.id, to: nil)
        session.move(members, to: nil, lock: false)
        session.save()
        session.context.delete(trip)
        session.save()
        // Nothing is left to snapshot after the delete.
        if log != nil {
            session.noteCorrectionDeferred(.delete, before: before, after: [], movedPhotoIDs: moved, outsideDelta: outsideDelta)
        }
    }

    static func plan(for chapterID: String, start: Date, end: Date, members: [Member], calendar: Calendar) -> Plan {
        plan(
            tripID: chapterID,
            first: dayKey(min(start, end), calendar: calendar),
            last: dayKey(max(start, end), calendar: calendar),
            members: members
        )
    }

    private static func stretchChapter(_ group: UserGroup, toHold keys: [String], calendar: Calendar) {
        guard let first = keys.min(), let last = keys.max() else { return }
        var info = group.chapterInfo
        if info.startDate.map({ first < dayKey($0, calendar: calendar) }) ?? true, let day = dayStart(first, calendar: calendar) {
            info.startDate = day
        }
        if info.endDate.map({ last > dayKey($0, calendar: calendar) }) ?? true, let day = dayStart(last, calendar: calendar) {
            info.endDate = endOfDay(day, calendar: calendar)
        }
        group.chapterInfo = info
    }
}
