import Foundation
import XCTest
@testable import MomentsCore

final class WishlistMatcherTests: XCTestCase {
    private let baseDate = Date(timeIntervalSince1970: 1_765_000_000)

    private func date(daysAfterBase days: Double) -> Date {
        baseDate.addingTimeInterval(days * 86_400)
    }

    func testCityNamesAreFoldedOncePerPlaceNotPerPhoto() {
        let wish = WishlistEntry(id: "w", displayName: "Kyoto", countryCode: "JP", cityName: "Kyoto")
        let photos = (0..<300).map {
            WishlistPhotoEvidence(id: "p\($0)", countryCode: "JP", cityName: ["Kyoto", "Osaka"][$0 % 2])
        }
        var asked = 0
        let result = WishlistMatcher.evaluate(wishes: [wish], photos: photos, cityKey: { country, city in
            asked += 1
            return TogetherFootprintsFilter.canonicalCityKey(countryCode: country, cityName: city)
        })
        // Two keys (with and without the country) for the wish and for each of the two places.
        XCTAssertEqual(asked, 6)
        XCTAssertEqual(result.primaryPrompt?.photoCount, 150)
    }

    // MARK: - City-key auto-matching

    func testCityKeyMatchAggregatesPhotosOrdersDeterministicallyAndPicksTrip() throws {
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
            photos: photos
        )

        XCTAssertEqual(result.pendingPrompts.count, 1)
        XCTAssertTrue(result.dismissedMatches.isEmpty)
        let match = try XCTUnwrap(result.primaryPrompt)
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

    func testDefaultNormalizerMatchesDifferentCaseDiacriticsAndUnknownCountry() {
        let wishes = [
            WishlistEntry(id: "w-diacritic", displayName: "Zürich", countryCode: "ch", cityName: "Zürich"),
            WishlistEntry(id: "w-case", displayName: "Kénitra", countryCode: "MA", cityName: "KÉNITRA"),
            WishlistEntry(id: "w-unknown", displayName: "São Paulo", countryCode: "UNKNOWN", cityName: "São Paulo"),
        ]
        let photos = [
            WishlistPhotoEvidence(id: "p-ch", capturedAt: date(daysAfterBase: 1), countryCode: "CH", cityName: "zurich"),
            WishlistPhotoEvidence(id: "p-ma", capturedAt: date(daysAfterBase: 2), countryCode: "ma", cityName: "kenitra"),
            WishlistPhotoEvidence(id: "p-br", capturedAt: date(daysAfterBase: 3), countryCode: nil, cityName: "sao paulo"),
        ]

        let result = WishlistMatcher.evaluate(wishes: wishes, photos: photos)
        let byWishID = Dictionary(uniqueKeysWithValues: result.pendingPrompts.map { ($0.wishID, $0) })

        XCTAssertEqual(byWishID["w-diacritic"]?.matchedCityKey, "CH|zurich")
        XCTAssertEqual(byWishID["w-diacritic"]?.photoIDs, ["p-ch"])
        XCTAssertEqual(byWishID["w-case"]?.matchedCityKey, "MA|kenitra")
        XCTAssertEqual(byWishID["w-case"]?.photoIDs, ["p-ma"])
        XCTAssertEqual(byWishID["w-unknown"]?.matchedCityKey, "unknown|sao paulo")
        XCTAssertEqual(byWishID["w-unknown"]?.photoIDs, ["p-br"])
    }

    func testUnknownCountryMatchesKnownCountryWithoutMatchingHomonymousCitiesAcrossCountries() throws {
        // Wish without country matches geocoded photo with country, and vice versa;
        // FR|paris and US|paris stay distinct.
        let wishes = [
            WishlistEntry(
                id: "w-kyoto-no-cc",
                displayName: "Kyoto",
                countryCode: nil,
                cityName: "Kyoto",
                coordinate: GeoPoint(latitude: 35.0116, longitude: 135.7681)
            ),
            WishlistEntry(
                id: "w-otaru-jp",
                displayName: "Otaru",
                countryCode: "JP",
                cityName: "Otaru"
            ),
            WishlistEntry(
                id: "w-paris-fr",
                displayName: "Paris",
                countryCode: "FR",
                cityName: "Paris"
            ),
        ]
        let photos = [
            WishlistPhotoEvidence(
                id: "p-kyoto-jp",
                capturedAt: date(daysAfterBase: 1),
                countryCode: "JP",
                cityName: "Kyoto",
                coordinate: GeoPoint(latitude: 35.0116, longitude: 135.7681)
            ),
            WishlistPhotoEvidence(
                id: "p-otaru-unknown",
                capturedAt: date(daysAfterBase: 2),
                countryCode: "UNKNOWN",
                cityName: "Otaru"
            ),
            WishlistPhotoEvidence(
                id: "p-paris-us",
                capturedAt: date(daysAfterBase: 3),
                countryCode: "US",
                cityName: "Paris"
            ),
        ]

        let result = WishlistMatcher.evaluate(wishes: wishes, photos: photos)
        let byID = Dictionary(uniqueKeysWithValues: result.pendingPrompts.map { ($0.wishID, $0) })

        XCTAssertEqual(Set(byID.keys), ["w-kyoto-no-cc", "w-otaru-jp"])
        XCTAssertEqual(byID["w-kyoto-no-cc"]?.matchKind, .cityKey)
        XCTAssertEqual(byID["w-kyoto-no-cc"]?.photoIDs, ["p-kyoto-jp"])
        XCTAssertEqual(byID["w-otaru-jp"]?.matchKind, .cityKey)
        XCTAssertEqual(byID["w-otaru-jp"]?.photoIDs, ["p-otaru-unknown"])
        XCTAssertNil(byID["w-paris-fr"])

        // Coordinate fallback also works when wish lacks countryCode and photo lacks cityName.
        let ungeocodedNearKyoto = WishlistPhotoEvidence(
            id: "p-kyoto-raw",
            capturedAt: date(daysAfterBase: 4),
            countryCode: "JP",
            cityName: nil,
            coordinate: GeoPoint(latitude: 35.0150, longitude: 135.7700)
        )
        let coordFallback = WishlistMatcher.evaluate(wishes: [wishes[0]], photos: [ungeocodedNearKyoto])
        let coordMatch = try XCTUnwrap(coordFallback.primaryPrompt)
        XCTAssertEqual(coordMatch.matchKind, .coordinateProximity)
        XCTAssertEqual(coordMatch.photoIDs, ["p-kyoto-raw"])
    }

    func testSentinelDatesAndDuplicateWishIDsAreHandledSafely() throws {
        let wishWithCreatedAt = WishlistEntry(
            id: "w-dated",
            displayName: "Kyoto",
            countryCode: "JP",
            cityName: "Kyoto",
            createdAt: date(daysAfterBase: 10)
        )
        let sentinelPhotos = [
            WishlistPhotoEvidence(id: "p-past", capturedAt: .distantPast, countryCode: "JP", cityName: "Kyoto"),
            WishlistPhotoEvidence(id: "p-future", capturedAt: .distantFuture, countryCode: "JP", cityName: "Kyoto"),
            WishlistPhotoEvidence(
                id: "p-nan",
                capturedAt: Date(timeIntervalSinceReferenceDate: .nan),
                countryCode: "JP",
                cityName: "Kyoto"
            ),
        ]
        // Sentinel dates are treated as undated, so none qualify when wish has a real createdAt.
        XCTAssertTrue(WishlistMatcher.evaluate(wishes: [wishWithCreatedAt], photos: sentinelPhotos).pendingPrompts.isEmpty)

        // When wish.createdAt itself is a sentinel (or nil), sentinel photo dates still stay nil in bounds
        // and never hijack primaryPrompt ahead of a real dated arrival.
        let wishes = [
            WishlistEntry(id: "w-b", displayName: "Otaru", countryCode: "JP", cityName: "Otaru", createdAt: .distantPast),
            // Duplicate wish ID should be ignored (first-wins).
            WishlistEntry(id: "w-b", displayName: "Otaru Duplicate", countryCode: "JP", cityName: "Otaru"),
            WishlistEntry(id: "w-a", displayName: "Lisbon", countryCode: "PT", cityName: "Lisbon"),
            WishlistEntry(id: "w-real", displayName: "Reykjavik", countryCode: "IS", cityName: "Reykjavik"),
        ]
        let photos = [
            WishlistPhotoEvidence(id: "p-otaru", capturedAt: .distantFuture, countryCode: "JP", cityName: "Otaru"),
            WishlistPhotoEvidence(id: "p-lisbon", capturedAt: .distantPast, countryCode: "PT", cityName: "Lisbon"),
            WishlistPhotoEvidence(id: "p-real", capturedAt: date(daysAfterBase: 5), countryCode: "IS", cityName: "Reykjavik"),
        ]

        let result = WishlistMatcher.evaluate(wishes: wishes, photos: photos)
        // Dated match sorts first; undated matches tie-break by wishID ascending ("w-a" before "w-b").
        XCTAssertEqual(result.pendingPrompts.map(\.wishID), ["w-real", "w-a", "w-b"])
        XCTAssertEqual(result.pendingPrompts.count + result.dismissedMatches.count, result.matchedWishIDs.count)

        let lisbon = try XCTUnwrap(result.pendingPrompts.first(where: { $0.wishID == "w-a" }))
        XCTAssertNil(lisbon.earliestPhotoDate)
        XCTAssertNil(lisbon.latestPhotoDate)
        let otaru = try XCTUnwrap(result.pendingPrompts.first(where: { $0.wishID == "w-b" }))
        XCTAssertEqual(otaru.displayName, "Otaru")
        XCTAssertNil(otaru.earliestPhotoDate)
        XCTAssertNil(otaru.latestPhotoDate)
    }

    func testResultActionChecksPendingMembershipAndAutoMatchingFlag() throws {
        let wishes = [
            WishlistEntry(id: "w-pending", displayName: "Otaru", countryCode: "JP", cityName: "Otaru"),
            WishlistEntry(id: "w-dismissed", displayName: "Lisbon", countryCode: "PT", cityName: "Lisbon"),
        ]
        let photos = [
            WishlistPhotoEvidence(id: "p1", capturedAt: date(daysAfterBase: 2), countryCode: "JP", cityName: "Otaru"),
            WishlistPhotoEvidence(id: "p2", capturedAt: date(daysAfterBase: 3), countryCode: "PT", cityName: "Lisbon"),
        ]
        var dismissals = WishlistDismissalState.empty
        dismissals.dismiss(wishID: "w-dismissed", cityKey: "PT|lisbon", at: date(daysAfterBase: 4))

        let result = WishlistMatcher.evaluate(wishes: wishes, photos: photos, dismissalState: dismissals)
        let pendingMatch = try XCTUnwrap(result.pendingPrompts.first)
        let dismissedMatch = try XCTUnwrap(result.dismissedMatches.first)

        XCTAssertEqual(result.action(for: pendingMatch), .promptUser)
        XCTAssertNil(result.action(for: dismissedMatch))

        let disabledPolicy = WishlistDisplayPolicy(isAutoMatchingEnabled: false)
        XCTAssertNil(result.action(for: pendingMatch, policy: disabledPolicy))

        let autoArchivePolicy = WishlistDisplayPolicy(promptsBeforeArchiving: false)
        XCTAssertEqual(result.action(for: pendingMatch, policy: autoArchivePolicy), .autoArchiveQuietly)
        XCTAssertNil(result.action(for: dismissedMatch, policy: autoArchivePolicy))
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
            photos: oldAndUndated
        )
        XCTAssertTrue(blocked.pendingPrompts.isEmpty)

        // Exact creation timestamp is eligible.
        let exact = WishlistPhotoEvidence(id: "exact", capturedAt: date(daysAfterBase: 10), countryCode: "JP", cityName: "Kyoto")
        let matched = WishlistMatcher.evaluate(
            wishes: [wish],
            photos: oldAndUndated + [exact]
        )
        XCTAssertEqual(matched.primaryPrompt?.photoIDs, ["exact"])

        // Disabling the date lower bound lets historical photos match.
        let relaxed = WishlistDisplayPolicy(requiresPhotoOnOrAfterWishCreation: false)
        let relaxedResult = WishlistMatcher.evaluate(
            wishes: [wish],
            photos: oldAndUndated,
            policy: relaxed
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
            photos: photos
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
            photos: [ujiPhoto]
        )
        XCTAssertTrue(result.pendingPrompts.isEmpty)
    }

    func testCoordinateFallbackRespectsRadiusAndCountryBorderGuard() throws {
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
            photos: [hkPhoto, nearbyPhoto, farPhoto]
        )

        let match = try XCTUnwrap(result.primaryPrompt)
        XCTAssertEqual(match.matchKind, .coordinateProximity)
        XCTAssertEqual(match.photoIDs, ["p-sz-near"])

        // Disabling fallback (0, negative, NaN, or infinity) stops coordinate-only matches.
        let noFallback = WishlistDisplayPolicy(coordinateFallbackRadiusMeters: 0)
        let disabledResult = WishlistMatcher.evaluate(
            wishes: [shenzhenWish],
            photos: [nearbyPhoto],
            policy: noFallback
        )
        XCTAssertTrue(disabledResult.pendingPrompts.isEmpty)
        XCTAssertEqual(WishlistDisplayPolicy(coordinateFallbackRadiusMeters: .nan).coordinateFallbackRadiusMeters, 0)
        XCTAssertEqual(WishlistDisplayPolicy(coordinateFallbackRadiusMeters: .infinity).coordinateFallbackRadiusMeters, 0)
        XCTAssertEqual(WishlistDisplayPolicy(coordinateFallbackRadiusMeters: -500).coordinateFallbackRadiusMeters, 0)

        let infinitePolicy = WishlistDisplayPolicy(coordinateFallbackRadiusMeters: .infinity)
        XCTAssertTrue(WishlistMatcher.evaluate(wishes: [shenzhenWish], photos: [farPhoto], policy: infinitePolicy).pendingPrompts.isEmpty)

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
            photos: [namedPhoto, nearbyPhoto]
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

        let strictFour = WishlistDisplayPolicy(minimumMatchingPhotos: 4)
        XCTAssertTrue(
            WishlistMatcher.evaluate(wishes: [wish], photos: photos, policy: strictFour).pendingPrompts.isEmpty
        )

        // Clamped minimumMatchingPhotos <= 0 never emits bogus 0-photo matches.
        let zeroMinPolicy = WishlistDisplayPolicy(minimumMatchingPhotos: 0)
        let negativeMinPolicy = WishlistDisplayPolicy(minimumMatchingPhotos: -3)
        XCTAssertEqual(zeroMinPolicy.minimumMatchingPhotos, 1)
        XCTAssertEqual(negativeMinPolicy.minimumMatchingPhotos, 1)
        XCTAssertTrue(
            WishlistMatcher.evaluate(
                wishes: [wish],
                photos: [WishlistPhotoEvidence(id: "p-other", capturedAt: date(daysAfterBase: 1), countryCode: "JP", cityName: "Kyoto")],
                policy: zeroMinPolicy
            ).pendingPrompts.isEmpty
        )

        // With threshold 2: both trips have 1 photo, trip-a has newer date -> trip-a wins.
        let strictTwo = WishlistDisplayPolicy(minimumMatchingPhotos: 2)
        let matched = WishlistMatcher.evaluate(wishes: [wish], photos: photos, policy: strictTwo)
        XCTAssertEqual(matched.primaryPrompt?.suggestedTripID, "trip-a")

        // When count AND latest date tie, lexicographically smallest tripID wins.
        let tiedPhotos = [
            WishlistPhotoEvidence(id: "p1", capturedAt: date(daysAfterBase: 2), countryCode: "TH", cityName: "Chiang Mai", tripID: "trip-z"),
            WishlistPhotoEvidence(id: "p2", capturedAt: date(daysAfterBase: 2), countryCode: "TH", cityName: "Chiang Mai", tripID: "trip-a"),
        ]
        let tied = WishlistMatcher.evaluate(wishes: [wish], photos: tiedPhotos, policy: strictTwo)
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

        let initial = WishlistMatcher.evaluate(wishes: wishes, photos: photos)
        // Both Reykjavik and Otaru share latestPhotoDate (day 10), but Reykjavik has 2 photos vs 1.
        XCTAssertEqual(initial.pendingPrompts.map(\.wishID), ["w-tied-more", "w-newer", "w-older"])

        var state = WishlistDismissalState.empty
        state.dismiss(initial.pendingPrompts[0], at: date(daysAfterBase: 11))

        let afterDismiss = WishlistMatcher.evaluate(
            wishes: wishes,
            photos: photos + [
                WishlistPhotoEvidence(id: "p5", capturedAt: date(daysAfterBase: 12), countryCode: "IS", cityName: "Reykjavik")
            ],
            dismissalState: state
        )
        XCTAssertEqual(afterDismiss.pendingPrompts.map(\.wishID), ["w-newer", "w-older"])
        XCTAssertEqual(afterDismiss.dismissedMatches.map(\.wishID), ["w-tied-more"])
        XCTAssertEqual(afterDismiss.primaryPrompt?.wishID, "w-newer")
        XCTAssertEqual(afterDismiss.matchedWishIDs, ["w-tied-more", "w-newer", "w-older"])
    }

    func testDismissalStatePersistenceEditInvalidationClearAndPrune() throws {
        XCTAssertEqual(WishlistDismissalState.decisionKey, "moments.wishlist.dismissedArrivals")

        var state = WishlistDismissalState.empty
        state.dismiss(wishID: "w1", cityKey: "JP|otaru", countrylessCityKey: "unknown|otaru", at: date(daysAfterBase: 3))
        state.dismiss(wishID: "w-deleted", cityKey: "PT|lisbon", at: date(daysAfterBase: 4))
        // Whitespace-only keys normalize to nil (pin-only dismissal).
        state.dismiss(wishID: "w-pin", cityKey: "   ", at: date(daysAfterBase: 5))

        let encoded = state.encoded()
        let decoded = WishlistDismissalState.decode(encoded)
        XCTAssertEqual(decoded, state)
        XCTAssertEqual(WishlistDismissalState.decode(nil), .empty)
        XCTAssertEqual(WishlistDismissalState.decode("not-json"), .empty)
        XCTAssertNil(decoded.recordsByWishID["w-pin"]?.dismissedCityKey)

        // contains(wishID:) is unconditional; isDismissed checks place identity.
        XCTAssertTrue(decoded.contains(wishID: "w1"))
        XCTAssertFalse(decoded.contains(wishID: "w-missing"))

        // Named city: same key stays dismissed; editing to nil (pin-only) or another city invalidates.
        XCTAssertTrue(decoded.isDismissed(wishID: "w1", currentCityKey: "JP|otaru", currentCountrylessCityKey: "unknown|otaru"))
        XCTAssertFalse(decoded.isDismissed(wishID: "w1", currentCityKey: nil))
        XCTAssertFalse(decoded.isDismissed(wishID: "w1", currentCityKey: "JP|kyoto", currentCountrylessCityKey: "unknown|kyoto"))

        // Pin-only: stays dismissed while pin-only; editing to a named city invalidates.
        XCTAssertTrue(decoded.isDismissed(wishID: "w-pin", currentCityKey: nil))
        XCTAssertFalse(decoded.isDismissed(wishID: "w-pin", currentCityKey: "JP|kyoto", currentCountrylessCityKey: "unknown|kyoto"))

        // Country-code enrichment ("unknown|otaru" -> "JP|otaru") preserves dismissal end-to-end.
        let unenrichedWish = WishlistEntry(id: "w-enrich", displayName: "Otaru", countryCode: nil, cityName: "Otaru")
        let otaruPhoto = WishlistPhotoEvidence(id: "p1", capturedAt: date(daysAfterBase: 6), countryCode: "JP", cityName: "Otaru")
        let firstEval = WishlistMatcher.evaluate(wishes: [unenrichedWish], photos: [otaruPhoto])
        let firstMatch = try XCTUnwrap(firstEval.primaryPrompt)
        var enrichState = WishlistDismissalState.empty
        enrichState.dismiss(firstMatch, at: date(daysAfterBase: 7))

        let enrichedWish = WishlistEntry(id: "w-enrich", displayName: "Otaru", countryCode: "JP", cityName: "Otaru")
        let afterEnrich = WishlistMatcher.evaluate(wishes: [enrichedWish], photos: [otaruPhoto], dismissalState: enrichState)
        XCTAssertTrue(afterEnrich.pendingPrompts.isEmpty)
        XCTAssertEqual(afterEnrich.dismissedMatches.map(\.wishID), ["w-enrich"])

        // Homonymous city edited to a different country ("FR|paris" -> "US|paris") is NOT suppressed.
        var parisState = WishlistDismissalState.empty
        parisState.dismiss(wishID: "w-paris", cityKey: "FR|paris", countrylessCityKey: "unknown|paris", at: date(daysAfterBase: 7))
        XCTAssertFalse(parisState.isDismissed(wishID: "w-paris", currentCityKey: "US|paris", currentCountrylessCityKey: "unknown|paris"))

        var mutable = decoded
        mutable.prune(keepingWishIDs: ["w1"])
        XCTAssertEqual(mutable.dismissedWishIDs, ["w1"])

        mutable.clear(wishID: "w1")
        XCTAssertTrue(mutable.isEmpty)
        XCTAssertFalse(mutable.isDismissed(wishID: "w1", currentCityKey: "JP|otaru"))
    }

    // MARK: - Centralized display rules

    func testPolicySwitchesAndMapVisibilityHelpers() throws {
        let policy = WishlistDisplayPolicy.default
        XCTAssertTrue(policy.showsDashedPinsByDefault)
        XCTAssertTrue(policy.showsCountInMacStatsBar)
        XCTAssertTrue(policy.showsCountInFullScreenMap)
        XCTAssertTrue(policy.isAutoMatchingEnabled)
        XCTAssertTrue(policy.promptsBeforeArchiving)
        XCTAssertFalse(policy.allowsSeasonTag)
        XCTAssertFalse(policy.allowsReferencePhoto)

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

        XCTAssertEqual(WishlistMatcher.visibleMapPins(from: wishes).map(\.id), ["w-pin"])
        XCTAssertTrue(WishlistMatcher.visibleMapPins(from: wishes, userShowsPins: false).isEmpty)
        XCTAssertEqual(WishlistMatcher.visibleCount(from: wishes, for: .fullScreenMap), 2)
        XCTAssertEqual(WishlistMatcher.visibleCount(from: wishes, for: .macStatsBar), 2)

        let hiddenPolicy = WishlistDisplayPolicy(
            showsDashedPinsByDefault: false,
            showsCountInMacStatsBar: false,
            showsCountInFullScreenMap: false,
            isAutoMatchingEnabled: false,
            promptsBeforeArchiving: false
        )

        XCTAssertTrue(WishlistMatcher.visibleMapPins(from: wishes, policy: hiddenPolicy).isEmpty)
        XCTAssertEqual(WishlistMatcher.visibleMapPins(from: wishes, userShowsPins: true, policy: hiddenPolicy).map(\.id), ["w-pin"])
        XCTAssertNil(WishlistMatcher.visibleCount(from: wishes, for: .fullScreenMap, policy: hiddenPolicy))
        XCTAssertNil(WishlistMatcher.visibleCount(from: wishes, for: .macStatsBar, policy: hiddenPolicy))

        let photo = WishlistPhotoEvidence(id: "p1", capturedAt: date(daysAfterBase: 2), countryCode: "JP", cityName: "Otaru")
        let disabled = WishlistMatcher.evaluate(
            wishes: [WishlistEntry(id: "w1", displayName: "Otaru", countryCode: "JP", cityName: "Otaru")],
            photos: [photo],
            policy: hiddenPolicy
        )
        XCTAssertTrue(disabled.pendingPrompts.isEmpty)

        let autoArchivePolicy = WishlistDisplayPolicy(promptsBeforeArchiving: false)
        let autoMatched = WishlistMatcher.evaluate(
            wishes: [WishlistEntry(id: "w1", displayName: "Otaru", countryCode: "JP", cityName: "Otaru")],
            photos: [photo],
            policy: autoArchivePolicy
        )
        let match = try XCTUnwrap(autoMatched.primaryPrompt)
        XCTAssertEqual(autoMatched.action(for: match, policy: autoArchivePolicy), .autoArchiveQuietly)
    }
}
