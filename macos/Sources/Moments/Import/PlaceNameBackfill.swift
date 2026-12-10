import Foundation
import MomentsCore
import SwiftData

/// Names cities the import left unnamed because the rate window had no room
/// or the geocoder failed. The work list comes from the store (cities with an
/// empty name), so a run that is cancelled or quits picks up where it stopped
/// on the next launch. Lookups go through the shared pacer, so the backfill and
/// any import together stay under CLGeocoder's rate limit.
struct PlaceNameBackfill: Sendable {
    let geocoder: any ImportGeocoder
    let geocodeCache: ImportGeocodeCache
    /// Waits until one lookup may start; the default draws on the pacer shared
    /// with imports, so both together stay under the rate limit. Tests pass an
    /// empty closure.
    var pace: @Sendable () async -> Void = { await ImportGeocodePacer.shared.wait() }
    var timeout: Duration = .seconds(10)
    var maxConsecutiveFailures = 3
    /// Longest stretch of named cities held in memory before a save. Each save
    /// rebuilds the pages that read places, so saving every city made a long
    /// run move the store revision once per city.
    var saveInterval: Duration = .seconds(10)
    /// The time a save decision compares against. Tests pass a clock they
    /// advance themselves instead of waiting for real time.
    var clock: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    /// Review item 15 (`ImportZoneFromBuiltInMap`): a photo whose zone becomes
    /// Apple's also loses its "time zone unknown" review reason. Off with the
    /// switch, as before.
    var clearsZoneReviews: Bool = ImportZoneFromBuiltInMap.isOn

    /// Returns how many cities were named. Stops early after repeated
    /// failures; the rest stay unnamed for the next run.
    @discardableResult
    func run(container: ModelContainer) async throws -> Int {
        let context = ModelContext(container)
        let cityKind = PlaceKind.city.rawValue
        let pending = try context.fetch(FetchDescriptor<Place>(
            predicate: #Predicate { $0.kindRaw == cityKind && $0.name == "" && $0.latitude != nil && $0.longitude != nil },
            sortBy: [SortDescriptor(\.id)]
        ))
        do {
            let named = pending.isEmpty ? 0 : try await name(pending, context: context)
            // After the cities: an area Set Location made under a city that
            // already had its name, which the city pass never reaches. Not
            // when the city pass stopped early: the geocoder is not answering.
            if named == pending.count {
                try await nameManualAreas(context: context)
            }
            await geocodeCache.persist()
            return named
        } catch {
            await geocodeCache.persist()
            throw error
        }
    }

    private func name(_ pending: [Place], context: ModelContext) async throws -> Int {
        var named = 0
        var failures = 0
        let runStart: ContinuousClock.Instant = clock()
        var lastSave: ContinuousClock.Instant = runStart
        // Answers already known, by coordinate: a city within 3 km of one
        // reuses it instead of asking the geocoder, as the import does for
        // centres within 3 km. Cities of many trips and imports sit in the same
        // town, and each lookup costs over a second of the rate limit. Only
        // answers that name a city are shared: one place near open water says
        // nothing about the coast beside it.
        var nearby = NearbyLookupAnswers<ImportGeocodeResult>(radiusMeters: Self.sharedAnswerRadiusMeters)
        for entry in await geocodeCache.entries() where entry.result.city != nil {
            nearby.insert(entry.result, at: entry.point)
        }
        // Names arrive in batches: a save happens once every `saveInterval`, and
        // before the trip pass reads the store through its own context. A quit
        // therefore loses the names of the current batch (about `saveInterval`
        // plus any lookup waits); the geocode cache is persisted only when a
        // run ends, so the next run looks those cities up again.
        do {
            for city in pending {
                try Task.checkCancellation()
                if clock() - lastSave >= saveInterval {
                    try save(context)
                    lastSave = clock()
                }
                guard let latitude = city.latitude, let longitude = city.longitude else { continue }
                let coordinate = GeoPoint(latitude: latitude, longitude: longitude)
                var result = await geocodeCache.result(for: coordinate)
                if result == nil, let shared = nearby.value(near: coordinate) {
                    result = shared
                    await geocodeCache.insert(shared, for: coordinate)
                }
                if result == nil {
                    await pace()
                    // A cancelled wait must end the run, not send a lookup that
                    // then records a failure against the failure stop.
                    try Task.checkCancellation()
                    let geocoder = self.geocoder
                    do {
                        result = try await ImportGeocodeGate.firstResult(within: timeout) {
                            try await geocoder.reverseGeocode(coordinate: coordinate)
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        result = nil
                    }
                    guard let result else {
                        failures += 1
                        if failures >= maxConsecutiveFailures { break }
                        continue
                    }
                    failures = 0
                    await geocodeCache.insert(result, for: coordinate)
                    if result.city != nil { nearby.insert(result, at: coordinate) }
                }
                guard let result else { continue }
                apply(result, to: city)
                clearRetryFlags(under: city)
                repairZones(under: city, named: result, at: coordinate)
                named += 1
                // Trips seen so far get their place names as they arrive, but
                // only once every city they touch is named (see
                // `TripNameBackfill`). It reads through its own context, so the
                // names it must see are saved first.
                if named.isMultiple(of: 10) {
                    try save(context)
                    lastSave = clock()
                    _ = try await TripNameBackfill(geocoder: geocoder, geocodeCache: geocodeCache, pace: pace)
                        .run(container: context.container, onlyFullyNamed: true)
                }
            }
        } catch is CancellationError {
            // Whatever was applied is still in memory; write it before leaving
            // so a cancelled run keeps the names it already looked up.
            if context.hasChanges { context.saveOrReport() }
            throw CancellationError()
        } catch {
            if context.hasChanges { context.saveOrReport() }
            throw error
        }
        // The last batch, the `break` after repeated failures and the run that
        // named nothing all end here.
        try save(context)
        return named
    }

    /// How close an unnamed city must be to a known answer to share it; the
    /// import's own rule for centres in one town.
    static let sharedAnswerRadiusMeters: Double = 3_000

    /// Writes the applied names, and only when there is something to write: an
    /// unchanged context tallies as a save in the page probes.
    private func save(_ context: ModelContext) throws {
        guard context.hasChanges else { return }
        try context.save()
    }

    /// Areas that Set Location made under a city that already has its name.
    /// The city pass names a city's areas with the city, so it never reaches
    /// these; each is looked up at its own coordinate instead. Only places
    /// Set Location made, so nothing the import made changes.
    private static func unnamedManualAreas(in context: ModelContext) throws -> [Place] {
        let areaKind = PlaceKind.area.rawValue
        let descriptor = FetchDescriptor<Place>(
            predicate: #Predicate { $0.kindRaw == areaKind && $0.name == "" && $0.latitude != nil && $0.longitude != nil },
            sortBy: [SortDescriptor(\.id)]
        )
        return try context.fetch(descriptor).filter { area in
            guard area.id.hasPrefix(ManualLocationEditing.placeIDPrefix), let city = area.parent else { return false }
            return !city.name.isEmpty
        }
    }

    private func nameManualAreas(context: ModelContext) async throws {
        let pending = try Self.unnamedManualAreas(in: context)
        guard !pending.isEmpty else { return }
        var failures = 0
        do {
            for area in pending {
                try Task.checkCancellation()
                guard let latitude = area.latitude, let longitude = area.longitude else { continue }
                let coordinate = GeoPoint(latitude: latitude, longitude: longitude)
                var result = await geocodeCache.result(for: coordinate)
                if result == nil {
                    await pace()
                    try Task.checkCancellation()
                    let geocoder = self.geocoder
                    do {
                        result = try await ImportGeocodeGate.firstResult(within: timeout) {
                            try await geocoder.reverseGeocode(coordinate: coordinate)
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        result = nil
                    }
                    guard let found = result else {
                        failures += 1
                        if failures >= maxConsecutiveFailures { break }
                        continue
                    }
                    failures = 0
                    await geocodeCache.insert(found, for: coordinate)
                }
                guard let result else { continue }
                // As the import names an area: its area, else the placeholder.
                area.name = result.area ?? String(localized: "Unknown area")
            }
        } catch {
            try? save(context)
            throw error
        }
        try save(context)
    }

    /// True while an area Set Location made still waits for its name.
    static func hasUnnamedManualAreas(in container: ModelContainer) throws -> Bool {
        try !unnamedManualAreas(in: ModelContext(container)).isEmpty
    }

    /// True while the store still holds cities without a name, so a run that
    /// stopped early has work left for the scheduler's retry.
    static func hasUnnamedCities(in container: ModelContainer) throws -> Bool {
        let context = ModelContext(container)
        let cityKind = PlaceKind.city.rawValue
        let descriptor = FetchDescriptor<Place>(
            predicate: #Predicate { $0.kindRaw == cityKind && $0.name == "" && $0.latitude != nil && $0.longitude != nil }
        )
        return try context.fetchCount(descriptor) > 0
    }

    private func apply(_ result: ImportGeocodeResult, to city: Place) {
        city.name = result.city ?? String(localized: "Unknown city")
        for area in city.children where area.kind == .area && area.name.isEmpty {
            area.name = result.area ?? String(localized: "Unknown area")
        }
    }

    /// Photos in a city that just got its name no longer need a place retry.
    private func clearRetryFlags(under city: Place) {
        let retry = ImportReviewReason.geocodingRetry.rawValue
        for item in items(under: city) {
            guard let raw = item.importReviewReasonsRaw, raw.contains(retry) else { continue }
            let reasons = raw
                .split(separator: ",")
                .map(String.init)
                .filter { $0 != retry }
            item.importReviewReasonsRaw = reasons.joined(separator: ",")
            if reasons.isEmpty, item.reviewDecisionRaw == ImportReviewDecision.pending.rawValue {
                item.reviewDecisionRaw = ImportReviewDecision.accepted.rawValue
            }
        }
    }

    /// Takes the "time zone unknown" reason off a photo whose zone is now
    /// certain; one left with nothing to review that was waiting for review
    /// is accepted, as `clearRetryFlags` does.
    private static func clearZoneReview(on item: MediaItem) {
        let unknown = ImportReviewReason.timeZoneUnknown.rawValue
        guard let raw = item.importReviewReasonsRaw else { return }
        let reasons: [String] = raw.split(separator: ",").map(String.init)
        guard reasons.contains(unknown) else { return }
        let rest: [String] = reasons.filter { $0 != unknown }
        item.importReviewReasonsRaw = rest.joined(separator: ",")
        if rest.isEmpty, item.reviewDecisionRaw == ImportReviewDecision.pending.rawValue {
            item.reviewDecisionRaw = ImportReviewDecision.accepted.rawValue
        }
    }

    /// Photos under a city whose zone the import could only guess because the
    /// city was still unnamed got the device zone (with `ImportZoneFromBuiltInMap`
    /// on, the built-in map's) and `.zoneUnknown`. Now that the city has a
    /// name (and usually its zone), they get the real one: the
    /// zone identifier, the day key in that zone and, for a folder photo whose
    /// EXIF wall-clock time was read in the wrong zone, the capture date
    /// resolved again from that wall-clock value. A city the lookup answered
    /// without a zone is open sea: its photos get the nautical zone of its
    /// longitude instead of this Mac's zone, and stay marked as a guess. A
    /// trip whose photos moved in time gets its start and end again.
    private func repairZones(under city: Place, named result: ImportGeocodeResult, at coordinate: GeoPoint) {
        let identifier: String
        let isGuess: Bool
        if let found = result.timeZoneIdentifier {
            identifier = found
            isGuess = false
        } else {
            identifier = NauticalTimeZone.identifier(longitude: coordinate.longitude)
            isGuess = true
        }
        guard let zone = TimeZone(identifier: identifier) else { return }
        var tripsBefore: [String: (trip: Trip, photos: (first: Date, last: Date)?)] = [:]
        for item in items(under: city) where item.timeConfidence == .zoneUnknown {
            // A date the person corrected themselves is never touched.
            guard item.userCorrectedCaptureDateUTC == nil else { continue }
            if let wallClock = item.captureDateHintUTC {
                let resolved = ImportOrganizer.resolveWallClockDate(wallClock, in: zone)
                if resolved != item.captureDate, let trip = item.trip, tripsBefore[trip.id] == nil {
                    tripsBefore[trip.id] = (trip, Self.photoDates(of: trip))
                }
                item.captureDate = resolved
                item.originalCaptureDateUTC = resolved
            }
            item.timeZoneIdentifier = identifier
            if let date = item.captureDate {
                item.localDayKey = Self.localDayKey(for: date, in: zone)
            }
            if !isGuess {
                item.timeConfidenceRaw = ImportTimeConfidence.exact.rawValue
                if clearsZoneReviews { Self.clearZoneReview(on: item) }
            }
        }
        for (trip, before) in tripsBefore.values {
            let bounds = TripDateRefresh.bounds(
                start: trip.startDate,
                end: trip.endDate,
                oldPhotos: before,
                newPhotos: Self.photoDates(of: trip)
            )
            guard bounds.start != trip.startDate || bounds.end != trip.endDate else { continue }
            trip.startDate = bounds.start
            trip.endDate = bounds.end
            trip.updatedAt = .now
        }
    }

    /// The earliest and latest capture date among the trip's photos outside
    /// Recently Deleted, the dates a trip's start and end come from.
    private static func photoDates(of trip: Trip) -> (first: Date, last: Date)? {
        let dates = trip.items.filter { $0.deletedAt == nil }.compactMap(\.effectiveCaptureDate)
        guard let first = dates.min(), let last = dates.max() else { return nil }
        return (first, last)
    }

    /// The `yyyy-MM-dd` day a moment falls on in `zone`, through the same
    /// function the import uses, so a repaired day key matches a fresh import.
    private static func localDayKey(for date: Date, in zone: TimeZone) -> String {
        ImportOrganizer.localDayKey(for: date, in: zone)
    }

    /// The city itself and every area and spot under it.
    private func items(under place: Place) -> [MediaItem] {
        var places = [place]
        var items: [MediaItem] = []
        while let place = places.popLast() {
            items.append(contentsOf: place.items)
            places.append(contentsOf: place.children)
        }
        return items
    }
}

/// Runs at most one backfill at a time, in the background, and only while no
/// import runs, so the two don't compete for the geocoder's rate limit. A run
/// that stops early with cities still unnamed is retried after a growing
/// delay, so a long offline stretch costs a few tries instead of the rest of
/// the app session.
@MainActor
final class PlaceNameBackfillScheduler {
    static let shared = PlaceNameBackfillScheduler()

    /// The first wait after a run that stopped early; doubles up to
    /// `maximumRetryDelay` while runs keep failing, and resets as soon as a
    /// run names a city.
    static let firstRetryDelay: Duration = .seconds(120)
    static let maximumRetryDelay: Duration = .seconds(1_800)

    private var task: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var retryDelay: Duration = PlaceNameBackfillScheduler.firstRetryDelay

    /// True while a backfill run is under way (not while a retry waits).
    var isRunning: Bool { task != nil }
    private var generation = 0
    private var activeImports = 0
    private var container: ModelContainer?
    var makeBackfill: () -> PlaceNameBackfill = {
        PlaceNameBackfill(
            geocoder: CoreLocationImportGeocoder(),
            geocodeCache: ImportGeocodeCache(fileURL: ImportGeocodeCache.defaultFileURL)
        )
    }

    func start(container: ModelContainer) {
        self.container = container
        guard task == nil, activeImports == 0 else { return }
        #if DEBUG
        // Unit tests drive PlaceNameBackfill directly and must not reach the network.
        if UnitTestHostDelegate.isUnitTestHost { return }
        #endif
        retryTask?.cancel()
        retryTask = nil
        retryDelay = Self.firstRetryDelay
        runNow(container: container)
    }

    func beginImport() {
        activeImports += 1
        task?.cancel()
        task = nil
        retryTask?.cancel()
        retryTask = nil
    }

    /// Restarts the backfill once the last running import ends, whatever
    /// its outcome, and drops a pending retry: the new run starts at once.
    func endImport() {
        activeImports = max(0, activeImports - 1)
        if let container { start(container: container) }
    }

    private func runNow(container: ModelContainer) {
        generation += 1
        let current = generation
        let backfill = makeBackfill()
        task = Task.detached(priority: .utility) { [weak self] in
            let named = (try? await backfill.run(container: container)) ?? 0
            // Whether any city still has no name, computed before the trip pass
            // (it can name cities itself and must not change the answer).
            let cancelled = Task.isCancelled
            let remaining = !cancelled && ((try? PlaceNameBackfill.hasUnnamedCities(in: container)) ?? false)
            let areasRemaining = !cancelled && ((try? PlaceNameBackfill.hasUnnamedManualAreas(in: container)) ?? false)
            // Then trips still named by date only get their places in the name.
            // The final pass waits too (the T1d fix): a trip renamed while only
            // some of its cities have names keeps that partial name forever,
            // because only placeless default names are renamed again.
            if !cancelled {
                _ = try? await TripNameBackfill(geocoder: backfill.geocoder, geocodeCache: backfill.geocodeCache)
                    .run(container: container, onlyFullyNamed: remaining)
            }
            await self?.finished(current, named: named, retryNeeded: remaining || areasRemaining)
        }
    }

    private func finished(_ finishedGeneration: Int, named: Int, retryNeeded: Bool) {
        // A paused run may finish after a newer one started.
        guard finishedGeneration == generation else { return }
        task = nil
        if named > 0 { retryDelay = Self.firstRetryDelay }
        // Offline runs stop after three failures. Cities stay unnamed for as
        // long as it lasts, so try again later instead of giving up until the
        // next import or launch.
        guard retryNeeded, activeImports == 0, let container else { return }
        scheduleRetry(container: container)
    }

    private func scheduleRetry(container: ModelContainer) {
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, Self.maximumRetryDelay)
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.retryNow()
        }
    }

    private func retryNow() {
        retryTask = nil
        guard task == nil, activeImports == 0, let container else { return }
        runNow(container: container)
    }
}
