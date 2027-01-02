// high-risk: sharing: keeps what was shared with one partner from going to another
import Foundation
import MomentsCore
import os
import SwiftData

/// ``ShareHistory`` in the library: one entry each, which travels in the
/// person's own zone like their other choices. An entry says everything with
/// its key and is only ever added.
enum ShareHistoryMarks {
    static let entryValue = "1"

    static func isKey(_ key: String) -> Bool { ShareHistory.Entry(key: key) != nil }

    private static let writes = OSAllocatedUnfairLock<(count: UInt64, unsaved: Bool)>(initialState: (0, false))
    /// Grows when entries were written in this process, and again once they
    /// are saved: only then other contexts see them.
    static var writeCount: UInt64 { writes.withLock { $0.count } }
    static func noteWrite() { writes.withLock { $0 = ($0.count &+ 1, true) } }
    /// Entries were written and saved in one go: no later save has to tell.
    private static func noteSavedWrite() { writes.withLock { $0.count &+= 1 } }
    /// True when there were some.
    @discardableResult
    static func noteSaved() -> Bool {
        writes.withLock {
            guard $0.unsaved else { return false }
            $0 = ($0.count &+ 1, false)
            return true
        }
    }

    /// Throws when the library can't be read: that is not an empty list.
    static func entries(in context: ModelContext) throws -> Set<ShareHistory.Entry> {
        let prefix: String = ShareHistory.keyPrefix
        let rows: [LocalDecision] = try context.fetch(FetchDescriptor<LocalDecision>(
            predicate: #Predicate { $0.key.starts(with: prefix) }
        ))
        return Set(rows.compactMap { ShareHistory.Entry(key: $0.key) })
    }

    /// Adds what the library lacks. Returns what sync calls the new entries.
    static func add(_ entries: Set<ShareHistory.Entry>, to container: ModelContainer) throws -> Set<SyncRecordKey> {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let missing: Set<ShareHistory.Entry> = entries.subtracting(try Self.entries(in: context))
        guard !missing.isEmpty, let value = LibraryDecisions.encode(entryValue) else { return [] }
        for entry in missing {
            context.insert(LocalDecision(key: entry.key, value: value, updatedAt: entry.at))
        }
        try context.save()
        noteSavedWrite()
        return Set(missing.map { CrossDeviceSyncKeys.syncedDecisionRecordKey(forKey: $0.key) })
    }

    /// The accounts other than this person's that left something here, made or
    /// changed: whoever did was in a share, not only invited to it.
    static func otherPeople(in container: ModelContainer, account: String) throws -> Set<String> {
        let context = ModelContext(container)
        let couple: String = SyncModelCoding.coupleCircleID
        let me: String = MomentsAccount.localID
        var others = Set<String>()
        others.formUnion(try context.fetch(FetchDescriptor<DailyMoment>(
            predicate: #Predicate { $0.circleID == couple && $0.authorAccountID != me }
        )).map(\.authorAccountID))
        others.formUnion(try context.fetch(FetchDescriptor<TimeCapsule>()).map(\.authorAccountID))
        others.formUnion(try context.fetch(FetchDescriptor<MilestoneDate>()).map(\.createdByAccountID))
        others.formUnion(try context.fetch(FetchDescriptor<WishlistPlace>()).map(\.proposedByAccountID))
        others.formUnion(try context.fetch(FetchDescriptor<Comment>()).map(\.authorAccountID))
        others.formUnion(try context.fetch(FetchDescriptor<VoiceMemory>()).map(\.authorAccountID))
        let posts = Set(try context.fetch(FetchDescriptor<DailyMoment>(predicate: #Predicate { $0.circleID == couple })).map(\.id))
        others.formUnion(try context.fetch(FetchDescriptor<DailyReply>()).filter { posts.contains($0.dailyMomentID) }.map(\.authorAccountID))
        others.formUnion(try context.fetch(FetchDescriptor<DailyReaction>()).filter { posts.contains($0.dailyMomentID) }.map(\.accountID))
        // A library has many of these: only somebody else's are read, and of
        // them only who it was.
        var photos = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.ownerAccountID != nil && $0.ownerAccountID != me && $0.ownerAccountID != account })
        photos.propertiesToFetch = [\.ownerAccountID]
        others.formUnion(try context.fetch(photos).compactMap(\.ownerAccountID))
        var memories = FetchDescriptor<Memory>(predicate: #Predicate { $0.authorAccountID != nil && $0.authorAccountID != me && $0.authorAccountID != account })
        memories.propertiesToFetch = [\.authorAccountID]
        others.formUnion(try context.fetch(memories).compactMap(\.authorAccountID))
        // Who changed something is not always an account: those begin with "_".
        var changed = FetchDescriptor<Memory>(predicate: #Predicate { $0.updatedBy != nil && $0.updatedBy != me && $0.updatedBy != account })
        changed.propertiesToFetch = [\.updatedBy]
        var editors: [String?] = try context.fetch(changed).map(\.updatedBy)
        var revisions = FetchDescriptor<MemoryRevision>(predicate: #Predicate { $0.editedBy != nil && $0.editedBy != me && $0.editedBy != account })
        revisions.propertiesToFetch = [\.editedBy]
        editors += try context.fetch(revisions).map(\.editedBy)
        editors += try context.fetch(FetchDescriptor<Trip>()).map(\.updatedBy)
        editors += try context.fetch(FetchDescriptor<MilestoneDate>()).map(\.updatedBy)
        editors += try context.fetch(FetchDescriptor<WishlistPlace>()).map(\.updatedBy)
        others.formUnion(editors.compactMap { $0 }.filter { $0.hasPrefix("_") })
        return others.subtracting([me, account, ""])
    }
}

/// What the shared zone's engine asks before it sends anything that
/// ``ShareHistory`` is about. The controller says who is in the share now.
final class ShareHistoryGate: @unchecked Sendable {
    private struct State {
        var partner: String?
        /// What this device knows itself, also when the library was replaced.
        var ownEntries = Set<ShareHistory.Entry>()
        /// What this person's other devices wrote down comes with the own
        /// zone. Until it was read in this run, what was made before waits.
        var waitsForOwnZoneSince: Date?
        var libraryEntries: Set<ShareHistory.Entry>?
        var writeCount: UInt64 = 0
        var readAt = ContinuousClock.now
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Entries another context saved are seen after this long at the latest.
    private static let freshFor: Duration = .seconds(5)

    /// Nil `partner`: nobody has joined, or it is not known who. True when
    /// that is somebody else than before.
    @discardableResult
    func update(partner: String?, entries: Set<ShareHistory.Entry>) -> Bool {
        state.withLock {
            let isNew: Bool = $0.partner != partner
            $0.partner = partner
            $0.ownEntries = entries
            return isNew
        }
    }

    /// Called as the engines start, before anything is sent. Without an own
    /// zone (`hasOwnZone`: no key for it) there is nothing to wait for.
    func enginesStart(hasOwnZone: Bool) {
        state.withLock { $0.waitsForOwnZoneSince = hasOwnZone ? $0.waitsForOwnZoneSince ?? .now : nil }
    }

    var isWaiting: Bool { state.withLock { $0.waitsForOwnZoneSince != nil } }

    /// The own zone was read to its end, or iCloud says that there is none.
    /// True when something waited for that.
    func noteOwnZoneRead() -> Bool {
        state.withLock { (state: inout State) -> Bool in
            let waited: Bool = state.waitsForOwnZoneSince != nil
            state.waitsForOwnZoneSince = nil
            state.libraryEntries = nil
            return waited
        }
    }

    /// Whether `key` may not be sent. `forGood`: because it was shared with
    /// someone else, not because the own zone is still to be read. `find` gives the library's record; it is
    /// only asked when there is somebody something could be kept from.
    func holds(_ key: SyncRecordKey, forGood: Bool, in context: ModelContext, find: (SyncRecordKey) -> SyncRecord?) -> Bool {
        guard key.type.isCouplesOwn else { return false }
        // Without an answer nothing goes; it is asked again next time.
        guard let (current, history, partner) = read(in: context) else { return !forGood }
        if current.waitsForOwnZoneSince == nil, history.concernsOnly(partner) { return false }
        var subject: SyncRecord? = find(key)
        if key.type == .dailyReply || key.type == .dailyReaction {
            // They go where their post goes.
            subject = subject?.string("dailyMomentID").flatMap { find(SyncRecordKey(.dailyMoment, $0)) }
        }
        guard let subject, let date = ShareHistory.date(of: subject) else { return false }
        // What the partner in the share made themselves, however long ago.
        if let partner, let author = ShareHistory.author(of: subject),
           SharingController.accountMark(of: author) == partner { return false }
        if let since = current.waitsForOwnZoneSince, date < since { return !forGood }
        return history.holds(madeAt: date, from: partner)
    }

    /// Whether `account` is the other person in the share now.
    func isPartner(_ account: String, in context: ModelContext) -> Bool {
        read(in: context)?.partner == SharingController.accountMark(of: account)
    }

    /// Nil when the library can't be read.
    private func read(in context: ModelContext) -> (state: State, history: ShareHistory, partner: String?)? {
        let now = ContinuousClock.now
        let writeCount: UInt64 = ShareHistoryMarks.writeCount
        var current: State = state.withLock { $0 }
        if current.libraryEntries == nil || current.writeCount != writeCount || Self.freshFor < now - current.readAt {
            guard let entries = try? ShareHistoryMarks.entries(in: context) else { return nil }
            current.libraryEntries = entries
            state.withLock {
                $0.libraryEntries = entries
                $0.writeCount = writeCount
                $0.readAt = now
            }
        }
        let history = ShareHistory(current.ownEntries.union(current.libraryEntries ?? []))
        // Another device may know already that this partner's share is over.
        return (current, history, current.partner.flatMap { history.hasEnded($0) ? nil : $0 })
    }
}

extension SwiftDataSyncStore {
    func isHeld(_ key: SyncRecordKey, by gate: ShareHistoryGate, forGood: Bool = false) -> Bool {
        gate.holds(key, forGood: forGood, in: context, find: { self.record(for: $0) })
    }
}

extension CloudSyncEngine {
    /// The iPhone looks through its library for what may go again: another
    /// person joined, or it is known only now who did.
    func lookForSharedThingsAgain() {
        sharedSlot?.didPhoneLaunchCatchUp = false
    }
}

extension CloudSyncEngine.ZoneSlot {
    /// What the chosen chapters put into the shared zone from the owner's Mac,
    /// as on the iPhone (`PhoneWriteRule.isOwnMediaItem`): their own photos.
    /// The other person's own devices add theirs; while they are in the share,
    /// theirs also go again from here.
    func ownerKeys(
        scope: SharingScope, records: [SyncRecord], sharedDailyMomentIDs: Set<String>,
        coupleRitualsEnabled: Bool, voiceMemoriesEnabled: Bool, in context: ModelContext
    ) -> Set<SyncRecordKey> {
        // Decided once each: a chapter may hold many photos of one person.
        var people: [String: Bool] = [:]
        // Of the same file imported here, this person has a copy of their own.
        var imported: Set<String>?
        return SharingScopeResolver.ownerKeys(
            scope: scope, records: records, sharedDailyMomentIDs: sharedDailyMomentIDs,
            coupleRitualsEnabled: coupleRitualsEnabled, voiceMemoriesEnabled: voiceMemoriesEnabled,
            isInZone: { self.state.hasBase(for: $0) },
            mayGo: { (photo: SyncRecord, owner: String) -> Bool in
                let person: Bool = people[owner] ?? (self.shareHistory?.isPartner(owner, in: context) ?? true || self.state.isOwnEarlierAccount(owner))
                people[owner] = person
                if person { return true }
                if imported == nil {
                    let shared: String = SyncModelCoding.sharedSourceRaw
                    let me: String? = MomentsAccount.localID
                    let here: [MediaItem]? = try? context.fetch(FetchDescriptor<MediaItem>(
                        predicate: #Predicate { $0.sourceRaw != shared && $0.ownerAccountID != nil && $0.ownerAccountID != me }
                    ))
                    imported = Set((here ?? []).map(\.id))
                }
                return imported?.contains(photo.id) == true
            }
        )
    }
}

private extension SyncRecordType {
    var isCouplesOwn: Bool {
        switch self {
        case .dailyMoment, .dailyReply, .dailyReaction, .timeCapsule, .milestoneDate, .wishlistPlace: return true
        default: return false
        }
    }
}
