import Foundation
import MomentsCore
import SwiftData

/// Regroups a library imported before trips meant time away from the usual
/// places (`TripSegmenter`): imports then put every photo in a trip, so daily
/// life became hundreds of small chapters. Runs once per rules version
/// (`TripSegmenter.rulesVersion`), not once per Mac, so a later rule change
/// reaches a library grouped by older rules.
///
/// Only photos still in a trip the import suggested and nobody touched are
/// grouped again. A trip that was renamed, confirmed, edited, merged, split,
/// given a cover or a trip memory keeps its photos; photos placed by hand
/// (`TripAssignmentLocks`) never move; and a photo in no trip was taken out
/// by hand (imports used to put every photo in one), so it stays out. An
/// old trip that keeps most of its photos keeps its id, and empty old trips
/// go away. Shared trips are never regrouped: neither one this Mac shares
/// nor one that arrived from the other person's Mac, whose photos stay in
/// it. At launch it runs on the main context before importing can start;
/// after a known-place change it runs on the trip edit worker, in turn with
/// the Chapters page's edits (`KnownPlaceStore.regroupInBackground`).
enum TripRegrouping {
    static let versionKey = "moments.trip.groupingVersion"
    static let currentVersion = TripSegmenter.rulesVersion

    /// Sharing on this Mac, so regrouping and the chapter judge leave shared
    /// trips alone (`SharingController.sharingOnThisMac`).
    struct Sharing: Equatable {
        /// Trips this Mac shares with the other person.
        var tripIDs: Set<String> = []
        /// This Mac joined the other person's share. Their trips can arrive
        /// before their photos, so a trip with no photos at all is kept.
        var receivesShares = false
        /// This Mac shares the whole library: `tripIDs` holds every trip.
        var sharesEverything = false
    }

    struct Outcome: Equatable {
        var trips = 0
        var removed = 0
        var leftTrips = 0
    }

    /// `regroup` result paired with the daily-life photos already read in memory,
    /// so `EventSuggestions.suggest` right after regroup needs no second fetch.
    struct RegroupPass {
        var outcome = Outcome()
        var dailyPhotos: [EventSuggestions.DailyPhoto] = []
    }

    /// Regroups once per rules version; later calls with the same version do nothing.
    @MainActor
    @discardableResult
    static func runOnce(context: ModelContext, defaults: any DecisionStore = TripAssignmentLocks.store, sharing: Sharing? = nil) throws -> Outcome? {
        guard defaults.integer(forKey: versionKey) < currentVersion else { return nil }
        let covered = Set(TripCoverChoice.decode(defaults.string(forKey: TripCoverChoice.defaultsKey) ?? "").keys)
        let outcome = try regroup(
            context: context,
            locked: TripAssignmentLocks.lockedIDs(defaults: defaults),
            covered: covered,
            sharing: sharing ?? SharingController.sharingOnThisMac(context: context)
        )
        defaults.set(currentVersion, forKey: versionKey)
        return outcome
    }

    /// A person did something with the trip: named, confirmed, merged or
    /// split it, wrote about it, chose its cover, placed a photo in it or
    /// shared it. A trip that came from the other person's Mac counts too:
    /// it is theirs, and so does a trip with no photos at all on a Mac that
    /// receives shared trips (its photos may still be on the way). Imports
    /// and the chapter judge never change such a trip.
    static func isTouched(_ trip: Trip, remembered: Set<String>, covered: Set<String>, locked: Set<String>, sharing: Sharing = Sharing()) -> Bool {
        isTouched(trip, items: trip.items, remembered: remembered, covered: covered, locked: locked, sharing: sharing)
    }

    /// `isTouched` with the trip's photos (deleted ones too) already at
    /// hand, so judging many trips reads no relationship.
    static func isTouched(_ trip: Trip, items: [MediaItem], remembered: Set<String>, covered: Set<String>, locked: Set<String>, sharing: Sharing = Sharing()) -> Bool {
        // Every hand edit sets `updatedBy`; imports never do.
        trip.overrideName != nil || !trip.isSuggestion || trip.updatedBy != nil
            || trip.mergeOverrideID != nil || trip.splitOverrideDayKeys != nil
            || remembered.contains(trip.id) || covered.contains(trip.id)
            || isShared(trip, items: items, sharing: sharing)
            || items.contains { locked.contains($0.id) }
    }

    /// Shared from this Mac, received from the other one, or possibly
    /// received with its photos still on the way.
    static func isShared(_ trip: Trip, sharing: Sharing) -> Bool {
        isShared(trip, items: trip.items, sharing: sharing)
    }

    static func isShared(_ trip: Trip, items: [MediaItem], sharing: Sharing) -> Bool {
        sharing.tripIDs.contains(trip.id) || isReceived(items) || (sharing.receivesShares && items.isEmpty)
    }

    /// The trip holds photos that arrived from the other person's Mac.
    static func isReceived(_ trip: Trip) -> Bool {
        isReceived(trip.items)
    }

    /// Some of these photos arrived from the other person's Mac.
    static func isReceived(_ items: [MediaItem]) -> Bool {
        let received: String = SyncModelCoding.sharedSourceRaw
        return items.contains { (item: MediaItem) -> Bool in item.sourceRaw == received }
    }

    /// True when this device is a sharing partner viewing a received shared
    /// chapter whose real `Trip.name` / `Trip.overrideName` is owner-controlled.
    /// Always returns `false` for the owner, even when partner-added photos exist.
    @MainActor
    static func isPartnerReceivedChapter(
        _ trip: Trip,
        sharing: SharingController? = nil,
        context: ModelContext? = nil
    ) -> Bool {
        let activeSharing = sharing ?? SharingController.current
        if let activeSharing {
            if activeSharing.canSetPrivateChapterName(for: trip.id) { return true }
            switch activeSharing.phase {
            case .shared(isOwner: true), .invited:
                return false
            case .shared(isOwner: false):
                break
            case .checking, .signedOut, .unavailable, .notShared:
                let ctx = context ?? trip.modelContext
                guard let ctx, SharingController.sharingOnThisMac(context: ctx).receivesShares else { return false }
            }
        } else {
            guard let ctx = context ?? trip.modelContext,
                  SharingController.sharingOnThisMac(context: ctx).receivesShares else { return false }
        }
        if isReceived(trip) { return true }
        if let updatedBy = trip.updatedBy, !updatedBy.isEmpty, !AuthorNames.isLocal(updatedBy) { return true }
        return trip.items.isEmpty
    }

    /// The trips with a memory written about them, or typed about one of their
    /// days: such words go where their trip goes, so it must not be replaced.
    @MainActor
    static func rememberedTripIDs(context: ModelContext) -> Set<String> {
        (try? remembered(context: context)) ?? []
    }

    static func remembered(context: ModelContext) throws -> Set<String> {
        let tripScope = NoteMemoryScope.trip.rawValue
        let memories: [CollectionMemory] = try context.fetch(
            FetchDescriptor<CollectionMemory>(predicate: #Predicate { $0.scopeRaw == tripScope || $0.sourceNoteID != nil })
        )
        return Set(memories.flatMap { (memory: CollectionMemory) -> [String] in
            memory.scope == .trip ? [memory.scopeKey] : SourceNotes.trips(memory.sourceNoteID)
        })
    }

    static func regroup(
        context: ModelContext,
        locked: Set<String>,
        covered: Set<String> = [],
        sharing: Sharing = Sharing(),
        configuration: ImportConfiguration = ImportConfiguration(),
        calendar: Calendar = .current
    ) throws -> Outcome {
        try regroupCollectingDaily(
            context: context,
            locked: locked,
            covered: covered,
            sharing: sharing,
            configuration: configuration,
            calendar: calendar,
            collectDaily: false
        ).outcome
    }

    static func regroupCollectingDaily(
        context: ModelContext,
        locked: Set<String>,
        covered: Set<String> = [],
        sharing: Sharing = Sharing(),
        configuration: ImportConfiguration = ImportConfiguration(),
        calendar: Calendar = .current,
        collectDaily: Bool = true
    ) throws -> RegroupPass {
        let liveDescriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.deletedAt == nil })
        let deletedInTripDescriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.deletedAt != nil && $0.tripID != nil })

        let items: [MediaItem] = try TripEditTimings.step("regroup: fetch items") {
            try context.fetch(liveDescriptor)
        }
        let deletedInTrip: [MediaItem] = try context.fetch(deletedInTripDescriptor)
        let trips = try context.fetch(FetchDescriptor<Trip>())
        let remembered: Set<String> = try Self.remembered(context: context)

        // Group items by tripID once so `isTouched` never faults `trip.items`
        // for every trip in a 50,000-photo library.
        var itemsByTripID: [String: [MediaItem]] = [:]
        itemsByTripID.reserveCapacity(trips.count)
        var liveCountByTripID: [String: Int] = [:]
        liveCountByTripID.reserveCapacity(trips.count)
        for item in items {
            guard let tripID = item.tripID else { continue }
            itemsByTripID[tripID, default: []].append(item)
            liveCountByTripID[tripID, default: 0] += 1
        }
        for item in deletedInTrip {
            guard let tripID = item.tripID else { continue }
            itemsByTripID[tripID, default: []].append(item)
        }
        let kept = Set(trips.filter { trip in
            isTouched(trip, items: itemsByTripID[trip.id] ?? [], remembered: remembered, covered: covered, locked: locked, sharing: sharing)
        }.map(\.id))

        let tripIDs = Set(trips.map(\.id))
        let undated = ImportCaptureDateSource.fileDateFallback.rawValue
        let received = SyncModelCoding.sharedSourceRaw

        var stops: [PhotoStop] = []
        var library: [PhotoStop] = []
        var byID: [String: MediaItem] = [:]
        var oldTripIDs: [String: String] = [:]
        var oldFreeCountByTripID: [String: Int] = [:]
        var freeDatesByID: [String: Date] = [:]
        var dailyPhotos: [EventSuggestions.DailyPhoto] = []
        stops.reserveCapacity(items.count / 2)
        library.reserveCapacity(items.count / 2)
        if collectDaily { dailyPhotos.reserveCapacity(items.count / 2) }

        for item in items {
            let itemID = item.id
            let tripID = item.tripID
            let latitude = item.latitude
            let longitude = item.longitude
            let coord: GeoPoint? = (latitude != nil && longitude != nil) ? GeoPoint(latitude: latitude!, longitude: longitude!) : nil
            let effectiveDate = item.effectiveCaptureDate

            // The other person's photos stay in the trips they shared.
            let isFree: Bool
            if let tripID,
               !kept.contains(tripID),
               tripIDs.contains(tripID),
               !locked.contains(itemID),
               effectiveDate != nil,
               item.captureDateSourceRaw != undated,
               item.sourceRaw != received {
                isFree = true
            } else {
                isFree = false
            }

            if isFree, let tripID, let effectiveDate {
                stops.append(PhotoStop(
                    id: itemID,
                    date: effectiveDate,
                    coordinate: coord,
                    localDayOrdinal: PhotoStop.dayOrdinal(from: item.localDayKey),
                    timeZoneOffsetMinutes: item.localTimeZoneOffsetMinutes
                ))
                if byID[itemID] == nil {
                    byID[itemID] = item
                    oldTripIDs[itemID] = tripID
                }
                oldFreeCountByTripID[tripID, default: 0] += 1
                freeDatesByID[itemID] = effectiveDate
            } else {
                if let date = item.captureDate, let coord {
                    library.append(PhotoStop(
                        id: itemID,
                        date: date,
                        coordinate: coord,
                        localDayOrdinal: PhotoStop.dayOrdinal(from: item.localDayKey),
                        timeZoneOffsetMinutes: item.localTimeZoneOffsetMinutes
                    ))
                }
                if collectDaily, tripID == nil, !item.isScreenshot,
                   let key = item.localDayKey, let effectiveDate {
                    dailyPhotos.append(EventSuggestions.DailyPhoto(
                        id: itemID,
                        dayKey: key,
                        date: effectiveDate,
                        coordinate: coord,
                        placeName: item.namedPlace
                    ))
                }
            }
        }

        // Clean up untouched micro ghost trips (< 5 live items, 100% file-dated
        // fallback, none locked or received) left behind by older imports of
        // EXIF-stripped messenger images.
        var ghostReleased = 0
        var ghostRemoved = 0
        for trip in trips where !kept.contains(trip.id) {
            let tripItems = itemsByTripID[trip.id] ?? []
            let liveItems = tripItems.filter { $0.deletedAt == nil }
            guard !liveItems.isEmpty, liveItems.count < 5,
                  liveItems.allSatisfy({ $0.captureDateSourceRaw == undated && $0.sourceRaw != received && !locked.contains($0.id) })
            else { continue }
            TripEdits.relink(liveItems, to: nil)
            for item in liveItems {
                item.tripID = nil
                item.updatedAt = .touched(after: item.updatedAt)
                if collectDaily, !item.isScreenshot, let key = item.localDayKey, let date = item.effectiveCaptureDate {
                    let coord: GeoPoint? = (item.latitude != nil && item.longitude != nil)
                        ? GeoPoint(latitude: item.latitude!, longitude: item.longitude!)
                        : nil
                    dailyPhotos.append(EventSuggestions.DailyPhoto(id: item.id, dayKey: key, date: date, coordinate: coord, placeName: item.namedPlace))
                }
            }
            ghostReleased += liveItems.count
            liveCountByTripID[trip.id] = 0
            for item in tripItems where item.deletedAt != nil {
                item.trip = nil
                item.tripID = nil
            }
            context.delete(trip)
            ghostRemoved += 1
        }

        guard !stops.isEmpty else {
            // Nothing moves, but a trip left without photos still goes away.
            var outcome = Outcome(trips: 0, removed: ghostRemoved, leftTrips: ghostReleased)
            outcome.removed += removeTripsWithoutPhotos(
                trips,
                itemsByTripID: itemsByTripID,
                liveCountByTripID: liveCountByTripID,
                remembered: remembered,
                covered: covered,
                locked: locked,
                sharing: sharing,
                context: context
            )
            if context.hasChanges { try context.save() }
            return RegroupPass(outcome: outcome, dailyPhotos: dailyPhotos)
        }

        var segmenter = TripSegmenter()
        segmenter.maximumTimeGap = configuration.maximumTimeGap
        segmenter.maximumTripDistanceMeters = configuration.maximumTripDistanceMeters
        segmenter.fixedUsualPlace = configuration.homeCoordinate
        (configuration.knownPlaces ?? KnownPlaceStore.book()).apply(to: &segmenter)
        let result = TripEditTimings.step("regroup: segment") {
            segmenter.segment(stops, context: library)
        }

        let replaceable = Dictionary(trips.filter { !kept.contains($0.id) && !$0.isDeleted }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var reused = Set<String>()
        var outcome = Outcome(trips: 0, removed: ghostRemoved, leftTrips: ghostReleased)
        let now = Date.now

        TripEditTimings.step("regroup: apply") {
            // Pre-load places once when any trip needs naming, avoiding per-photo place faults.
            var placesPreloaded = false
            func ensurePlacesPreloaded() {
                guard !placesPreloaded else { return }
                placesPreloaded = true
                _ = try? context.fetch(FetchDescriptor<Place>())
            }

            for (index, ids) in result.trips.enumerated() {
                let members = ids.compactMap { byID[$0] }
                guard !members.isEmpty else { continue }
                // The old trip holding most of these photos carries on.
                var counts: [String: Int] = [:]
                for id in ids {
                    if let oldID = oldTripIDs[id], replaceable[oldID] != nil, !reused.contains(oldID) {
                        counts[oldID, default: 0] += 1
                    }
                }
                let previous = counts.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }
                    .flatMap { replaceable[$0.key] }
                var minDate: Date?
                var maxDate: Date?
                for id in ids {
                    guard let date = freeDatesByID[id] else { continue }
                    if minDate == nil || date < minDate! { minDate = date }
                    if maxDate == nil || date > maxDate! { maxDate = date }
                }
                let trip: Trip
                let isReused: Bool
                if let previous {
                    trip = previous
                    reused.insert(previous.id)
                    isReused = true
                } else {
                    trip = Trip(id: stableID(ids), name: "", suggestionStatusRaw: "suggestion")
                    context.insert(trip)
                    isReused = false
                }

                // Diff-only: relink only photos whose trip actually changed, in one batch.
                let moving: [MediaItem]
                if isReused {
                    moving = members.filter { oldTripIDs[$0.id] != trip.id }
                } else {
                    moving = members
                }
                if !moving.isEmpty {
                    TripEdits.relink(moving, to: trip)
                    for item in moving {
                        item.tripID = trip.id
                        item.updatedAt = .touched(after: item.updatedAt, now: now)
                    }
                }

                let membershipUnchanged = isReused
                    && moving.isEmpty
                    && oldFreeCountByTripID[trip.id] == members.count
                let startMonthChanged: Bool = {
                    guard let oldStart = trip.startDate, let newStart = minDate else { return trip.startDate != minDate }
                    return calendar.component(.year, from: oldStart) != calendar.component(.year, from: newStart)
                        || calendar.component(.month, from: oldStart) != calendar.component(.month, from: newStart)
                }()
                let needsRename = !membershipUnchanged
                    || startMonthChanged
                    || trip.name.isEmpty
                    || TripNaming.isPlacelessDefaultName(trip.name)

                var tripChanged = !isReused || !moving.isEmpty || !membershipUnchanged
                if trip.startDate != minDate { trip.startDate = minDate; tripChanged = true }
                if trip.endDate != maxDate { trip.endDate = maxDate; tripChanged = true }
                if needsRename {
                    ensurePlacesPreloaded()
                    let newName = name(for: members, start: minDate, index: index + 1, calendar: calendar)
                    if trip.name != newName { trip.name = newName; tripChanged = true }
                }
                if tripChanged { trip.updatedAt = .touched(after: trip.updatedAt, now: now) }
                outcome.trips += 1
            }

            // Photos returning to daily life: drop from their old trips in one batch.
            var leaving: [MediaItem] = []
            leaving.reserveCapacity(result.atUsualPlaceIDs.count)
            for id in result.atUsualPlaceIDs {
                guard let item = byID[id], oldTripIDs[id] != nil else { continue }
                leaving.append(item)
                if collectDaily, !item.isScreenshot,
                   let key = item.localDayKey, let date = freeDatesByID[id] {
                    let coord: GeoPoint? = (item.latitude != nil && item.longitude != nil)
                        ? GeoPoint(latitude: item.latitude!, longitude: item.longitude!)
                        : nil
                    dailyPhotos.append(EventSuggestions.DailyPhoto(id: id, dayKey: key, date: date, coordinate: coord, placeName: item.namedPlace))
                }
            }
            if !leaving.isEmpty {
                TripEdits.relink(leaving, to: nil)
                for item in leaving {
                    item.tripID = nil
                    item.updatedAt = .touched(after: item.updatedAt, now: now)
                }
                outcome.leftTrips += leaving.count
            }
        }

        // Saved before the deletes, so they cannot take photos along.
        if context.hasChanges {
            try TripEditTimings.step("regroup: save moves") { try context.save() }
        }
        var replaced = Set<String>()
        for trip in replaceable.values where !reused.contains(trip.id) {
            replaced.insert(trip.id)
            // What is left is in Recently Deleted or dated by file only.
            let left = trip.items
            if left.allSatisfy({ $0.deletedAt != nil }) {
                for item in left {
                    item.trip = nil
                    item.tripID = nil
                }
                context.delete(trip)
                outcome.removed += 1
            } else {
                let dates = left.filter { $0.deletedAt == nil }.compactMap(\.effectiveCaptureDate)
                trip.startDate = dates.min()
                trip.endDate = dates.max()
            }
        }
        // A trip nothing is left in goes, unless a person touched it
        // (`removeTripsWithoutPhotos` keeps those, even when empty).
        let remaining = trips.filter { !replaced.contains($0.id) && !reused.contains($0.id) }
        outcome.removed += removeTripsWithoutPhotos(
            remaining,
            itemsByTripID: itemsByTripID,
            liveCountByTripID: liveCountByTripID,
            remembered: remembered,
            covered: covered,
            locked: locked,
            sharing: sharing,
            context: context
        )
        if context.hasChanges {
            try TripEditTimings.step("regroup: save deletes") { try context.save() }
        }
        return RegroupPass(outcome: outcome, dailyPhotos: dailyPhotos)
    }

    /// Deletes a trip only when no person touched it and it has no photo left
    /// outside Recently Deleted. Only trips with no hand edits are removed:
    /// status `nil`, `""` or `"suggestion"`, `updatedBy == nil`,
    /// `confirmedAt == nil`, no `overrideName`, no trip memory, no cover, no
    /// locked photo, and not shared either way. A trip a person made or
    /// confirmed stays even when it is empty, and its Recently Deleted photos
    /// keep pointing at it, so Recover
    /// puts them back in their trips. The sweep only clears leftovers no person
    /// touched: empty suggestions and trips left by an old import. When such a
    /// leftover goes, its Recently Deleted photos lose the trip first.
    private static func removeTripsWithoutPhotos(
        _ trips: [Trip],
        itemsByTripID: [String: [MediaItem]],
        liveCountByTripID: [String: Int],
        remembered: Set<String>,
        covered: Set<String>,
        locked: Set<String>,
        sharing: Sharing,
        context: ModelContext
    ) -> Int {
        var removed = 0
        for trip in trips where !trip.isDeleted {
            // Skip trips known to hold live photos without faulting `trip.items`.
            if (liveCountByTripID[trip.id] ?? 0) > 0 { continue }
            let status: String? = trip.suggestionStatusRaw
            let untouchedStatus: Bool = status == nil || status == "" || status == "suggestion"
            guard untouchedStatus,
                  trip.updatedBy == nil,
                  trip.confirmedAt == nil,
                  trip.overrideName == nil,
                  !remembered.contains(trip.id),
                  !covered.contains(trip.id) else { continue }
            let tripItems: [MediaItem] = trip.items
            let hasLockedPhoto: Bool = tripItems.contains { (item: MediaItem) -> Bool in locked.contains(item.id) }
            let onlyDeletedPhotos: Bool = tripItems.allSatisfy { (item: MediaItem) -> Bool in item.deletedAt != nil }
            guard !isShared(trip, items: tripItems, sharing: sharing),
                  !hasLockedPhoto,
                  onlyDeletedPhotos else { continue }
            for item in tripItems {
                item.trip = nil
                item.tripID = nil
            }
            context.delete(trip)
            removed += 1
        }
        return removed
    }

    /// Place and month for up to three named cities. A longer trip, or one
    /// whose cities are not named yet, gets the month alone, which
    /// `TripNameBackfill` turns into place and month later.
    private static func name(for members: [MediaItem], start: Date?, index: Int, calendar: Calendar) -> String {
        let cities = TripNameBackfill.orderedCities(of: members).map(\.name)
        let place = Set(cities).count <= 3 ? cities : []
        return TripNaming.name(cities: place, countries: [], start: start, index: index, calendar: calendar)
    }

    private static func coordinate(of item: MediaItem) -> GeoPoint? {
        guard let latitude = item.latitude, let longitude = item.longitude else { return nil }
        return GeoPoint(latitude: latitude, longitude: longitude)
    }

    private static func stableID(_ ids: [String]) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in ("trip\u{0}" + ids.sorted().joined(separator: "\u{0}")).utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return "trip-\(String(hash, radix: 16))"
    }
}
