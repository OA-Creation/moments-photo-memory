import Foundation
import MomentsCore
import XCTest
@testable import MomentsPhone

final class PhoneFootprintsM3Tests: XCTestCase {
    func testCompactBarSummaryTextFormatsCountriesCitiesAndTogetherWithoutWishlist() {
        let state = FootprintsCompactBarState(
            isVisible: true,
            allCountries: 6,
            allCities: 18,
            togetherCountries: 4,
            wishlistCount: nil
        )
        let parts = PhoneFootprintsBarSummary.parts(for: state)
        XCTAssertNotNil(parts)
        XCTAssertEqual(parts?.leadingLabel, String(localized: "Footprints", table: "MainWindow"))
        XCTAssertTrue(parts?.countsText.contains("6") == true)
        XCTAssertTrue(parts?.countsText.contains("18") == true)
        XCTAssertTrue(parts?.togetherText?.contains("4") == true)
        XCTAssertEqual(parts?.actionLabel, String(localized: "Expand", table: "MainWindow"))
        XCTAssertTrue(parts?.accessibilityLabel.contains("6") == true)
        XCTAssertTrue(parts?.accessibilityLabel.contains("18") == true)
        XCTAssertTrue(parts?.accessibilityLabel.contains("4") == true)
    }

    func testCompactBarSummaryOmitsTogetherWhenNilAndReturnsNilWhenHidden() {
        let hidden = FootprintsCompactBarState(
            isVisible: false, allCountries: 0, allCities: 0, togetherCountries: nil, wishlistCount: nil
        )
        XCTAssertNil(PhoneFootprintsBarSummary.parts(for: hidden))

        let solo = FootprintsCompactBarState(
            isVisible: true, allCountries: 2, allCities: 5, togetherCountries: nil, wishlistCount: nil
        )
        let soloParts = PhoneFootprintsBarSummary.parts(for: solo)
        XCTAssertNotNil(soloParts)
        XCTAssertNil(soloParts?.togetherText)
        XCTAssertTrue(soloParts?.countsText.contains("2") == true)
        XCTAssertTrue(soloParts?.countsText.contains("5") == true)

        let citiesOnly = FootprintsCompactBarState(
            isVisible: true, allCountries: 0, allCities: 3, togetherCountries: nil, wishlistCount: nil
        )
        let cityParts = PhoneFootprintsBarSummary.parts(for: citiesOnly)
        XCTAssertNotNil(cityParts)
        XCTAssertTrue(cityParts?.countsText.contains("3") == true)
    }

    func testSwitchHiddenWhenNoPartnerOrSharingAndForcesAllScope() {
        let kyoto = GeoPoint(latitude: 35.011, longitude: 135.768)
        let reykjavik = GeoPoint(latitude: 64.146, longitude: -21.942)
        let input = PhoneFootprintsBuildInput(
            items: [
                .init(id: "p1", tripID: "solo-1", isSharedChapter: false, date: Date(timeIntervalSince1970: 1_760_000_000),
                      latitude: kyoto.latitude, longitude: kyoto.longitude, dayKey: "2026-10-10", cityName: "Kyoto", owner: .me),
                .init(id: "p2", tripID: "solo-2", isSharedChapter: false, date: Date(timeIntervalSince1970: 1_761_000_000),
                      latitude: reykjavik.latitude, longitude: reykjavik.longitude, dayKey: "2026-10-20", cityName: "Reykjavik", owner: .me),
            ],
            sharedTripIDs: [],
            hasPartnerOrSharing: false,
            preloadedGeocoding: [
                FootprintsGeocodeCache.key(for: kyoto): .init(countryCode: "JP", countryName: "Japan", cityName: "Kyoto"),
                FootprintsGeocodeCache.key(for: reykjavik): .init(countryCode: "IS", countryName: "Iceland", cityName: "Reykjavik"),
            ],
            language: "en",
            readsDiskCache: false
        )

        let world = PhoneFootprintsBuilder.build(input: input)
        XCTAssertFalse(world.showsTogetherToggle)
        XCTAssertTrue(world.compactBarState.isVisible)
        XCTAssertEqual(world.compactBarState.allCountries, 2)
        XCTAssertEqual(world.compactBarState.allCities, 2)
        XCTAssertNil(world.compactBarState.togetherCountries)
        XCTAssertNil(world.compactBarState.wishlistCount)
        XCTAssertEqual(world.scopeView(for: .together), world.allView)
    }

    func testSwitchVisibleWithPartnerAndFiltersSharedPlusSameCitySameDay() {
        let kyoto = GeoPoint(latitude: 35.011, longitude: 135.768)
        let shanghai = GeoPoint(latitude: 31.230, longitude: 121.473)
        let reykjavik = GeoPoint(latitude: 64.146, longitude: -21.942)
        let chapterRef = PhoneFootprintsWorld.ChapterRef(
            id: "shared-kyoto", name: "Autumn in Kyoto", coverPhotoID: "k1", photoCount: 1, isShared: true
        )
        let input = PhoneFootprintsBuildInput(
            items: [
                // Shared chapter -> together
                .init(id: "k1", tripID: "shared-kyoto", isSharedChapter: true, date: Date(timeIntervalSince1970: 1_760_000_000),
                      latitude: kyoto.latitude, longitude: kyoto.longitude, dayKey: "2026-10-10", cityName: "Kyoto", owner: .me),
                // Unshared, same city & same day with both people's faces -> together
                .init(id: "s1", tripID: nil, isSharedChapter: false, date: Date(timeIntervalSince1970: 1_761_000_000),
                      latitude: shanghai.latitude, longitude: shanghai.longitude, dayKey: "2026-10-20", cityName: "Shanghai", owner: .me, faces: [.me]),
                .init(id: "s2", tripID: nil, isSharedChapter: false, date: Date(timeIntervalSince1970: 1_761_003_600),
                      latitude: shanghai.latitude + 0.001, longitude: shanghai.longitude + 0.001, dayKey: "2026-10-20", cityName: "Shanghai", owner: .me, faces: [.partner]),
                // Solo city -> excluded from Together
                .init(id: "r1", tripID: "solo-iceland", isSharedChapter: false, date: Date(timeIntervalSince1970: 1_762_000_000),
                      latitude: reykjavik.latitude, longitude: reykjavik.longitude, dayKey: "2026-11-01", cityName: "Reykjavik", owner: .me),
            ],
            chaptersByID: ["shared-kyoto": chapterRef],
            sharedTripIDs: ["shared-kyoto"],
            hasPartnerOrSharing: true,
            preloadedGeocoding: [
                FootprintsGeocodeCache.key(for: kyoto): .init(countryCode: "JP", countryName: "Japan", cityName: "Kyoto"),
                FootprintsGeocodeCache.key(for: shanghai): .init(countryCode: "CN", countryName: "China", cityName: "Shanghai"),
                FootprintsGeocodeCache.key(for: reykjavik): .init(countryCode: "IS", countryName: "Iceland", cityName: "Reykjavik"),
            ],
            language: "en",
            readsDiskCache: false
        )

        let world = PhoneFootprintsBuilder.build(input: input)
        XCTAssertTrue(world.showsTogetherToggle)
        XCTAssertEqual(world.compactBarState.allCountries, 3)
        XCTAssertEqual(world.compactBarState.allCities, 3)
        XCTAssertEqual(world.compactBarState.togetherCountries, 2)
        XCTAssertNil(world.compactBarState.wishlistCount)
        XCTAssertEqual(world.allView.summary.countryCount, 3)
        XCTAssertEqual(world.togetherView.summary.countryCount, 2)
        XCTAssertEqual(world.togetherView.summary.cityCount, 2)
        XCTAssertEqual(Set(world.togetherView.pins.map(\.name)), ["Kyoto", "Shanghai"])
        XCTAssertEqual(world.allView.pins.first(where: { $0.name == "Kyoto" })?.primaryChapter?.id, "shared-kyoto")
    }

    func testSwitchVisibleWhenPartnerExistsEvenWithZeroTogetherPlaces() {
        let reykjavik = GeoPoint(latitude: 64.146, longitude: -21.942)
        let input = PhoneFootprintsBuildInput(
            items: [
                .init(id: "r1", tripID: "solo", isSharedChapter: false, date: Date(timeIntervalSince1970: 1_760_000_000),
                      latitude: reykjavik.latitude, longitude: reykjavik.longitude, dayKey: "2026-10-10", cityName: "Reykjavik", owner: .me),
            ],
            hasPartnerOrSharing: true,
            preloadedGeocoding: [
                FootprintsGeocodeCache.key(for: reykjavik): .init(countryCode: "IS", countryName: "Iceland", cityName: "Reykjavik"),
            ],
            language: "en",
            readsDiskCache: false
        )
        let world = PhoneFootprintsBuilder.build(input: input)
        XCTAssertTrue(world.showsTogetherToggle)
        XCTAssertNil(world.compactBarState.togetherCountries)
        XCTAssertFalse(world.togetherView.summary.hasAnyPlace)
    }

    func testOfflineFallbackUsesChapterCityNamesWithoutNetworkOrCache() {
        let input = PhoneFootprintsBuildInput(
            items: [
                .init(id: "o1", tripID: "t1", isSharedChapter: true, date: Date(timeIntervalSince1970: 1_760_000_000),
                      latitude: 35.011, longitude: 135.768, dayKey: "2026-10-10", cityName: "Kyoto", owner: .me),
                .init(id: "o2", tripID: "t2", isSharedChapter: false, date: Date(timeIntervalSince1970: 1_761_000_000),
                      latitude: 48.135, longitude: 11.582, dayKey: "2026-10-20", cityName: "Munich", owner: .me),
            ],
            sharedTripIDs: ["t1"],
            hasPartnerOrSharing: true,
            preloadedGeocoding: [:],
            language: "en",
            readsDiskCache: false
        )
        let world = PhoneFootprintsBuilder.build(input: input)
        XCTAssertTrue(world.compactBarState.isVisible)
        XCTAssertEqual(world.allView.summary.cityCount, 2)
        XCTAssertEqual(Set(world.allView.pins.map(\.name)), ["Kyoto", "Munich"])
        XCTAssertEqual(Set(world.togetherView.pins.map(\.name)), ["Kyoto"])
    }

    func testFourThousandPhotosClusterSmoothlyOffMainThread() async {
        let hubs: [(lat: Double, lon: Double, code: String, name: String)] = (0..<20).map { idx in
            let lat = -40.0 + Double(idx / 5) * 25.0
            let lon = -120.0 + Double(idx % 5) * 60.0
            return (lat, lon, "C\(idx)", "City \(idx)")
        }
        var items: [PhoneFootprintsPhotoSignal] = []
        items.reserveCapacity(4_200)
        var preloaded: [String: FootprintsGeocodeResult] = [:]
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for (hIndex, hub) in hubs.enumerated() {
            preloaded[FootprintsGeocodeCache.key(for: GeoPoint(latitude: hub.lat, longitude: hub.lon))] = .init(
                countryCode: hub.code, countryName: hub.name, cityName: hub.name
            )
            for j in 0..<210 {
                let offset = Double(j % 15) * 0.0005
                items.append(.init(
                    id: "bulk-\(hIndex)-\(j)",
                    tripID: hIndex < 10 ? "shared-\(hIndex)" : "solo-\(hIndex)",
                    isSharedChapter: hIndex < 10,
                    date: base.addingTimeInterval(Double(hIndex * 300 + j) * 600),
                    latitude: hub.lat + offset,
                    longitude: hub.lon + offset,
                    dayKey: "2026-01-\(String(format: "%02d", (hIndex % 28) + 1))",
                    cityName: hub.name,
                    owner: .me
                ))
            }
        }
        let input = PhoneFootprintsBuildInput(
            items: items,
            sharedTripIDs: Set((0..<10).map { "shared-\($0)" }),
            hasPartnerOrSharing: true,
            preloadedGeocoding: preloaded,
            language: "en",
            readsDiskCache: false
        )

        let started = ContinuousClock().now
        let world = await PhoneFootprintsBuilder.buildAsync(input: input)
        let elapsed = ContinuousClock().now - started

        XCTAssertEqual(world.allView.pins.count, 20)
        XCTAssertEqual(world.togetherView.pins.count, 10)
        XCTAssertLessThanOrEqual(world.allView.routes.count, PhoneFootprintsPolicy.maxOverviewRouteSegments)
        XCTAssertLessThan(elapsed, .seconds(5), "4200 photos should cluster rapidly off-main")
    }

    func testEmptyInputReturnsHiddenEmptyWorld() {
        let world = PhoneFootprintsBuilder.build(input: PhoneFootprintsBuildInput(items: [], readsDiskCache: false))
        XCTAssertEqual(world, .empty)
        XCTAssertFalse(world.compactBarState.isVisible)
        XCTAssertFalse(world.showsTogetherToggle)
        XCTAssertTrue(world.allView.pins.isEmpty)
        XCTAssertTrue(world.togetherView.pins.isEmpty)
    }

    func testFootprintsTaskKeyChangesWhenSharedChapterIDsChange() {
        let base = PhoneFootprintsBuilder.taskKey(
            shelfRevision: 4, cardCount: 3, sharedChapterIDs: ["a"], peopleRevision: 1, sharing: .joined
        )
        let added = PhoneFootprintsBuilder.taskKey(
            shelfRevision: 4, cardCount: 3, sharedChapterIDs: ["a", "b"], peopleRevision: 1, sharing: .joined
        )
        let cleared = PhoneFootprintsBuilder.taskKey(
            shelfRevision: 4, cardCount: 3, sharedChapterIDs: [], peopleRevision: 1, sharing: .joined
        )
        let nilShared = PhoneFootprintsBuilder.taskKey(
            shelfRevision: 4, cardCount: 3, sharedChapterIDs: nil, peopleRevision: 1, sharing: .joined
        )
        XCTAssertNotEqual(base, added, "Sharing another chapter must invalidate footprintsTaskKey")
        XCTAssertNotEqual(base, cleared, "Unsharing a chapter must invalidate footprintsTaskKey")
        XCTAssertNotEqual(cleared, nilShared, "Nil vs empty sharedChapterIDs must remain distinct")
    }

    func testOverviewCameraUsesGlobeDistanceFittingPortraitSizeAndDistinctScopeTargets() {
        let portrait = CGSize(width: 402, height: 874)
        let kyoto = GeoPoint(latitude: 35.011, longitude: 135.768)
        let reykjavik = GeoPoint(latitude: 64.146, longitude: -21.942)
        let input = PhoneFootprintsBuildInput(
            items: [
                .init(id: "k1", tripID: "shared", isSharedChapter: true, date: Date(timeIntervalSince1970: 1_760_000_000),
                      latitude: kyoto.latitude, longitude: kyoto.longitude, dayKey: "2026-10-10", cityName: "Kyoto", owner: .me),
                .init(id: "r1", tripID: "solo", isSharedChapter: false, date: Date(timeIntervalSince1970: 1_761_000_000),
                      latitude: reykjavik.latitude, longitude: reykjavik.longitude, dayKey: "2026-10-20", cityName: "Reykjavik", owner: .me),
            ],
            sharedTripIDs: ["shared"],
            hasPartnerOrSharing: true,
            preloadedGeocoding: [
                FootprintsGeocodeCache.key(for: kyoto): .init(countryCode: "JP", countryName: "Japan", cityName: "Kyoto"),
                FootprintsGeocodeCache.key(for: reykjavik): .init(countryCode: "IS", countryName: "Iceland", cityName: "Reykjavik"),
            ],
            language: "en",
            readsDiskCache: false
        )
        let world = PhoneFootprintsBuilder.build(input: input)
        let allCam = PhoneFootprintsMapView.overviewCameraPosition(for: world.allView.cameraTarget, mapSize: portrait).camera
        let togetherCam = PhoneFootprintsMapView.overviewCameraPosition(for: world.togetherView.cameraTarget, mapSize: portrait).camera
        let expectedDistance = FootprintsCameraTarget.globeDistance(fitting: portrait)

        XCTAssertNotNil(allCam)
        XCTAssertNotNil(togetherCam)
        XCTAssertEqual(allCam?.distance ?? 0, expectedDistance, accuracy: 1.0)
        XCTAssertEqual(togetherCam?.distance ?? 0, expectedDistance, accuracy: 1.0)
        XCTAssertGreaterThan(expectedDistance, FootprintsCameraTarget.globeDistanceMetres)
        XCTAssertNotEqual(
            allCam?.centerCoordinate.longitude ?? 0,
            togetherCam?.centerCoordinate.longitude ?? 0,
            accuracy: 10.0,
            "All vs Together overview camera should re-center onto each scope's clusters"
        )
    }
}
