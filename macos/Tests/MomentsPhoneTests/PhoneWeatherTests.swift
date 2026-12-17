import Foundation
import MomentsCore
import SwiftUI
import UIKit
import XCTest
@testable import MomentsPhone

private final class FakePhoneWeatherFetcher: WeatherFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [WeatherRequest] = []
    var handler: @Sendable (WeatherRequest) async throws -> DayWeatherSnapshot?

    init(handler: @escaping @Sendable (WeatherRequest) async throws -> DayWeatherSnapshot?) {
        self.handler = handler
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

@MainActor
final class PhoneWeatherTests: XCTestCase {
    private var tempDir: URL!
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appending(path: "MomentsPhoneWeatherTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defaultsSuiteName = "com.momentsphotomemory.MomentsPhone.tests.weather.\(UUID().uuidString)"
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

    func testWeatherDefaultsOnAndOffSwitchMakesZeroRequests() async throws {
        XCTAssertTrue(WeatherSettings.defaultEnabled)
        XCTAssertTrue(WeatherSettings.isEnabled(in: defaults, arguments: []))
        XCTAssertFalse(WeatherSettings.isEnabled(in: defaults, arguments: ["MomentsPhone", "-MomentsWeather", "NO"]))

        WeatherSettings.setEnabled(false, in: defaults)
        XCTAssertFalse(WeatherSettings.isEnabled(in: defaults, arguments: []))

        let cache = WeatherCache(directoryURL: tempDir)
        let fetcher = FakePhoneWeatherFetcher { request in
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

        let photo = TimelineItemSnapshot(
            id: "photo-1",
            date: Date(timeIntervalSince1970: 1_718_462_262),
            latitude: 35.6762193,
            longitude: 139.6503421,
            dayKey: "2024-06-15"
        )
        let request = try XCTUnwrap(WritingWeatherSupport.request(for: photo))
        XCTAssertEqual(request.key.dayKey, "2024-06-15")
        XCTAssertEqual(request.key.coordinate.latitude, 35.7, accuracy: 1e-9)
        XCTAssertEqual(request.key.coordinate.longitude, 139.7, accuracy: 1e-9)

        let whileOff = await service.weather(for: request)
        XCTAssertNil(whileOff)
        XCTAssertEqual(fetcher.callCount, 0, "Turning weather off must make zero WeatherKit requests")

        // Turning weather back on fetches once and caches on device.
        WeatherSettings.setEnabled(true, in: defaults)
        let fetched = await service.weather(for: request)
        XCTAssertNotNil(fetched)
        XCTAssertEqual(fetcher.callCount, 1)

        // Turning off again hides cached weather while keeping it on device; turning back on restores without refetching.
        WeatherSettings.setEnabled(false, in: defaults)
        XCTAssertNil(service.cachedWeather(for: request))
        XCTAssertEqual(cache.count, 1, "Cached weather stays on device when turned off")

        WeatherSettings.setEnabled(true, in: defaults)
        XCTAssertEqual(service.cachedWeather(for: request), fetched)
        let restored = await service.weather(for: request)
        XCTAssertEqual(restored, fetched)
        XCTAssertEqual(fetcher.callCount, 1, "Re-enabling must reuse on-device cache with zero refetches")
    }

    func testWritingPageVisibilityDependsOnSwitchAndDayWeather() throws {
        let photoWithLocation = TimelineItemSnapshot(
            id: "p-loc",
            date: Date(timeIntervalSince1970: 1_718_462_262),
            latitude: 48.8566,
            longitude: 2.3522,
            dayKey: "2024-06-15"
        )
        let photoWithoutLocation = TimelineItemSnapshot(
            id: "p-noloc",
            date: Date(timeIntervalSince1970: 1_718_462_262),
            latitude: nil,
            longitude: nil,
            dayKey: "2024-06-15"
        )
        let photoWithoutDate = TimelineItemSnapshot(
            id: "p-nodate",
            date: nil,
            latitude: 48.8566,
            longitude: 2.3522,
            dayKey: nil
        )

        XCTAssertNil(WritingWeatherSupport.request(for: photoWithoutLocation))
        XCTAssertNil(WritingWeatherSupport.request(for: photoWithoutDate))

        let request = try XCTUnwrap(WritingWeatherSupport.request(for: photoWithLocation))
        let snapshot = DayWeatherSnapshot(
            key: request.key,
            conditionKind: .partlyCloudy,
            symbolName: "cloud.sun",
            highCelsius: 22,
            lowCelsius: 14
        )

        // Switch OFF hides weather even if cached or loaded.
        XCTAssertNil(
            WritingWeatherSupport.visibleSnapshot(
                for: photoWithLocation,
                isEnabled: false,
                cachedLookup: { _ in snapshot },
                loadedByPhotoID: [photoWithLocation.id: snapshot]
            )
        )

        // Switch ON with no weather for that day shows nothing.
        XCTAssertNil(
            WritingWeatherSupport.visibleSnapshot(
                for: photoWithLocation,
                isEnabled: true,
                cachedLookup: { _ in nil },
                loadedByPhotoID: [:]
            )
        )

        // Switch ON with cached weather shows immediately.
        XCTAssertEqual(
            WritingWeatherSupport.visibleSnapshot(
                for: photoWithLocation,
                isEnabled: true,
                cachedLookup: { _ in snapshot },
                loadedByPhotoID: [:]
            ),
            snapshot
        )

        // Switch ON with loaded weather shows it.
        XCTAssertEqual(
            WritingWeatherSupport.visibleSnapshot(
                for: photoWithLocation,
                isEnabled: true,
                cachedLookup: { _ in nil },
                loadedByPhotoID: [photoWithLocation.id: snapshot]
            ),
            snapshot
        )

        // Mismatched loaded key (e.g., photo's date or location changed in place) must NOT show stale weather.
        let otherDayKey = try XCTUnwrap(WeatherQueryKey(coordinate: request.key.coordinate, dayKey: "2024-06-16"))
        let staleDaySnapshot = DayWeatherSnapshot(
            key: otherDayKey,
            conditionKind: .rain,
            symbolName: "cloud.rain",
            highCelsius: 17,
            lowCelsius: 11
        )
        XCTAssertNil(
            WritingWeatherSupport.visibleSnapshot(
                for: photoWithLocation,
                isEnabled: true,
                cachedLookup: { _ in nil },
                loadedByPhotoID: [photoWithLocation.id: staleDaySnapshot]
            ),
            "Loaded snapshot from a different day must never be displayed for the updated photo"
        )

        let otherCoord = try XCTUnwrap(CoarseGeoCoordinate(latitude: 35.7, longitude: 139.7))
        let otherLocKey = try XCTUnwrap(WeatherQueryKey(coordinate: otherCoord, dayKey: "2024-06-15"))
        let staleLocSnapshot = DayWeatherSnapshot(
            key: otherLocKey,
            conditionKind: .clear,
            symbolName: "sun.max",
            highCelsius: 28,
            lowCelsius: 20
        )
        XCTAssertNil(
            WritingWeatherSupport.visibleSnapshot(
                for: photoWithLocation,
                isEnabled: true,
                cachedLookup: { _ in nil },
                loadedByPhotoID: [photoWithLocation.id: staleLocSnapshot]
            ),
            "Loaded snapshot from a different location must never be displayed for the updated photo"
        )

        // Fetching nil for the current photo clears any stale entry in loadedByPhotoID.
        var loaded: [String: DayWeatherSnapshot] = [photoWithLocation.id: snapshot]
        WritingWeatherSupport.applyFetchedResult(nil, for: photoWithLocation.id, in: &loaded)
        XCTAssertNil(loaded[photoWithLocation.id], "A nil fetch result must clear any stale loaded snapshot")
    }

    func testWritingPlaceMetadataRowHasNoVerticalLayoutJumpWhileWeatherLoads() throws {
        let coord = try XCTUnwrap(CoarseGeoCoordinate(latitude: 35.7, longitude: 139.7))
        let key = try XCTUnwrap(WeatherQueryKey(coordinate: coord, dayKey: "2024-06-15"))
        let snapshot = DayWeatherSnapshot(
            key: key,
            conditionKind: .lightRain,
            symbolName: "cloud.drizzle",
            highCelsius: 19,
            lowCelsius: 13
        )
        let placeState = WritingPlaceBannerState(
            displayedPlace: "Kyoto",
            correctedFrom: nil,
            fixNoteID: nil,
            revealKey: nil,
            description: nil
        )

        func measureHeight(dayWeather: DayWeatherSnapshot?) -> CGFloat {
            struct Wrapper: View {
                @Namespace var ns
                let placeState: WritingPlaceBannerState
                let dayWeather: DayWeatherSnapshot?
                var body: some View {
                    WritingPlaceMetadataRow(
                        placeState: placeState,
                        dateText: "Jun 15, 14:30",
                        dayWeather: dayWeather,
                        isShowingDescription: false,
                        skipPlaceAnimation: true,
                        badgeNamespace: ns,
                        onToggleDescription: {},
                        onUndoPlaceFix: { _ in }
                    )
                    .frame(width: 340, alignment: .leading)
                }
            }
            let host = UIHostingController(rootView: Wrapper(placeState: placeState, dayWeather: dayWeather))
            let size = host.sizeThatFits(in: CGSize(width: 340, height: UIView.layoutFittingCompressedSize.height))
            return size.height
        }

        let beforeLoad = measureHeight(dayWeather: nil)
        let afterLoad = measureHeight(dayWeather: snapshot)
        XCTAssertGreaterThan(beforeLoad, 0)
        XCTAssertEqual(beforeLoad, afterLoad, accuracy: 0.5, "Metadata row must not jump vertically when weather finishes loading")
    }

    func testSettingsWeatherTranslationsPresentInPhoneBundle() throws {
        let appBundle = Bundle.main
        let zhBundle = try XCTUnwrap(appBundle.path(forResource: "zh-Hans", ofType: "lproj").flatMap(Bundle.init(path:)))
        let deBundle = try XCTUnwrap(appBundle.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        let enBundle = try XCTUnwrap(appBundle.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))

        XCTAssertEqual(enBundle.localizedString(forKey: "Weather", value: nil, table: "Settings"), "Weather")
        XCTAssertEqual(zhBundle.localizedString(forKey: "Weather", value: nil, table: "Settings"), "天气")
        XCTAssertEqual(deBundle.localizedString(forKey: "Weather", value: nil, table: "Settings"), "Wetter")
        XCTAssertEqual(
            zhBundle.localizedString(
                forKey: "To show the weather, Moments sends a rough location (about 10 km) to Apple.",
                value: nil,
                table: "Settings"
            ),
            "为了显示天气，会把粗略位置（约 10 公里）发给 Apple。"
        )
    }
}
