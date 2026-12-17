import Foundation
import MomentsCore
import XCTest
@testable import Moments

private final class FakeWeatherFetcher: WeatherFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [WeatherRequest] = []
    var handler: @Sendable (WeatherRequest) async throws -> DayWeatherSnapshot?

    init(handler: @escaping @Sendable (WeatherRequest) async throws -> DayWeatherSnapshot?) {
        self.handler = handler
    }

    var requests: [WeatherRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _requests.count
    }

    func fetchDayWeather(for request: WeatherRequest) async throws -> DayWeatherSnapshot? {
        lock.lock()
        _requests.append(request)
        lock.unlock()
        return try await handler(request)
    }
}

final class WeatherServiceTests: XCTestCase {
    private var tempDir: URL!
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appending(path: "MomentsWeatherTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defaultsSuiteName = "com.momentsphotomemory.Moments.tests.weather.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuiteName))
        defaults.removePersistentDomain(forName: defaultsSuiteName)
    }

    override func tearDownWithError() throws {
        if let suite = defaultsSuiteName {
            defaults?.removePersistentDomain(forName: suite)
        }
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    func testFeatureFlagDefaultsOnAndKillSwitchDisables() {
        XCTAssertTrue(WeatherSettings.defaultEnabled)
        XCTAssertTrue(WeatherSettings.isEnabled(in: defaults, arguments: []))

        // Explicit per-device off switch disables weather.
        WeatherSettings.setEnabled(false, in: defaults)
        XCTAssertFalse(WeatherSettings.isEnabled(in: defaults, arguments: []))

        // Explicit per-device on switch re-enables weather.
        WeatherSettings.setEnabled(true, in: defaults)
        XCTAssertTrue(WeatherSettings.isEnabled(in: defaults, arguments: []))

        // Kill-switch launch argument (-MomentsWeather NO) forces off even when defaults are true or unset.
        XCTAssertFalse(WeatherSettings.isEnabled(in: defaults, arguments: ["Moments", "-MomentsWeather", "NO"]))
        XCTAssertFalse(WeatherSettings.isEnabled(in: defaults, arguments: ["Moments", "-MomentsWeather", "false"]))
        defaults.removeObject(forKey: WeatherSettings.enabledKey)
        XCTAssertFalse(WeatherSettings.isEnabled(in: defaults, arguments: ["Moments", "-MomentsWeather", "NO"]))

        // -MomentsWeather YES starts on and still lets the user turn it off in defaults.
        XCTAssertTrue(WeatherSettings.isEnabled(in: defaults, arguments: ["Moments", "-MomentsWeather", "YES"]))
        WeatherSettings.setEnabled(false, in: defaults)
        XCTAssertFalse(WeatherSettings.isEnabled(in: defaults, arguments: ["Moments", "-MomentsWeather", "YES"]))
    }

    func testFlagOffMeansZeroNetworkCalls() async throws {
        WeatherSettings.setEnabled(false, in: defaults)
        let cache = WeatherCache(directoryURL: tempDir)
        let fetcher = FakeWeatherFetcher { request in
            DayWeatherSnapshot(
                key: request.key,
                conditionKind: .lightRain,
                symbolName: "cloud.drizzle",
                highCelsius: 19,
                lowCelsius: 13
            )
        }
        let testDefaults = try XCTUnwrap(defaults)
        let service = WeatherKitService(
            fetcher: fetcher,
            cache: cache,
            isEnabled: { WeatherSettings.isEnabled(in: testDefaults, arguments: []) }
        )

        let request = try XCTUnwrap(
            WeatherRequest.make(
                latitude: 35.6762193,
                longitude: 139.6503421,
                captureDate: Date(timeIntervalSince1970: 1_718_462_262),
                timeZone: try XCTUnwrap(TimeZone(secondsFromGMT: 0))
            )
        )

        XCTAssertNil(service.cachedWeather(for: request))
        let result = await service.weather(for: request)
        XCTAssertNil(result)
        XCTAssertEqual(fetcher.callCount, 0, "Flag OFF must produce zero weather network calls")
        XCTAssertEqual(cache.count, 0)
    }

    func testKillSwitchLaunchArgumentMakesZeroNetworkCalls() async throws {
        let cache = WeatherCache(directoryURL: tempDir)
        let fetcher = FakeWeatherFetcher { request in
            DayWeatherSnapshot(
                key: request.key,
                conditionKind: .clear,
                symbolName: "sun.max",
                highCelsius: 25,
                lowCelsius: 17
            )
        }
        let testDefaults = try XCTUnwrap(defaults)
        let service = WeatherKitService(
            fetcher: fetcher,
            cache: cache,
            isEnabled: { WeatherSettings.isEnabled(in: testDefaults, arguments: ["Moments", "-MomentsWeather", "NO"]) }
        )

        let request = try XCTUnwrap(
            WeatherRequest.make(
                latitude: 35.6762193,
                longitude: 139.6503421,
                captureDate: Date(timeIntervalSince1970: 1_718_462_262),
                timeZone: try XCTUnwrap(TimeZone(secondsFromGMT: 0))
            )
        )

        XCTAssertNil(service.cachedWeather(for: request))
        let result = await service.weather(for: request)
        XCTAssertNil(result)
        XCTAssertEqual(fetcher.callCount, 0, "Kill switch -MomentsWeather NO must produce zero weather network calls")
    }

    func testFlagOnFetchesOnceWithCoarseRequestAndPermanentCacheHitNeverRefetches() async throws {
        WeatherSettings.setEnabled(true, in: defaults)
        let testDefaults = try XCTUnwrap(defaults)

        let cache = WeatherCache(directoryURL: tempDir)
        let fetcher = FakeWeatherFetcher { request in
            DayWeatherSnapshot(
                key: request.key,
                conditionKind: .lightRain,
                symbolName: "cloud.drizzle",
                highCelsius: 19,
                lowCelsius: 13
            )
        }
        let service = WeatherKitService(
            fetcher: fetcher,
            cache: cache,
            isEnabled: { WeatherSettings.isEnabled(in: testDefaults, arguments: []) }
        )

        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let firstPhoto = try XCTUnwrap(
            WeatherRequest.make(
                latitude: 35.6762193,
                longitude: 139.6503421,
                captureDate: Date(timeIntervalSince1970: 1_718_462_262),
                timeZone: utc
            )
        )
        // Second photo taken later the same day ~4 km away inside the same 0.1-degree cell.
        let secondPhotoSameCell = try XCTUnwrap(
            WeatherRequest.make(
                latitude: 35.7123456,
                longitude: 139.7345678,
                captureDate: Date(timeIntervalSince1970: 1_718_470_000),
                timeZone: utc
            )
        )

        let firstRaw = await service.weather(for: firstPhoto)
        let firstResult = try XCTUnwrap(firstRaw)
        XCTAssertEqual(firstResult.conditionKind, .lightRain)
        XCTAssertEqual(firstResult.representativeCelsius, 16)
        XCTAssertEqual(fetcher.callCount, 1)

        // Verify the outbound request sent ONLY the truncated 0.1-degree coordinate.
        let sent = try XCTUnwrap(fetcher.requests.first)
        XCTAssertEqual(sent.key.coordinate.latitude, 35.7, accuracy: 1e-9)
        XCTAssertEqual(sent.key.coordinate.longitude, 139.7, accuracy: 1e-9)
        XCTAssertEqual(sent.key.dayKey, "2024-06-15")

        // Memory cache hit for another photo in the same 10 km cell: zero refetches.
        let secondRaw = await service.weather(for: secondPhotoSameCell)
        let secondResult = try XCTUnwrap(secondRaw)
        XCTAssertEqual(secondResult, firstResult)
        XCTAssertEqual(fetcher.callCount, 1, "Cache hit must never refetch")

        // Reload cache from disk in a fresh service instance: permanent hit, still zero refetches.
        let reloadedCache = WeatherCache(directoryURL: tempDir)
        let reloadedFetcher = FakeWeatherFetcher { _ in
            XCTFail("Permanent disk cache hit must not invoke network fetcher")
            return nil
        }
        let reloadedService = WeatherKitService(
            fetcher: reloadedFetcher,
            cache: reloadedCache,
            isEnabled: { WeatherSettings.isEnabled(in: testDefaults, arguments: []) }
        )

        XCTAssertEqual(reloadedService.cachedWeather(for: secondPhotoSameCell), firstResult)
        let diskHitRaw = await reloadedService.weather(for: secondPhotoSameCell)
        let diskHit = try XCTUnwrap(diskHitRaw)
        XCTAssertEqual(diskHit, firstResult)
        XCTAssertEqual(reloadedFetcher.callCount, 0)
    }

    func testTurningFlagOffAfterCacheHitHidesWeatherAndReEnablingShowsCachedWithoutRefetch() async throws {
        WeatherSettings.setEnabled(true, in: defaults)
        let testDefaults = try XCTUnwrap(defaults)

        let cache = WeatherCache(directoryURL: tempDir)
        let fetcher = FakeWeatherFetcher { request in
            DayWeatherSnapshot(
                key: request.key,
                conditionKind: .clear,
                symbolName: "sun.max",
                highCelsius: 24,
                lowCelsius: 16
            )
        }
        let service = WeatherKitService(
            fetcher: fetcher,
            cache: cache,
            isEnabled: { WeatherSettings.isEnabled(in: testDefaults, arguments: []) }
        )

        let request = try XCTUnwrap(
            WeatherRequest.make(
                latitude: 48.8566,
                longitude: 2.3522,
                captureDate: Date(timeIntervalSince1970: 1_718_462_262),
                timeZone: try XCTUnwrap(TimeZone(secondsFromGMT: 0))
            )
        )

        let fetchedRaw = await service.weather(for: request)
        let fetched = try XCTUnwrap(fetchedRaw)
        XCTAssertEqual(fetcher.callCount, 1)

        // Turning flag off hides weather immediately and makes zero calls.
        WeatherSettings.setEnabled(false, in: defaults)
        XCTAssertNil(service.cachedWeather(for: request))
        let hidden = await service.weather(for: request)
        XCTAssertNil(hidden)
        XCTAssertEqual(fetcher.callCount, 1)

        // Turning flag back on restores cached weather with zero refetches.
        WeatherSettings.setEnabled(true, in: defaults)
        XCTAssertEqual(service.cachedWeather(for: request), fetched)
        let restoredRaw = await service.weather(for: request)
        let restored = try XCTUnwrap(restoredRaw)
        XCTAssertEqual(restored, fetched)
        XCTAssertEqual(fetcher.callCount, 1)
    }

    func testConcurrentLookupsCoalesceIntoSingleFetch() async throws {
        let cache = WeatherCache(directoryURL: tempDir)
        let fetcher = FakeWeatherFetcher { request in
            try await Task.sleep(for: .milliseconds(40))
            return DayWeatherSnapshot(
                key: request.key,
                conditionKind: .partlyCloudy,
                symbolName: "cloud.sun",
                highCelsius: 21,
                lowCelsius: 15
            )
        }
        let service = WeatherKitService(fetcher: fetcher, cache: cache, isEnabled: { true })
        let request = try XCTUnwrap(
            WeatherRequest.make(
                latitude: 52.52,
                longitude: 13.405,
                captureDate: Date(timeIntervalSince1970: 1_718_462_262),
                timeZone: try XCTUnwrap(TimeZone(secondsFromGMT: 0))
            )
        )

        async let a = service.weather(for: request)
        async let b = service.weather(for: request)
        async let c = service.weather(for: request)
        let results = await [a, b, c]

        XCTAssertEqual(results.compactMap(\.self).count, 3)
        XCTAssertEqual(fetcher.callCount, 1, "Concurrent requests for the same key must coalesce")
    }

    func testFetchFailureDegradesQuietlyToNil() async throws {
        enum SampleError: Error { case offline }
        let cache = WeatherCache(directoryURL: tempDir)
        let fetcher = FakeWeatherFetcher { _ in throw SampleError.offline }
        let service = WeatherKitService(fetcher: fetcher, cache: cache, isEnabled: { true })
        let request = try XCTUnwrap(
            WeatherRequest.make(
                latitude: 40.7128,
                longitude: -74.0060,
                captureDate: Date(timeIntervalSince1970: 1_718_462_262),
                timeZone: try XCTUnwrap(TimeZone(secondsFromGMT: 0))
            )
        )

        let result = await service.weather(for: request)
        XCTAssertNil(result)
        XCTAssertEqual(cache.count, 0)
        XCTAssertEqual(fetcher.callCount, 1)
    }

    func testUnmatchedForecastReturnsNilAndCachesNothing() async throws {
        let cache = WeatherCache(directoryURL: tempDir)
        let fetcher = FakeWeatherFetcher { _ in nil }
        let service = WeatherKitService(fetcher: fetcher, cache: cache, isEnabled: { true })
        let request = try XCTUnwrap(
            WeatherRequest.make(
                latitude: 31.2304,
                longitude: 121.4737,
                captureDate: Date(timeIntervalSince1970: 1_718_462_262),
                timeZone: try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3_600))
            )
        )

        let result = await service.weather(for: request)
        XCTAssertNil(result)
        XCTAssertEqual(cache.count, 0, "Unmatched forecast must never cache a wrong day")
        XCTAssertNil(service.cachedWeather(for: request))
        XCTAssertEqual(fetcher.callCount, 1)
    }

    func testTurningOffMidFetchCancelsInFlightTaskLogsNothingAndBlocksFollowUp() async throws {
        WeatherSettings.setEnabled(true, in: defaults)
        let testDefaults = try XCTUnwrap(defaults)
        let center = NotificationCenter()
        let cache = WeatherCache(directoryURL: tempDir)

        final class FetchProbe: @unchecked Sendable {
            private let lock = NSLock()
            private var startedContinuation: CheckedContinuation<Void, Never>?
            private var hasStarted = false
            private var _wasCancelled = false

            var wasCancelled: Bool {
                lock.lock()
                defer { lock.unlock() }
                return _wasCancelled
            }

            func markStarted() {
                lock.lock()
                hasStarted = true
                let cont = startedContinuation
                startedContinuation = nil
                lock.unlock()
                cont?.resume()
            }

            func markCancelled() {
                lock.lock()
                _wasCancelled = true
                lock.unlock()
            }

            func waitUntilStarted() async {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    lock.lock()
                    if hasStarted {
                        lock.unlock()
                        continuation.resume()
                    } else {
                        startedContinuation = continuation
                        lock.unlock()
                    }
                }
            }
        }

        let probe = FetchProbe()
        let fetcher = FakeWeatherFetcher { _ in
            probe.markStarted()
            return try await withTaskCancellationHandler {
                try await Task.sleep(for: .seconds(10))
                return nil
            } onCancel: {
                probe.markCancelled()
            }
        }

        let service = WeatherKitService(
            fetcher: fetcher,
            cache: cache,
            isEnabled: { WeatherSettings.isEnabled(in: testDefaults, arguments: []) },
            notificationCenter: center
        )
        let request = try XCTUnwrap(
            WeatherRequest.make(
                latitude: 35.6762,
                longitude: 139.6503,
                captureDate: Date(timeIntervalSince1970: 1_718_462_262),
                timeZone: try XCTUnwrap(TimeZone(secondsFromGMT: 0))
            )
        )

        let errorCountBefore = MomentsLog.journal.recent.filter { $0.name == "weather-fetch-failed" }.count
        let pending = Task { await service.weather(for: request) }
        await probe.waitUntilStarted()

        // Flip Weather OFF mid-fetch and broadcast .weatherSettingsDidChange.
        WeatherSettings.setEnabled(false, in: testDefaults)
        center.post(name: .weatherSettingsDidChange, object: nil)

        let result = await pending.value
        XCTAssertTrue(probe.wasCancelled, "Turning Weather OFF mid-fetch must cancel the in-flight task")
        XCTAssertNil(result)
        XCTAssertEqual(cache.count, 0, "Cancelled mid-fetch request must not write to WeatherCache")
        let errorCountAfter = MomentsLog.journal.recent.filter { $0.name == "weather-fetch-failed" }.count
        XCTAssertEqual(errorCountAfter, errorCountBefore, "Turning Weather OFF mid-fetch must not log weather-fetch-failed")

        // Follow-up request while OFF must start 0 new fetches.
        let followUp = await service.weather(for: request)
        XCTAssertNil(followUp)
        XCTAssertEqual(fetcher.callCount, 1, "No new weather request may start after Weather is turned OFF")
    }

    func testMidFetchNonCancellationErrorAfterDisableLogsNothing() async throws {
        enum SampleError: Error { case timedOut }
        WeatherSettings.setEnabled(true, in: defaults)
        let testDefaults = try XCTUnwrap(defaults)
        let center = NotificationCenter()
        let cache = WeatherCache(directoryURL: tempDir)

        let fetcher = FakeWeatherFetcher { _ in
            WeatherSettings.setEnabled(false, in: testDefaults)
            center.post(name: .weatherSettingsDidChange, object: nil)
            throw SampleError.timedOut
        }
        let service = WeatherKitService(
            fetcher: fetcher,
            cache: cache,
            isEnabled: { WeatherSettings.isEnabled(in: testDefaults, arguments: []) },
            notificationCenter: center
        )
        let request = try XCTUnwrap(
            WeatherRequest.make(
                latitude: 48.8566,
                longitude: 2.3522,
                captureDate: Date(timeIntervalSince1970: 1_718_462_262),
                timeZone: try XCTUnwrap(TimeZone(secondsFromGMT: 0))
            )
        )

        let errorCountBefore = MomentsLog.journal.recent.filter { $0.name == "weather-fetch-failed" }.count
        let result = await service.weather(for: request)
        XCTAssertNil(result)
        let errorCountAfter = MomentsLog.journal.recent.filter { $0.name == "weather-fetch-failed" }.count
        XCTAssertEqual(errorCountAfter, errorCountBefore, "Errors arriving after Weather is turned OFF must not log")
    }

    func testAppleWeatherKitFetcherNeverCallsLiveServiceInTestProcess() async throws {
        XCTAssertTrue(TestDataIsolationGuard.isTestProcess)
        let request = try XCTUnwrap(
            WeatherRequest.make(
                latitude: 35.6762,
                longitude: 139.6503,
                captureDate: Date(timeIntervalSince1970: 1_718_462_262),
                timeZone: try XCTUnwrap(TimeZone(secondsFromGMT: 0))
            )
        )
        let result = try await AppleWeatherKitFetcher().fetchDayWeather(for: request)
        XCTAssertNil(result, "AppleWeatherKitFetcher must return nil without invoking live WeatherKit in a test process")
    }

    func testTestDataIsolationForSettingsAndCache() {
        XCTAssertTrue(WeatherSettings.store !== UserDefaults.standard)
        XCTAssertFalse(TestDataIsolationGuard.isRealUserDataURL(WeatherCache.liveDirectoryURL()))
    }

    func testWeatherBadgeDisplayTextAndLocalizations() throws {
        let coord = try XCTUnwrap(CoarseGeoCoordinate(latitude: 35.7, longitude: 139.7))
        let key = try XCTUnwrap(WeatherQueryKey(coordinate: coord, dayKey: "2024-06-15"))
        let snapshot = DayWeatherSnapshot(
            key: key,
            conditionKind: .lightRain,
            symbolName: "cloud.drizzle",
            highCelsius: 19,
            lowCelsius: 13
        )

        let appBundle = Bundle(for: LibraryStore.self)
        let zhBundle = try XCTUnwrap(appBundle.path(forResource: "zh-Hans", ofType: "lproj").flatMap(Bundle.init(path:)))
        let deBundle = try XCTUnwrap(appBundle.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        let enBundle = try XCTUnwrap(appBundle.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))

        let zhText = WeatherBadge.displayText(for: snapshot, locale: Locale(identifier: "zh_Hans_CN"), bundle: zhBundle)
        XCTAssertTrue(zhText.contains("小雨"), "Expected Chinese light rain label, got: \(zhText)")
        XCTAssertTrue(zhText.contains("16"), "Expected 16°C, got: \(zhText)")
        XCTAssertTrue(zhText.contains("·"), "Expected middle dot separator, got: \(zhText)")

        let deText = WeatherBadge.displayText(for: snapshot, locale: Locale(identifier: "de_DE"), bundle: deBundle)
        XCTAssertTrue(deText.contains("Leichter Regen"), "Expected German light rain label, got: \(deText)")
        XCTAssertTrue(deText.contains("16"), "Expected 16°C, got: \(deText)")

        let enText = WeatherBadge.displayText(for: snapshot, locale: Locale(identifier: "en_GB"), bundle: enBundle)
        XCTAssertTrue(enText.contains("Light Rain"), "Expected English light rain label, got: \(enText)")
        XCTAssertTrue(enText.contains("16"), "Expected 16°C, got: \(enText)")

        // Every WeatherConditionKind must resolve to a non-empty localized label in all three languages.
        for kind in WeatherConditionKind.allCases {
            for langBundle in [enBundle, zhBundle, deBundle] {
                XCTAssertFalse(WeatherBadge.localizedCondition(kind, bundle: langBundle).isEmpty)
            }
        }
    }

    func testWeatherSettingsStringsLocalizedInSettingsTable() throws {
        let appBundle = Bundle(for: LibraryStore.self)
        let zhBundle = try XCTUnwrap(appBundle.path(forResource: "zh-Hans", ofType: "lproj").flatMap(Bundle.init(path:)))
        let deBundle = try XCTUnwrap(appBundle.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        let enBundle = try XCTUnwrap(appBundle.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))

        let expected: [(key: String, zhHans: String, de: String)] = [
            ("Weather", "天气", "Wetter"),
            ("Show weather for the day", "显示拍摄当天天气", "Wetter des Tages anzeigen"),
            (
                "To show the weather, Moments sends a rough location (about 10 km) to Apple.",
                "为了显示天气，会把粗略位置（约 10 公里）发给 Apple。",
                "Um das Wetter anzuzeigen, sendet Moments einen ungefähren Ort (etwa 10 km) an Apple."
            ),
        ]

        for entry in expected {
            XCTAssertEqual(enBundle.localizedString(forKey: entry.key, value: nil, table: "Settings"), entry.key)
            XCTAssertEqual(zhBundle.localizedString(forKey: entry.key, value: nil, table: "Settings"), entry.zhHans)
            XCTAssertEqual(deBundle.localizedString(forKey: entry.key, value: nil, table: "Settings"), entry.de)
        }
    }
}
