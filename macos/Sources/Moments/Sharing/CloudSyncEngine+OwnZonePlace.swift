// high-risk: sharing: decides when this person's photos and words may enter the shared zone
import CloudKit
import Foundation
import MomentsCore

/// Where the pass now running stands with the own zone, and the timer that
/// asks for another pass while shared changes wait.
final class OwnZoneReadState {
    /// How often the own zone had been read when the pass began; nil between passes.
    var readsAtPassStart: Int?
    var task: Task<Void, Never>?
    var tries = 0
    /// On the invited person's devices, where each zone has its own engine:
    /// what the two tell each other. The pass over both is then kept there.
    var board: PlaceBoard?
}

extension CloudSyncEngine.ZoneSlot {
    /// Whether the next direct read lists the zone instead of going on from
    /// its token. After an incremental read that began with drops another
    /// read had left unsettled: its token may lie past the rest of them.
    /// Also while the queue could not be read.
    var readsTheWholeZone: Bool {
        state.isQueueUnread || (listsForDrops && coordinator.hasUnsettledDrops) || (formats.map { $0.needsDeviceList || $0.needsRefetch } ?? false)
    }

    /// Whether a pass reads this zone itself before it sends.
    var asksForARead: Bool { recoveringCircle || state.isQueueUnread }

    /// Whether a listing that lacks `missing` known records is not trusted to
    /// say they were deleted.
    func holdsBack(_ missing: Int, present: Set<String>) -> Bool {
        let known = state.allBaseKeys().count
        guard present.isEmpty || directReadToken.expired || (known > 20 && missing * 2 > known) else { return false }
        MomentsLog.notice(.sharing, "direct-read-deletions-held-back", count: missing)
        return true
    }
}

extension CloudSyncEngine {
    nonisolated static func directReadLibraryMissingCount(
        present: Set<String>,
        listedRecordNames: Set<String>,
        failedRecordNames: Set<String>
    ) -> Int {
        present.subtracting(listedRecordNames).union(failedRecordNames).count
    }

    /// Where this person's photo is, their own zone says: the shared zone's
    /// changes to it wait for that answer. Where one engine runs both
    /// zones they ask each other; on the invited person's devices each has an
    /// engine of its own, and they ask through ``setPlaceBoard(_:)``.
    static func joinOwnPlaces(_ slots: [ZoneSlot], pass: OwnZoneReadState) {
        joinOwnPlaces(slots, pass: pass, enabled: OwnZonePlaceFlag.isEnabled())
    }

    private static func joinOwnPlaces(_ slots: [ZoneSlot], pass: OwnZoneReadState, enabled: Bool) {
        guard let shared = slots.first(where: { $0.kind == .partnerShared })?.coordinator,
              let own = slots.first(where: { $0.kind == .own })?.coordinator else { return }
        SyncCoordinator.join(shared: shared, own: own, enabled: enabled)
        // Never when CloudKit's engine sends by itself: a photo made private
        // on another device would still count as shared here, and its words
        // would follow.
        shared.ownZoneUnreadInPass = enabled ? { [weak own, weak pass] in
            guard let own, let before = pass?.readsAtPassStart else { return true }
            return own.completedReads <= before
        } : nil
    }

    /// CloudKit's engine asks the server nothing without a push, so a pass with
    /// something to share reads the zones itself (``readZoneDirectly()``).
    var awaitsOwnZoneRead: Bool {
        // The own zone's engine reads for the shared zone in the other one.
        if let board = ownZoneRead.board, sharedSlot == nil { return board.shareAwaitsRead }
        guard let shared = sharedSlot?.coordinator, shared.hasChangesToSend() else { return false }
        return shared.ownZoneUnreadInPass?() == true
    }

    /// CloudKit's engine skips a zone with nothing new, so a pass reads the own
    /// zone itself once in each run of the app.
    var waitsForShareHistory: Bool { slots.contains { $0.shareHistory?.isWaiting == true } }

    /// Joins this engine's zone to the one in the invited person's other engine.
    func setPlaceBoard(_ board: PlaceBoard) {
        ownZoneRead.board = board
        attachToPlaceBoard()
    }

    func attachToPlaceBoard() {
        guard let board = ownZoneRead.board else { return }
        for slot in slots { board.attach(slot.coordinator) }
        if let shared = sharedSlot?.coordinator { board.noteShare(waits: shared.hasChangesToSend()) }
    }

    /// The invited person's iPhone never makes the own zone, so it asks whether
    /// there is one, also on a first launch, and shares without it if not.
    func mayLackOwnZone(_ slot: ZoneSlot) -> Bool {
        ownZoneRead.board != nil && slot.kind == .own && slot.phonePushOnly && slot.isPartner
    }

    /// iCloud answered that the zone does not exist. While this iPhone still
    /// knows records of it, it was deleted: that is settled first.
    func noteZoneGone(_ slot: ZoneSlot) {
        if slot.kind == .own, slot.state.allBaseKeys().isEmpty { slot.shareHistoryMayGoOn() }
        guard mayLackOwnZone(slot), slot.state.allBaseKeys().isEmpty else { return }
        ownZoneRead.board?.noteOwnZoneMissing()
    }

    /// CloudKit's engine asks for a batch only when it was told of a change,
    /// and it is not told of one that waits. The own zone has been read by now,
    /// so what waited for it is told before the pass sends.
    func registerWhatTheReadLetGo() {
        guard let sharedSlot, sharedSlot.coordinator.ownZone != nil,
              !sharedSlot.coordinator.pending.isEmpty, !awaitsOwnZoneRead else { return }
        mirrorPendingIntoEngine(for: sharedSlot)
    }

    /// Whether what the own zone says decides what is shared. Without a shared
    /// zone here, it will once there is one: a miss is remembered until then.
    private var ownZoneDecides: Bool {
        sharedSlot.map { $0.coordinator.ownZone != nil } ?? OwnZonePlaceFlag.isEnabled()
    }

    /// A read reached the end of the zone. Not one that may have missed the
    /// choice of what is shared (`unread` nil), or a record for a newer app.
    func noteZoneRead(_ slot: ZoneSlot, unread: Set<SyncRecordKey>?) {
        guard let unread, slot.formats?.needsUpdate != true else { return }
        slot.coordinator.unreadPhotos = unread
        slot.coordinator.noteCompletedRead()
        // A folder import relies on it: only a read that missed nothing counts.
        guard slot.kind == .own, unread.isEmpty, missedRecords(of: slot) == [] else { return }
        do {
            try OwnLibrary.noteRead(in: slot.state.folder)
        } catch {
            MomentsLog.error(.sharing, "own-library-read-not-noted", error: error)
        }
    }

    func noteZoneRead(_ slot: ZoneSlot, missed: Set<String>?) {
        noteZoneRead(slot, unread: missed.flatMap { Self.unreadPhotos(behind: $0, in: slot) })
    }

    /// Names of records the own zone listed but could not hand over, perhaps a
    /// photo made private on another device. The token moves past them and
    /// never brings them again, so they are kept beside it, also over a
    /// restart, and asked for by name until they are read. Nil when the file
    /// cannot be read: which photo waits is then unknown.
    func missedRecords(of slot: ZoneSlot) -> Set<String>? {
        let file = Self.missedRecordsFile(of: slot)
        guard ownZoneDecides, slot.kind == .own, FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try? JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: file))
    }

    func setMissedRecords(_ names: Set<String>?, of slot: ZoneSlot) throws {
        guard ownZoneDecides, slot.kind == .own, let names, names != missedRecords(of: slot) else { return }
        let file = Self.missedRecordsFile(of: slot)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(names).write(to: file, options: .atomic)
    }

    /// Asks for what earlier reads missed: what came, and what is still
    /// missed, also when iCloud did not answer. Nil when nothing was missed.
    func askForMissedRecords(of slot: ZoneSlot) async -> (found: [CKRecord], left: Set<String>)? {
        guard let missed = missedRecords(of: slot) else {
            // Without a token the next read lists the zone, and says it anew.
            slot.directReadToken.remove()
            return nil
        }
        guard !missed.isEmpty else { return nil }
        var found: [CKRecord] = []
        var left = missed
        let ids = missed.sorted().map { CKRecord.ID(recordName: $0, zoneID: slot.zoneID) }
        for start in stride(from: 0, to: ids.count, by: 200) {
            let results = (try? await readRecords(Array(ids[start..<min(start + 200, ids.count)]))) ?? [:]
            for (id, result) in results {
                switch result {
                case .success(let record): found.append(record)
                case .failure(let error):
                    // One deleted just now still has its old place here: it
                    // waits until the next page brings the deletion.
                    guard (error as? CKError)?.code == .unknownItem,
                          slot.coordinator.localKey(type: .mediaItem, recordName: id.recordName).map({ slot.state.hasBase(for: $0) }) != true
                    else { continue }
                }
                left.remove(id.recordName)
            }
        }
        return (found, left)
    }

    /// Applies what ``askForMissedRecords(of:)`` brings, and says whether that
    /// was anything. Nil when the zone changed here meanwhile: ask again later.
    func readMissedRecords(of slot: ZoneSlot) async throws -> Bool? {
        let before = (engine, engineGeneration, fetchedBatches, sentBatches)
        guard let (found, left) = await askForMissedRecords(of: slot) else { return false }
        guard isSameDirectReadEngine(engineAtStart: before.0, generationAtStart: before.1),
              hasActiveEngineForLiveDirectRead, !engineFetching, slotsByZoneID[slot.zoneID] === slot,
              before.2 == fetchedBatches, before.3 == sentBatches else { return nil }
        if !found.isEmpty {
            slot.coordinator.zoneIsComplete = false
            guard applyFetched(modifications: found, deletions: []) else { throw DirectReadApplyRetry() }
        }
        try setMissedRecords(left, of: slot)
        return !found.isEmpty
    }

    /// The zone was listed for a queue that could not be read. One broken
    /// record does not stop all sending: without a token the next reads list
    /// the zone too, until it comes.
    func noteListedForQueue(_ slot: ZoneSlot, missed: Int) {
        guard slot.state.isQueueUnread, slot.formats?.needsUpdate != true, saveLocal() else { return }
        if missed > 0 { slot.directReadToken.remove() }
        slot.coordinator.noteZoneListed()
        saveLocal()
        mirrorPendingIntoEngine(for: slot)
    }

    /// In the engine's state folder, forgotten with the token.
    private static func missedRecordsFile(of slot: ZoneSlot) -> URL {
        slot.directReadToken.url.deletingPathExtension().appendingPathExtension("missed")
    }

    /// The photos behind the records a read missed. Only they wait
    /// then, so that one broken record does not stop all sharing: any other
    /// kind of record holds nothing, and a photo unknown here waits by itself,
    /// as the own zone has no version of it. Nil when it may be the choice of
    /// what is shared: everything waits for the next read.
    static func unreadPhotos(behind names: Set<String>, in slot: ZoneSlot) -> Set<SyncRecordKey>? {
        guard !names.isEmpty else { return [] }
        func name(_ type: SyncRecordType, _ id: String) -> String {
            slot.recordNameKey.map { OwnZoneRecordName.make(type: type, wireID: id, key: $0) } ?? SyncRecordName.make(type: type, id: id)
        }
        guard !names.contains(name(.peopleGroup, CrossDeviceSyncKeys.ownerSharingScopeRecordID)) else { return nil }
        // One the zone had dropped may be back in it.
        let dropped = slot.coordinator.droppedKeys.filter { $0.type == .mediaItem && names.contains(name(.mediaItem, $0.id)) }
        return dropped.union(names.compactMap { slot.coordinator.localKey(type: .mediaItem, recordName: $0) })
    }

    func setPhoneRemovalIDs(_ provider: @escaping @Sendable () -> PhoneSyncWriter.RemovalScope, areCurrent: (@Sendable () -> Bool)? = nil) {
        guard !forgotten, scope == .privateDatabase, let sharedSlot, let writer = sharedSlot.phoneWriter,
              writer.rule.libraryWritePolicy.isOwner else { return }
        // A private database normally starts complete. The phone must first
        // see the other chapters before deciding which references can go.
        sharedSlot.coordinator.zoneIsComplete = false
        writer.ownerRemovalScope = provider
        writer.removalsAreCurrent = areCurrent
        writer.refreshRemovals()
        // The engine may fetch or read before the first catch-up.
        if !sharedSlot.coordinator.authorizedZoneRemovals.isEmpty, let records = try? store.allRecordsWithoutPreviews() {
            writer.noteWordsWrittenBefore(localRecords: records)
        }
    }

    func beginOwnZonePass() {
        ownZoneRead.readsAtPassStart = slots.first { $0.kind == .own }?.coordinator.completedReads
    }

    func endOwnZonePass() {
        ownZoneRead.readsAtPassStart = nil
        scheduleOwnZoneRead()
    }

    /// A change saved here is followed by a pass, which reads the own zone.
    /// When that read fails, or comes too soon after the last one, another
    /// pass follows: soon at first, at most every fifteen minutes later. Until
    /// then the changes stay queued here and count as not sent yet.
    ///
    /// A read alone does not start the waits over: what is still queued after
    /// it waits for something else, a full iCloud say, and asking every few
    /// seconds would not end. Only an empty queue does, or a send of which
    /// iCloud took something: one it refused whole, being busy say, does not.
    func scheduleOwnZoneRead() {
        if let shared = sharedSlot?.coordinator { ownZoneRead.board?.noteShare(waits: shared.hasChangesToSend()) }
        // Of two engines, the one with the shared zone asks for the next pass.
        guard awaitsOwnZoneRead || waitsForShareHistory, !forgotten, ownZoneRead.board == nil || sharedSlot != nil else {
            let nothingLeft = sharedSlot?.coordinator.hasChangesToSend() != true
            cancelOwnZoneRead(startingOver: nothingLeft || forgotten)
            return
        }
        guard ownZoneRead.task == nil else { return }
        let now = directReadNow()
        let own = slots.first { $0.kind == .own }?.directReadGate.notBefore ?? .distantPast
        let gate = max(own, directReadSharedGate.notBefore).timeIntervalSince(now)
        let delay = max(min(900, 5 * pow(3, Double(min(ownZoneRead.tries, 6)))), min(900, gate) + 0.5)
        ownZoneRead.task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.ownZoneReadIsDue()
        }
    }

    func ownZoneReadIsDue() {
        ownZoneRead.task?.cancel()
        ownZoneRead.task = nil
        guard awaitsOwnZoneRead || waitsForShareHistory, !forgotten else { return scheduleOwnZoneRead() }
        ownZoneRead.tries += 1
        // The pass asks for the next one if it does not help either.
        onTroubleRetry?()
    }

    private func cancelOwnZoneRead(startingOver: Bool) {
        ownZoneRead.task?.cancel()
        ownZoneRead.task = nil
        if startingOver { ownZoneRead.tries = 0 }
    }

    #if DEBUG
    var testOwnLibraryReadFile: URL {
        (slots.first { $0.kind == .own }?.state.folder ?? URL(filePath: "/")).appending(path: OwnLibrary.readFileName)
    }
    func testJoinOwnPlaces() { Self.joinOwnPlaces(slots, pass: ownZoneRead, enabled: true) }
    /// What a pass has behind it when it sends the shared zone: the own zone
    /// took what waited for it, and was read to its end since. The pass stays
    /// open, so the next batch built is that pass's.
    @discardableResult
    func testPassOverOwnZone(now: Date = .now) -> [String] {
        guard let slot = slots.first(where: { $0.kind == .own }) else { return [] }
        beginOwnZonePass()
        let sent = testSendAndConfirmNextBatch(for: .own, now: now)
        noteZoneRead(slot, unread: [])
        return sent
    }

    /// The end of `readSlotPagesCore`, after its last page.
    func testEndIncrementalRead(for space: SyncSpace) async throws {
        guard let slot = slot(space: space), let found = try await readMissedRecords(of: slot) else { return }
        finishIncrementalRead(for: slot, applied: found, pages: 0, droppedBefore: slot.coordinator.hasUnsettledDrops)
    }

    func testOwnZoneReadIsScheduled() -> Bool { ownZoneRead.task != nil }
    func testOwnZoneReadTries() -> Int { ownZoneRead.tries }

    /// What a save that stays queued may be waiting for, for a test's message.
    func testOwnPlaceTrace() -> String {
        let shared = sharedSlot?.coordinator
        let own = slots.first { $0.kind == .own }?.coordinator
        let waiting: [String] = (shared?.pending.keys(for: .save) ?? []).map { key in
            let known = shared?.ownZone?.version(key)?.fields["tripID"]
            return "\(key.type)/\(key.id) ownZoneHasIt=\(shared?.ownZone?.version(key) != nil) trip=\(String(describing: known))"
        }
        return "joined=\(shared?.ownZone != nil) unread=\(String(describing: shared?.ownZoneUnreadInPass?()))"
            + " reads=\(shared?.ownZone?.completedReads() ?? -1) onlyPart=\(String(describing: shared?.ownZone?.knowsOnlyPart()))"
            + " sharedMaySend=\(String(describing: shared?.formats?.maySend)) ownMaySend=\(String(describing: own?.formats?.maySend))"
            + " ownQueue=\(own?.pending.count ?? -1) waiting=\(waiting)"
    }
    #endif
}
