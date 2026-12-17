import Foundation
import SwiftData
import XCTest
@testable import Moments
import MomentsCore

/// Verifies the Mac Footprints view-model mapping into `MomentsCore.TogetherFootprintsFilter`
/// (shared chapters, same-city same-day faces & owners, offline/unnamed/in-transit places,
/// year-filtered counts, toggle visibility policy, and zero-regeocode cluster projection).
@MainActor
final class MapTogetherFootprintsTests: XCTestCase {
    private let day1 = Date(timeIntervalSince1970: 1_715_947_200) // 2024-05-17 12:00 UTC
    private let day2 = Date(timeIntervalSince1970: 1_716_033_600) // 2024-05-18 12:00 UTC
    private let dayNextYear = Date(timeIntervalSince1970: 1_747_483_200) // 2025-05-17 12:00 UTC

    func testPhotoSignalsFromModelsAndRecordsAgreeOnOwnerTripAndDayKey() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext

        let trip = Trip(id: "trip-kyoto", name: "Kyoto")
        context.insert(trip)

        let ownLocal = MediaItem(
            id: "own-local", captureDate: day1, latitude: 35.0, longitude: 135.76,
            source: .photos, tripID: trip.id, trip: trip
        )
        ownLocal.localDayKey = "2024-05-17"
        ownLocal.localTimeZoneOffsetMinutes = 540
        ownLocal.timeZoneIdentifier = "Asia/Tokyo"
        ownLocal.ownerAccountID = MomentsAccount.localID

        let ownLegacy = MediaItem(
            id: "own-legacy", captureDate: day1, latitude: 35.0, longitude: 135.76,
            source: .file, trip: trip
        )
        let partnerByAccount = MediaItem(
            id: "partner-account", captureDate: day1, latitude: 35.0, longitude: 135.76,
            source: .file, tripID: "trip-lisbon"
        )
        partnerByAccount.sourceRaw = SyncModelCoding.sharedSourceRaw
        partnerByAccount.ownerAccountID = "partner-ck-id"

        let partnerLegacyShared = MediaItem(
            id: "partner-legacy", captureDate: day1, latitude: 38.72, longitude: -9.14,
            source: .file
        )
        partnerLegacyShared.sourceRaw = SyncModelCoding.sharedSourceRaw

        let ownFromZone = MediaItem(
            id: "own-zone", captureDate: day1, latitude: 38.72, longitude: -9.14,
            source: .file
        )
        ownFromZone.sourceRaw = SyncModelCoding.sharedSourceRaw
        ownFromZone.ownerAccountID = MomentsAccount.localID
        [ownLocal, ownLegacy, partnerByAccount, partnerLegacyShared, ownFromZone].forEach(context.insert)
        try context.save()

        for item in [ownLocal, ownLegacy, partnerByAccount, partnerLegacyShared, ownFromZone] {
            let fromModel = MapTogetherPhotoSignals(item: item)
            let fromRecord = MapTogetherPhotoSignals(record: PhotoRecord(item))
            XCTAssertEqual(fromModel, fromRecord, "Model and PhotoRecord signals must match for \(item.id)")
        }

        XCTAssertEqual(MapTogetherPhotoSignals(item: ownLocal).owner, .me)
        XCTAssertEqual(MapTogetherPhotoSignals(item: ownLocal).tripID, "trip-kyoto")
        XCTAssertEqual(MapTogetherPhotoSignals(item: ownLocal).dayKey, "2024-05-17")
        XCTAssertEqual(MapTogetherPhotoSignals(item: ownLocal).timeZoneOffsetMinutes, 540)
        XCTAssertEqual(MapTogetherPhotoSignals(item: ownLegacy).owner, .me)
        XCTAssertEqual(MapTogetherPhotoSignals(item: ownLegacy).tripID, "trip-kyoto")
        XCTAssertEqual(MapTogetherPhotoSignals(item: partnerByAccount).owner, .partner)
        XCTAssertEqual(MapTogetherPhotoSignals(item: partnerLegacyShared).owner, .partner)
        XCTAssertEqual(MapTogetherPhotoSignals(item: ownFromZone).owner, .me)
    }

    func testEvaluateMapsSharedChaptersFacesOwnersAndCountsThroughMomentsCore() {
        // 3 city clusters:
        // - c-kyoto (JP / Kyoto): shared chapter trip -> together
        // - c-lisbon (PT / Lisbon): same-city same-day faces (me + partner across 2 photos) -> together
        // - c-munich (DE / Munich): same-city same-day owners (me + partner) in 2025 -> together
        // - c-reykjavik (IS / Reykjavik): solo trip -> NOT together
        let kyoto = PlaceCluster(id: "c-kyoto", level: .city, stopIDs: ["p-kyoto-1"], center: GeoPoint(latitude: 35.0, longitude: 135.76), firstDate: day1)
        let lisbon = PlaceCluster(id: "c-lisbon", level: .city, stopIDs: ["p-lisbon-1", "p-lisbon-2"], center: GeoPoint(latitude: 38.72, longitude: -9.14), firstDate: day2)
        let munich = PlaceCluster(id: "c-munich", level: .city, stopIDs: ["p-munich-1", "p-munich-2"], center: GeoPoint(latitude: 48.14, longitude: 11.58), firstDate: dayNextYear)
        let reykjavik = PlaceCluster(id: "c-reykjavik", level: .city, stopIDs: ["p-ice-1"], center: GeoPoint(latitude: 64.15, longitude: -21.94), firstDate: day1)
        let transit = FootprintsJourney(
            cluster: PlaceCluster(id: "transit-p-plane", level: .city, stopIDs: ["p-plane"], center: GeoPoint(latitude: 50, longitude: 0), firstDate: day1),
            fromClusterID: "c-kyoto", toClusterID: "c-lisbon"
        )
        let snapshot = FootprintsSnapshot(
            cityClusters: [kyoto, lisbon, munich, reykjavik],
            overviewSegments: [],
            cameraTarget: FootprintsCalculator.cameraTarget(for: [kyoto, lisbon, munich, reykjavik]),
            journeys: [transit]
        )
        let geocoding: [String: FootprintsGeocodeResult] = [
            "c-kyoto": FootprintsGeocodeResult(countryCode: "JP", countryName: "Japan", cityName: "Kyoto"),
            "c-lisbon": FootprintsGeocodeResult(countryCode: "PT", countryName: "Portugal", cityName: "Lisbon"),
            "c-munich": FootprintsGeocodeResult(countryCode: "DE", countryName: "Germany", cityName: "Munich"),
            "c-reykjavik": FootprintsGeocodeResult(countryCode: "IS", countryName: "Iceland", cityName: "Reykjavik")
        ]
        let signals: [String: MapTogetherPhotoSignals] = [
            "p-kyoto-1": MapTogetherPhotoSignals(id: "p-kyoto-1", tripID: "trip-shared", owner: .me, dayKey: "2024-05-17"),
            "p-lisbon-1": MapTogetherPhotoSignals(id: "p-lisbon-1", owner: .me, dayKey: "2024-05-18"),
            "p-lisbon-2": MapTogetherPhotoSignals(id: "p-lisbon-2", owner: .me, dayKey: "2024-05-18"),
            "p-munich-1": MapTogetherPhotoSignals(id: "p-munich-1", owner: .me, dayKey: "2025-05-17"),
            "p-munich-2": MapTogetherPhotoSignals(id: "p-munich-2", owner: .partner, dayKey: "2025-05-17"),
            "p-ice-1": MapTogetherPhotoSignals(id: "p-ice-1", tripID: "trip-solo", owner: .me, dayKey: "2024-05-17"),
            "p-plane": MapTogetherPhotoSignals(id: "p-plane", tripID: "trip-shared", owner: .me, dayKey: "2024-05-17")
        ]
        let context = MapTogetherContext(
            signalsByID: signals,
            factsByID: [:],
            mePersonID: "person-me",
            partnerPersonID: "person-partner",
            myFacePhotoIDs: ["p-lisbon-1"],
            partnerFacePhotoIDs: ["p-lisbon-2"],
            sharedTripIDs: ["trip-shared"],
            hasPartnerOrSharing: true,
            isTopLevelFootprints: true
        )

        let evalAll = MapTogetherFootprints.evaluate(
            snapshot: snapshot, geocoding: geocoding, offline: [:], nothingFound: [],
            context: context, requestedScope: .all
        )
        XCTAssertTrue(evalAll.showsToggle)
        XCTAssertEqual(evalAll.effectiveScope, .all)
        XCTAssertEqual(evalAll.displayedSummary.countryCount, 4)
        XCTAssertEqual(evalAll.displayedSummary.cityCount, 4)
        XCTAssertEqual(
            evalAll.result.togetherPhotoIDs,
            ["p-kyoto-1", "p-lisbon-1", "p-lisbon-2", "p-munich-1", "p-munich-2"]
        )
        XCTAssertFalse(evalAll.result.togetherPhotoIDs.contains("p-ice-1"))
        XCTAssertFalse(evalAll.result.togetherPhotoIDs.contains("p-plane"), "In-transit photos never count as visited together")

        let evalTogether = MapTogetherFootprints.evaluate(
            snapshot: snapshot, geocoding: geocoding, offline: [:], nothingFound: [],
            context: context, requestedScope: .together
        )
        XCTAssertEqual(evalTogether.effectiveScope, .together)
        XCTAssertEqual(evalTogether.displayedSummary.countryCount, 3)
        XCTAssertEqual(evalTogether.displayedSummary.cityCount, 3)

        // Year filter (2025 only) keeps Munich only in both counts and summary.
        let evalTogether2025 = MapTogetherFootprints.evaluate(
            snapshot: snapshot, geocoding: geocoding, offline: [:], nothingFound: [],
            context: context, requestedScope: .together,
            visiblePhotoIDs: ["p-munich-1", "p-munich-2"]
        )
        XCTAssertEqual(evalTogether2025.displayedSummary.countryCount, 1)
        XCTAssertEqual(evalTogether2025.displayedSummary.cityCount, 1)
        XCTAssertEqual(evalTogether2025.displayedSummary.countryCodes, ["DE"])
    }

    func testToggleVisibilityAndScopedOverlayFallback() {
        let soloCluster = PlaceCluster(id: "c-solo", level: .city, stopIDs: ["p-1"], center: GeoPoint(latitude: 35.0, longitude: 135.76), firstDate: day1)
        let snapshot = FootprintsSnapshot(
            cityClusters: [soloCluster], overviewSegments: [],
            cameraTarget: FootprintsCalculator.cameraTarget(for: [soloCluster])
        )
        let geocoding = ["c-solo": FootprintsGeocodeResult(countryCode: "JP", countryName: "Japan", cityName: "Kyoto")]
        let soloSignals = ["p-1": MapTogetherPhotoSignals(id: "p-1", owner: .me, dayKey: "2024-05-17")]

        // Solo user (no sharing, no partner, no together places): toggle hidden, scope forced to .all.
        let soloContext = MapTogetherContext(
            signalsByID: soloSignals, factsByID: [:], mePersonID: nil, partnerPersonID: nil,
            myFacePhotoIDs: [], partnerFacePhotoIDs: [], sharedTripIDs: [],
            hasPartnerOrSharing: false, isTopLevelFootprints: true
        )
        let soloEval = MapTogetherFootprints.evaluate(
            snapshot: snapshot, geocoding: geocoding, offline: [:], nothingFound: [],
            context: soloContext, requestedScope: .together
        )
        XCTAssertFalse(soloEval.showsToggle)
        XCTAssertEqual(soloEval.effectiveScope, .all)
        XCTAssertEqual(soloEval.displayedSummary.countryCount, 1)

        // Scoped overlay map (e.g. opened from a chapter): toggle hidden and scope forced to .all
        // even when partner/sharing is active and the window remembered `.together`.
        let scopedOverlayContext = MapTogetherContext(
            signalsByID: soloSignals, factsByID: [:], mePersonID: "me", partnerPersonID: "partner",
            myFacePhotoIDs: [], partnerFacePhotoIDs: [], sharedTripIDs: ["other-trip"],
            hasPartnerOrSharing: true, isTopLevelFootprints: false
        )
        let overlayEval = MapTogetherFootprints.evaluate(
            snapshot: snapshot, geocoding: geocoding, offline: [:], nothingFound: [],
            context: scopedOverlayContext, requestedScope: .together
        )
        XCTAssertFalse(overlayEval.showsToggle)
        XCTAssertEqual(overlayEval.effectiveScope, .all)

        // Centralized policy override flips overlay visibility without touching call sites.
        let allowOverlayPolicy = MacFootprintsScopePolicy(hidesOnScopedMapOverlay: false)
        let overlayAllowedEval = MapTogetherFootprints.evaluate(
            snapshot: snapshot, geocoding: geocoding, offline: [:], nothingFound: [],
            context: scopedOverlayContext, requestedScope: .together, policy: allowOverlayPolicy
        )
        XCTAssertTrue(overlayAllowedEval.showsToggle)
        XCTAssertEqual(overlayAllowedEval.effectiveScope, .together)
        XCTAssertEqual(overlayAllowedEval.displayedSummary.countryCount, 0)
    }

    func testOfflineUnnamedPlacesMatchFootprintsStatisticsCounts() {
        let shanghai = PlaceCluster(id: "c-sh", level: .city, stopIDs: ["sh-1"], center: GeoPoint(latitude: 31.23, longitude: 121.47), firstDate: day1)
        let kyoto = PlaceCluster(id: "c-ky", level: .city, stopIDs: ["ky-1", "ky-2"], center: GeoPoint(latitude: 35.0, longitude: 135.76), firstDate: day2)
        let sea = PlaceCluster(id: "c-sea", level: .city, stopIDs: ["sea-1"], center: GeoPoint(latitude: 0.0, longitude: 0.0), firstDate: day1)
        let snapshot = FootprintsSnapshot(
            cityClusters: [shanghai, kyoto, sea], overviewSegments: [],
            cameraTarget: FootprintsCalculator.cameraTarget(for: [shanghai, kyoto, sea])
        )
        let offline: [String: OfflinePlace] = [
            "c-sh": OfflinePlace(countryCode: "CN", town: nil),
            "c-ky": OfflinePlace(countryCode: "JP", town: nil)
        ]
        let nothingFound: Set<String> = ["c-sea"]
        let signals: [String: MapTogetherPhotoSignals] = [
            "sh-1": MapTogetherPhotoSignals(id: "sh-1", owner: .me, dayKey: "2024-05-17"),
            "ky-1": MapTogetherPhotoSignals(id: "ky-1", owner: .me, dayKey: "2024-05-18"),
            "ky-2": MapTogetherPhotoSignals(id: "ky-2", owner: .partner, dayKey: "2024-05-18"),
            "sea-1": MapTogetherPhotoSignals(id: "sea-1", owner: .me, dayKey: "2024-05-17")
        ]
        let context = MapTogetherContext(
            signalsByID: signals, factsByID: [:], mePersonID: nil, partnerPersonID: nil,
            myFacePhotoIDs: [], partnerFacePhotoIDs: [], sharedTripIDs: [],
            hasPartnerOrSharing: true, isTopLevelFootprints: true
        )

        let evalAll = MapTogetherFootprints.evaluate(
            snapshot: snapshot, geocoding: [:], offline: offline, nothingFound: nothingFound,
            context: context, requestedScope: .all
        )
        let statsAll = FootprintsCalculator.statistics(
            for: snapshot, geocoding: [:], offline: offline, nothingFound: nothingFound
        )
        XCTAssertEqual(evalAll.displayedSummary.countryCount, statsAll.countryCount)
        XCTAssertEqual(evalAll.displayedSummary.cityCount, statsAll.cityCount)
        XCTAssertEqual(evalAll.displayedSummary.countryCount, 2)
        XCTAssertEqual(evalAll.displayedSummary.cityCount, 0)

        let evalTogether = MapTogetherFootprints.evaluate(
            snapshot: snapshot, geocoding: [:], offline: offline, nothingFound: nothingFound,
            context: context, requestedScope: .together
        )
        XCTAssertEqual(evalTogether.displayedSummary.countryCount, 1)
        XCTAssertEqual(evalTogether.displayedSummary.countryCodes, ["JP"])
        XCTAssertEqual(evalTogether.displayedSummary.cityCount, 0)
        XCTAssertEqual(evalTogether.result.togetherPhotoIDs, ["ky-1", "ky-2"])
    }

    func testFilteredSnapshotPreservesClusterIDsNarrowsStopsAndDropsJourneysInTogetherMode() {
        let stopKyotoSolo = PhotoStop(id: "ky-solo", date: day1, coordinate: GeoPoint(latitude: 35.00, longitude: 135.75))
        let stopKyotoTogether = PhotoStop(id: "ky-tog", date: day2, coordinate: GeoPoint(latitude: 35.02, longitude: 135.77))
        let stopParisSolo = PhotoStop(id: "pa-solo", date: day1, coordinate: GeoPoint(latitude: 48.85, longitude: 2.35))
        let stopPlane = PhotoStop(id: "plane-1", date: day1.addingTimeInterval(3_600), coordinate: GeoPoint(latitude: 45.0, longitude: 60.0))

        let kyotoCluster = PlaceCluster(
            id: "city-ky-solo", level: .city, stopIDs: ["ky-solo", "ky-tog"],
            center: GeoPoint(latitude: 35.01, longitude: 135.76), firstDate: day1
        )
        let parisCluster = PlaceCluster(
            id: "city-pa-solo", level: .city, stopIDs: ["pa-solo"],
            center: GeoPoint(latitude: 48.85, longitude: 2.35), firstDate: day1
        )
        let journey = FootprintsJourney(
            cluster: PlaceCluster(id: "transit-plane-1", level: .city, stopIDs: ["plane-1"], center: stopPlane.coordinate, firstDate: stopPlane.date),
            fromClusterID: "city-pa-solo", toClusterID: "city-ky-solo"
        )
        let base = FootprintsSnapshot(
            cityClusters: [kyotoCluster, parisCluster],
            overviewSegments: [],
            cameraTarget: FootprintsCalculator.cameraTarget(for: [kyotoCluster, parisCluster]),
            probes: ["city-ky-solo": [stopKyotoSolo.coordinate!], "city-pa-solo": [stopParisSolo.coordinate!]],
            journeys: [journey]
        )

        let projected = MapTogetherFootprints.filteredSnapshot(
            from: base,
            keepingPhotoIDs: ["ky-tog"],
            orderedStops: [stopParisSolo, stopPlane, stopKyotoSolo, stopKyotoTogether],
            scope: .together
        )
        XCTAssertEqual(projected.cityClusters.map(\.id), ["city-ky-solo"], "Surviving cluster ID stays unchanged for geocoding cache reuse")
        XCTAssertEqual(projected.cityClusters.first?.stopIDs, ["ky-tog"])
        XCTAssertEqual(projected.cityClusters.first?.center, stopKyotoTogether.coordinate)
        XCTAssertTrue(projected.journeys.isEmpty, "In-transit journeys are omitted in Together scope")
        XCTAssertEqual(Set(projected.probes.keys), ["city-ky-solo"])
        XCTAssertTrue(projected.overviewSegments.isEmpty)
    }

    func testHasPartnerOrSharingCoversSharingPhaseTripsPartnerRelationAndPartnerPhotos() {
        XCTAssertFalse(MapTogetherFootprints.hasPartnerOrSharing(
            sharingPhase: .notShared, sharedTripIDs: [], partnerPersonID: nil,
            signalsByID: ["p1": MapTogetherPhotoSignals(id: "p1", owner: .me)]
        ))
        XCTAssertTrue(MapTogetherFootprints.hasPartnerOrSharing(
            sharingPhase: .shared(isOwner: true), sharedTripIDs: [], partnerPersonID: nil, signalsByID: [:]
        ))
        XCTAssertTrue(MapTogetherFootprints.hasPartnerOrSharing(
            sharingPhase: .notShared, sharedTripIDs: ["trip-1"], partnerPersonID: nil, signalsByID: [:]
        ))
        XCTAssertTrue(MapTogetherFootprints.hasPartnerOrSharing(
            sharingPhase: .notShared, sharedTripIDs: [], partnerPersonID: "person-partner", signalsByID: [:]
        ))
        XCTAssertTrue(MapTogetherFootprints.hasPartnerOrSharing(
            sharingPhase: .notShared, sharedTripIDs: [], partnerPersonID: nil,
            signalsByID: ["p2": MapTogetherPhotoSignals(id: "p2", owner: .partner)]
        ))
    }

    func testYearFilterPreservesQualificationForTimezoneSplitCouplePair() {
        // Couple visits Tokyo on local 2025-01-01 (Asia/Tokyo, UTC+9):
        // - p-tokyo-me: 2024-12-31 17:00 UTC (2025-01-01 02:00 JST) -> Calendar.current in Americas/UTC buckets into 2024
        // - p-tokyo-partner: 2025-01-01 06:00 UTC (2025-01-01 15:00 JST) -> 2025
        // Plus a solo 2025 photo in Reykjavik that must stay excluded in Together scope.
        let tokyo = PlaceCluster(
            id: "c-tokyo", level: .city, stopIDs: ["p-tokyo-me", "p-tokyo-partner"],
            center: GeoPoint(latitude: 35.68, longitude: 139.77), firstDate: dayNextYear
        )
        let reykjavik = PlaceCluster(
            id: "c-reykjavik", level: .city, stopIDs: ["p-ice-solo"],
            center: GeoPoint(latitude: 64.15, longitude: -21.94), firstDate: dayNextYear
        )
        let snapshot = FootprintsSnapshot(
            cityClusters: [tokyo, reykjavik],
            overviewSegments: [],
            cameraTarget: FootprintsCalculator.cameraTarget(for: [tokyo, reykjavik])
        )
        let geocoding: [String: FootprintsGeocodeResult] = [
            "c-tokyo": FootprintsGeocodeResult(countryCode: "JP", countryName: "Japan", cityName: "Tokyo"),
            "c-reykjavik": FootprintsGeocodeResult(countryCode: "IS", countryName: "Iceland", cityName: "Reykjavik")
        ]
        let signals: [String: MapTogetherPhotoSignals] = [
            "p-tokyo-me": MapTogetherPhotoSignals(
                id: "p-tokyo-me", owner: .me, dayKey: "2025-01-01",
                timeZoneOffsetMinutes: 540, timeZoneIdentifier: "Asia/Tokyo"
            ),
            "p-tokyo-partner": MapTogetherPhotoSignals(
                id: "p-tokyo-partner", owner: .partner, dayKey: "2025-01-01",
                timeZoneOffsetMinutes: 540, timeZoneIdentifier: "Asia/Tokyo"
            ),
            "p-ice-solo": MapTogetherPhotoSignals(id: "p-ice-solo", owner: .me, dayKey: "2025-06-01")
        ]
        let context = MapTogetherContext(
            signalsByID: signals, factsByID: [:], mePersonID: nil, partnerPersonID: nil,
            myFacePhotoIDs: [], partnerFacePhotoIDs: [], sharedTripIDs: [],
            hasPartnerOrSharing: true, isTopLevelFootprints: true
        )

        // Year 2025 keeps only partner's half of the timezone-split pair.
        let evalYear2025Together = MapTogetherFootprints.evaluate(
            snapshot: snapshot, geocoding: geocoding, offline: [:], nothingFound: [],
            context: context, requestedScope: .together,
            visiblePhotoIDs: ["p-tokyo-partner"]
        )
        XCTAssertEqual(evalYear2025Together.result.togetherPhotoIDs, ["p-tokyo-me", "p-tokyo-partner"])
        XCTAssertEqual(evalYear2025Together.displayedSummary.countryCount, 1)
        XCTAssertEqual(evalYear2025Together.displayedSummary.cityCount, 1)
        XCTAssertEqual(evalYear2025Together.displayedSummary.countryCodes, ["JP"])
        XCTAssertEqual(evalYear2025Together.displayedSummary.photoCount, 1)

        // Even if visiblePhotoIDs includes all 2025 photos (both together survivor and solo),
        // Together counts only Tokyo while All counts both Tokyo and Reykjavik.
        let evalYear2025Both = MapTogetherFootprints.evaluate(
            snapshot: snapshot, geocoding: geocoding, offline: [:], nothingFound: [],
            context: context, requestedScope: .together,
            visiblePhotoIDs: ["p-tokyo-partner", "p-ice-solo"]
        )
        XCTAssertEqual(evalYear2025Both.displayedSummary.countryCount, 1)
        XCTAssertEqual(evalYear2025Both.displayedSummary.cityCount, 1)
        XCTAssertEqual(evalYear2025Both.displayedSummary.countryCodes, ["JP"])

        let evalYear2025All = MapTogetherFootprints.evaluate(
            snapshot: snapshot, geocoding: geocoding, offline: [:], nothingFound: [],
            context: context, requestedScope: .all,
            visiblePhotoIDs: ["p-tokyo-partner", "p-ice-solo"]
        )
        XCTAssertEqual(evalYear2025All.displayedSummary.countryCount, 2)
        XCTAssertEqual(evalYear2025All.displayedSummary.cityCount, 2)
    }

    func testNeedsPinRebuildAfterGeocodingDetectsTogetherSetAndScopeChanges() {
        // Two separate city clusters in Tokyo on the same day: before geocoding,
        // each has its own cluster bucket (no match); once both geocode to JP/Tokyo,
        // they merge into one city bucket and qualify as Together.
        let west = PlaceCluster(id: "c-west", level: .city, stopIDs: ["p-me"], center: GeoPoint(latitude: 35.65, longitude: 139.60), firstDate: day1)
        let east = PlaceCluster(id: "c-east", level: .city, stopIDs: ["p-partner"], center: GeoPoint(latitude: 35.70, longitude: 139.95), firstDate: day1)
        let snapshot = FootprintsSnapshot(
            cityClusters: [west, east], overviewSegments: [],
            cameraTarget: FootprintsCalculator.cameraTarget(for: [west, east])
        )
        let signals: [String: MapTogetherPhotoSignals] = [
            "p-me": MapTogetherPhotoSignals(id: "p-me", owner: .me, dayKey: "2024-05-17"),
            "p-partner": MapTogetherPhotoSignals(id: "p-partner", owner: .partner, dayKey: "2024-05-17")
        ]
        let context = MapTogetherContext(
            signalsByID: signals, factsByID: [:], mePersonID: nil, partnerPersonID: nil,
            myFacePhotoIDs: [], partnerFacePhotoIDs: [], sharedTripIDs: [],
            hasPartnerOrSharing: true, isTopLevelFootprints: true
        )
        let geocoded: [String: FootprintsGeocodeResult] = [
            "c-west": FootprintsGeocodeResult(countryCode: "JP", countryName: "Japan", cityName: "Tokyo"),
            "c-east": FootprintsGeocodeResult(countryCode: "JP", countryName: "Japan", cityName: "Tokyo")
        ]

        let beforeTogether = MapTogetherFootprints.evaluate(
            snapshot: snapshot, geocoding: [:], offline: [:], nothingFound: [],
            context: context, requestedScope: .together
        )
        let afterTogether = MapTogetherFootprints.evaluate(
            snapshot: snapshot, geocoding: geocoded, offline: [:], nothingFound: [],
            context: context, requestedScope: .together
        )
        XCTAssertTrue(beforeTogether.result.togetherPhotoIDs.isEmpty)
        XCTAssertEqual(afterTogether.result.togetherPhotoIDs, ["p-me", "p-partner"])
        XCTAssertTrue(MapTogetherFootprints.needsPinRebuildAfterGeocoding(previous: beforeTogether, updated: afterTogether))
        XCTAssertFalse(MapTogetherFootprints.needsPinRebuildAfterGeocoding(previous: afterTogether, updated: afterTogether))

        // In .all scope, geocoding arrival does not require rebuilding pins.
        let beforeAll = MapTogetherFootprints.evaluate(
            snapshot: snapshot, geocoding: [:], offline: [:], nothingFound: [],
            context: context, requestedScope: .all
        )
        let afterAll = MapTogetherFootprints.evaluate(
            snapshot: snapshot, geocoding: geocoded, offline: [:], nothingFound: [],
            context: context, requestedScope: .all
        )
        XCTAssertFalse(MapTogetherFootprints.needsPinRebuildAfterGeocoding(previous: beforeAll, updated: afterAll))
    }
}
