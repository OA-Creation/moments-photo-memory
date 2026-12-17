import Foundation
import MomentsCore
#if canImport(CoreLocation)
import CoreLocation
#endif
#if canImport(WeatherKit)
import WeatherKit
#endif

/// Network boundary for historical daily weather lookups.
///
/// Accepts ONLY a `WeatherRequest` (0.1-degree coarse coordinate + UTC calendar
/// day bounds) so exact GPS, EXIF, names, and photo content cannot cross into
/// the weather provider.
protocol WeatherFetching: Sendable {
    func fetchDayWeather(for request: WeatherRequest) async throws -> DayWeatherSnapshot?
}

/// Live Apple WeatherKit fetcher using only the pre-truncated `WeatherRequest`.
struct AppleWeatherKitFetcher: WeatherFetching {
    func fetchDayWeather(for request: WeatherRequest) async throws -> DayWeatherSnapshot? {
        #if DEBUG
        if TestDataIsolationGuard.isTestProcess {
            return nil
        }
        #endif
        #if canImport(WeatherKit) && canImport(CoreLocation)
        let coarseLocation = CLLocation(
            latitude: request.key.coordinate.latitude,
            longitude: request.key.coordinate.longitude
        )
        let forecast = try await WeatherService.shared.weather(
            for: coarseLocation,
            including: .daily(startDate: request.startDate, endDate: request.endDate)
        )
        // Resolve the queried location's local time zone strictly on-device so
        // WeatherKit's location-local DayWeather.date matches request.key.dayKey
        // across UTC-12..UTC+14. Never fall back to forecast.first.
        let point = GeoPoint(
            latitude: request.key.coordinate.latitude,
            longitude: request.key.coordinate.longitude
        )
        let locationTimeZone = OfflinePlaces.shipped?.timeZone(at: point)
            ?? request.key.coordinate.nauticalTimeZone
        guard let day = request.key.selectMatchingDay(
            from: Array(forecast),
            date: \.date,
            in: locationTimeZone
        ) else {
            return nil
        }
        return DayWeatherSnapshot(
            key: request.key,
            conditionKind: WeatherConditionKind(appleConditionRawValue: day.condition.rawValue),
            symbolName: day.symbolName,
            highCelsius: day.highTemperature.converted(to: .celsius).value,
            lowCelsius: day.lowTemperature.converted(to: .celsius).value
        )
        #else
        return nil
        #endif
    }
}

/// On-demand historical weather lookup coordinator backed by `WeatherCache`.
///
/// Invariants:
/// - When `isEnabled()` is `false`, returns `nil` immediately with zero network calls.
/// - Cache hits return immediately and never refetch.
/// - Concurrent callers for the same `(dayKey, ~10 km grid)` coalesce into one fetch.
/// - Network, entitlement, or unmatched-day outcomes degrade quietly to `nil` without caching.
final class WeatherKitService: @unchecked Sendable {
    static let shared = WeatherKitService()

    private let fetcher: any WeatherFetching
    private let cache: WeatherCache
    private let isEnabled: @Sendable () -> Bool
    private let notificationCenter: NotificationCenter
    private let lock = NSLock()
    private var inFlight: [WeatherQueryKey: Task<DayWeatherSnapshot?, Never>] = [:]
    private var settingsObserver: NSObjectProtocol?

    var isFeatureEnabled: Bool {
        isEnabled()
    }

    init(
        fetcher: any WeatherFetching = AppleWeatherKitFetcher(),
        cache: WeatherCache = .shared,
        isEnabled: @escaping @Sendable () -> Bool = { WeatherSettings.isEnabled() },
        notificationCenter: NotificationCenter = .default
    ) {
        self.fetcher = fetcher
        self.cache = cache
        self.isEnabled = isEnabled
        self.notificationCenter = notificationCenter
        self.settingsObserver = notificationCenter.addObserver(
            forName: .weatherSettingsDidChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self, !self.isEnabled() else { return }
            self.cancelAllInFlight()
        }
    }

    deinit {
        if let settingsObserver {
            notificationCenter.removeObserver(settingsObserver)
        }
    }

    /// Cancels all in-flight weather lookups immediately (for example when the
    /// user switches Weather off in Settings mid-fetch).
    func cancelAllInFlight() {
        let tasksToCancel: [Task<DayWeatherSnapshot?, Never>] = {
            lock.lock()
            defer { lock.unlock() }
            let tasks = Array(inFlight.values)
            inFlight.removeAll()
            return tasks
        }()
        for task in tasksToCancel {
            task.cancel()
        }
    }

    /// Synchronous cache lookup for zero-flicker rendering when already cached.
    /// Returns `nil` whenever the weather feature flag is off.
    func cachedWeather(for request: WeatherRequest) -> DayWeatherSnapshot? {
        guard isEnabled() else { return nil }
        return cache.snapshot(for: request.key)
    }

    /// Lazily resolves historical weather for a single photo's day and ~10 km grid.
    func weather(for request: WeatherRequest) async -> DayWeatherSnapshot? {
        guard isEnabled() else { return nil }
        if let hit = cache.snapshot(for: request.key) {
            return hit
        }

        enum LookupAction {
            case disabled
            case cached(DayWeatherSnapshot)
            case awaitTask(Task<DayWeatherSnapshot?, Never>)
        }

        let action: LookupAction = {
            lock.lock()
            defer { lock.unlock() }
            guard isEnabled() else { return .disabled }
            if let hit = cache.snapshot(for: request.key) {
                return .cached(hit)
            }
            if let existing = inFlight[request.key] {
                return .awaitTask(existing)
            }
            let created = Task<DayWeatherSnapshot?, Never> { [fetcher, cache, isEnabled] in
                guard !Task.isCancelled, isEnabled() else { return nil }
                do {
                    guard let snapshot = try await fetcher.fetchDayWeather(for: request) else {
                        return nil
                    }
                    guard !Task.isCancelled, isEnabled() else { return nil }
                    cache.store(snapshot)
                    return snapshot
                } catch {
                    if !(error is CancellationError) && !Task.isCancelled && isEnabled() {
                        MomentsLog.error(.app, "weather-fetch-failed", error: error)
                    }
                    return nil
                }
            }
            inFlight[request.key] = created
            return .awaitTask(created)
        }()

        switch action {
        case .disabled:
            return nil
        case .cached(let hit):
            guard isEnabled() else { return nil }
            return hit
        case .awaitTask(let task):
            let result = await task.value
            lock.lock()
            if inFlight[request.key] == task {
                inFlight.removeValue(forKey: request.key)
            }
            lock.unlock()
            guard !Task.isCancelled, isEnabled() else { return nil }
            return result
        }
    }
}
