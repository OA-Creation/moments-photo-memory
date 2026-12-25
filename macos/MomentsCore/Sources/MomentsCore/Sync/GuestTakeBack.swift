// high-risk: sharing: what a guest's iPhone takes back out of the zone of the person who shares with them
import Foundation

/// A guest adds a photo to the other person's chapter, then makes it private.
/// Their iPhone takes it out of that zone, with what hangs off it, as far as a
/// Mac does (``SyncCoordinator/updateSharedKeys(_:)``, the partner's side).
/// Other people's words, and places and tags, stay.
///
/// Only a photo that is here says so, never a missing one, and only once the
/// own zone says the same (``agrees(_:about:)``).
extension PhoneSyncWriter {
    /// A photo that is private here while the zone has it or something on it,
    /// and what was said of it when it was looked at last.
    struct PrivatePhoto {
        struct Places: Equatable {
            let here: String?, inShare: String?
            let isInOwnZone: Bool, inOwnZone: String?
        }
        let places: Places
        /// The own zone's reads, and iCloud's answers that there is no own
        /// zone, before all of this was so.
        let reads: Int, answers: Int
    }

    private struct TakeBack {
        /// Leaves now.
        var leaving = Set<SyncRecordKey>()
        /// Was to leave already, and waits for the own zone, after a restart say.
        var waiting = Set<SyncRecordKey>()
        /// The notes that leave with each photo, and their earlier versions.
        var notes: [SyncRecordKey: Set<SyncRecordKey>] = [:]
    }

    /// Whether a pass has something to take out by now, or to call off. Also
    /// notes what the own zone says, so it is asked after each read.
    public func hasPhotoToTakeBack() -> Bool {
        guard takesBackOwnPhotos, let found = takeBack() else { return false }
        let queued = coordinator.authorizedZoneRemovals
        return !found.leaving.isSubset(of: queued.intersection(confirmedTakeBacks))
            || !queued.isSubset(of: found.leaving.union(found.waiting))
    }

    /// Part of a whole pass, before anything is sent.
    func takeBackPrivatePhotos() {
        guard takesBackOwnPhotos else { return }
        guard let found = takeBack() else { confirmedTakeBacks = []; return }
        notesBeforePhotos = found.notes
        coordinator.cancelZoneRemovals(except: found.leaving.union(found.waiting))
        confirmedTakeBacks = found.leaving
        coordinator.takeOutOfHostsZone(found.leaving)
    }

    /// Asked as a removal leaves: the photo may have moved since the pass.
    func holdsTakeBack(_ key: SyncRecordKey) -> Bool {
        guard takesBackOwnPhotos, coordinator.authorizedZoneRemovals.contains(key) else { return false }
        // What an earlier pass read may be hours old.
        guard confirmedTakeBacks.contains(key), coordinator.ownZoneUnreadInPass?() != true else { return true }
        // The photo goes last: only it still tells that the notes are private.
        if notesBeforePhotos[key]?.contains(where: coordinator.isInZone) == true { return true }
        guard let photo = coordinator.state.base(for: key).flatMap({ coordinator.photoKey(of: $0) }),
              coordinator.local.record(for: photo) != nil else { return false }
        return !isPrivateHere(photo)
    }

    /// This person's photo, here in no chapter that the zone has. One moved to
    /// a chapter that nothing here knows yet is not: the zone may bring it.
    public func isPrivateHere(_ photo: SyncRecordKey) -> Bool {
        guard takesBackOwnPhotos, let view = coordinator.local as? GuestZoneView,
              let mine = view.record(for: photo), isMine(mine) else { return false }
        let held: SyncRecord? = coordinator.state.base(for: photo)
        if let held, !isMine(held) { return false }
        guard let trip = mine.string("tripID") else { return true }
        let chapter = SyncRecordKey(.trip, trip)
        guard !coordinator.isInZone(chapter), !coordinator.state.isRefused(chapter) else { return false }
        return view.library.record(for: chapter) != nil || coordinator.ownZone?.version(chapter) != nil
            || held?.string("tripID") == trip
    }

    private func isMine(_ photo: SyncRecord) -> Bool {
        coordinator.accounts.role(of: photo.string("ownerAccountID")) == .me
    }

    /// Nil when nothing may be worked out now: what is queued then waits.
    private func takeBack() -> TakeBack? {
        awaitsOwnZone = false
        noteOwnZoneKnown()
        let state = coordinator.state
        guard coordinator.zoneIsComplete, !state.isCatchingUpAfterRestore, !state.isConfirmingShareAfterRestore else { return nil }
        var hanging: [(record: SyncRecord, photo: SyncRecordKey)] = [], notes: [SyncRecord] = [], revisions: [SyncRecord] = []
        for key in state.allBaseKeys() {
            guard let record = state.base(for: key), coordinator.accounts.canEdit(record),
                  coordinator.local.mayTakeOut(key, held: record) else { continue }
            // Deleted by hand meanwhile: that goes out by itself.
            if coordinator.pending.pending(key)?.operation == .delete, !coordinator.authorizedZoneRemovals.contains(key) { continue }
            if let photo = coordinator.photoKey(of: record) {
                hanging.append((record, photo))
            } else if key.type == .memoryRevision {
                revisions.append(record)
            } else if rule.isOwnWords(record) {
                notes.append(record)
            }
        }
        let known = privatePhotos
        privatePhotos = [:]
        for photo in Set(hanging.map(\.photo)) where isPrivateHere(photo) {
            privatePhotos[photo] = look(at: photo, known: known[photo])
        }
        let agreed: Set<SyncRecordKey> = Set(privatePhotos.filter { agrees($0.value, about: $0.key) }.keys)
        awaitsOwnZone = agreed.count < privatePhotos.count
        var found = TakeBack()
        for (record, photo) in hanging {
            let wasQueued: Bool = coordinator.authorizedZoneRemovals.contains(record.key)
            if coordinator.local.record(for: photo) == nil {
                // Gone from here since: that undoes nothing.
                if wasQueued, !isSharedElsewhere(photo) { found.leaving.insert(record.key) }
            } else if agreed.contains(photo) {
                if wasQueued || leaves(record, with: photo) { found.leaving.insert(record.key) }
            } else if wasQueued, privatePhotos[photo] != nil {
                found.waiting.insert(record.key)
            }
        }
        addNotes(notes, revisions, agreed, to: &found)
        return found
    }

    /// While the zone has the photo, all this person may change. Without it,
    /// only what is surely theirs: the other person may have the same file.
    private func leaves(_ record: SyncRecord, with photo: SyncRecordKey) -> Bool {
        if coordinator.isInZone(photo) || rule.isOwnWords(record) { return true }
        return record.type == .previewAsset && (coordinator.local as? GuestZoneView)?.isSentByMe(record.key) == true
    }

    /// This person's notes about a day or a place that only such photos kept
    /// in the zone, with their earlier versions.
    private func addNotes(_ notes: [SyncRecord], _ revisions: [SyncRecord], _ agreed: Set<SyncRecordKey>, to found: inout TakeBack) {
        let queued = coordinator.authorizedZoneRemovals
        guard !agreed.isEmpty || !queued.isEmpty, !notes.isEmpty || !revisions.isEmpty else { return }
        // One gone from this library since goes on leaving, and so do its notes.
        let going: Set<SyncRecordKey> = agreed.union(found.leaving.filter { $0.type == .mediaItem })
        func leave(_ key: SyncRecordKey, with photos: Set<SyncRecordKey>) {
            found.leaving.insert(key)
            for photo in photos { found.notes[photo, default: []].insert(key) }
        }
        let index: ZonePhotoIndex = coordinator.zonePhotoIndex()
        for note in notes {
            guard let photos = photosKeeping(note, index)?.filter(coordinator.isInZone), !photos.isEmpty || queued.contains(note.key) else { continue }
            if photos.isSubset(of: going) {
                leave(note.key, with: photos)
            } else if queued.contains(note.key), photos.allSatisfy({ privatePhotos[$0] != nil }) {
                found.waiting.insert(note.key)
            }
        }
        for revision in revisions {
            guard let id = revision.string("memoryID") else { continue }
            let parents: [SyncRecordKey] = [SyncRecordKey(.placeNote, id), SyncRecordKey(.collectionMemory, id)]
            // Its note may have gone first: the library still has that.
            let note: SyncRecord? = parents.lazy.compactMap { self.coordinator.state.base(for: $0) ?? self.coordinator.local.record(for: $0) }.first
            let photos: Set<SyncRecordKey> = note.flatMap { photosKeeping($0, index) }?.filter(coordinator.isInZone) ?? []
            if parents.contains(where: found.leaving.contains)
                || (!parents.contains(where: coordinator.isInZone) && !photos.isEmpty && photos.isSubset(of: going)) {
                leave(revision.key, with: photos)
            } else if queued.contains(revision.key) {
                if parents.contains(where: found.waiting.contains) { found.waiting.insert(revision.key) }
                else if !parents.contains(where: coordinator.isInZone) { found.leaving.insert(revision.key) }
            }
        }
    }

    /// The photos in the zone that a note is there for, and the photo it was
    /// written about, there or not. Nil for one that is
    /// there for something else, a chapter say.
    private func photosKeeping(_ note: SyncRecord, _ index: ZonePhotoIndex) -> Set<SyncRecordKey>? {
        let source: [SyncRecordKey] = note.string("sourceNoteID")
            .map { SyncRecordKey(.photoNote, $0) }
            .flatMap { coordinator.state.base(for: $0) ?? coordinator.local.record(for: $0) }
            .flatMap { coordinator.photoKey(of: $0) }.map { [$0] } ?? []
        switch note.type {
        case .collectionMemory:
            switch note.string("scopeRaw") {
            case "trip": return nil
            case "day": return Set(note.string("scopeKey").flatMap { index.byDay[$0] } ?? [])
            default: return Set(source)
            }
        case .placeNote: return Set(source + (note.string("placeKey").flatMap { index.byPlaceNoteKey[$0] } ?? []))
        case .placeOverride: return Set(note.string("placeID").flatMap { index.byPlaceID[$0] } ?? [])
        default: return nil
        }
    }

    /// The note about a day or a place that `record` is, or is an earlier version of.
    private func noteAboutPhotos(_ record: SyncRecord) -> SyncRecord? {
        switch record.type {
        case .collectionMemory, .placeNote: return record
        case .placeOverride: return record.string("mediaID") == nil ? record : nil
        case .memoryRevision:
            guard let id = record.string("memoryID") else { return nil }
            return coordinator.local.record(for: SyncRecordKey(.placeNote, id)) ?? coordinator.local.record(for: SyncRecordKey(.collectionMemory, id))
        default: return nil
        }
    }

    /// Whether a note is about a day or a place of which the zone has no photo,
    /// and is about to get none. The place itself stays in the zone, so it does
    /// not say that its notes are shared.
    func lacksItsPhotos(_ record: SyncRecord, in zone: any SyncZoneCopy) -> Bool {
        guard takesBackOwnPhotos, let note = noteAboutPhotos(record),
              let there = photosKeeping(note, zone.zonePhotoIndex()) else { return false }
        // One made private again may still be queued.
        func goesUp(_ photo: SyncRecordKey) -> Bool { zone.isQueuedToSave(photo) && !isPrivateHere(photo) }
        if there.contains(where: { zone.isInZone($0) || goesUp($0) }) { return false }
        let photos: [SyncRecord] = zone.queuedSaveRecords().filter { $0.type == .mediaItem && goesUp($0.key) }
        guard !photos.isEmpty else { return true }
        func place(_ key: SyncRecordKey) -> SyncRecord? { zone.localRecord(for: key) ?? zone.zoneRecord(for: key) }
        let ids: Set<String> = photos.reduce(into: []) { $0.formUnion(PhoneWriteRule.placeChain(startingAt: $1.string("placeID"), lookup: place)) }
        let places: [SyncRecord] = ids.compactMap { place(SyncRecordKey(.place, $0)) }
        return photosKeeping(note, ZonePhotoIndex(photos: photos, places: places))?.contains(where: goesUp) != true
    }

    /// Asked as a note leaves: it waits until the photo that brings it is in
    /// the zone. That one may wait itself, and be made private meanwhile.
    func holdsNote(_ key: SyncRecordKey) -> Bool {
        guard takesBackOwnPhotos, [.collectionMemory, .placeNote, .placeOverride, .memoryRevision].contains(key.type),
              let note = coordinator.local.record(for: key).flatMap(noteAboutPhotos),
              let photos = photosKeeping(note, coordinator.zonePhotoIndex()) else { return false }
        return !photos.contains(where: coordinator.isInZone) && !lacksItsPhotos(note, in: coordinator)
    }

    // MARK: What the own zone says

    private func isSharedElsewhere(_ photo: SyncRecordKey) -> Bool {
        coordinator.ownZone?.version(photo)?.string("tripID").map { coordinator.isInZone(SyncRecordKey(.trip, $0)) } == true
    }

    /// Counted anew when one of the places changed.
    private func look(at photo: SyncRecordKey, known: PrivatePhoto?) -> PrivatePhoto {
        let own = coordinator.ownZone, there: SyncRecord? = own?.version(photo)
        let places = PrivatePhoto.Places(
            here: coordinator.local.record(for: photo)?.string("tripID"), inShare: coordinator.state.base(for: photo)?.string("tripID"),
            isInOwnZone: there != nil, inOwnZone: there?.string("tripID"))
        // Gone from the zone, the photo is no less private than it was.
        if let known, known.places == places || (!coordinator.isInZone(photo) && known.places.here == places.here
            && known.places.isInOwnZone == places.isInOwnZone && known.places.inOwnZone == places.inOwnZone) { return known }
        return PrivatePhoto(places: places, reads: own?.completedReads() ?? 0, answers: answersBefore(own))
    }

    /// Two complete reads of the own zone that ended since, the second of which
    /// began since too, and it has the photo where it is here: a move made on
    /// another device would have been read. Anything in doubt waits.
    private func agrees(_ found: PrivatePhoto, about photo: SyncRecordKey) -> Bool {
        guard let own = coordinator.ownZone else { return false }
        if own.isMissing() { return isAloneWithoutOwnZone(found, own) }
        return found.places.isInOwnZone && found.places.inOwnZone == found.places.here
            && own.completedReads() >= found.reads + 2
            && !own.knowsOnlyPart() && !own.isUnread(photo) && !own.missesUnknownRecords()
    }
}

/// Whoever has only an iPhone has no own zone: that phone never makes one.
/// Then no other device of theirs can have moved the photo, and the library
/// here decides, once iCloud said in two passes that there is no such zone.
/// Not on a phone that ever knew one: it was deleted, and says nothing.
extension PhoneSyncWriter {
    private func isAloneWithoutOwnZone(_ found: PrivatePhoto, _ own: SyncCoordinator.OwnZoneView) -> Bool {
        !coordinator.state.knewOwnZone && own.missingAnswers() >= found.answers + 2
    }

    private func answersBefore(_ own: SyncCoordinator.OwnZoneView?) -> Int {
        // The answer of the pass now running counts.
        own.map { $0.missingAnswers() - ($0.isMissing() ? 1 : 0) } ?? 0
    }

    private func noteOwnZoneKnown() {
        if coordinator.ownZone?.isKnown() == true { coordinator.state.noteOwnZoneKnown() }
    }
}
