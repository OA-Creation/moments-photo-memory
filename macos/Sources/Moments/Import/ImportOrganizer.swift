// not-high-risk: a cache of place names looked up online; lost, they are looked up again
import Foundation
import MomentsCore

public actor ImportGeocodeCache {
    private var values: [String: ImportGeocodeResult]
    private let fileURL: URL?
    private var isDirty = false

    /// Where the app keeps the cache: this build's data folder.
    static var defaultFileURL: URL {
        MomentsPersistence.appDataFolder.appending(path: "import-geocoding.json")
    }

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL
        if let fileURL,
           let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: ImportGeocodeResult].self, from: data) {
            values = decoded
        } else {
            values = [:]
        }
    }

    public func result(for coordinate: GeoPoint) -> ImportGeocodeResult? {
        values[key(for: coordinate)]
    }

    public func insert(_ result: ImportGeocodeResult, for coordinate: GeoPoint) {
        values[key(for: coordinate)] = result
        isDirty = true
    }

    /// Writes the cache once (call at the end of an import). Rewriting the
    /// whole file on every insert made large imports quadratic.
    public func persist() {
        guard isDirty, let fileURL else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(values) {
            try? data.write(to: fileURL, options: .atomic)
        }
        isDirty = false
    }

    /// Every cached answer with its coordinate, read back from the keys, so
    /// the background backfill can reuse an answer for a place nearby.
    public func entries() -> [(point: GeoPoint, result: ImportGeocodeResult)] {
        var found: [(point: GeoPoint, result: ImportGeocodeResult)] = []
        found.reserveCapacity(values.count)
        for (key, result) in values {
            let parts = key.split(separator: ",")
            guard parts.count == 2, let latitude = Double(parts[0]), let longitude = Double(parts[1]) else { continue }
            found.append((point: GeoPoint(latitude: latitude, longitude: longitude), result: result))
        }
        // Dictionary order changes from run to run; a fixed order keeps the
        // nearest-answer choice the same every time.
        found.sort { lhs, rhs in
            lhs.point.latitude == rhs.point.latitude ? lhs.point.longitude < rhs.point.longitude : lhs.point.latitude < rhs.point.latitude
        }
        return found
    }

    private func key(for coordinate: GeoPoint) -> String {
        String(format: "%.5f,%.5f", coordinate.latitude, coordinate.longitude)
    }
}

/// Spaces reverse-geocoding during one import. CLGeocoder is rate-limited
/// (roughly one request a second, then throttling errors), so lookups run one at
/// a time, each with `timeout`, and stop after `maxConsecutiveFailures`
/// failures in a row. `geocodeDelay()` decides whether a lookup may happen now;
/// when it says no, the gate is `deferred` and the rest of the places are named
/// later by `PlaceNameBackfill`. There is deliberately no per-import lookup
/// budget: the owner wants every place named on the first import, however many
/// distinct places it holds.
actor ImportGeocodeGate {
    enum Purpose { case timeZone, placeName }

    let maxConsecutiveFailures: Int
    let timeout: Duration
    private(set) var lookups = 0
    /// How many lookups the organizer plans for the passes it runs; the
    /// progress callback shows it as the total. Only ever raised.
    private(set) var planned = 0
    private var consecutiveFailures = 0
    /// True once the pacer had no room for another lookup. Deliberately not a
    /// failure: the three-failure stop must not trip, and every later lookup in
    /// this import returns nil at once instead of waiting for the rate window.
    /// The progress total also stops growing: those places belong to the
    /// background backfill, so the import does not promise to name them.
    /// Time-zone lookups ignore it: a wrong zone moves a photo's capture date,
    /// so the import waits for those few cells instead of deferring them.
    private(set) var isDeferred = false

    init(maxConsecutiveFailures: Int = 3, timeout: Duration = .seconds(10)) {
        self.maxConsecutiveFailures = maxConsecutiveFailures
        self.timeout = timeout
    }

    /// Reserves one lookup, or returns false while the service keeps failing.
    func reserve(for _: Purpose) -> Bool {
        guard consecutiveFailures < maxConsecutiveFailures else { return false }
        lookups += 1
        return true
    }

    /// True when this import will make no further lookup: the pacer had no
    /// room (`isDeferred`) or the failure stop was reached. Later places then
    /// return nil at once instead of paying the pacer's spacing per place.
    var isFinishedLookingUp: Bool {
        isFailureStopped || isDeferred
    }

    /// True once several lookups in a row failed. The service itself is not
    /// answering, so even the time-zone pass stops instead of waiting.
    var isFailureStopped: Bool {
        consecutiveFailures >= maxConsecutiveFailures
    }

    /// The organizer knows how many lookups a pass holds before it starts.
    /// Once no further lookup will happen, nothing more is planned: lookups
    /// left to the background backfill must not inflate the progress total.
    func plan(_ count: Int) {
        guard !isFinishedLookingUp else { return }
        planned = max(planned, lookups) + max(0, count)
    }

    func recordSuccess() { consecutiveFailures = 0 }
    func recordFailure() { consecutiveFailures += 1 }

    /// The pacer is out of room for now; this import leaves the rest to the
    /// background backfill. Not a failure, so the failure stop stays clear.
    func markDeferred() { isDeferred = true }
}

extension ImportGeocodeGate {
    /// Returns the lookup's result, or nil once `timeout` passes, without
    /// waiting for a lookup that ignores cancellation (a task group would wait
    /// for every child). The losing task is cancelled.
    static func firstResult(
        within timeout: Duration,
        _ operation: @escaping @Sendable () async throws -> ImportGeocodeResult
    ) async throws -> ImportGeocodeResult? {
        let race = ResumeOnce<ImportGeocodeResult?>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.attach(continuation)
                let work = Task {
                    do { race.finish(.success(try await operation())) } catch { race.finish(.failure(error)) }
                }
                let timer = Task {
                    try? await Task.sleep(for: timeout)
                    race.finish(.success(nil))
                }
                race.onFinish { work.cancel(); timer.cancel() }
            }
        } onCancel: {
            race.finish(.failure(CancellationError()))
        }
    }
}

/// Spaces reverse-geocoding lookups under CLGeocoder's rate limit, for the
/// whole app: the import, the background backfill and the map's visited
/// lists all draw on it, so together they never add up past the limit.
/// CLGeocoder allows about 50 calls a minute (no published figure; measured
/// by developers) and then throws throttling errors, which would trip the
/// gate's three-failure stop and leave most places unnamed. Keeping every
/// lookup under the limit is what lets every place get its name (the owner's
/// rule). `wait()` is for work that can wait for room; `startIfRoom()` is for
/// the import, which must finish without waiting: it takes the lookups that
/// fit now and leaves the rest to `PlaceNameBackfill`.
actor ImportGeocodePacer {
    static let shared = ImportGeocodePacer()

    private let limit: Int
    private let window: Duration
    private let spacing: Duration
    private let clock = ContinuousClock()
    /// Start times of the lookups inside the current window, oldest first.
    private var calls: [ContinuousClock.Instant] = []

    /// 40 a minute: about 50 is where Apple starts refusing, and the map's
    /// lists share the budget with any import.
    init(limit: Int = 40, window: Duration = .seconds(60), spacing: Duration = .milliseconds(100)) {
        self.limit = limit
        self.window = window
        self.spacing = spacing
    }

    /// Starts one lookup now if the window has room, without waiting for room.
    /// Sleeps `spacing` first (false if cancelled), drops calls older than
    /// `window`, and returns false *without recording* when `limit` calls are
    /// already inside it. The caller then leaves the place to the backfill.
    func startIfRoom() async -> Bool {
        guard await sleep(spacing) else { return false }
        let now = clock.now
        calls.removeAll { instant in instant.duration(to: now) >= window }
        guard calls.count < limit else { return false }
        calls.append(clock.now)
        return true
    }

    /// Returns once the caller may start one lookup. A cancelled wait returns
    /// without recording a call, so a cancel never spins on the sleep.
    func wait() async {
        guard await sleep(spacing) else { return }
        while true {
            let now = clock.now
            calls.removeAll { instant in instant.duration(to: now) >= window }
            guard calls.count >= limit, let oldest = calls.first else { break }
            let remaining = now.duration(to: oldest + window)
            guard remaining > .zero else { break }
            guard await sleep(remaining) else { return }
        }
        calls.append(clock.now)
    }

    private func sleep(_ duration: Duration) async -> Bool {
        do {
            try await clock.sleep(for: duration)
            return true
        } catch {
            return false
        }
    }
}

/// Resumes a continuation exactly once, whichever side finishes first, and
/// keeps an early result until the continuation is attached.
final class ResumeOnce<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var pending: Result<Value, Error>?
    private var finished = false
    private var cleanup: (() -> Void)?

    func attach(_ continuation: CheckedContinuation<Value, Error>) {
        lock.lock()
        if let pending {
            lock.unlock()
            continuation.resume(with: pending)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func onFinish(_ action: @escaping () -> Void) {
        lock.lock()
        if finished {
            lock.unlock()
            action()
            return
        }
        cleanup = action
        lock.unlock()
    }

    func finish(_ result: Result<Value, Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        if continuation == nil { pending = result }
        let cleanup = self.cleanup
        self.cleanup = nil
        lock.unlock()
        continuation?.resume(with: result)
        cleanup?()
    }
}

struct OrganizedPlace: Equatable, Sendable {
    let id: String
    let name: String
    let kind: PlaceKind
    let latitude: Double?
    let longitude: Double?
    let parentID: String?
}

struct OrganizedMedia: Equatable, Sendable {
    let metadata: ImportedMediaMetadata
    /// The confidence stored for the photo's time zone. Usually the metadata's
    /// own value; `.zoneUnknown` when the group loop had to fall back to the
    /// device zone (or, with `ImportZoneFromBuiltInMap` on, the built-in map's)
    /// because the photo's city is still waiting for its name.
    /// `PlaceNameBackfill` repairs those once the city is named.
    let timeConfidence: ImportTimeConfidence
    /// nil for daily life at a usual place (常驻地), which belongs to no trip.
    let tripID: String?
    let placeID: String?
    let suggestedPlaceID: String?
    let suggestedPlaceName: String?
    let localDayKey: String
    let timeZoneIdentifier: String?
    let reasons: [ImportReviewReason]
    let reviewDetail: String?
}

struct OrganizedTrip: Equatable, Sendable {
    let id: String
    let name: String
    let startDate: Date?
    let endDate: Date?
    let itemIDs: [String]
}

struct OrganizedImportPlan: Equatable, Sendable {
    let media: [OrganizedMedia]
    let trips: [OrganizedTrip]
    let places: [OrganizedPlace]
    let collectionCount: Int
    let routeCount: Int
    let flags: [ImportReviewFlag]
    let conflicts: [ImportConflictEvent]
}

struct ImportOrganizer {
    let configuration: ImportConfiguration
    let geocoder: any ImportGeocoder
    let geocodeCache: ImportGeocodeCache
    /// Decides whether a lookup may happen now: true: look up now; false:
    /// leave the place to the background backfill.
    let geocodeDelay: @Sendable () async -> Bool
    /// Waits until one time-zone lookup may start. Time-zone cells are few
    /// (half-degree cells) and a wrong zone moves the capture date, so the
    /// import waits for them instead of deferring them. Place names can come
    /// later.
    let timeZoneDelay: @Sendable () async -> Void
    let geocodeGate: ImportGeocodeGate
    /// Reports (lookups made, lookups planned) so the UI shows progress while
    /// places are looked up.
    let geocodeProgress: @Sendable (Int, Int) -> Void

    init(
        configuration: ImportConfiguration,
        geocoder: any ImportGeocoder,
        geocodeCache: ImportGeocodeCache,
        geocodeDelay: @escaping @Sendable () async -> Bool = {
            await ImportGeocodePacer.shared.startIfRoom()
        },
        timeZoneDelay: @escaping @Sendable () async -> Void = {
            await ImportGeocodePacer.shared.wait()
        },
        geocodeGate: ImportGeocodeGate = ImportGeocodeGate(),
        geocodeProgress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }
    ) {
        self.configuration = configuration
        self.geocoder = geocoder
        self.geocodeCache = geocodeCache
        self.geocodeDelay = geocodeDelay
        self.timeZoneDelay = timeZoneDelay
        self.geocodeGate = geocodeGate
        self.geocodeProgress = geocodeProgress
    }

    /// `sourceFolderName` names trips whose photos carry no real capture date;
    /// it stays in the local store only. `library` holds the photos already
    /// imported, which tell where the usual places are.
    func organize(
        _ inputMetadata: [ImportedMediaMetadata],
        sourceFolderName: String? = nil,
        library: [PhotoStop] = []
    ) async throws -> OrganizedImportPlan {
        let metadata = try await resolveCaptureDates(inputMetadata)
        guard !metadata.isEmpty else {
            return OrganizedImportPlan(media: [], trips: [], places: [], collectionCount: 0, routeCount: 0, flags: [], conflicts: [])
        }

        let ordered = metadata.sorted { lhs, rhs in
            lhs.captureDate == rhs.captureDate ? lhs.id < rhs.id : lhs.captureDate < rhs.captureDate
        }
        let (tripGroups, usualPlaceGroup) = splitTrips(ordered, library: library, isFolder: sourceFolderName != nil)
        var allMedia: [OrganizedMedia] = []
        var trips: [OrganizedTrip] = []
        var places: [OrganizedPlace] = []
        var allFlags: [ImportReviewFlag] = []
        let conflicts = ImportConflictDetector(configuration: configuration.conflictConfiguration).detect(metadata)
        let conflictsByItemID = conflicts.reduce(into: [String: [ImportConflictEvent]]()) { result, event in
            for itemID in event.itemIDs { result[itemID, default: []].append(event) }
        }
        let nearDuplicateIDs = nearDuplicateIDs(in: ordered)
        let orderedIndex = Dictionary(ordered.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        var outsideDateIDs = Set<String>()
        for group in tripGroups {
            guard let current = group.first, let index = orderedIndex[current.id], index > 0 else { continue }
            let previous = ordered[index - 1]
            if current.captureDate.timeIntervalSince(previous.captureDate) > configuration.captureDateConflictThreshold {
                outsideDateIDs.insert(current.id)
            }
        }

        var undatedTripCount = 0
        // Daily life at the usual places goes through the same place and review steps as
        // one group, without a trip.
        let groups = tripGroups.map { (items: $0, isTrip: true) } + (usualPlaceGroup.isEmpty ? [] : [(items: usualPlaceGroup, isTrip: false)])
        try await prefetchCityNames(groups: groups)
        var builtInZoneCells = OfflineZoneCells(read: configuration.builtInTimeZone)
        for (index, (group, isTrip)) in groups.enumerated() {
            try Task.checkCancellation()
            let tripID = isTrip ? stableID(prefix: "trip", ids: group.map(\.id)) : nil
            let isUndated = isTrip && group.allSatisfy { $0.captureDateSource == .fileDateFallback }
            let locatedInGroup = group.filter { $0.latitude != nil && $0.longitude != nil }
            // Only a zone with confidence behind it may be lent to another photo:
            // `.zoneUnknown` already means `resolveCaptureDates` fell back to the
            // device zone, which says nothing about where the group was.
            let zonedInGroup = group.filter { $0.timeZoneIdentifier != nil && $0.timeConfidence != .zoneUnknown }
            var tripName: String
            if isUndated {
                // Several undated groups from one folder get numbered names.
                undatedTripCount += 1
                let base = Self.undatedTripName(folderName: sourceFolderName)
                tripName = undatedTripCount == 1 ? base : base + " " + String(undatedTripCount)
            } else {
                tripName = ""
            }
            let stops = group.compactMap { item -> PhotoStop? in
                guard let latitude = item.latitude, let longitude = item.longitude else { return nil }
                return PhotoStop(id: item.id, date: item.captureDate, coordinate: GeoPoint(latitude: latitude, longitude: longitude))
            }
            let clusterer = PlaceClusterer(maximumTimeGap: configuration.maximumTimeGap)
            let spotClusters = clusterer.clusters(for: stops, level: .spot)
            let areaClusters = clusterer.clusters(for: stops, level: .area)
            let cityClusters = clusterer.clusters(for: stops, level: .city)
            let cityLookup = try await cityNames(for: cityClusters)
            let cityNames = cityLookup.values
            if isTrip, !isUndated {
                if cityLookup.deferred.isEmpty, cityLookup.failed.isEmpty {
                    // "Morocco August 2026" or "Shanghai · Chongqing · Wulong April 2026":
                    // cities in the order they were first visited.
                    var orderedCities: [ImportGeocodeResult] = []
                    var seenClusters = Set<String>()
                    let cityOfStop = clusterMap(cityClusters)
                    for stop in stops {
                        guard let cluster = cityOfStop[stop.id], seenClusters.insert(cluster.id).inserted,
                              let result = cityNames[cluster.id] else { continue }
                        orderedCities.append(result)
                    }
                    tripName = TripNaming.name(
                        cities: orderedCities.compactMap(\.city),
                        countries: orderedCities.compactMap(\.country),
                        start: group.first?.captureDate,
                        index: index + 1
                    )
                } else {
                    // Only a placeless default here. A name built from the cities
                    // that happen to be known would freeze a half-named trip
                    // ("Shanghai April 2026" for Shanghai + Chongqing), and the
                    // backfill never renames a trip that already has places in
                    // its name. The placeless default is exactly what
                    // `TripNameBackfill` renames once every city has a name.
                    tripName = TripNaming.name(cities: [], countries: [], start: group.first?.captureDate, index: index + 1)
                }
            }

            let cityByStop = clusterMap(cityClusters)
            let areaByStop = clusterMap(areaClusters)
            let spotByStop = clusterMap(spotClusters)
            var placeByID: [String: OrganizedPlace] = [:]
            // A deferred city has no name yet, exactly like a failed one; the
            // backfill fills it in. Neither gets the "Unknown city" placeholder,
            // which would look like a real name.
            func unnamedCluster(_ id: String) -> Bool {
                cityLookup.failed.contains(id) || cityLookup.deferred.contains(id)
            }
            for cluster in cityClusters {
                let name = unnamedCluster(cluster.id)
                    ? ""
                    : cityNames[cluster.id]?.city ?? String(localized: "Unknown city")
                placeByID[cluster.id] = OrganizedPlace(
                    id: cluster.id,
                    name: name,
                    kind: .city,
                    latitude: cluster.center?.latitude,
                    longitude: cluster.center?.longitude,
                    parentID: nil
                )
            }
            for cluster in areaClusters {
                let parent = cluster.stopIDs.compactMap { cityByStop[$0]?.id }.first
                placeByID[cluster.id] = OrganizedPlace(
                    id: cluster.id,
                    name: unnamedCluster(parent ?? "")
                        ? ""
                        : cityNames[parent ?? ""]?.area ?? String(localized: "Unknown area"),
                    kind: .area,
                    latitude: cluster.center?.latitude,
                    longitude: cluster.center?.longitude,
                    parentID: parent
                )
            }
            for cluster in spotClusters {
                let parent = cluster.stopIDs.compactMap { areaByStop[$0]?.id }.first
                placeByID[cluster.id] = OrganizedPlace(
                    id: cluster.id,
                    name: String(localized: "Spot") + " " + String(cluster.id.suffix(6)),
                    kind: .spot,
                    latitude: cluster.center?.latitude,
                    longitude: cluster.center?.longitude,
                    parentID: parent
                )
            }
            places.append(contentsOf: placeByID.values)

            // The trip's first and last moment, from the photos as stored.
            var tripDates: [Date] = []
            for (groupIndex, groupItem) in group.enumerated() {
                let coordinate = groupItem.latitude.flatMap { latitude in
                    groupItem.longitude.map { longitude in GeoPoint(latitude: latitude, longitude: longitude) }
                }
                let city = cityByStop[groupItem.id].flatMap { cityNames[$0.id] }
                let cityWasDeferred = cityByStop[groupItem.id].map { cityLookup.deferred.contains($0.id) } ?? false
                // Review item 15: a city no lookup could name (offline, or the
                // lookup failing) is left to the backfill like a deferred one.
                let cityLookupFailed = configuration.zoneFromBuiltInMap
                    && (cityByStop[groupItem.id].map { cityLookup.failed.contains($0.id) } ?? false)
                let cityIsUnnamed = cityWasDeferred || cityLookupFailed
                // Review item 15: a wall-clock photo whose own time-zone
                // lookup failed is a guess; where this import named its city
                // after all, the city's zone settles it now, as the backfill
                // settles a guess under a city it names (and it only visits
                // cities the import left unnamed).
                let item: ImportedMediaMetadata = configuration.zoneFromBuiltInMap && !cityIsUnnamed
                    ? Self.settlingGuessedZone(of: groupItem, cityZone: city?.timeZoneIdentifier)
                    : groupItem
                if let exactDate = item.exactCaptureDate { tripDates.append(exactDate) }
                // A photo with no zone of its own (Apple Photos assets carry
                // none, and an offset-less EXIF value whose time-zone cell could
                // not be looked up gets only the device zone) whose city the
                // import left to the backfill has no zone from either side: no
                // city zone (the name is not known yet) and no zoned photo in
                // the group to borrow one from. It gets the device zone for now,
                // but is stored as a guess, so `PlaceNameBackfill` repairs zone,
                // day key and (for a folder photo whose EXIF wall-clock time was
                // read in the wrong zone) the capture date once the city has a
                // name. The capture date itself stays as it is here: Photos
                // dates are absolute.
                let borrowedZone = Self.nearest(to: item, in: zonedInGroup)?.timeZoneIdentifier
                let hasOwnZone = item.timeZoneIdentifier != nil && item.timeConfidence != .zoneUnknown
                // A file-dated photo has no EXIF reading at all: its `.low` is
                // about the date, and its `dateHintUTC` is a file timestamp that
                // must never be re-read in another zone.
                let mayGuess = !hasOwnZone && cityIsUnnamed && item.captureDateSource != .fileDateFallback
                // Review item 15: the built-in map's zone at the photo's own
                // position, as a guess until the backfill has Apple's. A zone
                // borrowed from the photo nearest in time with the same clock
                // at that moment stands as before.
                var builtInZone: String?
                var builtInSea = false
                if mayGuess, configuration.zoneFromBuiltInMap, item.timeZoneIdentifier == nil, let coordinate {
                    switch builtInZoneCells.zone(at: coordinate) {
                    case .zone(let mapZone)?:
                        let agrees: Bool = borrowedZone.map { (borrowed: String) -> Bool in
                            Self.sameClock(mapZone, borrowed, at: item.captureDate)
                        } ?? false
                        if !agrees { builtInZone = mapZone }
                    case .sea?:
                        builtInSea = true
                    case nil:
                        break
                    }
                }
                let zoneUnknown = mayGuess && (builtInZone != nil || borrowedZone == nil)
                // A city the lookup answered without a zone is open sea, and
                // so is a place where the built-in map has none: the nautical
                // zone of the photo's longitude, not this Mac's zone, after a
                // zone lent by a photo nearby in time.
                let seaZone: String? = city == nil && !builtInSea
                    ? nil
                    : coordinate.map { NauticalTimeZone.identifier(longitude: $0.longitude) }
                let timeZoneIdentifier = item.timeZoneIdentifier
                    ?? city?.timeZoneIdentifier
                    ?? builtInZone
                    ?? borrowedZone
                    ?? seaZone
                    ?? TimeZone.autoupdatingCurrent.identifier
                var reasons: [ImportReviewReason] = []
                var detailParts: [String] = []
                if coordinate == nil { reasons.append(.missingLocation) }
                if item.timeConfidence == .zoneUnknown { reasons.append(.timeZoneUnknown) }
                if item.captureDateSource == .fileDateFallback {
                    reasons.append(.fileDateFallback)
                    reasons.append(.needsDate)
                }
                if item.isAirDropLike {
                    reasons.append(.airDropReceived)
                    detailParts.append(String(localized: "The file name suggests a received/shared copy; check its date and place."))
                }
                if isGPSJump(item: item, in: ordered, index: orderedIndex) { reasons.append(.gpsJump) }
                if isTrip, outsideDateIDs.contains(item.id) || isCaptureDateOutsideTrip(item: item, at: groupIndex, in: group) {
                    reasons.append(.captureDateOutsideTrip)
                }
                if nearDuplicateIDs.contains(item.id) { reasons.append(.nearDuplicate) }
                if let cityID = cityByStop[item.id]?.id, cityLookup.failed.contains(cityID) {
                    reasons.append(.geocodingRetry)
                }
                for event in conflictsByItemID[item.id] ?? [] {
                    switch event.kind {
                    case .transport:
                        reasons.append(.transportCandidate)
                    case .noPhotosGap:
                        reasons.append(.noPhotosGap)
                    default:
                        reasons.append(.timePlaceConflict)
                    }
                    detailParts.append(event.detail)
                }
                reasons = Array(Set(reasons)).sorted { $0.rawValue < $1.rawValue }
                let suggested = nearestPlaceSuggestion(for: item, located: locatedInGroup, spotByStop: spotByStop)
                let suggestedName = suggested.flatMap { placeByID[$0]?.name }
                let dayKey = localDayKey(for: item, timeZoneIdentifier: timeZoneIdentifier)
                let placeID = item.latitude.flatMap { latitude in
                    item.longitude.flatMap { longitude in
                        spotByStop[item.id]?.id ?? cityByStop[item.id]?.id
                    }
                }
                let reviewDetail = detailParts.isEmpty ? nil : Array(Set(detailParts)).joined(separator: " ")
                allMedia.append(OrganizedMedia(
                    metadata: item,
                    timeConfidence: zoneUnknown ? .zoneUnknown : item.timeConfidence,
                    tripID: tripID,
                    placeID: placeID,
                    suggestedPlaceID: placeID == nil ? suggested : nil,
                    suggestedPlaceName: placeID == nil ? suggestedName : nil,
                    localDayKey: dayKey,
                    timeZoneIdentifier: timeZoneIdentifier,
                    reasons: reasons,
                    reviewDetail: reviewDetail
                ))
                if !reasons.isEmpty {
                    allFlags.append(ImportReviewFlag(
                        id: item.id,
                        fileName: item.fileName,
                        reasons: reasons,
                        detail: reviewDetail,
                        suggestedDayKey: dayKey,
                        suggestedPlaceName: suggestedName
                    ))
                }
            }
            guard let tripID else { continue }
            trips.append(OrganizedTrip(
                id: tripID,
                name: tripName,
                startDate: tripDates.min(),
                endDate: tripDates.max(),
                itemIDs: group.map(\.id)
            ))
        }

        let descriptors = metadata.map {
            MediaDescriptor(id: $0.id, captureDate: $0.captureDate, pixelWidth: $0.width, pixelHeight: $0.height, fileNameHint: $0.fileName)
        }
        let collectionCount = CollectionGrouper().group(descriptors).count
        let metadataByID = Dictionary(metadata.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let routeCount = trips.reduce(into: 0) { result, trip in
            let stops = trip.itemIDs.compactMap { id -> PhotoStop? in
                guard let item = metadataByID[id], let latitude = item.latitude, let longitude = item.longitude else { return nil }
                return PhotoStop(id: id, date: item.captureDate, coordinate: GeoPoint(latitude: latitude, longitude: longitude))
            }
            result += RouteBuilder(
                stops: stops,
                clusterer: PlaceClusterer(maximumTimeGap: configuration.maximumTimeGap)
            ).overview().count
        }
        return OrganizedImportPlan(
            media: allMedia.sorted { $0.metadata.id < $1.metadata.id },
            trips: trips,
            places: places.sorted { $0.id < $1.id },
            collectionCount: collectionCount,
            routeCount: routeCount,
            flags: allFlags.sorted { $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending },
            conflicts: conflicts
        )
    }

    /// Resolve offset-less EXIF wall-clock values before any ordering,
    /// grouping, conflict detection, or Live Photo pairing uses them.
    func resolveCaptureDates(_ metadata: [ImportedMediaMetadata]) async throws -> [ImportedMediaMetadata] {
        let unresolved = metadata.filter { wallClockDate(for: $0) != nil }
        guard !unresolved.isEmpty else { return metadata }

        var timeZones: [String: String] = [:]
        for item in metadata {
            if let identifier = item.timeZoneIdentifier {
                timeZones[item.id] = identifier
            }
        }

        // A coordinate's own geocode is the strongest source for an
        // offset-less EXIF value. Time zones don't change within a few dozen
        // kilometres, so look up one representative per ~0.5° cell instead of
        // one per photo (thousands of photos used to mean thousands of
        // rate-limited calls). Failures are ignored so a neighbouring known
        // zone or the device zone can still be used.
        let needingZone = unresolved.filter { timeZones[$0.id] == nil && coordinate(for: $0) != nil }
        let cells = Dictionary(grouping: needingZone) { item -> String in
            let point = coordinate(for: item)!
            return "\((point.latitude * 2).rounded()),\((point.longitude * 2).rounded())"
        }
        // A cell the lookup answered without a zone is open sea: its photos
        // still prefer a real zone nearby in time, but never fall back to this
        // Mac's zone; the nautical zone of their own longitude is the guess.
        var seaZones: [String: String] = [:]
        await geocodeGate.plan(cells.count)
        for (_, members) in cells.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            guard let representative = members.first.flatMap(coordinate(for:)),
                  let result = try await lookupGeocode(coordinate: representative, for: .timeZone) else { continue }
            guard let identifier = result.timeZoneIdentifier else {
                for member in members {
                    guard let point = coordinate(for: member) else { continue }
                    seaZones[member.id] = NauticalTimeZone.identifier(longitude: point.longitude)
                }
                continue
            }
            for member in members { timeZones[member.id] = identifier }
        }

        // Review item 15: where no lookup answered (offline, or the lookup
        // failing), the built-in map reads each photo's own position. Right
        // for nearly every photo, but still a guess: the backfill reads the
        // wall-clock time again in Apple's zone once the place has a name.
        // Where the map has open sea, the photo is out at sea as for a
        // lookup that answers without a zone.
        var builtInZones: [String: String] = [:]
        if configuration.zoneFromBuiltInMap {
            var zoneCells = OfflineZoneCells(read: configuration.builtInTimeZone)
            for item in unresolved where timeZones[item.id] == nil && seaZones[item.id] == nil {
                guard let point = coordinate(for: item) else { continue }
                switch zoneCells.zone(at: point) {
                case .zone(let identifier)?:
                    builtInZones[item.id] = identifier
                case .sea?:
                    seaZones[item.id] = NauticalTimeZone.identifier(longitude: point.longitude)
                case nil:
                    break
                }
            }
        }

        // The rules themselves live in MomentsCore (`WallClockZones`), so
        // the hold-out exam runs them too; with the switch, a photo without
        // a place of its own takes the zone of a placed photo near in time.
        let photos: [WallClockZones.Photo] = metadata.map { (item: ImportedMediaMetadata) -> WallClockZones.Photo in
            WallClockZones.Photo(
                id: item.id,
                captureDate: item.captureDate,
                wallClock: wallClockDate(for: item),
                knownZone: timeZones[item.id],
                mapZone: builtInZones[item.id],
                seaZone: seaZones[item.id]
            )
        }
        let choices: [String: WallClockZones.Choice] = WallClockZones.choose(
            photos,
            fallback: TimeZone.autoupdatingCurrent.identifier,
            lendsPlacedZones: configuration.zoneFromBuiltInMap
        )
        return metadata.map { item in
            guard let wallClockDate = wallClockDate(for: item), let choice = choices[item.id] else { return item }
            let resolvedDate = Self.resolveWallClockDate(
                wallClockDate,
                in: TimeZone(identifier: choice.identifier) ?? .autoupdatingCurrent
            )
            return item.resolving(
                captureDate: resolvedDate,
                exactCaptureDate: resolvedDate,
                dateHintUTC: choice.isGuess ? wallClockDate : nil,
                timeConfidence: choice.isGuess ? .zoneUnknown : .exact,
                timeZoneIdentifier: choice.identifier
            )
        }
    }

    /// Review item 15: a wall-clock photo left as a guess (its own time-zone
    /// lookup failed) whose city has a zone: read again in that zone, for
    /// certain, exactly as `PlaceNameBackfill` settles it once it names the
    /// city. Any other photo is returned as it is.
    static func settlingGuessedZone(of item: ImportedMediaMetadata, cityZone: String?) -> ImportedMediaMetadata {
        guard item.timeConfidence == .zoneUnknown,
              item.captureDateSource != .fileDateFallback,
              let wallClock = item.dateHintUTC,
              let cityZone,
              let zone = TimeZone(identifier: cityZone) else { return item }
        let resolved = resolveWallClockDate(wallClock, in: zone)
        return item.resolving(
            captureDate: resolved,
            exactCaptureDate: resolved,
            dateHintUTC: nil,
            timeConfidence: .exact,
            timeZoneIdentifier: cityZone
        )
    }

    /// Whether two zones put the same clock on a moment.
    static func sameClock(_ first: String, _ second: String, at moment: Date) -> Bool {
        WallClockZones.sameClock(first, second, at: moment)
    }

    /// Whether two zones read a wall-clock time as the same moment.
    static func sameClock(_ first: String, _ second: String, wallClock: Date) -> Bool {
        WallClockZones.sameClock(first, second, wallClock: wallClock)
    }

    /// The identifier closest in time (ties go to the smaller identifier),
    /// found by binary search in `sorted` (by date, then identifier).
    static func nearestIdentifier(in sorted: [(date: Date, identifier: String)], to date: Date) -> String? {
        WallClockZones.nearestEntry(in: sorted, to: date)?.identifier
    }

    /// The same clock time read in `timeZone`: 22:30 read in Tokyo becomes the
    /// UTC instant of 22:30 Tokyo time. Shared with the backfill's zone repair,
    /// so a resolved wall-clock value is only ever computed one way.
    static func resolveWallClockDate(_ wallClockDate: Date, in timeZone: TimeZone) -> Date {
        WallClockZones.read(wallClockDate, in: timeZone)
    }

    /// Only items that still carry raw EXIF wall-clock time need resolving.
    /// `resolving(...)` clears it, so running this twice (importer, then
    /// organizer) never re-resolves an item against the zone it was given.
    private func wallClockDate(for item: ImportedMediaMetadata) -> Date? {
        item.wallClockDate
    }

    private func coordinate(for item: ImportedMediaMetadata) -> GeoPoint? {
        guard let latitude = item.latitude, let longitude = item.longitude else { return nil }
        return GeoPoint(latitude: latitude, longitude: longitude)
    }

    private func lookupGeocode(coordinate: GeoPoint, for purpose: ImportGeocodeGate.Purpose) async throws -> ImportGeocodeResult? {
        if let cached = await geocodeCache.result(for: coordinate) { return cached }
        // Once the pacer had no room, the rest of the import belongs to the
        // background backfill: return at once instead of spacing every
        // remaining place through another rate-window wait. Time-zone cells are
        // the exception: they are few (half-degree cells) and a wrong zone
        // moves the capture date, so the import waits for them; only a service
        // that keeps failing stops those too.
        switch purpose {
        case .timeZone:
            if await geocodeGate.isFailureStopped { return nil }
            await timeZoneDelay()
            try Task.checkCancellation()
        case .placeName:
            if await geocodeGate.isFinishedLookingUp { return nil }
            guard await geocodeDelay() else {
                // A cancelled lookup is not a full rate window.
                try Task.checkCancellation()
                await geocodeGate.markDeferred()
                return nil
            }
        }
        guard await geocodeGate.reserve(for: purpose) else { return nil }
        let lookups = await geocodeGate.lookups
        let planned = await geocodeGate.planned
        geocodeProgress(lookups, planned)
        do {
            let geocoder = self.geocoder
            let result = try await ImportGeocodeGate.firstResult(within: geocodeGate.timeout) {
                try await geocoder.reverseGeocode(coordinate: coordinate)
            }
            guard let result else {
                await geocodeGate.recordFailure()
                return nil
            }
            await geocodeGate.recordSuccess()
            await geocodeCache.insert(result, for: coordinate)
            return result
        } catch is CancellationError {
            try Task.checkCancellation()
            await geocodeGate.recordFailure()
            return nil
        } catch {
            await geocodeGate.recordFailure()
            return nil
        }
    }

    /// The library's located photos, which tell where the usual places are.
    static func libraryStops(_ items: [MediaItem]) -> [PhotoStop] {
        items.compactMap { item in
            guard item.deletedAt == nil, let date = item.captureDate,
                  let latitude = item.latitude, let longitude = item.longitude else { return nil }
            return PhotoStop(id: item.id, date: date, coordinate: GeoPoint(latitude: latitude, longitude: longitude))
        }
    }

    /// Trips are the stretches away from the usual places (see `TripSegmenter`); the
    /// rest is daily life, in date order. Photos dated only by their file
    /// say nothing about when they were taken, so they keep their own trips,
    /// split where the file dates are far apart.
    private func splitTrips(
        _ ordered: [ImportedMediaMetadata],
        library: [PhotoStop],
        isFolder: Bool
    ) -> (trips: [[ImportedMediaMetadata]], atUsualPlace: [ImportedMediaMetadata]) {
        var segmenter = TripSegmenter()
        segmenter.maximumTimeGap = configuration.maximumTimeGap
        segmenter.maximumTripDistanceMeters = configuration.maximumTripDistanceMeters
        segmenter.fixedUsualPlace = configuration.homeCoordinate
        (configuration.knownPlaces ?? KnownPlaceStore.book()).apply(to: &segmenter)
        // A folder from a camera without GPS is more likely an outing than
        // a pile of screenshots.
        segmenter.locationlessDefaultsToAway = isFolder
        let dated = ordered.filter { $0.captureDateSource != .fileDateFallback }
        let stops = dated.map { PhotoStop(id: $0.id, date: $0.captureDate, coordinate: coordinate(for: $0)) }
        let result = segmenter.segment(stops, context: library)
        let byID = Dictionary(dated.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var undated: [[ImportedMediaMetadata]] = []
        for item in ordered where item.captureDateSource == .fileDateFallback {
            if let previous = undated.last?.last,
               item.captureDate.timeIntervalSince(previous.captureDate) <= configuration.maximumTimeGap {
                undated[undated.count - 1].append(item)
            } else {
                undated.append([item])
            }
        }
        let trips = (result.trips.map { $0.compactMap { byID[$0] } } + undated)
            .filter { !$0.isEmpty }
            .sorted { ($0[0].captureDate, $0[0].id) < ($1[0].captureDate, $1[0].id) }
        return (trips, dated.filter { result.atUsualPlaceIDs.contains($0.id) })
    }

    /// Shared with incremental import matching so refreshed assets follow the
    /// same distance and home-boundary rules as initial organization.
    static func tripCoordinatesCanJoin(
        _ lhs: GeoPoint,
        _ rhs: GeoPoint,
        configuration: ImportConfiguration
    ) -> Bool {
        if lhs.distance(to: rhs) > configuration.maximumTripDistanceMeters { return false }
        if let home = configuration.homeCoordinate,
           (lhs.distance(to: home) <= configuration.maximumTripDistanceMeters)
                != (rhs.distance(to: home) <= configuration.maximumTripDistanceMeters) {
            return false
        }
        return true
    }

    private func isGPSJump(item: ImportedMediaMetadata, in ordered: [ImportedMediaMetadata], index orderedIndex: [String: Int]) -> Bool {
        guard let index = orderedIndex[item.id] else { return false }
        guard index > 0, index + 1 < ordered.count else { return false }
        let before = ordered[index - 1]
        let after = ordered[index + 1]
        guard let first = coordinate(for: before), let middle = coordinate(for: item), let last = coordinate(for: after) else { return false }
        let withinHour = abs(item.captureDate.timeIntervalSince(before.captureDate)) <= configuration.gpsJumpMaximumTimeGap
            && abs(after.captureDate.timeIntervalSince(item.captureDate)) <= configuration.gpsJumpMaximumTimeGap
        return withinHour && first.distance(to: middle) > configuration.gpsJumpDistanceMeters
            && middle.distance(to: last) > configuration.gpsJumpDistanceMeters
            && first.distance(to: last) <= configuration.gpsJumpDistanceMeters
    }

    private func isCaptureDateOutsideTrip(item: ImportedMediaMetadata, at index: Int, in group: [ImportedMediaMetadata]) -> Bool {
        guard group.count > 1 else { return false }
        let neighbours = [index > 0 ? group[index - 1] : nil, index + 1 < group.count ? group[index + 1] : nil].compactMap { $0 }
        return neighbours.contains { abs(item.captureDate.timeIntervalSince($0.captureDate)) > configuration.captureDateConflictThreshold }
    }

    private func localDayKey(for item: ImportedMediaMetadata, timeZoneIdentifier: String?) -> String {
        if let offset = item.timeZoneOffsetMinutes,
           let timeZone = TimeZone(secondsFromGMT: offset * 60) {
            return Self.localDayKey(for: item.captureDate, in: timeZone)
        }
        if let timeZoneIdentifier,
           let timeZone = TimeZone(identifier: timeZoneIdentifier) {
            return Self.localDayKey(for: item.captureDate, in: timeZone)
        }
        return Self.localDayKey(for: item.captureDate, in: .autoupdatingCurrent)
    }

    /// The `yyyy-MM-dd` day `date` falls on in `timeZone`. Imports and the
    /// backfill's zone repair both use this one function (backed by
    /// `UserGroupRuleSet.localDayKey`) so a day key is never formatted twice.
    static func localDayKey(for date: Date, in timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return UserGroupRuleSet.localDayKey(for: date, calendar: calendar)
    }

    /// Looks up every distinct city centre the import needs before the groups
    /// are built, so a first import names all its places instead of stopping at
    /// a budget. Centres within 3 km of a kept centre share its result, and
    /// centres already in the cache need no call.
    private func prefetchCityNames(groups: [(items: [ImportedMediaMetadata], isTrip: Bool)]) async throws {
        var centres: [(coordinate: GeoPoint, firstDate: Date)] = []
        for group in groups {
            let stops = group.items.compactMap { item -> PhotoStop? in
                guard let latitude = item.latitude, let longitude = item.longitude else { return nil }
                return PhotoStop(id: item.id, date: item.captureDate, coordinate: GeoPoint(latitude: latitude, longitude: longitude))
            }
            let clusterer = PlaceClusterer(maximumTimeGap: configuration.maximumTimeGap)
            for cluster in clusterer.clusters(for: stops, level: .city) {
                guard let center = cluster.center else { continue }
                centres.append((center, cluster.firstDate))
            }
        }
        centres.sort { lhs, rhs in
            if lhs.firstDate != rhs.firstDate { return lhs.firstDate < rhs.firstDate }
            if lhs.coordinate.latitude != rhs.coordinate.latitude { return lhs.coordinate.latitude < rhs.coordinate.latitude }
            return lhs.coordinate.longitude < rhs.coordinate.longitude
        }

        var kept: [GeoPoint] = []
        var skipped: [(coordinate: GeoPoint, kept: GeoPoint)] = []
        var pending: [GeoPoint] = []
        for centre in centres {
            // 0.03° of latitude is about 3.3 km, so a centre further away in
            // latitude cannot be within 3 km; the cheap test saves the trig.
            if let near = kept.first(where: { point in
                abs(point.latitude - centre.coordinate.latitude) <= 0.03
                    && point.distance(to: centre.coordinate) <= 3_000
            }) {
                skipped.append((centre.coordinate, near))
                continue
            }
            kept.append(centre.coordinate)
            if await geocodeCache.result(for: centre.coordinate) == nil {
                pending.append(centre.coordinate)
            }
        }

        await geocodeGate.plan(pending.count)
        for coordinate in pending {
            try Task.checkCancellation()
            _ = try await lookupGeocode(coordinate: coordinate, for: .placeName)
        }
        for (coordinate, source) in skipped {
            // A nearby centre already in the cache keeps its own result.
            guard await geocodeCache.result(for: coordinate) == nil,
                  let result = await geocodeCache.result(for: source) else { continue }
            await geocodeCache.insert(result, for: coordinate)
        }
    }

    /// The city names this pass could get. `failed` holds the clusters no
    /// lookup could answer (review flag, summary flag); `deferred` holds the
    /// ones the rate window left to `PlaceNameBackfill`. A deferred cluster is
    /// not a failure: the import just names it later, so its city keeps an
    /// empty name and the photos carry no retry reason.
    private func cityNames(for clusters: [PlaceCluster]) async throws -> (values: [String: ImportGeocodeResult], failed: Set<String>, deferred: Set<String>) {
        var values: [String: ImportGeocodeResult] = [:]
        var failed = Set<String>()
        var deferred = Set<String>()
        for cluster in clusters {
            try Task.checkCancellation()
            guard let center = cluster.center else { continue }
            if let cached = await geocodeCache.result(for: center) {
                values[cluster.id] = cached
                continue
            }
            do {
                if let result = try await lookupGeocode(coordinate: center, for: .placeName) {
                    values[cluster.id] = result
                } else if await geocodeGate.isDeferred {
                    deferred.insert(cluster.id)
                } else {
                    failed.insert(cluster.id)
                }
            } catch is CancellationError {
                throw CancellationError()
            }
        }
        return (values, failed, deferred)
    }

    private func clusterMap(_ clusters: [PlaceCluster]) -> [String: PlaceCluster] {
        clusters.reduce(into: [:]) { result, cluster in
            for stopID in cluster.stopIDs { result[stopID] = cluster }
        }
    }

    private func nearDuplicateIDs(in ordered: [ImportedMediaMetadata]) -> Set<String> {
        let groups = Dictionary(grouping: ordered) { item in
            "\(item.captureDate.timeIntervalSinceReferenceDate)|\(item.width)x\(item.height)"
        }
        return groups.values
            .filter { $0.count > 1 }
            .flatMap { $0.map(\.id) }
            .reduce(into: Set<String>()) { $0.insert($1) }
    }

    private func nearestPlaceSuggestion(
        for item: ImportedMediaMetadata,
        located: [ImportedMediaMetadata],
        spotByStop: [String: PlaceCluster]
    ) -> String? {
        guard item.latitude == nil || item.longitude == nil else { return nil }
        return Self.nearest(to: item, in: located).flatMap { spotByStop[$0.id]?.id }
    }

    /// The photo closest in time to `item` (the earlier one on a tie), by
    /// binary search in `sorted` (by capture date). Daily life is one group
    /// of thousands of photos, so a scan per photo would be quadratic.
    static func nearest(to item: ImportedMediaMetadata, in sorted: [ImportedMediaMetadata]) -> ImportedMediaMetadata? {
        var low = 0, high = sorted.count
        while low < high {
            let mid = (low + high) / 2
            if sorted[mid].captureDate < item.captureDate { low = mid + 1 } else { high = mid }
        }
        let candidates = [low - 1, low].filter { sorted.indices.contains($0) }
        return candidates
            .min { abs(sorted[$0].captureDate.timeIntervalSince(item.captureDate)) < abs(sorted[$1].captureDate.timeIntervalSince(item.captureDate)) }
            .map { sorted[$0] }
    }

    /// Folders are usually named after the trip; generic container folders
    /// such as Downloads or a camera's DCIM say nothing about it.
    static func undatedTripName(folderName: String?) -> String {
        let name = folderName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lowered = name.lowercased()
        let generic: Set<String> = [
            "downloads", "desktop", "documents", "pictures", "photos", "images", "dcim",
            "camera", "camera roll", "import", "imports", "export", "new folder", "untitled folder",
            "untitled", "no name", "eos_digital",
            "下载", "桌面", "文稿", "图片", "照片", "相册", "新建文件夹", "未命名文件夹"
        ]
        // DCF camera folders such as 100APPLE, 101MSDCF or 100_PANA, but not
        // trip names that start with a year such as 2025Rome.
        let isCameraFolder = lowered.range(of: #"^\d{3}(?:[a-z]{5}|_[a-z]{4})$"#, options: .regularExpression) != nil
        if name.isEmpty || generic.contains(lowered) || isCameraFolder {
            return String(localized: "Undated photos")
        }
        return name
    }

    private func stableID(prefix: String, ids: [String]) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in (prefix + "\u{0}" + ids.sorted().joined(separator: "\u{0}")).utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return "\(prefix)-\(String(hash, radix: 16))"
    }
}
