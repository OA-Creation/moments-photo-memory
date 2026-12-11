import Foundation
import SwiftData
import QuartzCore

/// The facts `LibraryPhotoFactsCache.facts` returns, not put together yet:
/// the store's two lists and the cache's facts as they were at the end of a
/// read (the facts shared, not copied), so a background task can put the
/// two lists of 50,000 entries together instead of the main thread. Holds no
/// model. While one is held, the cache's next change copies its facts once,
/// so a holder lets go of it as soon as it has put the lists together.
struct LibraryPhotoFactsSnapshot: Sendable {
    let regularIDs: [String]
    let screenshotIDs: [String]
    fileprivate let known: [String: LibraryPhotoFacts]
    /// Photos a batch removed that the store's lists still name: left out.
    fileprivate let removed: Set<String>

    /// Each listed photo's facts, in the lists' order; a photo with none
    /// (not live when it was to be read) is left out.
    func facts() -> (regular: [LibraryPhotoFacts], screenshots: [LibraryPhotoFacts]) {
        (
            regular: Self.facts(of: regularIDs, known: known, removed: removed),
            screenshots: Self.facts(of: screenshotIDs, known: known, removed: removed)
        )
    }

    private static func facts(of ids: [String], known: [String: LibraryPhotoFacts], removed: Set<String>) -> [LibraryPhotoFacts] {
        var result: [LibraryPhotoFacts] = []
        result.reserveCapacity(ids.count)
        for id in ids where removed.isEmpty || !removed.contains(id) {
            if let facts: LibraryPhotoFacts = known[id] { result.append(facts) }
        }
        return result
    }
}

/// Each photo's `LibraryPhotoFacts`, kept across regroups so a regroup reads
/// only the photos that changed since the last one.
///
/// A photo is read again when the store lists it as edited (its date, place,
/// trip, kind, favorite or trash state moved), when one of its memories or
/// its place correction changed, or when the Mac's time zone changed (the
/// month and day keys depend on it). Places are a table of their own, read
/// again when the store's places move. Everything else stays as it was read.
///
/// A photo is read from its record in the photo replica when the replica
/// has it current, so no model is faulted in; otherwise from its model, as
/// before. A record holds saved values, so while the main context has an
/// edit not saved yet every photo is read from its model: a fact read then
/// shows the edit, as the model does.
@MainActor
final class LibraryPhotoFactsCache {
    static let shared = LibraryPhotoFactsCache()

    private var storeID: ObjectIdentifier?
    private var byID: [String: LibraryPhotoFacts] = [:]
    /// Moves whenever facts are dropped. A read checks it once it is done:
    /// another caller may have dropped, while the read waited between two
    /// slices, facts the read had already passed.
    private var dropGeneration = 0
    private var editMark: LibraryStore.PhotoEditMark?
    private var memoryStamps: [String: Int] = [:]
    private var overrideStamps: [String: Int] = [:]
    /// The same for place-wide renames (an override with no photo), by place
    /// id, and the places whose rename changed since the last place pass.
    private var placeOverrideStamps: [String: Int] = [:]
    private var placesRenamed: Set<String> = []
    private var favoriteRevision: Int?
    private var replicaGeneration: Int?
    private var needsFavoriteSweep = false
    private var placeRevision: Int?
    private var timeZoneID: String?
    private(set) var places: [String: LibraryPlaceFacts] = [:]
    /// What `places` was read from, by persistent id: the hash of each
    /// place's read (`LibraryStore.PlaceRead`, which the store's
    /// `placeHashes` are too) and its string id. Empty when the table has to
    /// be read whole again.
    private var placeHashes: [PersistentIdentifier: Int] = [:]
    private var placeIDs: [PersistentIdentifier: String] = [:]
    /// Made again on a reset, so a new time zone is the one it writes in.
    private var monthFormatter: DateFormatter = LibraryRegroupEngine.makeMonthFormatter()

    /// How many photos were read since the cache was made, and how many of
    /// them from the photo replica's records; for tests and the page probe.
    private(set) var readCount = 0
    private(set) var readFromRecordsCount = 0
    /// How many places were read into `places`; for tests and the page probe.
    private(set) var placeReadCount = 0

    #if DEBUG
    /// Tests: each table of places updated in part is checked against one
    /// read whole, and one that differs is counted (and the whole one kept).
    static var checksPlaceUpdates: Bool = UnitTestHostDelegate.isUnitTestHost
    private(set) var placeUpdateMismatches = 0
    #endif

    /// Photos read between two yields: a few milliseconds of main-thread time.
    /// Tests make it small.
    #if DEBUG
    static var sliceSize = 2_000
    #else
    static let sliceSize = 2_000
    #endif

    #if DEBUG
    /// Tests run this after each yield, to change something mid-read.
    var afterEachYield: (() -> Void)?
    #endif

    /// Forgets everything; the next call reads every photo. Called by
    /// `forgetStale` (which then reads the places again) and by tests.
    func reset() {
        storeID = nil
        byID = [:]
        dropGeneration &+= 1
        editMark = nil
        memoryStamps = [:]
        overrideStamps = [:]
        placeOverrideStamps = [:]
        placesRenamed = []
        favoriteRevision = nil
        replicaGeneration = nil
        needsFavoriteSweep = false
        placeRevision = nil
        timeZoneID = nil
        places = [:]
        placeHashes = [:]
        placeIDs = [:]
        monthFormatter = LibraryRegroupEngine.makeMonthFormatter()
    }

    /// The facts of the store's photos and screenshots, in the store's
    /// order. Photos it has to read are read a slice at a time with a yield
    /// in between, so a first visit to a large library never holds the main
    /// thread for long. Each model is looked up in the store when it is read,
    /// and a photo a batch removed during a yield is skipped, never read,
    /// even before the store's lists drop it. Nil when the
    /// task was cancelled before it finished; what it read stays.
    func facts(
        store: LibraryStore,
        memories: [Memory],
        overrides: [PlaceOverride],
        favoritesMatter: Bool
    ) async -> (regular: [LibraryPhotoFacts], screenshots: [LibraryPhotoFacts])? {
        await factsSnapshot(store: store, memories: memories, overrides: overrides, favoritesMatter: favoritesMatter)?.facts()
    }

    /// `facts`, read the same way, without putting the two lists together:
    /// for a background task to put them together (the Library's regroup
    /// pass), which on a 50,000-photo library spares the main thread a copy
    /// of every photo's facts in each pass. The lists are the store's when
    /// the read ends, less the photos a batch removed meanwhile; a photo
    /// added during the read is in the next one.
    func factsSnapshot(
        store: LibraryStore,
        memories: [Memory],
        overrides: [PlaceOverride],
        favoritesMatter: Bool
    ) async -> LibraryPhotoFactsSnapshot? {
        forgetStale(store: store, memories: memories, overrides: overrides, favoritesMatter: favoritesMatter)
        var drops: Int = dropGeneration
        guard await bulkFillMissingFromReplicaIfNeeded(store: store),
              await readMissing(store.regularIDs, store: store),
              await readMissing(store.screenshotIDs, store: store) else { return nil }
        // Facts another caller dropped while this read waited are read again
        // (only those: the rest are kept).
        while drops != dropGeneration {
            drops = dropGeneration
            guard await readMissing(store.regularIDs, store: store),
                  await readMissing(store.screenshotIDs, store: store) else { return nil }
        }
        let regularIDs: [String] = store.regularIDs
        let screenshotIDs: [String] = store.screenshotIDs
        // Photos that left the library (deleted for good) are dropped now and
        // then, not on every regroup.
        let live: Int = regularIDs.count + screenshotIDs.count
        if byID.count > live + max(1_000, live / 4) {
            var kept: [String: LibraryPhotoFacts] = [:]
            kept.reserveCapacity(live)
            for ids in [regularIDs, screenshotIDs] {
                for id in ids {
                    if let facts: LibraryPhotoFacts = byID[id] { kept[id] = facts }
                }
            }
            byID = kept
            dropGeneration &+= 1
        }
        return LibraryPhotoFactsSnapshot(
            regularIDs: regularIDs,
            screenshotIDs: screenshotIDs,
            known: byID,
            removed: store.removedPendingRebuildIDs
        )
    }

    /// Drops the facts that may no longer be true, so `readMissing` reads
    /// them again.
    private func forgetStale(store: LibraryStore, memories: [Memory], overrides: [PlaceOverride], favoritesMatter: Bool) {
        #if DEBUG
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        defer { PageProbe.job("photo facts: forget stale", since: probeStarted) }
        #endif
        // Nothing here adds facts, so fewer of them means some were dropped.
        let keptBefore: Int = byID.count
        defer { if byID.count < keptBefore { dropGeneration &+= 1 } }
        let id = ObjectIdentifier(store)
        let zone: String = TimeZone.current.identifier
        if storeID != id || timeZoneID != zone {
            reset()
            storeID = id
            timeZoneID = zone
        }

        // Photos the store says changed since the last call.
        let mark: LibraryStore.PhotoEditMark = store.photoEditMark
        var editedPhotos: Set<String>? = nil
        if let editMark {
            if let edited = store.photosEdited(since: editMark) {
                for photoID in edited { byID[photoID] = nil }
                editedPhotos = edited
            } else {
                byID = [:]
            }
        }
        editMark = mark

        // Track replica changes incrementally so a favorite saved without
        // touching its MediaItem still invalidates only its photo ID.
        let replica = store.photoReplica
        var replicaChangedIDs: Set<String>? = nil
        if replica.isReady {
            if let from = replicaGeneration, from != replica.generation {
                if let ids = replica.changedIDs(since: from) {
                    let idSet = Set(ids)
                    for photoID in idSet { byID[photoID] = nil }
                    replicaChangedIDs = idSet
                }
            }
            replicaGeneration = replica.generation
        }

        // A memory written, edited or removed: that photo's memory flag.
        let newMemoryStamps: [String: Int] = Self.stamps(memories)
        forgetChanged(old: memoryStamps, new: newMemoryStamps)
        memoryStamps = newMemoryStamps

        // A place corrected on one photo.
        let newOverrideStamps: (photos: [String: Int], places: [String: Int]) = Self.stamps(overrides)
        forgetChanged(old: overrideStamps, new: newOverrideStamps.photos)
        overrideStamps = newOverrideStamps.photos

        // A place renamed, or its rename moved to another place or removed:
        // both places are read again at the next place pass, whether or not
        // the store's hash of them moved.
        if newOverrideStamps.places != placeOverrideStamps {
            for (placeID, stamp) in newOverrideStamps.places where placeOverrideStamps[placeID] != stamp {
                placesRenamed.insert(placeID)
            }
            for placeID in placeOverrideStamps.keys where newOverrideStamps.places[placeID] == nil {
                placesRenamed.insert(placeID)
            }
            placeOverrideStamps = newOverrideStamps.places
        }

        // Track `favoriteRevision` incrementally on every pass: normal heart
        // toggles already invalidate their exact photo via `photosEdited` or
        // `photoReplica.changedIDs`, so toggling the Favorites filter later
        // never wipes the entire 50k `byID` cache. Only an unexplained favorite
        // bump with no known delta falls back to a full sweep when favorites matter.
        if let previousFavorite = favoriteRevision {
            if previousFavorite != store.favoriteRevision {
                let coveredByDelta = (editedPhotos?.isEmpty == false)
                    || (replicaChangedIDs?.isEmpty == false)
                    || byID.isEmpty
                if !coveredByDelta {
                    needsFavoriteSweep = true
                }
                favoriteRevision = store.favoriteRevision
            }
        } else {
            favoriteRevision = store.favoriteRevision
        }
        if favoritesMatter && needsFavoriteSweep {
            byID = [:]
            needsFavoriteSweep = false
        }

        if placeRevision != store.placeRevision || !placesRenamed.isEmpty {
            if !readChangedPlaces(store: store) { readAllPlaces(store: store) }
            placeRevision = store.placeRevision
            placesRenamed = []
        }
    }

    /// Reads every place into `places`. Uses the photo replica's place table
    /// when it is current and there are no unsaved edits, avoiding faulting
    /// every `Place` SwiftData model on the main thread.
    private func readAllPlaces(store: LibraryStore) {
        if !store.hasUnsavedEdits,
           let placeTable: PlaceTable = store.photoReplica.placeTable(),
           placeTable.byRow.count == store.places.count {
            var table: [String: LibraryPlaceFacts] = [:]
            table.reserveCapacity(placeTable.byRow.count)
            var ids: [PersistentIdentifier: String] = [:]
            ids.reserveCapacity(placeTable.byRow.count)
            var hashes: [PersistentIdentifier: Int] = [:]
            hashes.reserveCapacity(placeTable.byRow.count)
            for (pid, record) in placeTable.byRow {
                let read = LibraryStore.PlaceRead(record: record)
                table[read.id] = read.facts
                ids[pid] = read.id
                hashes[pid] = read.hash
            }
            places = table
            placeReadCount += placeTable.byRow.count
            #if DEBUG
            PageProbe.tally("photo facts: every place read")
            #endif
            if table.count == ids.count {
                placeIDs = ids
                placeHashes = hashes
            } else {
                placeIDs = [:]
                placeHashes = [:]
            }
            return
        }
        let listed: [Place] = store.places
        var table: [String: LibraryPlaceFacts] = [:]
        table.reserveCapacity(listed.count)
        var ids: [PersistentIdentifier: String] = [:]
        ids.reserveCapacity(listed.count)
        var hashes: [PersistentIdentifier: Int] = [:]
        hashes.reserveCapacity(listed.count)
        for place in listed {
            let read = LibraryStore.PlaceRead(place)
            let pid: PersistentIdentifier = place.persistentModelID
            table[read.id] = read.facts
            ids[pid] = read.id
            hashes[pid] = read.hash
        }
        places = table
        placeReadCount += listed.count
        #if DEBUG
        PageProbe.tally("photo facts: every place read")
        #endif
        // Two places with one id: which one the table keeps depends on the
        // list's order, so every change reads them all again.
        if table.count == ids.count {
            placeIDs = ids
            placeHashes = hashes
        } else {
            placeIDs = [:]
            placeHashes = [:]
        }
    }

    /// Reads again only the places that may have changed, and drops the ones
    /// the store no longer lists: a batch that adds a few places reads those,
    /// not all of them (2,000 places were about 45 ms of the main thread).
    /// Read again: a place whose hash in the store
    /// (`LibraryStore.placeHashes`) differs from the hash of what was read for
    /// it (a new place too), a place whose parent left, and a place whose
    /// rename changed (`placesRenamed`). Like the photos' facts, a place
    /// follows the saves the store has applied: one that a fetch brought in
    /// ahead of its save is read when that save is applied, and one read
    /// ahead of the store is read again at each place pass until the two
    /// agree. False when this would not give what a whole read gives
    /// (nothing read yet, an edit not saved, a place listed but not hashed
    /// yet, a place whose id changed, two places with one id): the caller
    /// reads them all.
    private func readChangedPlaces(store: LibraryStore) -> Bool {
        guard !placeHashes.isEmpty, !store.hasUnsavedEdits else { return false }
        let hashes: [PersistentIdentifier: Int] = store.placeHashes
        guard hashes.count == store.places.count else { return false }
        var stale: [PersistentIdentifier] = []
        var added = 0
        for (pid, hash) in hashes where placeHashes[pid] != hash {
            if placeIDs[pid] == nil { added += 1 }
            stale.append(pid)
        }
        var named: Set<PersistentIdentifier> = Set(stale)
        if !placesRenamed.isEmpty {
            for (pid, id) in placeIDs where placesRenamed.contains(id) && hashes[pid] != nil && !named.contains(pid) {
                stale.append(pid)
                named.insert(pid)
            }
        }
        // Every listed place is known once the new ones are in; any more
        // known ones are places the store no longer lists.
        var gone: [PersistentIdentifier] = []
        if placeHashes.count + added != hashes.count {
            for pid in placeHashes.keys where hashes[pid] == nil { gone.append(pid) }
        }
        // A place whose parent left has lost it, named by a save or not.
        if !gone.isEmpty {
            var goneIDs: Set<String> = []
            for pid in gone {
                if let id = placeIDs[pid] { goneIDs.insert(id) }
            }
            for (pid, id) in placeIDs where hashes[pid] != nil && !named.contains(pid) {
                guard let parentID = places[id]?.parentID, goneIDs.contains(parentID) else { continue }
                stale.append(pid)
                named.insert(pid)
            }
        }
        // Read before anything changes, so a false leaves the table as it was.
        var reads: [(pid: PersistentIdentifier, read: LibraryStore.PlaceRead)] = []
        reads.reserveCapacity(stale.count)
        var newIDs: Set<String> = []
        for pid in stale {
            guard let place = store.place(for: pid) else { return false }
            let read = LibraryStore.PlaceRead(place)
            if let known = placeIDs[pid] {
                guard known == read.id else { return false }
            } else {
                // A new place whose id another place already has.
                guard places[read.id] == nil, newIDs.insert(read.id).inserted else { return false }
            }
            reads.append((pid: pid, read: read))
        }
        for pid in gone {
            placeHashes[pid] = nil
            if let id = placeIDs.removeValue(forKey: pid) { places[id] = nil }
        }
        for entry in reads {
            places[entry.read.id] = entry.read.facts
            placeIDs[entry.pid] = entry.read.id
            placeHashes[entry.pid] = entry.read.hash
        }
        placeReadCount += reads.count
        #if DEBUG
        PageProbe.tally("photo facts: changed places read")
        if Self.checksPlaceUpdates {
            var whole: [String: LibraryPlaceFacts] = [:]
            for place in store.places { whole[place.id] = LibraryPlaceFacts(place: place) }
            if whole != places {
                placeUpdateMismatches += 1
                return false
            }
        }
        #endif
        return true
    }

    private func forgetChanged(old: [String: Int], new: [String: Int]) {
        guard old != new else { return }
        for (photoID, stamp) in new where old[photoID] != stamp { byID[photoID] = nil }
        for photoID in old.keys where new[photoID] == nil { byID[photoID] = nil }
    }

    /// The same as `facts`, read at once without a yield: for the Library's
    /// first grid, which is built while the window opens. Only when at most
    /// `modelReadLimit` photos need their model read (neither kept nor
    /// answered by the photo replica's records), and never while an edit is
    /// unsaved (kept facts may not show it; the grid's own pass on the
    /// models does); nil otherwise, before anything is read. A facts read
    /// from the models reads more of each photo (its memories, favorites and
    /// corrections) than the grid's own pass on the models, so right after
    /// launch, before the replica's first read, or while many new photos
    /// wait to be read into it, the page keeps that pass. What is read stays
    /// for the background passes after it.
    func factsNow(
        store: LibraryStore,
        memories: [Memory],
        overrides: [PlaceOverride],
        favoritesMatter: Bool,
        modelReadLimit: Int = 2_000
    ) -> (regular: [LibraryPhotoFacts], screenshots: [LibraryPhotoFacts])? {
        if store.hasUnsavedEdits { return nil }
        forgetStale(store: store, memories: memories, overrides: overrides, favoritesMatter: favoritesMatter)
        let replica: PhotoReplica = store.photoReplica
        let fromRecords: Bool = replica.answersRecords
        var modelReads = 0
        for ids in [store.regularIDs, store.screenshotIDs] {
            for photoID in ids where byID[photoID] == nil {
                if fromRecords, let item = store.liveItem(id: photoID), replica.record(at: item.persistentModelID) != nil { continue }
                modelReads += 1
                if modelReads > modelReadLimit { return nil }
            }
        }
        #if DEBUG
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        defer { PageProbe.job("photo facts: read at once", since: probeStarted) }
        #endif
        let regular: [LibraryPhotoFacts] = readNow(store.regularIDs, store: store, fromRecords: fromRecords)
        let screenshots: [LibraryPhotoFacts] = readNow(store.screenshotIDs, store: store, fromRecords: fromRecords)
        return (regular, screenshots)
    }

    private func readNow(_ ids: [String], store: LibraryStore, fromRecords: Bool) -> [LibraryPhotoFacts] {
        var result: [LibraryPhotoFacts] = []
        result.reserveCapacity(ids.count)
        for photoID in ids {
            if let facts = factsOf(photoID, store: store, fromRecords: fromRecords) { result.append(facts) }
        }
        return result
    }

    /// When many photos are missing (e.g., first regroup after cold launch)
    /// and the photo replica's records are current, builds their
    /// `LibraryPhotoFacts` off the main thread in one pass and installs them
    /// atomically instead of reading 50,000 facts on the main thread.
    /// Returns false only if cancelled.
    private func bulkFillMissingFromReplicaIfNeeded(store: LibraryStore) async -> Bool {
        guard !store.hasUnsavedEdits else { return true }
        let regularIDs: [String] = store.regularIDs
        let screenshotIDs: [String] = store.screenshotIDs
        let totalCount: Int = regularIDs.count + screenshotIDs.count
        guard totalCount > byID.count + 500 else { return true }
        let regularPIDs: [PersistentIdentifier] = store.regularItemPIDs
        let screenshotPIDs: [PersistentIdentifier] = store.screenshotItemPIDs
        guard regularIDs.count == regularPIDs.count, screenshotIDs.count == screenshotPIDs.count else { return true }
        guard let snapshot: ReplicaSnapshot = store.photoReplica.photosSnapshot() else { return true }
        let removed: Set<String> = store.removedPendingRebuildIDs
        let existingKeys: Set<String> = byID.isEmpty ? [] : Set(byID.keys)
        let dropGenBefore: Int = dropGeneration
        let storeBefore: ObjectIdentifier? = storeID
        #if DEBUG
        let started: CFTimeInterval = CACurrentMediaTime()
        #endif
        let built: [String: LibraryPhotoFacts] = await Task.detached(priority: .userInitiated) { () -> [String: LibraryPhotoFacts] in
            let formatter: DateFormatter = LibraryRegroupEngine.makeMonthFormatter()
            var result: [String: LibraryPhotoFacts] = [:]
            result.reserveCapacity(max(0, totalCount - existingKeys.count))
            func fill(_ ids: [String], _ pids: [PersistentIdentifier]) {
                for index in ids.indices {
                    let id: String = ids[index]
                    if !removed.isEmpty && removed.contains(id) { continue }
                    if !existingKeys.isEmpty && existingKeys.contains(id) { continue }
                    guard let record = snapshot.tables.recordByRow[pids[index]] else { continue }
                    result[id] = LibraryPhotoFacts(record: record, monthFormatter: formatter)
                }
            }
            fill(regularIDs, regularPIDs)
            fill(screenshotIDs, screenshotPIDs)
            return result
        }.value
        guard !Task.isCancelled else { return false }
        guard dropGenBefore == dropGeneration, storeBefore == storeID, !store.hasUnsavedEdits else { return true }
        if byID.isEmpty {
            byID = built
            readCount += built.count
            readFromRecordsCount += built.count
        } else {
            var added = 0
            for (id, facts) in built where byID[id] == nil {
                byID[id] = facts
                added += 1
            }
            readCount += added
            readFromRecordsCount += added
        }
        #if DEBUG
        PageProbe.tally("photo facts: bulk read from replica (off main)", seconds: CACurrentMediaTime() - started)
        #endif
        return true
    }

    /// Reads the photos in `ids` the cache has no facts for, a slice at a
    /// time (see `facts`). A kept photo is only looked up, never copied.
    /// False when the task was cancelled; what it read stays.
    private func readMissing(_ ids: [String], store: LibraryStore) async -> Bool {
        var readInSlice = 0
        let replica: PhotoReplica = store.photoReplica
        // Asked again after each yield: an edit may have been made meanwhile.
        var fromRecords: Bool = replica.answersRecords && !store.hasUnsavedEdits
        #if DEBUG
        var sliceStarted: CFTimeInterval = CACurrentMediaTime()
        // The last, partial slice; nothing when the loop ended on a yield.
        defer { if readInSlice > 0 { PageProbe.job("photo facts: read slice", since: sliceStarted) } }
        #endif
        // Like every user of the shared budget, the first slice waits too
        // when the pass is already spent, but only once a photo has to be
        // read: a regroup whose facts are all known never waits.
        var waitedForFirstRead = false
        for photoID in ids {
            if store.isRemovedPendingRebuild(photoID) { continue }
            if byID.index(forKey: photoID) != nil { continue }
            if !waitedForFirstRead {
                waitedForFirstRead = true
                await MainThreadTurns.waitForBudget()
                #if DEBUG
                sliceStarted = CACurrentMediaTime()
                #endif
                if Task.isCancelled { return false }
                fromRecords = replica.answersRecords && !store.hasUnsavedEdits
                if store.isRemovedPendingRebuild(photoID) { continue }
            }
            guard factsOf(photoID, store: store, fromRecords: fromRecords) != nil else { continue }
            readInSlice += 1
            // Ends the slice when the pass's shared budget is used up (asked
            // every 32 rows), or at `sliceSize` rows at the most.
            if readInSlice >= Self.sliceSize || (readInSlice % 32 == 0 && MainThreadTurns.mustWait) {
                readInSlice = 0
                #if DEBUG
                PageProbe.job("photo facts: read slice", since: sliceStarted)
                #endif
                await MainThreadTurns.waitForBudget()
                #if DEBUG
                afterEachYield?()
                sliceStarted = CACurrentMediaTime()
                #endif
                if Task.isCancelled { return false }
                fromRecords = replica.answersRecords && !store.hasUnsavedEdits
            }
        }
        return true
    }

    /// One photo's facts: the ones kept, else read from its record when
    /// `fromRecords` and the replica has it current, else from its model.
    /// Nil for a photo a batch removed or that is no longer live; it is
    /// never read.
    private func factsOf(_ photoID: String, store: LibraryStore, fromRecords: Bool) -> LibraryPhotoFacts? {
        if store.isRemovedPendingRebuild(photoID) { return nil }
        if let known = byID[photoID] { return known }
        guard let item = store.liveItem(id: photoID) else { return nil }
        let replica: PhotoReplica = store.photoReplica
        let facts: LibraryPhotoFacts
        if fromRecords, let record = replica.record(at: item.persistentModelID) {
            facts = LibraryPhotoFacts(record: record, monthFormatter: monthFormatter)
            readFromRecordsCount += 1
            #if DEBUG
            PageProbe.tally("photo facts: from a record")
            #endif
        } else {
            facts = LibraryPhotoFacts(item: item, monthFormatter: monthFormatter)
            #if DEBUG
            // Counted (not timed) in the probe: how often the model was
            // read, and why.
            if !replica.isReady {
                PageProbe.tally("photo facts: model read, replica not read yet")
            } else if store.hasUnsavedEdits {
                PageProbe.tally("photo facts: model read, unsaved edit")
            } else if fromRecords {
                PageProbe.tally("photo facts: model read, its record waits")
            } else {
                PageProbe.tally("photo facts: model read, replica waits")
            }
            #endif
        }
        byID[photoID] = facts
        readCount += 1
        return facts
    }

    /// One number per photo for the memories on it, so a change to any of
    /// them is noticed without reading the photo.
    private static func stamps(_ memories: [Memory]) -> [String: Int] {
        var result: [String: Int] = [:]
        for memory in memories {
            guard let mediaID = memory.mediaID else { continue }
            var hasher = Hasher()
            hasher.combine(memory.id)
            hasher.combine(memory.updatedAt)
            hasher.combine(memory.revision)
            result[mediaID, default: 0] &+= hasher.finalize()
        }
        return result
    }

    /// One number per photo for the corrections on it, and one per place for
    /// the place-wide renames of it (an override with no photo).
    private static func stamps(_ overrides: [PlaceOverride]) -> (photos: [String: Int], places: [String: Int]) {
        var photos: [String: Int] = [:]
        var places: [String: Int] = [:]
        for override in overrides {
            var hasher = Hasher()
            hasher.combine(override.id)
            hasher.combine(override.accountID)
            hasher.combine(override.nameOverride)
            hasher.combine(override.updatedAt)
            if let mediaID = override.mediaID {
                photos[mediaID, default: 0] &+= hasher.finalize()
            } else if let placeID = override.placeID ?? override.place?.id {
                places[placeID, default: 0] &+= hasher.finalize()
            }
        }
        return (photos: photos, places: places)
    }
}
