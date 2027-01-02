import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

final class MacWishlistTests: XCTestCase {
    private func makeInMemoryContainer() throws -> ModelContainer {
        let schema = Schema(SchemaV13.models)
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(for: schema, configurations: [config])
    }

    private func makeThrowawayDefaults() -> UserDefaults {
        let suite = "org.example.MomentsTests.wishlist.\(UUID().uuidString)"
        let defaults = temporaryDefaults(suite)!
        return defaults
    }

    func testPolicyGatesByFeatureFlagAndScopedMap() {
        XCTAssertTrue(CoupleRitualsFlag.defaultEnabled)
        let policy = MacWishlistPolicy.current
        XCTAssertFalse(policy.isAvailable(isTopLevelFootprints: true, featureEnabled: false))
        XCTAssertTrue(policy.isAvailable(isTopLevelFootprints: true, featureEnabled: true))
        XCTAssertFalse(policy.isAvailable(isTopLevelFootprints: false, featureEnabled: true))
    }

    @MainActor
    func testAddMarkVisitedReopenAndRemoveWishlistPlaceInMemory() throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let defaults = makeThrowawayDefaults()

        XCTAssertNil(MacWishlistBridge.addWish(displayName: "   ", cityName: nil, countryCode: nil, point: nil, reason: nil, in: context))

        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let added = try XCTUnwrap(MacWishlistBridge.addWish(
            displayName: "  Otaru  ",
            cityName: "  Otaru ",
            countryCode: "jp",
            point: GeoPoint(latitude: 43.1907, longitude: 140.9947),
            reason: "  Snow and hot soup curry.  ",
            in: context,
            now: createdAt
        ))
        XCTAssertEqual(added.displayName, "Otaru")
        XCTAssertEqual(added.cityName, "Otaru")
        XCTAssertEqual(added.countryCode, "JP")
        XCTAssertEqual(added.proposedByAccountID, MomentsAccount.localID)
        XCTAssertEqual(added.reason, "Snow and hot soup curry.")
        XCTAssertFalse(added.isVisited)

        let trip = Trip(id: "trip-winter", name: "Winter in Hokkaido")
        context.insert(trip)
        try context.save()

        let visitedAt = createdAt.addingTimeInterval(86_400 * 30)
        XCTAssertTrue(MacWishlistBridge.markVisited(added, visitedAt: visitedAt, tripID: trip.id, in: context, now: visitedAt))
        XCTAssertTrue(added.isVisited)
        XCTAssertEqual(added.visitedTripID, trip.id)
        XCTAssertEqual(MacWishlistBridge.tripNames(for: [added], in: context), [trip.id: "Winter in Hokkaido"])

        // Dismissing and reopening should clear dismissal state.
        let match = WishlistArrivalMatch(
            wishID: added.id, displayName: added.displayName, matchedCityKey: "JP|otaru",
            matchKind: .cityKey, photoIDs: ["p1"], suggestedTripID: trip.id,
            earliestPhotoDate: visitedAt, latestPhotoDate: visitedAt
        )
        _ = MacWishlistBridge.dismissArrival(match, in: defaults, now: visitedAt)
        XCTAssertTrue(MacWishlistBridge.readDismissalState(from: defaults).contains(wishID: added.id))

        XCTAssertTrue(MacWishlistBridge.reopen(added, in: context, dismissalStore: defaults, now: visitedAt))
        XCTAssertFalse(added.isVisited)
        XCTAssertNil(added.visitedTripID)
        XCTAssertFalse(MacWishlistBridge.readDismissalState(from: defaults).contains(wishID: added.id))

        XCTAssertTrue(MacWishlistBridge.remove(added, in: context, dismissalStore: defaults))
        let remaining = try context.fetch(FetchDescriptor<WishlistPlace>())
        XCTAssertTrue(remaining.isEmpty)
    }

    func testEvaluateArrivalMatchesCityAndCoordinateFallbackAndIgnoresInTransit() {
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        let afterCreated = created.addingTimeInterval(86_400 * 5)
        let beforeCreated = created.addingTimeInterval(-86_400 * 5)

        let kyotoWish = WishlistPlace(
            id: "wish-kyoto", displayName: "Kyoto", cityName: nil, countryCode: "JP",
            latitude: 35.01, longitude: 135.76, createdAt: created, updatedAt: created
        )
        let lisbonWish = WishlistPlace(
            id: "wish-lisbon", displayName: "Lisbon", cityName: "Lisbon", countryCode: "PT",
            latitude: 38.7223, longitude: -9.1393, createdAt: created, updatedAt: created
        )
        let oldTokyoWish = WishlistPlace(
            id: "wish-tokyo", displayName: "Tokyo", cityName: "Tokyo", countryCode: "JP",
            latitude: 35.68, longitude: 139.77, createdAt: created, updatedAt: created
        )

        let kyotoCluster = PlaceCluster(id: "c-kyoto", level: .city, stopIDs: ["p-kyoto-1", "p-kyoto-2"], center: GeoPoint(latitude: 35.0, longitude: 135.76), firstDate: afterCreated)
        let tokyoCluster = PlaceCluster(id: "c-tokyo", level: .city, stopIDs: ["p-tokyo-old"], center: GeoPoint(latitude: 35.68, longitude: 139.77), firstDate: beforeCreated)
        let lisbonJourney = FootprintsJourney(cluster: PlaceCluster(id: "j-lisbon", level: .city, stopIDs: ["p-lisbon-plane"], center: GeoPoint(latitude: 38.7223, longitude: -9.1393), firstDate: afterCreated), fromClusterID: nil, toClusterID: nil)

        let snapshot = FootprintsSnapshot(
            cityClusters: [kyotoCluster, tokyoCluster],
            overviewSegments: [],
            cameraTarget: FootprintsCalculator.cameraTarget(for: [kyotoCluster, tokyoCluster]),
            probes: [:],
            journeys: [lisbonJourney]
        )
        let geocoding: [String: FootprintsGeocodeResult] = [
            "c-kyoto": FootprintsGeocodeResult(countryCode: "JP", countryName: "Japan", cityName: "Kyoto"),
            "c-tokyo": FootprintsGeocodeResult(countryCode: "JP", countryName: "Japan", cityName: "Tokyo")
        ]
        let factsByID: [String: MapPhotoFacts] = [
            "p-kyoto-1": MapPhotoFacts(id: "p-kyoto-1", date: afterCreated, latitude: 35.0, longitude: 135.76),
            "p-kyoto-2": MapPhotoFacts(id: "p-kyoto-2", date: afterCreated.addingTimeInterval(600), latitude: 35.002, longitude: 135.762),
            "p-tokyo-old": MapPhotoFacts(id: "p-tokyo-old", date: beforeCreated, latitude: 35.68, longitude: 139.77),
            "p-lisbon-plane": MapPhotoFacts(id: "p-lisbon-plane", date: afterCreated, latitude: 38.7223, longitude: -9.1393)
        ]
        let signalsByID: [String: MapTogetherPhotoSignals] = [
            "p-kyoto-1": MapTogetherPhotoSignals(id: "p-kyoto-1", tripID: "trip-kyoto"),
            "p-kyoto-2": MapTogetherPhotoSignals(id: "p-kyoto-2", tripID: "trip-kyoto")
        ]
        let context = MapTogetherContext(
            signalsByID: signalsByID, factsByID: factsByID,
            mePersonID: nil, partnerPersonID: nil, myFacePhotoIDs: [], partnerFacePhotoIDs: [],
            sharedTripIDs: [], hasPartnerOrSharing: true, isTopLevelFootprints: true
        )

        let result = MacWishlistBridge.evaluate(MacWishlistMatchInput(
            wishes: MacWishlistBridge.entries(from: [kyotoWish, lisbonWish, oldTokyoWish]),
            snapshot: snapshot, geocoding: geocoding, offline: [:],
            context: context, manualCoordinates: [:], dismissalState: .empty
        ))
        XCTAssertEqual(result.pendingPrompts.count, 1)
        XCTAssertEqual(result.primaryPrompt?.wishID, "wish-kyoto")
        XCTAssertEqual(result.primaryPrompt?.photoCount, 2)
        XCTAssertEqual(result.primaryPrompt?.suggestedTripID, "trip-kyoto")

        // Dismissing persists to LocalDecision store and suppresses repeat prompt.
        let defaults = makeThrowawayDefaults()
        let dismissed = MacWishlistBridge.dismissArrival(result.primaryPrompt!, in: defaults, now: afterCreated)
        let afterDismiss = MacWishlistBridge.evaluate(MacWishlistMatchInput(
            wishes: MacWishlistBridge.entries(from: [kyotoWish, lisbonWish, oldTokyoWish]),
            snapshot: snapshot, geocoding: geocoding, offline: [:],
            context: context, manualCoordinates: [:], dismissalState: dismissed
        ))
        XCTAssertNil(afterDismiss.primaryPrompt)
        XCTAssertEqual(afterDismiss.dismissedMatches.count, 1)
    }

    /// One redraw asks for the match up to three times: it may run once, and it
    /// must follow every wish, photo, place name and answer at once.
    func testKeptMatchRunsOncePerChangeAndFollowsEveryChange() {
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        let kyoto = GeoPoint(latitude: 35.0, longitude: 135.76)
        let wish = WishlistEntry(id: "w", displayName: "Kyoto", countryCode: "JP", cityName: "Kyoto", coordinate: kyoto, createdAt: created)
        let farWish = WishlistEntry(id: "far", displayName: "Lisbon", countryCode: "PT", cityName: "Lisbon",
                                    coordinate: GeoPoint(latitude: 38.72, longitude: -9.14), createdAt: created)
        func snapshot(_ ids: [String]) -> FootprintsSnapshot {
            FootprintsSnapshot(
                cityClusters: [PlaceCluster(id: "c", level: .city, stopIDs: ids, center: kyoto, firstDate: created)],
                overviewSegments: [], cameraTarget: FootprintsSnapshot.empty.cameraTarget
            )
        }
        func context(_ ids: [String]) -> MapTogetherContext {
            let facts = ids.map { MapPhotoFacts(id: $0, date: created.addingTimeInterval(60), latitude: 10, longitude: 10) }
            return MapTogetherContext(
                signalsByID: [:], factsByID: Dictionary(uniqueKeysWithValues: facts.map { ($0.id, $0) }),
                mePersonID: nil, partnerPersonID: nil, myFacePhotoIDs: [], partnerFacePhotoIDs: [],
                sharedTripIDs: [], hasPartnerOrSharing: false, isTopLevelFootprints: true
            )
        }
        let kyotoName = ["c": FootprintsGeocodeResult(countryCode: "JP", countryName: "Japan", cityName: "Kyoto")]
        let lisbonName = ["c": FootprintsGeocodeResult(countryCode: "PT", countryName: "Portugal", cityName: "Lisbon")]
        let kept = LastResult<MacWishlistMatchInput, WishlistMatchResult>()
        func photosByWish(
            wishes: [WishlistEntry], ids: [String], geocoding: [String: FootprintsGeocodeResult] = [:],
            manual: [String: GeoPoint] = [:], dismissed: WishlistDismissalState = .empty
        ) -> [String: [String]] {
            let before = kept.runCount
            var result = WishlistMatchResult.empty
            for _ in 0..<3 {
                result = kept.value(for: MacWishlistMatchInput(
                    wishes: wishes, snapshot: snapshot(ids), geocoding: geocoding, offline: [:],
                    context: context(ids), manualCoordinates: manual, dismissalState: dismissed
                ), calculate: MacWishlistBridge.evaluate)
            }
            XCTAssertEqual(kept.runCount, before + 1)
            return Dictionary(uniqueKeysWithValues: result.pendingPrompts.map { ($0.wishID, $0.photoIDs) })
        }

        XCTAssertEqual(photosByWish(wishes: [wish], ids: ["a"]), [:])
        XCTAssertEqual(photosByWish(wishes: [wish], ids: ["a"], manual: ["a": kyoto]), ["w": ["a"]])
        XCTAssertEqual(photosByWish(wishes: [wish], ids: ["a"], geocoding: kyotoName), ["w": ["a"]])
        XCTAssertEqual(photosByWish(wishes: [wish], ids: ["a", "b"], geocoding: kyotoName), ["w": ["a", "b"]])
        XCTAssertEqual(photosByWish(wishes: [wish, farWish], ids: ["a", "b"], geocoding: lisbonName), ["far": ["a", "b"]])
        XCTAssertEqual(photosByWish(wishes: [wish], ids: ["a", "b"], geocoding: lisbonName), [:])
        var dismissed = WishlistDismissalState.empty
        dismissed.dismiss(wishID: "w", cityKey: "JP|kyoto", at: created)
        XCTAssertEqual(photosByWish(wishes: [wish], ids: ["a"], geocoding: kyotoName, dismissed: dismissed), [:])
        XCTAssertEqual(photosByWish(wishes: [wish], ids: ["a"], geocoding: kyotoName), ["w": ["a"]])
    }

    func testZoomedInPinTapUsesPinPopoverAndNeverSticksStatsPopoverTrue() {
        var state = MacWishlistUIState()

        // World view tap anchors on stats bar.
        state.handlePinTap(wishID: "wish-lisbon", showsWorldSummary: true)
        XCTAssertTrue(state.showingPopover)
        XCTAssertNil(state.pinPopoverID)
        XCTAssertTrue(state.isAnyPopoverOpen)

        // Zooming in hides worldSummary and must clear showingPopover so it cannot stick true.
        state.handleWorldSummaryVisibilityChange(isShown: false)
        XCTAssertFalse(state.showingPopover)
        XCTAssertFalse(state.isAnyPopoverOpen)

        // Tapping a dashed pin while zoomed in anchors on the pin instead of stranding showingPopover.
        state.handlePinTap(wishID: "wish-lisbon", showsWorldSummary: false)
        XCTAssertFalse(state.showingPopover)
        XCTAssertEqual(state.pinPopoverID, "wish-lisbon")
        XCTAssertEqual(state.highlightedID, "wish-lisbon")
        XCTAssertTrue(state.isAnyPopoverOpen)

        // Returning to Whole world clears the pin popover and must not unexpectedly pop open stats popover.
        state.handleWorldSummaryVisibilityChange(isShown: true)
        XCTAssertFalse(state.showingPopover)
        XCTAssertNil(state.pinPopoverID)
        XCTAssertFalse(state.isAnyPopoverOpen)

        // Hiding pins or removing the anchored wish closes any pin popover cleanly.
        state.handlePinTap(wishID: "wish-lisbon", showsWorldSummary: false)
        state.handleWishRemovedFromPins(wishID: "wish-lisbon")
        XCTAssertNil(state.pinPopoverID)
        state.handlePinTap(wishID: "wish-chiangmai", showsWorldSummary: false)
        state.handlePinsVisibilityChange(showsPins: false)
        XCTAssertNil(state.pinPopoverID)
    }

    func testHelpersFormatLocalizedCountryAndProposerInitial() {
        XCTAssertEqual(MacWishlistBridge.localizedCountryName(for: "jp", locale: Locale(identifier: "en_US")), "Japan")
        XCTAssertNil(MacWishlistBridge.localizedCountryName(for: "   ", locale: Locale(identifier: "en_US")))
        XCTAssertEqual(MacWishlistBridge.proposerInitial(for: "lina"), "L")
        XCTAssertEqual(MacWishlistBridge.proposerInitial(for: " 苏 "), "苏")
        XCTAssertEqual(MacWishlistBridge.proposerInitial(for: "  "), "?")
        XCTAssertNil(MacWishlistBridge.normalizedReason(" \n\t "))
        XCTAssertEqual(MacWishlistBridge.normalizedReason("  Hot springs  "), "Hot springs")
    }

    @MainActor
    func testSyntheticWishlistSeedFramesAllActivePinsWithinGlobeHorizon() throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let sampleURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("demo/sample-data.json")
        try DemoSeeder.seedIfNeeded(context: context, data: Data(contentsOf: sampleURL))
        try DemoSeeder.addSyntheticPlaceSamples(context: context, includeWishlistSamples: true, markKyotoTogether: false)

        let items = try context.fetch(FetchDescriptor<MediaItem>())
        let places = try context.fetch(FetchDescriptor<WishlistPlace>())
        let snapshot = FootprintsCalculator.snapshot(
            for: FootprintsCalculator.input(from: items, visibleItemIDs: nil)
        )
        let center = snapshot.cameraTarget.center
        let earthRadiusMetres = 6_371_000.0
        let horizonDegrees = acos(earthRadiusMetres / (earthRadiusMetres + snapshot.cameraTarget.distanceMetres)) * 180 / .pi

        let activePins = WishlistMatcher.visibleMapPins(from: MacWishlistBridge.entries(from: places), userShowsPins: true)
        XCTAssertEqual(Set(activePins.map(\.id)), ["demo-wish-kyoto", "demo-wish-lisbon", "demo-wish-chiangmai"])
        for pin in activePins {
            let point = try XCTUnwrap(pin.coordinate, "Active wish \(pin.id) missing coordinates")
            let angularDegrees = (center.distance(to: point) / earthRadiusMetres) * 180 / .pi
            XCTAssertLessThan(
                angularDegrees,
                horizonDegrees - 15,
                "Wish \(pin.id) is \(angularDegrees)° from globe centre \(center) (horizon \(horizonDegrees)°) and would be culled off the visible globe"
            )
        }

        // Only Kyoto should match as an arrival; the European framing stops must not falsely match Lisbon.
        let ordered = MapPhotoStops.ordered(items.map(MapPhotoFacts.init(item:)), visibleIDs: nil)
        let factsByID = Dictionary(ordered.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let mapContext = MapTogetherContext(
            signalsByID: [:], factsByID: factsByID,
            mePersonID: nil, partnerPersonID: nil, myFacePhotoIDs: [], partnerFacePhotoIDs: [],
            sharedTripIDs: [], hasPartnerOrSharing: false, isTopLevelFootprints: true
        )
        let matchResult = MacWishlistBridge.evaluate(MacWishlistMatchInput(
            wishes: MacWishlistBridge.entries(from: places), snapshot: snapshot, geocoding: [:], offline: [:],
            context: mapContext, manualCoordinates: [:], dismissalState: .empty
        ))
        XCTAssertEqual(matchResult.pendingPrompts.map(\.wishID), ["demo-wish-kyoto"])
    }
}
