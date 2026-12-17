import Foundation
import XCTest
@testable import MomentsCore

final class WishlistMatcherTests: XCTestCase {
    private let baseDate = Date(timeIntervalSince1970: 1_765_000_000)

    /// Simple deterministic stub for tests; production default wires `TogetherFootprintsFilter` once #675 merges.
    private func stubCityKey(countryCode: String?, cityName: String?) -> String? {
        guard let rawCity = cityName?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCity.isEmpty else {
            return nil
        }
        let country = stubCountryCode(countryCode) ?? "unknown"
        return "\(country)|\(rawCity.lowercased())"
    }

    private func stubCountryCode(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let upper = trimmed.uppercased()
        return upper == "UNKNOWN" ? nil : upper
    }

    private func date(daysAfterBase days: Double) -> Date {
        baseDate.addingTimeInterval(days * 86_400)
    }

    // MARK: - City-key auto-matching

    func testCityKeyMatchAggregatesPhotosOrdersDeterministicallyAndPicksTrip() {
        let wish = WishlistEntry(
            id: "wish-otaru",
            displayName: "Otaru",
            countryCode: "JP",
            cityName: "Otaru",
            coordinate: GeoPoint(latitude: 43.1907, longitude: 140.9947),
            createdAt: date(daysAfterBase: 0)
        )
        let photos = [
            WishlistPhotoEvidence(
                id: "p3", capturedAt: date(daysAfterBase: 12),
                countryCode: "jp", cityName: "  Otaru ", tripID: "trip-snow"
            ),
            WishlistPhotoEvidence(
                id: "p1", capturedAt: date(daysAfterBase: 10),
                countryCode: "JP", cityName: "OTARU", tripID: "trip-snow"
            ),
            WishlistPhotoEvidence(
                id: "p2", capturedAt: date(daysAfterBase: 10),
                countryCode: "JP", cityName: "Otaru", tripID: "trip-weekend"
            ),
            // Duplicate ID should not inflate count.
            WishlistPhotoEvidence(
                id: "p1", capturedAt: date(daysAfterBase: 10),
                countryCode: "JP", cityName: "Otaru", tripID: "trip-snow"
            ),
            // Unrelated city.
            WishlistPhotoEvidence(
                id: "p-other", capturedAt: date(daysAfterBase: 11),
                countryCode: "PT", cityName: "Lisbon", tripID: "trip-lisbon"
            ),
        ]

        let result = WishlistMatcher.evaluate(
            wishes: [wish],
            photos: photos,
            cityKey: stubCityKey,
            countryCode: stubCountryCode
        )

        XCTAssertEqual(result.pendingPrompts.count, 1)
        XCTAssertTrue(result.dismissedMatches.isEmpty)
        let match = try! XCTUnwrap(result.primaryPrompt)
        XCTAssertEqual(match.wishID, "wish-otaru")
        XCTAssertEqual(match.displayName, "Otaru")
        XCTAssertEqual(match.matchedCityKey, "JP|otaru")
        XCTAssertEqual(match.matchKind, .cityKey)
        XCTAssertEqual(match.photoIDs, ["p1", "p2", "p3"])
        XCTAssertEqual(match.photoCount, 3)
        XCTAssertEqual(match.suggestedTripID, "trip-snow")
        XCTAssertEqual(match.earliestPhotoDate, date(daysAfterBase: 10))
        XCTAssertEqual(match.latestPhotoDate, date(daysAfterBase: 12))
        XCTAssertEqual(result.action(for: match), .promptUser)
    }

    func testCustomInjectedCityKeyResolverControlsMatching() {
        let wish = WishlistEntry(id: "w1", displayName: "Hokkaido", countryCode: "JP", cityName: "Sapporo")
        let photo = WishlistPhotoEvidence(id: "p1", capturedAt: date(daysAfterBase: 1), countryCode: "JP", cityName: "Otaru")

        let result = WishlistMatcher.evaluate(
            wishes: [wish],
            photos: [photo],
            cityKey: { _, name in name == nil ? nil : "region:hokkaido" }
        )

        XCTAssertEqual(result.primaryPrompt?.wishID, "w1")
        XCTAssertEqual(result.primaryPrompt?.matchedCityKey, "region:hokkaido")
        XCTAssertEqual(result.primaryPrompt?.matchKind, .cityKey)
    }

    // MARK: - False-positive prevention

    func testPreExistingPhotosAndUndatedPhotosDoNotTriggerWhenWishHasCreatedAt() {
        let wish = WishlistEntry(
            id: "wish-kyoto",
            displayName: "Kyoto",
            countryCode: "JP",
            cityName: "Kyoto",
            createdAt: date(daysAfterBase: 10)
        )
        let oldAndUndated = [
            WishlistPhotoEvidence(id: "old", capturedAt: date(daysAfterBase: 9.99), countryCode: "JP", cityName: "Kyoto"),
            WishlistPhotoEvidence(id: "undated", capturedAt: nil, countryCode: "JP", cityName: "Kyoto"),
        ]

        let blocked = WishlistMatcher.evaluate(
            wishes: [wish],
            photos: oldAndUndated,
            cityKey: stubCityKey
        )
        XCTAssertTrue(blocked.pendingPrompts.isEmpty)

        // Exact creation timestamp is eligible.
        let exact = WishlistPhotoEvidence(id: "exact", capturedAt: date(daysAfterBase: 10), countryCode: "JP", cityName: "Kyoto")
        let matched = WishlistMatcher.evaluate(
            wishes: [wish],
            photos: oldAndUndated + [exact],
            cityKey: stubCityKey
        )
        XCTAssertEqual(matched.primaryPrompt?.photoIDs, ["exact"])

        // Disabling the date lower bound lets historical photos match.
        var relaxed = WishlistDisplayPolicy.default
        relaxed.requiresPhotoOnOrAfterWishCreation = false
        let relaxedResult = WishlistMatcher.evaluate(
            wishes: [wish],
            photos: oldAndUndated,
            policy: relaxed,
            cityKey: stubCityKey
        )
        XCTAssertEqual(relaxedResult.primaryPrompt?.photoIDs, ["undated", "old"])
    }

    func testVisitedWishesAndInTransitPhotosAreIgnored() {
        let visited = WishlistEntry(
            id: "w-visited",
            displayName: "Lisbon",
            countryCode: "PT",
            cityName: "Lisbon",
            coordinate: GeoPoint(latitude: 38.7223, longitude: -9.1393),
            visitedAt: date(daysAfterBase: 1)
        )
        let active = WishlistEntry(
            id: "w-active",
            displayName: "Reykjavik",
            countryCode: "IS",
            cityName: "Reykjavik",
            coordinate: GeoPoint(latitude: 64.1466, longitude: -21.9426)
        )
        let photos = [
            WishlistPhotoEvidence(
                id: "p-lisbon", capturedAt: date(daysAfterBase: 5),
                countryCode: "PT", cityName: "Lisbon",
                coordinate: GeoPoint(latitude: 38.7223, longitude: -9.1393)
            ),
            WishlistPhotoEvidence(
                id: "p-plane", capturedAt: date(daysAfterBase: 5),
                countryCode: "IS", cityName: "Reykjavik",
                coordinate: GeoPoint(latitude: 64.1466, longitude: -21.9426),
                isInTransit: true
            ),
        ]

        let result = WishlistMatcher.evaluate(
            wishes: [visited, active],
            photos: photos,
            cityKey: stubCityKey,
            countryCode: stubCountryCode
        )
        XCTAssertTrue(result.pendingPrompts.isEmpty)
        XCTAssertTrue(result.dismissedMatches.isEmpty)
    }

    func testDistinctNamedCitiesWithinRadiusDoNotFalsePositive() {
        // Kyoto and Uji are ~14 km apart (within 25 km), but both have distinct named city keys.
        let wish = WishlistEntry(
            id: "w-kyoto",
            displayName: "Kyoto",
            countryCode: "JP",
            cityName: "Kyoto",
            coordinate: GeoPoint(latitude: 35.0116, longitude: 135.7681)
        )
        let ujiPhoto = WishlistPhotoEvidence(
            id: "p-uji",
            capturedAt: date(daysAfterBase: 2),
            countryCode: "JP",
            cityName: "Uji",
            coordinate: GeoPoint(latitude: 34.8843, longitude: 135.7998)
        )

        let result = WishlistMatcher.evaluate(
            wishes: [wish],
            photos: [ujiPhoto],
            cityKey: stubCityKey,
            countryCode: stubCountryCode
        )
        XCTAssertTrue(result.pendingPrompts.isEmpty)
    }

    func testCoordinateFallbackRespectsRadiusAndCountryBorderGuard() {
        let shenzhenWish = WishlistEntry(
            id: "w-sz",
            displayName: "Shenzhen",
            countryCode: "CN",
            cityName: "Shenzhen",
            coordinate: GeoPoint(latitude: 22.5431, longitude: 114.0579)
        )
        // Ungeocoded photo ~20 km south in Hong Kong (different country code -> blocked).
        let hkPhoto = WishlistPhotoEvidence(
            id: "p-hk",
            capturedAt: date(daysAfterBase: 2),
            countryCode: "HK",
            cityName: nil,
            coordinate: GeoPoint(latitude: 22.3700, longitude: 114.1100)
        )
        // Ungeocoded photo ~4 km away in same country -> matches via coordinate proximity.
        let nearbyPhoto = WishlistPhotoEvidence(
            id: "p-sz-near",
            capturedAt: date(daysAfterBase: 3),
            countryCode: "CN",
            cityName: nil,
            coordinate: GeoPoint(latitude: 22.5600, longitude: 114.0800)
        )
        // Photo ~40 km away -> outside default 25 km radius.
        let farPhoto = WishlistPhotoEvidence(
            id: "p-far",
            capturedAt: date(daysAfterBase: 3),
            countryCode: "CN",
            cityName: nil,
            coordinate: GeoPoint(latitude: 22.9000, longitude: 114.0579)
        )

        let result = WishlistMatcher.evaluate(
            wishes: [shenzhenWish],
            photos: [hkPhoto, nearbyPhoto, farPhoto],
            cityKey: stubCityKey,
            countryCode: stubCountryCode
        )

        let match = try! XCTUnwrap(result.primaryPrompt)
        XCTAssertEqual(match.matchKind, .coordinateProximity)
        XCTAssertEqual(match.photoIDs, ["p-sz-near"])

        // Disabling fallback (0 or NaN) stops coordinate-only matches.
        var noFallback = WishlistDisplayPolicy.default
        noFallback.coordinateFallbackRadiusMeters = 0
        let disabledResult = WishlistMatcher.evaluate(
            wishes: [shenzhenWish],
            photos: [nearbyPhoto],
            policy: noFallback,
            cityKey: stubCityKey,
            countryCode: stubCountryCode
        )
        XCTAssertTrue(disabledResult.pendingPrompts.isEmpty)
        XCTAssertEqual(WishlistDisplayPolicy(coordinateFallbackRadiusMeters: .nan).coordinateFallbackRadiusMeters, 0)

        // Combining a city-key photo and a nearby ungeocoded photo aggregates both with `.cityKey`.
        let namedPhoto = WishlistPhotoEvidence(
            id: "p-sz-named",
            capturedAt: date(daysAfterBase: 2),
            countryCode: "CN",
            cityName: "Shenzhen",
            coordinate: GeoPoint(latitude: 22.5431, longitude: 114.0579)
        )
        let mixed = WishlistMatcher.evaluate(
            wishes: [shenzhenWish],
            photos: [namedPhoto, nearbyPhoto],
            cityKey: stubCityKey,
            countryCode: stubCountryCode
        )
        XCTAssertEqual(mixed.primaryPrompt?.matchKind, .cityKey)
        XCTAssertEqual(mixed.primaryPrompt?.photoIDs, ["p-sz-named", "p-sz-near"])
    }

    func testMinimumMatchingPhotosThresholdAndTripTieBreaking() {
        let wish = WishlistEntry(id: "w-cm", displayName: "Chiang Mai", countryCode: "TH", cityName: "Chiang Mai")
        let photos = [
            WishlistPhotoEvidence(id: "p1", capturedAt: date(daysAfterBase: 1), countryCode: "TH", cityName: "Chiang Mai", tripID: "trip-b"),
            WishlistPhotoEvidence(id: "p2", capturedAt: date(daysAfterBase: 2), countryCode: "TH", cityName: "Chiang Mai", tripID: "trip-a"),
            WishlistPhotoEvidence(id: "p3", capturedAt: date(daysAfterBase: 2), countryCode: "TH", cityName: "Chiang Mai", tripID: "   "),
        ]

        var strict = WishlistDisplayPolicy.default
        strict.minimumMatchingPhotos = 4
        XCTAssertTrue(
            WishlistMatcher.evaluate(wishes: [wish], photos: photos, policy: strict, cityKey: stubCityKey).pendingPrompts.isEmpty
        )

        // With threshold 2: both trips have 1 photo, trip-a has newer date -> trip-a wins.
        strict.minimumMatchingPhotos = 2
        let matched = WishlistMatcher.evaluate(wishes: [wish], photos: photos, policy: strict, cityKey: stubCityKey)
        XCTAssertEqual(matched.primaryPrompt?.suggestedTripID, "trip-a")

        // When count AND latest date tie, lexicographically smallest tripID wins.
        let tiedPhotos = [
            WishlistPhotoEvidence(id: "p1", capturedAt: date(daysAfterBase: 2), countryCode: "TH", cityName: "Chiang Mai", tripID: "trip-z"),
            WishlistPhotoEvidence(id: "p2", capturedAt: date(daysAfterBase: 2), countryCode: "TH", cityName: "Chiang Mai", tripID: "trip-a"),
        ]
        let tied = WishlistMatcher.evaluate(wishes: [wish], photos: tiedPhotos, policy: strict, cityKey: stubCityKey)
        XCTAssertEqual(tied.primaryPrompt?.suggestedTripID, "trip-a")
    }

    // MARK: - Priority ordering & ignore/dismiss state

    func testMultipleMatchesSortByRecencyThenPhotoCountAndDismissalAdvancesPrimary() {
        let wishes = [
            WishlistEntry(id: "w-older", displayName: "Lisbon", countryCode: "PT", cityName: "Lisbon"),
            WishlistEntry(id: "w-newer", displayName: "Otaru", countryCode: "JP", cityName: "Otaru"),
            WishlistEntry(id: "w-tied-more", displayName: "Reykjavik", countryCode: "IS", cityName: "Reykjavik"),
        ]
        let photos = [
            WishlistPhotoEvidence(id: "p1", capturedAt: date(daysAfterBase: 5), countryCode: "PT", cityName: "Lisbon"),
            WishlistPhotoEvidence(id: "p2", capturedAt: date(daysAfterBase: 10), countryCode: "JP", cityName: "Otaru"),
            WishlistPhotoEvidence(id: "p3", capturedAt: date(daysAfterBase: 10), countryCode: "IS", cityName: "Reykjavik"),
            WishlistPhotoEvidence(id: "p4", capturedAt: date(daysAfterBase: 10), countryCode: "IS", cityName: "Reykjavik"),
        ]

        let initial = WishlistMatcher.evaluate(wishes: wishes, photos: photos, cityKey: stubCityKey)
        // Both Reykjavik and Otaru share latestPhotoDate (day 10), but Reykjavik has 2 photos vs 1.
        XCTAssertEqual(initial.pendingPrompts.map(\.wishID), ["w-tied-more", "w-newer", "w-older"])

        var state = WishlistDismissalState.empty
        state.dismiss(initial.pendingPrompts[0], at: date(daysAfterBase: 11))

        let afterDismiss = WishlistMatcher.evaluate(
            wishes: wishes,
            photos: photos + [
                WishlistPhotoEvidence(id: "p5", capturedAt: date(daysAfterBase: 12), countryCode: "IS", cityName: "Reykjavik")
            ],
            dismissalState: state,
            cityKey: stubCityKey
        )
        XCTAssertEqual(afterDismiss.pendingPrompts.map(\.wishID), ["w-newer", "w-older"])
        XCTAssertEqual(afterDismiss.dismissedMatches.map(\.wishID), ["w-tied-more"])
        XCTAssertEqual(afterDismiss.primaryPrompt?.wishID, "w-newer")
        XCTAssertEqual(afterDismiss.matchedWishIDs, ["w-tied-more", "w-newer", "w-older"])
    }

    func testDismissalStatePersistenceEditInvalidationClearAndPrune() {
        var state = WishlistDismissalState.empty
        state.dismiss(wishID: "w1", cityKey: "JP|otaru", at: date(daysAfterBase: 3))
        state.dismiss(wishID: "w-deleted", cityKey: "PT|lisbon", at: date(daysAfterBase: 4))

        let encoded = state.encoded()
        let decoded = WishlistDismissalState.decode(encoded)
        XCTAssertEqual(decoded, state)
        XCTAssertEqual(WishlistDismissalState.decode(nil), .empty)
        XCTAssertEqual(WishlistDismissalState.decode("not-json"), .empty)

        // Same city stays dismissed; editing the wish to another city resumes matching.
        XCTAssertTrue(decoded.isDismissed(wishID: "w1", currentCityKey: "JP|otaru"))
        XCTAssertTrue(decoded.isDismissed(wishID: "w1", currentCityKey: nil))
        XCTAssertFalse(decoded.isDismissed(wishID: "w1", currentCityKey: "JP|kyoto"))

        var mutable = decoded
        mutable.prune(keepingWishIDs: ["w1"])
        XCTAssertEqual(mutable.dismissedWishIDs, ["w1"])

        mutable.clear(wishID: "w1")
        XCTAssertTrue(mutable.isEmpty)
        XCTAssertFalse(mutable.isDismissed(wishID: "w1", currentCityKey: "JP|otaru"))
    }

    // MARK: - Centralized display rules

    func testPolicySwitchesAndMapVisibilityHelpers() {
        let policy = WishlistDisplayPolicy.default
        XCTAssertTrue(policy.showsDashedPinsByDefault)
        XCTAssertTrue(policy.showsCountInMacStatsBar)
        XCTAssertTrue(policy.showsCountInFullScreenMap)
        XCTAssertTrue(policy.isAutoMatchingEnabled)
        XCTAssertTrue(policy.promptsBeforeArchiving)
        XCTAssertEqual(policy.maxDetailFieldCount, 3)

        let wishes = [
            WishlistEntry(id: "w-pin", displayName: "Otaru", coordinate: GeoPoint(latitude: 43.19, longitude: 140.99)),
            WishlistEntry(id: "w-nopin", displayName: "Somewhere", coordinate: nil),
            WishlistEntry(
                id: "w-done",
                displayName: "Kyoto",
                coordinate: GeoPoint(latitude: 35.01, longitude: 135.76),
                visitedAt: date(daysAfterBase: 1)
            ),
        ]

        XCTAssertEqual(WishlistMatcher.activeWishes(from: wishes).map(\.id), ["w-pin", "w-nopin"])
        XCTAssertEqual(WishlistMatcher.visitedWishes(from: wishes).map(\.id), ["w-done"])
        XCTAssertEqual(WishlistMatcher.visibleMapPins(from: wishes).map(\.id), ["w-pin"])
        XCTAssertTrue(WishlistMatcher.visibleMapPins(from: wishes, userShowsPins: false).isEmpty)
        XCTAssertEqual(WishlistMatcher.fullScreenMapCount(from: wishes), 2)
        XCTAssertEqual(WishlistMatcher.macStatsBarCount(from: wishes), 2)

        var hiddenPolicy = WishlistDisplayPolicy.default
        hiddenPolicy.showsDashedPinsByDefault = false
        hiddenPolicy.showsCountInFullScreenMap = false
        hiddenPolicy.showsCountInMacStatsBar = false
        hiddenPolicy.isAutoMatchingEnabled = false
        hiddenPolicy.promptsBeforeArchiving = false

        XCTAssertTrue(WishlistMatcher.visibleMapPins(from: wishes, policy: hiddenPolicy).isEmpty)
        XCTAssertEqual(WishlistMatcher.visibleMapPins(from: wishes, userShowsPins: true, policy: hiddenPolicy).map(\.id), ["w-pin"])
        XCTAssertNil(WishlistMatcher.fullScreenMapCount(from: wishes, policy: hiddenPolicy))
        XCTAssertNil(WishlistMatcher.macStatsBarCount(from: wishes, policy: hiddenPolicy))

        let photo = WishlistPhotoEvidence(id: "p1", capturedAt: date(daysAfterBase: 2), countryCode: "JP", cityName: "Otaru")
        let disabled = WishlistMatcher.evaluate(
            wishes: [WishlistEntry(id: "w1", displayName: "Otaru", countryCode: "JP", cityName: "Otaru")],
            photos: [photo],
            policy: hiddenPolicy,
            cityKey: stubCityKey
        )
        XCTAssertTrue(disabled.pendingPrompts.isEmpty)

        var autoArchivePolicy = WishlistDisplayPolicy.default
        autoArchivePolicy.promptsBeforeArchiving = false
        let autoMatched = WishlistMatcher.evaluate(
            wishes: [WishlistEntry(id: "w1", displayName: "Otaru", countryCode: "JP", cityName: "Otaru")],
            photos: [photo],
            policy: autoArchivePolicy,
            cityKey: stubCityKey
        )
        let match = try! XCTUnwrap(autoMatched.primaryPrompt)
        XCTAssertEqual(autoMatched.action(for: match, policy: autoArchivePolicy), .autoArchiveQuietly)
    }
}
