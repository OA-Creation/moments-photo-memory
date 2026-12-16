import Foundation
import XCTest
@testable import MomentsCore

final class TogetherFootprintsFilterTests: XCTestCase {
    func testEmptyInputReturnsEmptySummariesAndHiddenBar() {
        let result = TogetherFootprintsFilter.evaluate(photos: [])

        XCTAssertEqual(result.all, .empty)
        XCTAssertEqual(result.together, .empty)
        XCTAssertTrue(result.all.isEmpty)
        XCTAssertFalse(result.all.hasAnyPlace)
        XCTAssertTrue(result.togetherPhotoIDs.isEmpty)
        XCTAssertTrue(result.togetherCityClusterIDs.isEmpty)
        XCTAssertTrue(result.matchReasonsByPhotoID.isEmpty)

        let bar = result.compactBarState(wishlistCount: 0)
        XCTAssertFalse(bar.isVisible)
        XCTAssertEqual(bar.allCountries, 0)
        XCTAssertEqual(bar.allCities, 0)
        XCTAssertNil(bar.togetherCountries)
        XCTAssertNil(bar.wishlistCount)
    }

    func testSharedChapterQualifiesWithoutFacesOrPartnerOwnerOrDate() {
        let photos = [
            TogetherFootprintsPhoto(
                id: "p1",
                tripID: "trip-lisbon",
                countryCode: "PT",
                cityName: "Lisbon",
                cityClusterID: "city-lisbon",
                dayOrdinal: nil,
                owner: .me,
                faces: []
            ),
            TogetherFootprintsPhoto(
                id: "p2",
                tripID: nil,
                isInSharedChapter: true,
                countryCode: "PT",
                cityName: "Porto",
                cityClusterID: "city-porto",
                dayKey: "2025-05-02",
                owner: .me,
                faces: []
            ),
            TogetherFootprintsPhoto(
                id: "p3",
                tripID: "trip-solo",
                countryCode: "IS",
                cityName: "Reykjavik",
                cityClusterID: "city-rek",
                dayKey: "2025-06-01",
                owner: .me,
                faces: [.me]
            )
        ]

        let result = TogetherFootprintsFilter.evaluate(
            photos: photos,
            sharedTripIDs: ["trip-lisbon"]
        )

        XCTAssertEqual(result.togetherPhotoIDs, ["p1", "p2"])
        XCTAssertEqual(result.matchReasonsByPhotoID["p1"], .sharedChapter)
        XCTAssertEqual(result.matchReasonsByPhotoID["p2"], .sharedChapter)
        XCTAssertNil(result.matchReasonsByPhotoID["p3"])
        XCTAssertEqual(result.all.countryCount, 2)
        XCTAssertEqual(result.all.cityCount, 3)
        XCTAssertEqual(result.together.countryCount, 1)
        XCTAssertEqual(result.together.cityCount, 2)
        XCTAssertEqual(result.together.countryCodes, ["PT"])
        XCTAssertEqual(result.togetherCityClusterIDs, ["city-lisbon", "city-porto"])
    }

    func testSameCitySameDayBothFacesAcrossSeparatePhotosIncludesWholeDay() {
        let photos = [
            TogetherFootprintsPhoto(
                id: "portrait-me",
                countryCode: "JP",
                cityName: "Kyoto",
                cityClusterID: "city-kyoto",
                dayKey: "2025-10-03",
                owner: .me,
                faces: [.me]
            ),
            TogetherFootprintsPhoto(
                id: "portrait-partner",
                countryCode: "JP",
                cityName: "Kyoto",
                cityClusterID: "city-kyoto",
                dayKey: "2025-10-03",
                owner: .me,
                faces: [.partner]
            ),
            TogetherFootprintsPhoto(
                id: "temple-scenery",
                countryCode: "JP",
                cityName: "Kyoto",
                cityClusterID: "city-kyoto",
                dayKey: "2025-10-03",
                owner: .me,
                faces: []
            )
        ]

        let result = TogetherFootprintsFilter.evaluate(photos: photos)

        XCTAssertEqual(result.togetherPhotoIDs, ["portrait-me", "portrait-partner", "temple-scenery"])
        XCTAssertEqual(result.matchReasonsByPhotoID["temple-scenery"], .sameCitySameDayFaces)
        XCTAssertEqual(result.together.countryCount, 1)
        XCTAssertEqual(result.together.cityCount, 1)
        XCTAssertEqual(result.together.photoCount, 3)
    }

    func testSameCitySameDayBothOwnersWithoutFacesQualifies() {
        let photos = [
            TogetherFootprintsPhoto(
                id: "my-ramen",
                countryCode: "JP",
                cityName: "Osaka",
                cityClusterID: "city-osaka",
                dayKey: "2025-10-04",
                owner: .me,
                faces: []
            ),
            TogetherFootprintsPhoto(
                id: "partner-street",
                countryCode: "JP",
                cityName: "Osaka",
                cityClusterID: "city-osaka",
                dayKey: "2025-10-04",
                owner: .partner,
                faces: []
            )
        ]

        let result = TogetherFootprintsFilter.evaluate(photos: photos)

        XCTAssertEqual(result.togetherPhotoIDs, ["my-ramen", "partner-street"])
        XCTAssertEqual(result.matchReasonsByPhotoID["my-ramen"], .sameCitySameDayOwners)
        XCTAssertEqual(result.matchReasonsByPhotoID["partner-street"], .sameCitySameDayOwners)
        XCTAssertEqual(result.together.countryCount, 1)
        XCTAssertEqual(result.together.cityCount, 1)
    }

    func testSamePhotoCoAppearanceQualifiesEvenWhenUndated() {
        let photos = [
            TogetherFootprintsPhoto(
                id: "undated-couple",
                countryCode: "FR",
                cityName: "Lyon",
                cityClusterID: "city-lyon",
                dayOrdinal: nil,
                owner: .me,
                faces: [.me, .partner]
            )
        ]

        let result = TogetherFootprintsFilter.evaluate(photos: photos)

        XCTAssertEqual(result.togetherPhotoIDs, ["undated-couple"])
        XCTAssertEqual(result.matchReasonsByPhotoID["undated-couple"], .sameCitySameDayFaces)
        XCTAssertEqual(result.together.countryCount, 1)
        XCTAssertEqual(result.together.cityCount, 1)
    }

    func testSameCityDifferentDaysDoesNotQualify() {
        let photos = [
            TogetherFootprintsPhoto(
                id: "day1",
                countryCode: "JP",
                cityName: "Kyoto",
                dayKey: "2025-10-03",
                owner: .me,
                faces: [.me]
            ),
            TogetherFootprintsPhoto(
                id: "day2",
                countryCode: "JP",
                cityName: "Kyoto",
                dayKey: "2025-10-04",
                owner: .partner,
                faces: [.partner]
            )
        ]

        let result = TogetherFootprintsFilter.evaluate(photos: photos)

        XCTAssertTrue(result.togetherPhotoIDs.isEmpty)
        XCTAssertEqual(result.all.countryCount, 1)
        XCTAssertEqual(result.all.cityCount, 1)
        XCTAssertEqual(result.together.countryCount, 0)
        XCTAssertEqual(result.together.cityCount, 0)
    }

    func testDifferentCitiesSameDayDoesNotQualify() {
        let photos = [
            TogetherFootprintsPhoto(
                id: "tokyo",
                countryCode: "JP",
                cityName: "Tokyo",
                dayKey: "2025-10-03",
                owner: .me,
                faces: [.me]
            ),
            TogetherFootprintsPhoto(
                id: "osaka",
                countryCode: "JP",
                cityName: "Osaka",
                dayKey: "2025-10-03",
                owner: .partner,
                faces: [.partner]
            )
        ]

        let result = TogetherFootprintsFilter.evaluate(photos: photos)

        XCTAssertTrue(result.togetherPhotoIDs.isEmpty)
        XCTAssertEqual(result.all.countryCount, 1)
        XCTAssertEqual(result.all.cityCount, 2)
        XCTAssertEqual(result.together.countryCount, 0)
    }

    func testSameCityNameInDifferentCountriesDoesNotConflate() {
        let photos = [
            TogetherFootprintsPhoto(
                id: "paris-fr",
                countryCode: "FR",
                cityName: "Paris",
                dayKey: "2025-07-14",
                owner: .me,
                faces: [.me]
            ),
            TogetherFootprintsPhoto(
                id: "paris-us",
                countryCode: "US",
                cityName: "Paris",
                dayKey: "2025-07-14",
                owner: .partner,
                faces: [.partner]
            )
        ]

        let result = TogetherFootprintsFilter.evaluate(photos: photos)

        XCTAssertTrue(result.togetherPhotoIDs.isEmpty)
        XCTAssertEqual(result.all.countryCount, 2)
        XCTAssertEqual(result.all.cityCount, 2)
    }

    func testCityNameNormalizationFoldsCaseDiacriticsAndTraditionalChinese() {
        let photos = [
            TogetherFootprintsPhoto(
                id: "cq-trad",
                countryCode: " cn ",
                cityName: "重慶",
                cityClusterID: "cluster-a",
                dayKey: "2025-05-01",
                faces: [.me]
            ),
            TogetherFootprintsPhoto(
                id: "cq-simp",
                countryCode: "CN",
                cityName: " 重庆 ",
                cityClusterID: "cluster-b",
                dayKey: "2025-05-01",
                faces: [.partner]
            ),
            TogetherFootprintsPhoto(
                id: "ma-accent",
                countryCode: "ma",
                cityName: "Kénitra",
                dayKey: "2025-08-10",
                owner: .me
            ),
            TogetherFootprintsPhoto(
                id: "ma-plain",
                countryCode: "MA",
                cityName: "kenitra",
                dayKey: "2025-08-10",
                owner: .partner
            )
        ]

        let result = TogetherFootprintsFilter.evaluate(photos: photos)

        XCTAssertEqual(result.togetherPhotoIDs, ["cq-trad", "cq-simp", "ma-accent", "ma-plain"])
        XCTAssertEqual(result.all.countryCount, 2)
        XCTAssertEqual(result.all.cityCount, 2)
        XCTAssertEqual(result.together.countryCount, 2)
        XCTAssertEqual(result.together.cityCount, 2)
        XCTAssertEqual(result.together.countryCodes, ["CN", "MA"])
    }

    func testOfflineUngeocodedPhotosFallbackToCityClusterID() {
        let photos = [
            TogetherFootprintsPhoto(
                id: "p1",
                countryCode: "JP",
                cityName: nil,
                cityClusterID: "city-abc",
                dayKey: "2025-10-03",
                owner: .me
            ),
            TogetherFootprintsPhoto(
                id: "p2",
                countryCode: "JP",
                cityName: nil,
                cityClusterID: "city-abc",
                dayKey: "2025-10-03",
                owner: .partner
            ),
            TogetherFootprintsPhoto(
                id: "p3",
                countryCode: "DE",
                cityName: nil,
                cityClusterID: "city-solo",
                dayKey: "2025-10-09",
                owner: .me
            )
        ]

        let result = TogetherFootprintsFilter.evaluate(photos: photos)

        XCTAssertEqual(result.togetherPhotoIDs, ["p1", "p2"])
        XCTAssertEqual(result.all.countryCount, 2)
        XCTAssertEqual(result.all.cityCount, 2)
        XCTAssertEqual(result.together.countryCount, 1)
        XCTAssertEqual(result.together.cityCount, 1)
        XCTAssertEqual(result.together.cityKeys, ["cluster:city-abc"])
    }

    func testPartialGeocodingMaintainsTogetherNotExceedingAllInvariant() {
        let photos = [
            TogetherFootprintsPhoto(
                id: "solo-named",
                countryCode: "JP",
                cityName: "Tokyo",
                cityClusterID: "c-tokyo",
                dayKey: "2025-01-01",
                owner: .me
            ),
            TogetherFootprintsPhoto(
                id: "together-pending-1",
                isInSharedChapter: true,
                countryCode: "PT",
                cityName: nil,
                cityClusterID: "c-pending-1",
                dayKey: "2025-02-01",
                owner: .me
            ),
            TogetherFootprintsPhoto(
                id: "together-pending-2",
                isInSharedChapter: true,
                countryCode: "ES",
                cityName: nil,
                cityClusterID: "c-pending-2",
                dayKey: "2025-02-02",
                owner: .me
            )
        ]

        let result = TogetherFootprintsFilter.evaluate(photos: photos)

        XCTAssertEqual(result.all.cityCount, 1)
        XCTAssertEqual(result.together.cityCount, 0)
        XCTAssertLessThanOrEqual(result.together.cityCount, result.all.cityCount)
        XCTAssertEqual(result.together.countryCount, 2)
        XCTAssertLessThanOrEqual(result.together.countryCount, result.all.countryCount)
    }

    func testUnnamedOfflineOnlyPlaceCountsCountryNotCity() {
        let photos = [
            TogetherFootprintsPhoto(
                id: "park-1",
                countryCode: "JP",
                cityName: nil,
                cityClusterID: "c-park",
                dayKey: "2025-09-01",
                owner: .me,
                isUnnamedPlace: true
            ),
            TogetherFootprintsPhoto(
                id: "park-2",
                countryCode: "JP",
                cityName: nil,
                cityClusterID: "c-park",
                dayKey: "2025-09-01",
                owner: .partner,
                isUnnamedPlace: true
            )
        ]

        let result = TogetherFootprintsFilter.evaluate(photos: photos)

        XCTAssertEqual(result.togetherPhotoIDs, ["park-1", "park-2"])
        XCTAssertEqual(result.togetherCityClusterIDs, ["c-park"])
        XCTAssertEqual(result.all.countryCount, 1)
        XCTAssertEqual(result.all.cityCount, 0)
        XCTAssertEqual(result.together.countryCount, 1)
        XCTAssertEqual(result.together.cityCount, 0)
    }

    func testInTransitPhotoExcludedFromCountryCityCountsAndSameCityTrigger() {
        let photos = [
            TogetherFootprintsPhoto(
                id: "plane-me",
                tripID: "trip-shared",
                countryCode: "KR",
                cityName: "Busan",
                cityClusterID: "transit-1",
                dayKey: "2025-10-01",
                owner: .me,
                faces: [.me],
                isInTransit: true
            ),
            TogetherFootprintsPhoto(
                id: "plane-unshared-1",
                countryCode: "KR",
                cityName: "Seoul",
                cityClusterID: "transit-2",
                dayKey: "2025-10-02",
                owner: .me,
                faces: [.me, .partner],
                isInTransit: true
            ),
            TogetherFootprintsPhoto(
                id: "landed",
                tripID: "trip-shared",
                countryCode: "JP",
                cityName: "Kyoto",
                cityClusterID: "city-kyoto",
                dayKey: "2025-10-01",
                owner: .me
            )
        ]

        let result = TogetherFootprintsFilter.evaluate(
            photos: photos,
            sharedTripIDs: ["trip-shared"]
        )

        XCTAssertEqual(result.all.countryCodes, ["JP"])
        XCTAssertEqual(result.together.countryCodes, ["JP"])
        XCTAssertEqual(result.all.cityCount, 1)
        XCTAssertEqual(result.together.cityCount, 1)
        XCTAssertEqual(result.all.photoCount, 1)
        XCTAssertEqual(result.together.photoCount, 1)
        XCTAssertEqual(result.togetherPhotoIDs, ["landed"])
        XCTAssertFalse(result.togetherPhotoIDs.contains("plane-me"))
        XCTAssertNil(result.matchReasonsByPhotoID["plane-me"])
        XCTAssertFalse(result.togetherPhotoIDs.contains("plane-unshared-1"))
        XCTAssertEqual(result.togetherCityClusterIDs, ["city-kyoto"])
    }

    func testInTransitOnlyAndUnlocatedSharedPhotosNeverLeakIntoTogetherOrToggle() {
        let inTransitOnly = TogetherFootprintsFilter.evaluate(
            photos: [
                TogetherFootprintsPhoto(
                    id: "overflight",
                    tripID: "trip-shared",
                    countryCode: "KR",
                    cityName: "Busan",
                    cityClusterID: "transit-1",
                    dayKey: "2025-10-01",
                    owner: .me,
                    isInTransit: true
                )
            ],
            sharedTripIDs: ["trip-shared"]
        )
        XCTAssertTrue(inTransitOnly.togetherPhotoIDs.isEmpty)
        XCTAssertTrue(inTransitOnly.matchReasonsByPhotoID.isEmpty)
        XCTAssertEqual(inTransitOnly.together.photoCount, 0)
        XCTAssertFalse(inTransitOnly.shouldShowTogetherToggle(hasPartnerOrSharing: false))

        let unlocatedOnly = TogetherFootprintsFilter.evaluate(
            photos: [
                TogetherFootprintsPhoto(
                    id: "no-gps",
                    isInSharedChapter: true,
                    countryCode: nil,
                    cityName: nil,
                    cityClusterID: nil,
                    dayKey: "2025-10-01",
                    owner: .me,
                    faces: [.me, .partner]
                )
            ]
        )
        XCTAssertTrue(unlocatedOnly.togetherPhotoIDs.isEmpty)
        XCTAssertEqual(unlocatedOnly.all.photoCount, 0)
        XCTAssertEqual(unlocatedOnly.together.photoCount, 0)
        XCTAssertFalse(unlocatedOnly.shouldShowTogetherToggle(hasPartnerOrSharing: false))

        let oceanClusterOnly = TogetherFootprintsFilter.evaluate(
            photos: [
                TogetherFootprintsPhoto(
                    id: "open-sea",
                    isInSharedChapter: true,
                    countryCode: nil,
                    cityName: nil,
                    cityClusterID: "c-ocean",
                    dayKey: "2025-10-01",
                    owner: .me,
                    isUnnamedPlace: true
                )
            ]
        )
        XCTAssertEqual(oceanClusterOnly.togetherPhotoIDs, ["open-sea"])
        XCTAssertEqual(oceanClusterOnly.together.photoCount, 1)
        XCTAssertFalse(oceanClusterOnly.together.hasAnyPlace)
        XCTAssertFalse(oceanClusterOnly.shouldShowTogetherToggle(hasPartnerOrSharing: false))
    }

    func testDuplicatePhotoIDsDeduplicateFirstWinsAndKeepCountsConsistent() {
        let photos = [
            // Identical duplicate of a qualifying shared photo
            TogetherFootprintsPhoto(
                id: "dup-shared",
                isInSharedChapter: true,
                countryCode: "JP",
                cityName: "Kyoto",
                cityClusterID: "c-kyoto",
                dayKey: "2025-10-03",
                owner: .me
            ),
            TogetherFootprintsPhoto(
                id: "dup-shared",
                isInSharedChapter: true,
                countryCode: "JP",
                cityName: "Kyoto",
                cityClusterID: "c-kyoto",
                dayKey: "2025-10-03",
                owner: .me
            ),
            // Conflicting duplicate: first-wins keeps Lisbon (shared) over Osaka (unshared)
            TogetherFootprintsPhoto(
                id: "dup-conflict",
                isInSharedChapter: true,
                countryCode: "PT",
                cityName: "Lisbon",
                cityClusterID: "c-lisbon",
                dayKey: "2025-05-01",
                owner: .me
            ),
            TogetherFootprintsPhoto(
                id: "dup-conflict",
                isInSharedChapter: false,
                countryCode: "JP",
                cityName: "Osaka",
                cityClusterID: "c-osaka",
                dayKey: "2025-05-01",
                owner: .partner
            ),
            // Duplicate solo photo must not double-count `all.photoCount`
            TogetherFootprintsPhoto(
                id: "dup-solo",
                countryCode: "DE",
                cityName: "Munich",
                cityClusterID: "c-muc",
                dayKey: "2025-03-01",
                owner: .me
            ),
            TogetherFootprintsPhoto(
                id: "dup-solo",
                countryCode: "DE",
                cityName: "Munich",
                cityClusterID: "c-muc",
                dayKey: "2025-03-01",
                owner: .me
            )
        ]

        let result = TogetherFootprintsFilter.evaluate(photos: photos)

        XCTAssertEqual(result.all.photoCount, 3)
        XCTAssertEqual(result.together.photoCount, 2)
        XCTAssertEqual(result.togetherPhotoIDs, ["dup-shared", "dup-conflict"])
        XCTAssertEqual(result.together.photoCount, result.togetherPhotoIDs.count)
        XCTAssertEqual(result.together.countryCodes, ["JP", "PT"])
        XCTAssertEqual(result.together.cityKeys, ["JP|kyoto", "PT|lisbon"])
        XCTAssertFalse(result.all.cityKeys.contains("JP|osaka"))
    }

    func testUndatedSeparatePhotosDoNotMatchSameCitySameDay() {
        let photos = [
            TogetherFootprintsPhoto(
                id: "old-me",
                countryCode: "JP",
                cityName: "Kyoto",
                dayKey: nil,
                date: .distantPast,
                owner: .me,
                faces: [.me]
            ),
            TogetherFootprintsPhoto(
                id: "old-partner",
                countryCode: "JP",
                cityName: "Kyoto",
                dayKey: nil,
                date: nil,
                owner: .partner,
                faces: [.partner]
            )
        ]

        let result = TogetherFootprintsFilter.evaluate(photos: photos)

        XCTAssertTrue(result.togetherPhotoIDs.isEmpty)
        XCTAssertEqual(result.together.countryCount, 0)
        XCTAssertEqual(result.all.countryCount, 1)
    }

    func testCrossChannelSoloSavedPhotoDoesNotFalsePositiveByDefault() {
        let photos = [
            TogetherFootprintsPhoto(
                id: "saved-partner-selfie",
                countryCode: "DE",
                cityName: "Berlin",
                cityClusterID: "city-berlin",
                dayKey: "2025-07-01",
                owner: .me,
                faces: [.partner]
            )
        ]

        let defaultResult = TogetherFootprintsFilter.evaluate(photos: photos)
        XCTAssertTrue(defaultResult.togetherPhotoIDs.isEmpty)
        XCTAssertEqual(defaultResult.together.countryCount, 0)

        let permissivePolicy = TogetherFootprintsPolicy(allowCrossChannelPresence: true)
        let permissiveResult = TogetherFootprintsFilter.evaluate(photos: photos, policy: permissivePolicy)
        XCTAssertEqual(permissiveResult.togetherPhotoIDs, ["saved-partner-selfie"])
        XCTAssertEqual(
            permissiveResult.matchReasonsByPhotoID["saved-partner-selfie"],
            .sameCitySameDayCrossChannel
        )
    }

    func testUnionOfSharedChapterAndSameCitySameDayExcludesSoloVisits() {
        let photos = [
            // Shared chapter in Portugal (scenery only)
            TogetherFootprintsPhoto(
                id: "lisbon-1",
                tripID: "shared-pt",
                countryCode: "PT",
                cityName: "Lisbon",
                cityClusterID: "c-lisbon",
                dayKey: "2025-04-10",
                owner: .me
            ),
            // Unshared solo visit to Kyoto in 2023
            TogetherFootprintsPhoto(
                id: "kyoto-solo-2023",
                tripID: "solo-jp-2023",
                countryCode: "JP",
                cityName: "Kyoto",
                cityClusterID: "c-kyoto",
                dayKey: "2023-04-01",
                owner: .me,
                faces: [.me]
            ),
            // Unshared couple visit to Kyoto in 2025 (both people on same day)
            TogetherFootprintsPhoto(
                id: "kyoto-2025-me",
                tripID: "unshared-jp-2025",
                countryCode: "JP",
                cityName: "Kyoto",
                cityClusterID: "c-kyoto",
                dayKey: "2025-10-12",
                owner: .me,
                faces: [.me]
            ),
            TogetherFootprintsPhoto(
                id: "kyoto-2025-partner",
                tripID: "unshared-jp-2025",
                countryCode: "JP",
                cityName: "Kyoto",
                cityClusterID: "c-kyoto",
                dayKey: "2025-10-12",
                owner: .partner,
                faces: [.partner]
            ),
            // Solo trip to Iceland
            TogetherFootprintsPhoto(
                id: "rek-solo",
                tripID: "solo-is",
                countryCode: "IS",
                cityName: "Reykjavik",
                cityClusterID: "c-rek",
                dayKey: "2024-08-05",
                owner: .me,
                faces: [.me]
            )
        ]

        let result = TogetherFootprintsFilter.evaluate(
            photos: photos,
            sharedTripIDs: ["shared-pt"]
        )

        XCTAssertEqual(result.summary(for: .all).countryCount, 3)
        XCTAssertEqual(result.summary(for: .all).cityCount, 3)
        XCTAssertEqual(result.summary(for: .together).countryCount, 2)
        XCTAssertEqual(result.summary(for: .together).cityCount, 2)
        XCTAssertEqual(result.together.countryCodes, ["PT", "JP"])
        XCTAssertEqual(result.togetherPhotoIDs, ["lisbon-1", "kyoto-2025-me", "kyoto-2025-partner"])
        XCTAssertEqual(
            result.matchReasonsByPhotoID["kyoto-2025-me"],
            [.sameCitySameDayFaces, .sameCitySameDayOwners]
        )

        let orderedIDs = ["rek-solo", "kyoto-solo-2023", "kyoto-2025-partner", "lisbon-1"]
        XCTAssertEqual(result.filterPhotoIDs(orderedIDs, scope: .all), orderedIDs)
        XCTAssertEqual(
            result.filterPhotoIDs(orderedIDs, scope: .together),
            ["kyoto-2025-partner", "lisbon-1"]
        )
    }

    func testStrictSamePhotoCoAppearancePolicyMatchesOnlyCoupleSelfies() {
        let photos = [
            TogetherFootprintsPhoto(
                id: "couple-frame",
                countryCode: "JP",
                cityName: "Kyoto",
                dayKey: "2025-10-12",
                owner: .me,
                faces: [.me, .partner]
            ),
            TogetherFootprintsPhoto(
                id: "same-day-scenery",
                countryCode: "JP",
                cityName: "Kyoto",
                dayKey: "2025-10-12",
                owner: .me,
                faces: []
            ),
            TogetherFootprintsPhoto(
                id: "shared-scenery",
                isInSharedChapter: true,
                countryCode: "PT",
                cityName: "Lisbon",
                dayKey: "2025-04-10",
                owner: .me,
                faces: []
            )
        ]

        let strictPolicy = TogetherFootprintsPolicy(
            includeSharedChapters: false,
            includeSameCitySameDay: false,
            requireSamePhotoCoAppearance: true
        )
        let result = TogetherFootprintsFilter.evaluate(photos: photos, policy: strictPolicy)

        XCTAssertEqual(result.togetherPhotoIDs, ["couple-frame"])
        XCTAssertEqual(result.together.countryCodes, ["JP"])
        XCTAssertEqual(result.together.cityCount, 1)
    }

    func testCompactBarStateFollowsSection5Item4PolicyAndFlipsCleanly() {
        let soloPhotos = [
            TogetherFootprintsPhoto(
                id: "solo-1",
                countryCode: "DE",
                cityName: "Munich",
                dayKey: "2025-03-01",
                owner: .me
            )
        ]
        let soloResult = TogetherFootprintsFilter.evaluate(photos: soloPhotos)
        let soloBar = soloResult.compactBarState(wishlistCount: 3)
        XCTAssertTrue(soloBar.isVisible)
        XCTAssertEqual(soloBar.allCountries, 1)
        XCTAssertEqual(soloBar.allCities, 1)
        XCTAssertNil(soloBar.togetherCountries)
        XCTAssertNil(soloBar.wishlistCount)

        let couplePhotos = soloPhotos + [
            TogetherFootprintsPhoto(
                id: "shared-1",
                isInSharedChapter: true,
                countryCode: "JP",
                cityName: "Kyoto",
                dayKey: "2025-10-12",
                owner: .me
            )
        ]
        let coupleResult = TogetherFootprintsFilter.evaluate(photos: couplePhotos)
        let defaultBar = coupleResult.compactBarState(wishlistCount: 3)
        XCTAssertTrue(defaultBar.isVisible)
        XCTAssertEqual(defaultBar.allCountries, 2)
        XCTAssertEqual(defaultBar.allCities, 2)
        XCTAssertEqual(defaultBar.togetherCountries, 1)
        XCTAssertNil(defaultBar.wishlistCount)

        let wishlistBarPolicy = TogetherFootprintsPolicy(showsWishlistCountInCompactBar: true)
        let flippedBar = coupleResult.compactBarState(wishlistCount: 3, policy: wishlistBarPolicy)
        XCTAssertEqual(flippedBar.wishlistCount, 3)

        let emptyWithWishlist = TogetherFootprintsFilter.evaluate(photos: [])
            .compactBarState(wishlistCount: 2, policy: wishlistBarPolicy)
        XCTAssertTrue(emptyWithWishlist.isVisible)
        XCTAssertEqual(emptyWithWishlist.wishlistCount, 2)
    }

    func testTogetherToggleVisibilityPolicy() {
        let soloResult = TogetherFootprintsFilter.evaluate(photos: [
            TogetherFootprintsPhoto(id: "s1", countryCode: "DE", cityName: "Munich", dayKey: "2025-03-01", owner: .me)
        ])
        XCTAssertFalse(soloResult.shouldShowTogetherToggle(hasPartnerOrSharing: false))
        XCTAssertTrue(soloResult.shouldShowTogetherToggle(hasPartnerOrSharing: true))
        XCTAssertTrue(
            soloResult.shouldShowTogetherToggle(
                hasPartnerOrSharing: false,
                policy: TogetherFootprintsPolicy(showsTogetherToggleWithoutPartner: true)
            )
        )

        let togetherResult = TogetherFootprintsFilter.evaluate(photos: [
            TogetherFootprintsPhoto(id: "t1", isInSharedChapter: true, countryCode: "JP", cityName: "Kyoto")
        ])
        XCTAssertTrue(togetherResult.shouldShowTogetherToggle(hasPartnerOrSharing: false))
    }

    func testParticipantFacesHelperAndConvenienceDateInitializer() {
        XCTAssertEqual(
            TogetherParticipant.faces(in: ["p-me", "p-friend"], mePersonID: "p-me", partnerPersonID: "p-love"),
            [.me]
        )
        XCTAssertEqual(
            TogetherParticipant.faces(in: ["p-me", "p-love"], mePersonID: "p-me", partnerPersonID: "p-love"),
            [.me, .partner]
        )
        // Corrupted duplicate IDs must not count one person as both participants.
        XCTAssertEqual(
            TogetherParticipant.faces(in: ["same"], mePersonID: "same", partnerPersonID: "same"),
            [.me]
        )

        // 2025-10-03 22:30 UTC is 2025-10-04 07:30 in JST (+09:00).
        let utcDate = Date(timeIntervalSince1970: 1_759_530_600)
        let byDateJST = TogetherFootprintsPhoto(
            id: "jst",
            countryCode: "JP",
            cityName: "Kyoto",
            dayKey: nil,
            date: utcDate,
            timeZoneOffsetMinutes: 9 * 60,
            owner: .me
        )
        let byDayKey = TogetherFootprintsPhoto(
            id: "daykey",
            countryCode: "JP",
            cityName: "Kyoto",
            dayKey: "2025-10-04",
            owner: .partner
        )
        XCTAssertEqual(byDateJST.dayOrdinal, byDayKey.dayOrdinal)
        let result = TogetherFootprintsFilter.evaluate(photos: [byDateJST, byDayKey])
        XCTAssertEqual(result.togetherPhotoIDs, ["jst", "daykey"])
    }

    func testUnknownAndBlankCountryCodesAreIgnored() {
        let photos = [
            TogetherFootprintsPhoto(id: "u1", isInSharedChapter: true, countryCode: "unknown", cityName: "  "),
            TogetherFootprintsPhoto(id: "u2", isInSharedChapter: true, countryCode: "  ", cityName: nil),
            TogetherFootprintsPhoto(id: "u3", isInSharedChapter: true, countryCode: nil, cityName: "Kyoto")
        ]

        let result = TogetherFootprintsFilter.evaluate(photos: photos)

        XCTAssertEqual(result.all.countryCount, 0)
        XCTAssertEqual(result.together.countryCount, 0)
        XCTAssertEqual(result.all.cityCount, 1)
        XCTAssertEqual(result.together.cityCount, 1)
        XCTAssertEqual(result.together.photoCount, 1)
        XCTAssertEqual(result.togetherPhotoIDs, ["u3"])
        XCTAssertEqual(result.together.cityKeys, ["unknown|kyoto"])
    }

    func testUnnamedPlaceWithFallbackCityNameCountsCountryNotCityAndBlankTripIDIgnored() {
        let photos = [
            TogetherFootprintsPhoto(
                id: "near-1",
                tripID: "   ",
                countryCode: "JP",
                cityName: "Near Kyoto",
                cityClusterID: "c-near-kyoto",
                dayKey: "2025-09-01",
                owner: .me,
                isUnnamedPlace: true
            ),
            TogetherFootprintsPhoto(
                id: "near-2",
                tripID: "",
                countryCode: "JP",
                cityName: "Near Kyoto",
                cityClusterID: "c-near-kyoto",
                dayKey: "2025-09-01",
                owner: .partner,
                isUnnamedPlace: true
            ),
            TogetherFootprintsPhoto(
                id: "blank-trip-solo",
                tripID: "   ",
                countryCode: "DE",
                cityName: "Berlin",
                cityClusterID: "c-berlin",
                dayKey: "2025-09-02",
                owner: .me
            )
        ]

        let result = TogetherFootprintsFilter.evaluate(photos: photos, sharedTripIDs: [""])

        XCTAssertEqual(result.togetherPhotoIDs, ["near-1", "near-2"])
        XCTAssertEqual(result.matchReasonsByPhotoID["near-1"], .sameCitySameDayOwners)
        XCTAssertEqual(result.together.countryCodes, ["JP"])
        XCTAssertEqual(result.together.countryCount, 1)
        XCTAssertEqual(result.together.cityCount, 0)
        XCTAssertEqual(result.all.countryCount, 2)
        XCTAssertEqual(result.all.cityCount, 1)
        XCTAssertEqual(result.all.cityKeys, ["DE|berlin"])
    }
}
