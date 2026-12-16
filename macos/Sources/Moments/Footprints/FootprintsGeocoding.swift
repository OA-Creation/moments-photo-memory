// not-high-risk: a cache of place names looked up online; lost, they are looked up again
import CoreLocation
import Foundation
import MomentsCore

protocol FootprintsGeocoder {
    /// The country and city at a point. Nil when the geocoder answered and
    /// knows no country there (open water, or land it has no name for).
    /// Throws when the request failed: no network, or the rate limit, which
    /// Apple's geocoder reports as the same network error.
    func reverseGeocode(coordinate: GeoPoint) async throws -> FootprintsGeocodeResult?
}

/// A geocoder on a Mac without a network: every request fails.
struct UnreachableFootprintsGeocoder: FootprintsGeocoder {
    func reverseGeocode(coordinate: GeoPoint) async throws -> FootprintsGeocodeResult? {
        throw URLError(.notConnectedToInternet)
    }
}

struct CoreLocationFootprintsGeocoder: FootprintsGeocoder {
    func reverseGeocode(coordinate: GeoPoint) async throws -> FootprintsGeocodeResult? {
        // A geocoder per request, so a cancelled or timed-out lookup really
        // stops: the async CLGeocoder API ignores task cancellation.
        let geocoder = CLGeocoder()
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        try Task.checkCancellation()
        let placemarks: [CLPlacemark]
        do {
            placemarks = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[CLPlacemark], Error>) in
                    geocoder.reverseGeocodeLocation(location) { placemarks, error in
                        if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: placemarks ?? []) }
                    }
                }
            } onCancel: {
                geocoder.cancelGeocode()
            }
        } catch CLError.geocodeFoundNoResult {
            return nil
        }
        guard let placemark = placemarks.first,
              let countryCode = placemark.isoCountryCode,
              let countryName = placemark.country else {
            return nil
        }
        return FootprintsGeocodeResult(
            countryCode: countryCode,
            countryName: countryName,
            cityName: FootprintsCityName.pick(
                countryCode: countryCode,
                administrativeArea: placemark.administrativeArea,
                locality: placemark.locality,
                subAdministrativeArea: placemark.subAdministrativeArea
            )
        )
    }
}

/// The city at the level a person means when saying "I have been to Chongqing":
/// one big city even when its suburbs come back as separate localities.
enum FootprintsCityName {
    /// Mainland China's four province-level municipalities: the geocoder names
    /// a district such as 万州区 in `locality`, the city in `administrativeArea`.
    private static let municipalities: Set<String> = [
        "beijing", "shanghai", "tianjin", "chongqing",
        "北京市", "上海市", "天津市", "重庆市"
    ]

    static func pick(
        countryCode: String?,
        administrativeArea: String?,
        locality: String?,
        subAdministrativeArea: String?
    ) -> String? {
        let country = countryCode?.uppercased()
        let administrativeArea = cleaned(administrativeArea)
        let locality = cleaned(locality)
        let subAdministrativeArea = cleaned(subAdministrativeArea)

        if country == "CN",
           let administrativeArea,
           municipalities.contains(administrativeArea.lowercased()) {
            return administrativeArea
        }
        // In China, Hong Kong, Macao and Taiwan the city is the locality; the
        // administrative area above it is the province or region. Elsewhere
        // the same order holds, with a commune sometimes named one level up.
        return locality ?? subAdministrativeArea ?? administrativeArea
    }

    private static func cleaned(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// What the visited lists already know, by place: the country and city of
/// each answer, kept for good, and the places the geocoder knew nothing
/// about, kept for `nothingFoundLifetime` and then asked again.
final class FootprintsGeocodeCache {
    /// How long a place the geocoder knew nothing about is left alone.
    static let nothingFoundLifetime: TimeInterval = 30 * 24 * 60 * 60

    private(set) var values: [String: FootprintsGeocodeResult]
    /// When the geocoder last knew nothing at each place, by key.
    private(set) var nothingFound: [String: Date]
    let fileURL: URL

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.liveFileURL()
        self.values = Self.read(from: self.fileURL)
        self.nothingFound = Self.readDates(from: Self.nothingFoundURL(next: self.fileURL))
    }

    func result(for coordinate: GeoPoint) -> FootprintsGeocodeResult? {
        values[Self.key(for: coordinate)] ?? values[Self.legacyKey(for: coordinate)]
    }

    func insert(_ result: FootprintsGeocodeResult, for coordinate: GeoPoint) {
        let key: String = Self.key(for: coordinate)
        values[key] = result
        nothingFound[key] = nil
        nothingFound[Self.legacyKey(for: coordinate)] = nil
    }

    /// True while the geocoder's "nothing here" for this place is recent.
    func knowsNothing(at coordinate: GeoPoint, now: Date) -> Bool {
        let date = nothingFound[Self.key(for: coordinate)] ?? nothingFound[Self.legacyKey(for: coordinate)]
        guard let date else { return false }
        return now.timeIntervalSince(date) < Self.nothingFoundLifetime
    }

    func insertNothingFound(for coordinate: GeoPoint, at date: Date) {
        nothingFound[Self.key(for: coordinate)] = date
    }

    func save() throws {
        TestDataIsolationGuard.assertSafeFileURL(fileURL, purpose: "FootprintsGeocodeCache")
        let parent = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try JSONEncoder().encode(values).write(to: fileURL, options: .atomic)
        try JSONEncoder().encode(nothingFound).write(to: Self.nothingFoundURL(next: fileURL), options: .atomic)
    }

    static func defaultFileURL() -> URL {
        MomentsPersistence.appDataFolder
            .appending(path: "footprints-geocoding.json")
    }

    static func liveFileURL() -> URL {
        #if DEBUG
        if TestDataIsolationGuard.isTestProcess {
            return TestDataIsolationGuard.testTempURL("Moments-TestFootprintsGeocode.json", isDirectory: false)
        }
        #endif
        return defaultFileURL()
    }

    /// The places the geocoder knew nothing about, in a file next to the
    /// answers, so the answers' file keeps the shape it always had.
    static func nothingFoundURL(next fileURL: URL) -> URL {
        let name: String = fileURL.deletingPathExtension().lastPathComponent + "-nothing-found.json"
        return fileURL.deletingLastPathComponent().appending(path: name)
    }

    /// Rounded to 0.02° (about 2.2 km): fine enough to keep border cities
    /// (Shenzhen/Hong Kong, Ceuta/Fnideq, Gibraltar/La Línea, Singapore/JB)
    /// in separate country buckets while still sharing cache hits within a
    /// neighbourhood.
    static func key(for coordinate: GeoPoint) -> String {
        let step = 0.02
        let lat = (coordinate.latitude / step).rounded() * step
        let lon = (coordinate.longitude / step).rounded() * step
        return String(
            format: "%.2f,%.2f",
            locale: Locale(identifier: "en_US_POSIX"),
            lat == 0 ? 0 : lat,
            lon == 0 ? 0 : lon
        )
    }

    /// Legacy 0.1° (~11 km) bucket key kept read-only so existing on-disk
    /// caches stay warm until refreshed at 0.02° precision.
    static func legacyKey(for coordinate: GeoPoint) -> String {
        String(
            format: "%.1f,%.1f",
            locale: Locale(identifier: "en_US_POSIX"),
            coordinate.latitude,
            coordinate.longitude
        )
    }

    /// The answers on disk. Entries without a country are dropped: they are
    /// the "open ocean" that earlier versions kept for good, and those
    /// places are asked again, at their photos.
    private static func read(from url: URL) -> [String: FootprintsGeocodeResult] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: FootprintsGeocodeResult].self, from: data) else {
            return [:]
        }
        return decoded.filter { (_, result: FootprintsGeocodeResult) in result.countryCode != nil }
    }

    private static func readDates(from url: URL) -> [String: Date] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: Date].self, from: data) else {
            return [:]
        }
        return decoded
    }
}

struct FootprintsGeocodeBatch: Equatable {
    let results: [String: FootprintsGeocodeResult]
    /// Places the geocoder knew nothing about at any of their photos, now or
    /// within `FootprintsGeocodeCache.nothingFoundLifetime`.
    let nothingFound: Set<String>
    /// What the map built into the app says about the places the geocoder
    /// could not name: those in `nothingFound`, and those left unasked
    /// when the run stopped early (the Mac offline, or the geocoder failing
    /// again and again). An empty place: the map knows nothing there
    /// either. Never cached; the geocoder is asked again next time.
    var offline: [String: OfflinePlace] = [:]
    /// The Mac was offline before every place was asked.
    let didEncounterError: Bool
}

private enum FootprintsGeocodingError: Error {
    case timeout
}

/// Names the visited lists' places: from the cache, else by asking the
/// geocoder at the places' own photos (`VisitedPlaceNaming`), through the
/// pace every place lookup in the app shares, so the map and an import
/// together stay under the geocoder's limit. A refused request waits a
/// minute and asks again; an offline Mac stops the run, and so do five
/// refusals in a row (the geocoder is down). What the geocoder cannot
/// name, or never got to, the map built into the app names at the same
/// photos (`OfflinePlaces`), on the device. An actor: the map starts a new
/// run while a cancelled one may still be finishing, and both use the
/// cache.
actor FootprintsGeocodeResolver {
    private let geocoder: any FootprintsGeocoder
    private let cache: FootprintsGeocodeCache
    private let pace: () async -> Void
    private let isOnline: () async -> Bool
    private let offlinePlaces: () -> OfflinePlaces?
    private let retryDelay: Duration
    private let requestTimeout: TimeInterval
    private let now: () -> Date
    /// Cached entries that were looked up again for a missing city name. Kept
    /// here so a place whose geocoder returns no city is asked only once.
    private var refreshedCityNameKeys: Set<String> = []

    init(
        geocoder: any FootprintsGeocoder,
        cache: FootprintsGeocodeCache,
        pace: @escaping () async -> Void = { await ImportGeocodePacer.shared.wait() },
        isOnline: @escaping () async -> Bool = { @MainActor in NetworkStatus.shared.isOnline },
        offlinePlaces: @escaping () -> OfflinePlaces? = { OfflinePlaces.shipped },
        retryDelay: Duration = .seconds(60),
        requestTimeout: TimeInterval = 10,
        now: @escaping () -> Date = { Date() }
    ) {
        self.geocoder = geocoder
        self.cache = cache
        self.pace = pace
        self.isOnline = isOnline
        self.offlinePlaces = offlinePlaces
        self.retryDelay = retryDelay
        self.requestTimeout = max(0, requestTimeout)
        self.now = now
    }

    init() {
        self.init(
            geocoder: CoreLocationFootprintsGeocoder(),
            cache: FootprintsGeocodeCache()
        )
    }

    /// The map's resolver. UI tests launched with
    /// `-MomentsUITestPlacesOffline` get one on an offline Mac: every lookup
    /// fails, nothing is cached, and the lists show what the built-in map
    /// names.
    static func forThisLaunch(arguments: [String] = ProcessInfo.processInfo.arguments) -> FootprintsGeocodeResolver {
        guard arguments.contains("-MomentsUITestPlacesOffline") else { return FootprintsGeocodeResolver() }
        let cache: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("MomentsUITestPlacesOffline-\(UUID().uuidString).json")
        return FootprintsGeocodeResolver(
            geocoder: UnreachableFootprintsGeocoder(),
            cache: FootprintsGeocodeCache(fileURL: cache),
            isOnline: { false }
        )
    }

    /// `probes` are the points to ask at for each cluster, by id
    /// (`PlaceProbes`); a cluster without any is asked at its centre.
    /// `progress` gets the batch so far after every place that was asked.
    func resolve(
        clusters: [PlaceCluster],
        probes: [String: [GeoPoint]] = [:],
        progress: (@MainActor (FootprintsGeocodeBatch) -> Void)? = nil
    ) async -> FootprintsGeocodeBatch {
        var results: [String: FootprintsGeocodeResult] = [:]
        var nothingFound: Set<String> = []
        var offline: [String: OfflinePlace] = [:]
        var toAsk: [VisitedPlaceNaming<FootprintsGeocodeResult>.Place] = []
        var centres: [String: GeoPoint] = [:]
        var refreshedKeys: [String: String] = [:]
        let today: Date = now()
        let offlinePlaces = self.offlinePlaces
        /// The built-in map's answer at a place's photos; read only when
        /// some place needs it.
        func offlinePlace(at points: [GeoPoint]) -> OfflinePlace? {
            guard let places = offlinePlaces() else { return nil }
            return places.place(atAny: points) ?? OfflinePlace(countryCode: nil, town: nil)
        }

        for cluster in clusters {
            guard let center = cluster.center else { continue }
            let key: String = FootprintsGeocodeCache.key(for: center)
            let points: [GeoPoint] = probes[cluster.id].flatMap { $0.isEmpty ? nil : $0 } ?? [center]
            if let cached = cache.result(for: center) {
                // Old cache entries have a country but no city. Look those up
                // once more, keeping the country meanwhile.
                results[cluster.id] = cached
                guard cached.cityName == nil, !refreshedCityNameKeys.contains(key) else { continue }
                refreshedCityNameKeys.insert(key)
                refreshedKeys[cluster.id] = key
            } else if cache.knowsNothing(at: center, now: today) {
                nothingFound.insert(cluster.id)
                offline[cluster.id] = offlinePlace(at: points)
                continue
            }
            centres[cluster.id] = center
            toAsk.append(.init(id: cluster.id, probes: points))
        }

        let geocoder = self.geocoder
        let timeout: TimeInterval = requestTimeout
        let retryDelay: Duration = self.retryDelay
        let naming = VisitedPlaceNaming<FootprintsGeocodeResult>(
            ask: { (point: GeoPoint) in
                guard let result = try await Self.reverseGeocode(point, with: geocoder, timeout: timeout) else {
                    return .nothingHere
                }
                return .named(result)
            },
            pace: pace,
            isOnline: isOnline,
            waitAfterFailure: {
                do {
                    try await Task.sleep(for: retryDelay)
                    return true
                } catch {
                    return false
                }
            }
        )
        var answered: Set<String> = []
        // The report uses `self`, so it runs on the actor wherever the
        // naming run calls it from: a run the map cancelled may still be
        // reporting while the next one reads the cache.
        let ending = await naming.run(toAsk) { (place, outcome) in
            guard let center = centres[place.id] else { return }
            answered.insert(place.id)
            switch outcome {
            case .named(let result, _):
                self.remember(result, at: center)
                results[place.id] = result
            case .nothingFound:
                // A place that already has its country keeps it when the
                // second look for its city finds nothing.
                guard results[place.id] == nil else { break }
                self.rememberNothingFound(at: center)
                nothingFound.insert(place.id)
                offline[place.id] = offlinePlace(at: place.probes)
            }
            if let progress {
                let batch = FootprintsGeocodeBatch(results: results, nothingFound: nothingFound, offline: offline, didEncounterError: false)
                await progress(batch)
            }
        }
        // A place cut off before its city name came back (offline, or the
        // map moved on) is asked again on the next run.
        for (clusterID, key) in refreshedKeys where !answered.contains(clusterID) {
            refreshedCityNameKeys.remove(key)
        }
        // Offline, or the geocoder down: what it never got to, the built-in
        // map names, until the next run asks again.
        if ending == .offline || ending == .gaveUp {
            let left: [VisitedPlaceNaming<FootprintsGeocodeResult>.Place] = toAsk.filter { (place) in
                !answered.contains(place.id) && results[place.id] == nil
            }
            for place in left {
                offline[place.id] = offlinePlace(at: place.probes)
            }
            if ending == .gaveUp {
                MomentsLog.notice(.app, "visited-places-geocoder-gave-up", count: left.count)
            }
        }
        return FootprintsGeocodeBatch(results: results, nothingFound: nothingFound, offline: offline, didEncounterError: ending == .offline)
    }

    /// Every change to the cache is made here, on the actor.
    private func remember(_ result: FootprintsGeocodeResult, at center: GeoPoint) {
        cache.insert(result, for: center)
        try? cache.save()
    }

    private func rememberNothingFound(at center: GeoPoint) {
        cache.insertNothingFound(for: center, at: now())
        try? cache.save()
    }

    private static func reverseGeocode(
        _ coordinate: GeoPoint,
        with geocoder: any FootprintsGeocoder,
        timeout: TimeInterval
    ) async throws -> FootprintsGeocodeResult? {
        guard timeout > 0 else {
            return try await geocoder.reverseGeocode(coordinate: coordinate)
        }
        return try await withThrowingTaskGroup(of: FootprintsGeocodeResult?.self) { group in
            group.addTask {
                try await geocoder.reverseGeocode(coordinate: coordinate)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw FootprintsGeocodingError.timeout
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
}
