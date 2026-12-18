import Foundation
import MomentsCore
import SwiftData
import QuartzCore

/// The Library's place and trip filter options. The grid and the filter
/// chips need the same options from the same photos, so they share one
/// build per change instead of building them twice.
struct LibraryFilterOptionSet: Equatable {
    var places: [LibraryPlaceOption] = []
    var trips: [String] = []
    var tripNames: [String: String] = [:]
}

@MainActor
enum LibraryFilterOptionsCache {
    /// How many option sets were built; tests read it to prove a cache hit
    /// did not build again.
    static var buildCount = 0
    /// How many times the photos were read into sources; a place-only save
    /// must not read them again.
    static var sourceBuildCount = 0

    private static var lastKey: Int?
    private static var lastOptions: LibraryFilterOptionSet?

    private static var lastSourceKey: Int?
    private static var lastSources: Sources?

    /// What the photos are listed under, counted: the trips' names and, per
    /// override name and per place, how many photos are listed that way. A
    /// place rename only changes the names read from the places, so the
    /// options can be rebuilt from this without touching the photos.
    fileprivate struct Sources {
        var tripNames: [String: String] = [:]
        var overrideCounts: [String: Int] = [:]
        var placeCounts: [PersistentIdentifier: (place: Place, count: Int)] = [:]
    }

    /// Forgets the last build and the sources, so a test starts from an
    /// empty cache.
    static func resetForTests() {
        lastKey = nil
        lastOptions = nil
        lastSourceKey = nil
        lastSources = nil
        lastPhotoDays = nil
        buildCount = 0
        sourceBuildCount = 0
        #if DEBUG
        recordSourceCount = 0
        #endif
    }

    private static func displayName(for trip: Trip) -> String {
        if let sharing = SharingController.current, sharing.canSetPrivateChapterName(for: trip.id) {
            return ChapterDisplayTitleResolver.displayTitle(for: trip, viewer: .partner(sharing.privateChapterNameLedger()))
        }
        return ChapterDisplayTitleResolver.displayTitle(for: trip, viewer: .owner)
    }

    /// The key both callers use: the store's revision plus each trip's id and names.
    static func key(revision: Int, trips: [Trip]) -> Int {
        var hasher = Hasher()
        hasher.combine(revision)
        for trip in trips {
            hasher.combine(trip.id)
            hasher.combine(trip.name)
            hasher.combine(trip.overrideName)
            hasher.combine(displayName(for: trip))
        }
        return hasher.finalize()
    }

    /// The key for the photos' sources: the same trip inputs as `key`, under
    /// a fixed marker so the two keys never collide.
    static func sourceKey(photoFaceRevision: Int, trips: [Trip]) -> Int {
        var hasher = Hasher()
        hasher.combine("sources")
        hasher.combine(photoFaceRevision)
        for trip in trips {
            hasher.combine(trip.id)
            hasher.combine(trip.name)
            hasher.combine(trip.overrideName)
            hasher.combine(displayName(for: trip))
        }
        return hasher.finalize()
    }

    /// As `options(for:key:sourceKey:)` for the store's Library photos (no
    /// screenshots), read from their records in the photo replica where it
    /// has them current, so no model is faulted in; from their models
    /// otherwise. `trips` names each photo's chapter, as the photo's own
    /// chapter does.
    static func options(store: LibraryStore, trips: [Trip], key: Int, sourceKey: Int) -> LibraryFilterOptionSet {
        options(key: key, sourceKey: sourceKey) { (sources: inout Sources) -> Void in
            buildSources(into: &sources, store: store, trips: trips)
        }
    }

    /// The cached options when `key` matches the last build; otherwise builds,
    /// keeps and returns them.
    static func options(for items: [MediaItem], key: Int) -> LibraryFilterOptionSet {
        options(for: items, key: key, sourceKey: key)
    }

    /// As `options(for:key:)`, except that a build under a new `key` reuses
    /// the sources when `sourceKey` says only place names can have changed;
    /// then the photos are not read again.
    static func options(for items: [MediaItem], key: Int, sourceKey: Int) -> LibraryFilterOptionSet {
        options(key: key, sourceKey: sourceKey) { (sources: inout Sources) -> Void in
            sourceBuildCount += 1
            for item in items { sources.add(item) }
        }
    }

    private static func options(key: Int, sourceKey: Int, build: (inout Sources) -> Void) -> LibraryFilterOptionSet {
        if let lastOptions, lastKey == key { return lastOptions }
        var sources: Sources
        if let lastSources, lastSourceKey == sourceKey {
            sources = lastSources
        } else {
            sources = Sources()
            #if DEBUG
            let probeStarted: CFTimeInterval = CACurrentMediaTime()
            #endif
            build(&sources)
            #if DEBUG
            PageProbe.job("filter options: read photos", since: probeStarted)
            #endif
            lastSourceKey = sourceKey
            lastSources = sources
        }
        let options = options(from: sources)
        lastKey = key
        lastOptions = options
        return options
    }

    /// The options for `sources`: the trips come from the photos, so a trip
    /// nobody's photo mentions is not listed.
    private static func options(from sources: Sources) -> LibraryFilterOptionSet {
        buildCount += 1
        return LibraryFilterOptionSet(
            // One row per name: unnamed spots are listed under the area or
            // city that names them, places with the same name are one row,
            // and the filter matches all of them.
            places: PlaceNames.options(
                overrideCounts: sources.overrideCounts,
                placeCounts: sources.placeCounts
            ),
            trips: sources.tripNames.keys.sorted(),
            tripNames: sources.tripNames
        )
    }

    /// One pass over the store's photos, once per change. A photo's record
    /// is used only while it is current and the main context holds no
    /// unsaved edit (a record holds saved values), and only when its place
    /// and chapter are known here; otherwise its model is read.
    private static func buildSources(into sources: inout Sources, store: LibraryStore, trips: [Trip]) {
        sourceBuildCount += 1
        let replica: PhotoReplica = store.photoReplica
        let fromRecords: Bool = replica.answersRecords && !store.hasUnsavedEdits
        var tripNames: [String: String] = [:]
        var placesByID: [String: Place] = [:]
        if fromRecords {
            tripNames.reserveCapacity(trips.count)
            for trip in trips where tripNames[trip.id] == nil { tripNames[trip.id] = displayName(for: trip) }
            placesByID.reserveCapacity(store.places.count)
            for place in store.places where placesByID[place.id] == nil { placesByID[place.id] = place }
        }
        for photoID in store.regularIDs {
            guard let item = store.liveItem(id: photoID) else { continue }
            // The row the store holds: two rows can share an id.
            if fromRecords, let record = replica.record(at: item.persistentModelID) {
                // The chapter's name as the photo's own chapter gives it.
                let tripName: String?? = record.tripRelationID.map { (id: String) -> String? in tripNames[id] }
                let place: Place?? = record.placeID.map { (id: String) -> Place? in placesByID[id] }
                if tripName != .some(nil), place != .some(nil) {
                    sources.add(
                        tripID: record.tripID,
                        tripName: tripName ?? nil,
                        overrideName: record.placeOverrideName,
                        place: place ?? nil
                    )
                    #if DEBUG
                    recordSourceCount += 1
                    #endif
                    continue
                }
            }
            sources.add(item)
        }
    }

    private static var lastPhotoDays: (store: Int, revision: Int, zone: String, days: Set<Date>)?

    /// The days the Library's photos were taken on (start of day, current
    /// calendar), for the dots in the date picker. Each date is read from
    /// the photo's record where the replica has it current, else from its
    /// model; kept until the store's photos move, unless an edit is still
    /// unsaved (then it is read again each time, from the models).
    static func photoDays(store: LibraryStore) -> Set<Date> {
        // The store's serial, not its address: a new store can reuse a freed one's.
        let id: Int = store.serial
        let calendar: Calendar = .current
        let zone: String = calendar.timeZone.identifier
        let unsaved: Bool = store.hasUnsavedEdits
        if !unsaved, let last = lastPhotoDays, last.store == id, last.revision == store.photoFaceRevision, last.zone == zone {
            return last.days
        }
        #if DEBUG
        let probeStarted: CFTimeInterval = CACurrentMediaTime()
        defer { PageProbe.job("filter options: photo days", since: probeStarted) }
        #endif
        let replica: PhotoReplica = store.photoReplica
        let fromRecords: Bool = replica.answersRecords && !unsaved
        var dates = Set<Date>()
        for photoID in store.regularIDs {
            guard let item = store.liveItem(id: photoID) else { continue }
            let date: Date?
            if fromRecords, let record = replica.record(at: item.persistentModelID) {
                date = record.effectiveCaptureDate
            } else {
                date = item.effectiveCaptureDate
            }
            if let date { dates.insert(date) }
        }
        // Many photos share a moment (bursts, imports); the day is worked
        // out once per distinct date.
        var days = Set<Date>()
        for date in dates { days.insert(calendar.startOfDay(for: date)) }
        if !unsaved { lastPhotoDays = (store: id, revision: store.photoFaceRevision, zone: zone, days: days) }
        return days
    }

    #if DEBUG
    /// Photos counted from their records; for tests.
    static var recordSourceCount = 0
    #endif
}

private extension LibraryFilterOptionsCache.Sources {
    /// Counts one photo, read from its model.
    @MainActor
    mutating func add(_ item: MediaItem) {
        let name: String? = item.trip.map { trip in
            if let sharing = SharingController.current, sharing.canSetPrivateChapterName(for: trip.id) {
                return ChapterDisplayTitleResolver.displayTitle(for: trip, viewer: .partner(sharing.privateChapterNameLedger()))
            }
            return ChapterDisplayTitleResolver.displayTitle(for: trip, viewer: .owner)
        }
        add(tripID: item.tripID, tripName: name, overrideName: item.placeOverrideName, place: item.place)
    }

    /// Counts one photo under its trimmed per-photo name, else under its
    /// place (the place's own name is resolved later, once per place).
    /// `tripName` is the name of the chapter the photo's chapter
    /// relationship points at.
    mutating func add(tripID: String?, tripName: String?, overrideName: String?, place: Place?) {
        if let tripID, tripNames[tripID] == nil {
            tripNames[tripID] = tripName ?? tripID
        }
        if let override = overrideName?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            overrideCounts[override, default: 0] += 1
            return
        }
        guard let place else { return }
        let id = place.persistentModelID
        if let entry = placeCounts[id] {
            placeCounts[id] = (place: entry.place, count: entry.count + 1)
        } else {
            placeCounts[id] = (place: place, count: 1)
        }
    }
}
