import Foundation
import XCTest
@testable import MomentsCore

final class TogetherFootprintsFilterTests: XCTestCase {
    private func makePhoto(
        id: String,
        tripID: String? = nil,
        isInSharedChapter: Bool = false,
        countryCode: String? = nil,
        cityName: String? = nil,
        cityClusterID: String? = nil,
        dayKey: String? = nil,
        date: Date? = nil,
        timeZoneOffsetMinutes: Int? = nil,
        timeZoneIdentifier: String? = nil,
        owner: TogetherParticipant? = nil,
        faces: Set<TogetherParticipant> = [],
        isInTransit: Bool = false,
        isUnnamedPlace: Bool = false
    ) -> TogetherFootprintsPhoto {
        TogetherFootprintsPhoto(
            id: id,
            tripID: tripID,
            isInSharedChapter: isInSharedChapter,
            countryCode: countryCode,
            cityName: cityName,
            cityClusterID: cityClusterID,
            dayOrdinal: TogetherFootprintsPhoto.resolveDayOrdinal(
                dayKey: dayKey,
                date: date,
                timeZoneOffsetMinutes: timeZoneOffsetMinutes,
                timeZoneIdentifier: timeZoneIdentifier
            ),
            owner: owner,
            faces: faces,
            isInTransit: isInTransit,
            isUnnamedPlace: isUnnamedPlace
        )
    }

    /// The map evaluates all photos again for each place name that arrives.
    func testCityNamesAreFoldedOncePerPlaceNotPerPhoto() {
        let photos = (0..<300).map { index in
            makePhoto(id: "p\(index)", countryCode: "JP", cityName: ["Kyoto", "Osaka", " KYOTO "][index % 3],
                      cityClusterID: "c\(index % 3)", dayKey: "2024-05-17", owner: index.isMultiple(of: 2) ? .me : .partner)
        }
        var asked = 0
        let result = TogetherFootprintsFilter.evaluate(photos: photos, cityKey: { country, city in
            asked += 1
            return TogetherFootprintsFilter.canonicalCityKey(countryCode: country, cityName: city)
        })
        XCTAssertEqual(asked, 3)
        XCTAssertEqual(result.all.cityKeys, ["JP|kyoto", "JP|osaka"])
        XCTAssertEqual(result, TogetherFootprintsFilter.evaluate(photos: photos.reversed()))
    }

    /// Two places with the same city name are one city for the same-day rule,
    /// and an unnamed place is never mixed up with a named one in its cluster.
    func testSameCityAcrossClustersMatchesAndUnnamedPlaceStaysApart() {
        let result = TogetherFootprintsFilter.evaluate(photos: [
            makePhoto(id: "mine", countryCode: "jp", cityName: "Kyoto", cityClusterID: "c1", dayKey: "2024-05-17", owner: .me),
            makePhoto(id: "theirs", countryCode: "JP", cityName: " kyoto", cityClusterID: "c2", dayKey: "2024-05-17", owner: .partner),
            makePhoto(id: "unnamed", countryCode: "JP", cityName: "Kyoto", cityClusterID: "c1", dayKey: "2024-05-17", owner: .me, isUnnamedPlace: true),
            makePhoto(id: "nowhere", dayKey: "2024-05-17", owner: .partner),
        ])
        XCTAssertEqual(result.togetherPhotoIDs, ["mine", "theirs"])
        XCTAssertEqual(result.togetherCityClusterIDs, ["c1", "c2"])
        XCTAssertEqual(result.all.photoCount, 3)
        XCTAssertEqual(result.all.cityKeys, ["JP|kyoto"])
    }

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
            makePhoto(
                id: "p1",
                tripID: "trip-lisbon",
                countryCode: "PT",
                cityName: "Lisbon",
                cityClusterID: "city-lisbon",
                owner: .me
            ),
            makePhoto(
                id: "p2",
                isInSharedChapter: true,
                countryCode: "PT",
                cityName: "Porto",
                cityClusterID: "city-porto",
                dayKey: "2025-05-02",
                owner: .me
            ),
            makePhoto(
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

        let result = TogetherFootprintsFilter.evaluate(photos: photos, sharedTripIDs: ["trip-lisbon"])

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
            makePhoto(id: "portrait-me", countryCode: "JP", cityName: "Kyoto", cityClusterID: "city-kyoto", dayKey: "2025-10-03", owner: .me, faces: [.me]),
            makePhoto(id: "portrait-partner", countryCode: "JP", cityName: "Kyoto", cityClusterID: "city-kyoto", dayKey: "2025-10-03", owner: .me, faces: [.partner]),
            makePhoto(id: "temple-scenery", countryCode: "JP", cityName: "Kyoto", cityClusterID: "city-kyoto", dayKey: "2025-10-03", owner: .me)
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
            makePhoto(id: "my-ramen", countryCode: "JP", cityName: "Osaka", cityClusterID: "city-osaka", dayKey: "2025-10-04", owner: .me),
            makePhoto(id: "partner-street", countryCode: "JP", cityName: "Osaka", cityClusterID: "city-osaka", dayKey: "2025-10-04", owner: .partner)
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
            makePhoto(id: "undated-couple", countryCode: "FR", cityName: "Lyon", cityClusterID: "city-lyon", owner: .me, faces: [.me, .partner])
        ]

        let result = TogetherFootprintsFilter.evaluate(photos: photos)

        XCTAssertEqual(result.togetherPhotoIDs, ["undated-couple"])
        XCTAssertEqual(result.matchReasonsByPhotoID["undated-couple"], .sameCitySameDayFaces)
        XCTAssertEqual(result.together.countryCount, 1)
        XCTAssertEqual(result.together.cityCount, 1)
    }

    func testSameCityDifferentDaysDoesNotQualify() {
        let photos = [
            makePhoto(id: "day1", countryCode: "JP", cityName: "Kyoto", dayKey: "2025-10-03", owner: .me, faces: [.me]),
            makePhoto(id: "day2", countryCode: "JP", cityName: "Kyoto", dayKey: "2025-10-04", owner: .partner, faces: [.partner])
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
            makePhoto(id: "tokyo", countryCode: "JP", cityName: "Tokyo", dayKey: "2025-10-03", owner: .me, faces: [.me]),
            makePhoto(id: "osaka", countryCode: "JP", cityName: "Osaka", dayKey: "2025-10-03", owner: .partner, faces: [.partner])
        ]

        let result = TogetherFootprintsFilter.evaluate(photos: photos)

        XCTAssertTrue(result.togetherPhotoIDs.isEmpty)
        XCTAssertEqual(result.all.countryCount, 1)
        XCTAssertEqual(result.all.cityCount, 2)
        XCTAssertEqual(result.together.countryCount, 0)
    }

    func testSameCityNameInDifferentCountriesDoesNotConflate() {
        let photos = [
            makePhoto(id: "paris-fr", countryCode: "FR", cityName: "Paris", dayKey: "2025-07-14", owner: .me, faces: [.me]),
            makePhoto(id: "paris-us", countryCode: "US", cityName: "Paris", dayKey: "2025-07-14", owner: .partner, faces: [.partner])
        ]

        let result = TogetherFootprintsFilter.evaluate(photos: photos)

        XCTAssertTrue(result.togetherPhotoIDs.isEmpty)
        XCTAssertEqual(result.all.countryCount, 2)
        XCTAssertEqual(result.all.cityCount, 2)
    }

    func testCityNameNormalizationFoldsCaseDiacriticsAndTraditionalChinese() {
        let photos = [
            makePhoto(id: "cq-trad", countryCode: " cn ", cityName: "重慶", cityClusterID: "cluster-a", dayKey: "2025-05-01", faces: [.me]),
            makePhoto(id: "cq-simp", countryCode: "CN", cityName: " 重庆 ", cityClusterID: "cluster-b", dayKey: "2025-05-01", faces: [.partner]),
            makePhoto(id: "ma-accent", countryCode: "ma", cityName: "Kénitra", dayKey: "2025-08-10", owner: .me),
            makePhoto(id: "ma-plain", countryCode: "MA", cityName: "kenitra", dayKey: "2025-08-10", owner: .partner)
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
            makePhoto(id: "p1", countryCode: "JP", cityClusterID: "city-abc", dayKey: "2025-10-03", owner: .me),
            makePhoto(id: "p2", countryCode: "JP", cityClusterID: "city-abc", dayKey: "2025-10-03", owner: .partner),
            makePhoto(id: "p3", countryCode: "DE", cityClusterID: "city-solo", dayKey: "2025-10-09", owner: .me)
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
            makePhoto(id: "solo-named", countryCode: "JP", cityName: "Tokyo", cityClusterID: "c-tokyo", dayKey: "2025-01-01", owner: .me),
            makePhoto(id: "together-pending-1", isInSharedChapter: true, countryCode: "PT", cityClusterID: "c-pending-1", dayKey: "2025-02-01", owner: .me),
            makePhoto(id: "together-pending-2", isInSharedChapter: true, countryCode: "ES", cityClusterID: "c-pending-2", dayKey: "2025-02-02", owner: .me)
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
            makePhoto(id: "park-1", countryCode: "JP", cityClusterID: "c-park", dayKey: "2025-09-01", owner: .me, isUnnamedPlace: true),
            makePhoto(id: "park-2", countryCode: "JP", cityClusterID: "c-park", dayKey: "2025-09-01", owner: .partner, isUnnamedPlace: true)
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
            makePhoto(id: "plane-me", tripID: "trip-shared", countryCode: "KR", cityName: "Busan", cityClusterID: "transit-1", dayKey: "2025-10-01", owner: .me, faces: [.me], isInTransit: true),
            makePhoto(id: "plane-unshared-1", countryCode: "KR", cityName: "Seoul", cityClusterID: "transit-2", dayKey: "2025-10-02", owner: .me, faces: [.me, .partner], isInTransit: true),
            makePhoto(id: "landed", tripID: "trip-shared", countryCode: "JP", cityName: "Kyoto", cityClusterID: "city-kyoto", dayKey: "2025-10-01", owner: .me)
        ]

        let result = TogetherFootprintsFilter.evaluate(photos: photos, sharedTripIDs: ["trip-shared"])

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
                makePhoto(id: "overflight", tripID: "trip-shared", countryCode: "KR", cityName: "Busan", cityClusterID: "transit-1", dayKey: "2025-10-01", owner: .me, isInTransit: true)
            ],
            sharedTripIDs: ["trip-shared"]
        )
        XCTAssertTrue(inTransitOnly.togetherPhotoIDs.isEmpty)
        XCTAssertTrue(inTransitOnly.matchReasonsByPhotoID.isEmpty)
        XCTAssertEqual(inTransitOnly.together.photoCount, 0)
        XCTAssertFalse(inTransitOnly.shouldShowTogetherToggle(hasPartnerOrSharing: false))

        let unlocatedOnly = TogetherFootprintsFilter.evaluate(
            photos: [
                makePhoto(id: "no-gps", isInSharedChapter: true, dayKey: "2025-10-01", owner: .me, faces: [.me, .partner])
            ]
        )
        XCTAssertTrue(unlocatedOnly.togetherPhotoIDs.isEmpty)
        XCTAssertEqual(unlocatedOnly.all.photoCount, 0)
        XCTAssertEqual(unlocatedOnly.together.photoCount, 0)
        XCTAssertFalse(unlocatedOnly.shouldShowTogetherToggle(hasPartnerOrSharing: false))

        let oceanClusterOnly = TogetherFootprintsFilter.evaluate(
            photos: [
                makePhoto(id: "open-sea", isInSharedChapter: true, cityClusterID: "c-ocean", dayKey: "2025-10-01", owner: .me, isUnnamedPlace: true)
            ]
        )
        XCTAssertEqual(oceanClusterOnly.togetherPhotoIDs, ["open-sea"])
        XCTAssertEqual(oceanClusterOnly.together.photoCount, 1)
        XCTAssertFalse(oceanClusterOnly.together.hasAnyPlace)
        XCTAssertFalse(oceanClusterOnly.shouldShowTogetherToggle(hasPartnerOrSharing: false))
    }

    func testDuplicatePhotoIDsDeduplicateFirstWinsAndKeepCountsConsistent() {
        let photos = [
            makePhoto(id: "dup-shared", isInSharedChapter: true, countryCode: "JP", cityName: "Kyoto", cityClusterID: "c-kyoto", dayKey: "2025-10-03", owner: .me),
            makePhoto(id: "dup-shared", isInSharedChapter: true, countryCode: "JP", cityName: "Kyoto", cityClusterID: "c-kyoto", dayKey: "2025-10-03", owner: .me),
            makePhoto(id: "dup-conflict", isInSharedChapter: true, countryCode: "PT", cityName: "Lisbon", cityClusterID: "c-lisbon", dayKey: "2025-05-01", owner: .me),
            makePhoto(id: "dup-conflict", isInSharedChapter: false, countryCode: "JP", cityName: "Osaka", cityClusterID: "c-osaka", dayKey: "2025-05-01", owner: .partner),
            makePhoto(id: "dup-solo", countryCode: "DE", cityName: "Munich", cityClusterID: "c-muc", dayKey: "2025-03-01", owner: .me),
            makePhoto(id: "dup-solo", countryCode: "DE", cityName: "Munich", cityClusterID: "c-muc", dayKey: "2025-03-01", owner: .me)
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
            makePhoto(id: "old-me", countryCode: "JP", cityName: "Kyoto", date: .distantPast, owner: .me, faces: [.me]),
            makePhoto(id: "old-partner", countryCode: "JP", cityName: "Kyoto", owner: .partner, faces: [.partner])
        ]

        let result = TogetherFootprintsFilter.evaluate(photos: photos)

        XCTAssertTrue(result.togetherPhotoIDs.isEmpty)
        XCTAssertEqual(result.together.countryCount, 0)
        XCTAssertEqual(result.all.countryCount, 1)
    }

    func testCrossChannelSoloSavedPhotoDoesNotFalsePositiveByDefault() {
        let photos = [
            makePhoto(id: "saved-partner-selfie", countryCode: "DE", cityName: "Berlin", cityClusterID: "city-berlin", dayKey: "2025-07-01", owner: .me, faces: [.partner])
        ]

        let defaultResult = TogetherFootprintsFilter.evaluate(photos: photos)
        XCTAssertTrue(defaultResult.togetherPhotoIDs.isEmpty)
        XCTAssertEqual(defaultResult.together.countryCount, 0)

        let permissivePolicy = TogetherFootprintsPolicy(allowCrossChannelSameCityDay: true)
        let permissiveResult = TogetherFootprintsFilter.evaluate(photos: photos, policy: permissivePolicy)
        XCTAssertEqual(permissiveResult.togetherPhotoIDs, ["saved-partner-selfie"])
        XCTAssertEqual(permissiveResult.matchReasonsByPhotoID["saved-partner-selfie"], .sameCitySameDayCrossChannel)
    }

    func testUnionOfSharedChapterAndSameCitySameDayExcludesSoloVisits() {
        let photos = [
            makePhoto(id: "lisbon-1", tripID: "shared-pt", countryCode: "PT", cityName: "Lisbon", cityClusterID: "c-lisbon", dayKey: "2025-04-10", owner: .me),
            makePhoto(id: "kyoto-solo-2023", tripID: "solo-jp-2023", countryCode: "JP", cityName: "Kyoto", cityClusterID: "c-kyoto", dayKey: "2023-04-01", owner: .me, faces: [.me]),
            makePhoto(id: "kyoto-2025-me", tripID: "unshared-jp-2025", countryCode: "JP", cityName: "Kyoto", cityClusterID: "c-kyoto", dayKey: "2025-10-12", owner: .me, faces: [.me]),
            makePhoto(id: "kyoto-2025-partner", tripID: "unshared-jp-2025", countryCode: "JP", cityName: "Kyoto", cityClusterID: "c-kyoto", dayKey: "2025-10-12", owner: .partner, faces: [.partner]),
            makePhoto(id: "rek-solo", tripID: "solo-is", countryCode: "IS", cityName: "Reykjavik", cityClusterID: "c-rek", dayKey: "2024-08-05", owner: .me, faces: [.me])
        ]

        let result = TogetherFootprintsFilter.evaluate(photos: photos, sharedTripIDs: ["shared-pt"])

        XCTAssertEqual(result.summary(for: .all).countryCount, 3)
        XCTAssertEqual(result.summary(for: .all).cityCount, 3)
        XCTAssertEqual(result.summary(for: .together).countryCount, 2)
        XCTAssertEqual(result.summary(for: .together).cityCount, 2)
        XCTAssertEqual(result.together.countryCodes, ["PT", "JP"])
        XCTAssertEqual(result.togetherPhotoIDs, ["lisbon-1", "kyoto-2025-me", "kyoto-2025-partner"])
        XCTAssertEqual(result.matchReasonsByPhotoID["kyoto-2025-me"], [.sameCitySameDayFaces, .sameCitySameDayOwners])

        let orderedIDs = ["rek-solo", "kyoto-solo-2023", "kyoto-2025-partner", "lisbon-1"]
        XCTAssertEqual(result.filterPhotoIDs(orderedIDs, scope: .all), orderedIDs)
        XCTAssertEqual(result.filterPhotoIDs(orderedIDs, scope: .together), ["kyoto-2025-partner", "lisbon-1"])
    }

    func testOrthogonalPolicyModesAndStrictSamePhotoOnlyPreset() {
        let photos = [
            makePhoto(id: "couple-frame", countryCode: "JP", cityName: "Kyoto", dayKey: "2025-10-12", owner: .me, faces: [.me, .partner]),
            makePhoto(id: "same-day-scenery", countryCode: "JP", cityName: "Kyoto", dayKey: "2025-10-12", owner: .me),
            makePhoto(id: "owners-day-me", countryCode: "IT", cityName: "Rome", dayKey: "2025-06-02", owner: .me),
            makePhoto(id: "owners-day-partner", countryCode: "IT", cityName: "Rome", dayKey: "2025-06-02", owner: .partner),
            makePhoto(id: "shared-scenery", isInSharedChapter: true, countryCode: "PT", cityName: "Lisbon", dayKey: "2025-04-10", owner: .me)
        ]

        // Option B preset: strictly same-frame couple photos only.
        let strictResult = TogetherFootprintsFilter.evaluate(photos: photos, policy: .strictSamePhotoOnly)
        XCTAssertEqual(strictResult.togetherPhotoIDs, ["couple-frame"])
        XCTAssertEqual(strictResult.together.countryCodes, ["JP"])
        XCTAssertEqual(strictResult.together.cityCount, 1)

        // Face matching disabled: even same-frame couple selfie is ignored, while shared + owners still work.
        let noFacesPolicy = TogetherFootprintsPolicy(
            includeSharedChapters: true,
            faceMatchMode: .disabled,
            matchBothOwnersInSameCityDay: true
        )
        let noFacesResult = TogetherFootprintsFilter.evaluate(photos: photos, policy: noFacesPolicy)
        XCTAssertEqual(noFacesResult.togetherPhotoIDs, ["owners-day-me", "owners-day-partner", "shared-scenery"])
        XCTAssertFalse(noFacesResult.togetherPhotoIDs.contains("couple-frame"))

        // Orthogonal combination: samePhotoOnly faces + both-owners city-day, without shared chapters.
        let mixedPolicy = TogetherFootprintsPolicy(
            includeSharedChapters: false,
            faceMatchMode: .samePhotoOnly,
            matchBothOwnersInSameCityDay: true
        )
        let mixedResult = TogetherFootprintsFilter.evaluate(photos: photos, policy: mixedPolicy)
        XCTAssertEqual(mixedResult.togetherPhotoIDs, ["couple-frame", "owners-day-me", "owners-day-partner"])
        XCTAssertFalse(mixedResult.togetherPhotoIDs.contains("same-day-scenery"))
        XCTAssertFalse(mixedResult.togetherPhotoIDs.contains("shared-scenery"))
    }

    func testCompactBarStateFollowsSection5Item4PolicyAndClampsMinimumThreshold() {
        let soloPhotos = [
            makePhoto(id: "solo-1", countryCode: "DE", cityName: "Munich", dayKey: "2025-03-01", owner: .me)
        ]
        let soloResult = TogetherFootprintsFilter.evaluate(photos: soloPhotos)
        let soloBar = soloResult.compactBarState(wishlistCount: 3)
        XCTAssertTrue(soloBar.isVisible)
        XCTAssertEqual(soloBar.allCountries, 1)
        XCTAssertEqual(soloBar.allCities, 1)
        XCTAssertNil(soloBar.togetherCountries)
        XCTAssertNil(soloBar.wishlistCount)

        // Passing 0 or negative threshold must clamp to 1 so "together 0 countries" is never shown.
        let zeroThresholdPolicy = TogetherFootprintsPolicy(minimumTogetherCountriesForCompactBar: 0)
        XCTAssertEqual(zeroThresholdPolicy.minimumTogetherCountriesForCompactBar, 1)
        XCTAssertNil(soloResult.compactBarState(policy: zeroThresholdPolicy).togetherCountries)
        let negativeThresholdPolicy = TogetherFootprintsPolicy(minimumTogetherCountriesForCompactBar: -5)
        XCTAssertEqual(negativeThresholdPolicy.minimumTogetherCountriesForCompactBar, 1)
        XCTAssertNil(soloResult.compactBarState(policy: negativeThresholdPolicy).togetherCountries)

        let couplePhotos = soloPhotos + [
            makePhoto(id: "shared-1", isInSharedChapter: true, countryCode: "JP", cityName: "Kyoto", dayKey: "2025-10-12", owner: .me)
        ]
        let coupleResult = TogetherFootprintsFilter.evaluate(photos: couplePhotos)
        let defaultBar = coupleResult.compactBarState(wishlistCount: 3)
        XCTAssertTrue(defaultBar.isVisible)
        XCTAssertEqual(defaultBar.allCountries, 2)
        XCTAssertEqual(defaultBar.allCities, 2)
        XCTAssertEqual(defaultBar.togetherCountries, 1)
        XCTAssertNil(defaultBar.wishlistCount)

        let wishlistBarPolicy = TogetherFootprintsPolicy(showsWishlistCountInCompactBar: true)
        XCTAssertEqual(coupleResult.compactBarState(wishlistCount: 3, policy: wishlistBarPolicy).wishlistCount, 3)

        let emptyWithWishlist = TogetherFootprintsFilter.evaluate(photos: [])
            .compactBarState(wishlistCount: 2, policy: wishlistBarPolicy)
        XCTAssertTrue(emptyWithWishlist.isVisible)
        XCTAssertEqual(emptyWithWishlist.wishlistCount, 2)
    }

    func testTogetherToggleVisibilityPolicy() {
        let soloResult = TogetherFootprintsFilter.evaluate(photos: [
            makePhoto(id: "s1", countryCode: "DE", cityName: "Munich", dayKey: "2025-03-01", owner: .me)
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
            makePhoto(id: "t1", isInSharedChapter: true, countryCode: "JP", cityName: "Kyoto")
        ])
        XCTAssertTrue(togetherResult.shouldShowTogetherToggle(hasPartnerOrSharing: false))
    }

    func testParticipantFacesHelperGuardsDuplicateIDs() {
        XCTAssertEqual(
            TogetherParticipant.faces(in: ["p-me", "p-friend"], mePersonID: "p-me", partnerPersonID: "p-love"),
            [.me]
        )
        XCTAssertEqual(
            TogetherParticipant.faces(in: ["p-me", "p-love"], mePersonID: "p-me", partnerPersonID: "p-love"),
            [.me, .partner]
        )
        XCTAssertEqual(
            TogetherParticipant.faces(in: ["same"], mePersonID: "same", partnerPersonID: "same"),
            [.me]
        )
    }

    func testResolveDayOrdinalPositiveAndNegativeOffsetsAndExactMidnightBoundary() {
        // 2025-10-03 22:30:00 UTC -> 2025-10-04 07:30:00 JST (+09:00)
        let utcForward = Date(timeIntervalSince1970: 1_759_530_600)
        let jstPhoto = makePhoto(id: "jst", countryCode: "JP", cityName: "Kyoto", date: utcForward, timeZoneOffsetMinutes: 9 * 60, owner: .me)
        let jstDayKeyPhoto = makePhoto(id: "jst-key", countryCode: "JP", cityName: "Kyoto", dayKey: "2025-10-04", owner: .partner)
        XCTAssertEqual(jstPhoto.dayOrdinal, jstDayKeyPhoto.dayOrdinal)
        XCTAssertEqual(TogetherFootprintsFilter.evaluate(photos: [jstPhoto, jstDayKeyPhoto]).togetherPhotoIDs, ["jst", "jst-key"])

        // 2025-10-04 02:30:00 UTC -> 2025-10-03 19:30:00 PDT (-07:00)
        let utcBackward = Date(timeIntervalSince1970: 1_759_545_000)
        let pdtPhoto = makePhoto(id: "pdt", countryCode: "US", cityName: "San Francisco", date: utcBackward, timeZoneOffsetMinutes: -7 * 60, owner: .me)
        let pdtDayKeyPhoto = makePhoto(id: "pdt-key", countryCode: "US", cityName: "San Francisco", dayKey: "2025-10-03", owner: .partner)
        XCTAssertEqual(pdtPhoto.dayOrdinal, pdtDayKeyPhoto.dayOrdinal)
        XCTAssertEqual(TogetherFootprintsFilter.evaluate(photos: [pdtPhoto, pdtDayKeyPhoto]).togetherPhotoIDs, ["pdt", "pdt-key"])

        // Exact 23:59:59 vs 00:00:00 local midnight boundary in JST (+09:00):
        // 2025-10-03 14:59:59 UTC == 2025-10-03 23:59:59 JST
        // 2025-10-03 15:00:00 UTC == 2025-10-04 00:00:00 JST
        let beforeMidnight = makePhoto(
            id: "235959", countryCode: "JP", cityName: "Kyoto",
            date: Date(timeIntervalSince1970: 1_759_503_599), timeZoneOffsetMinutes: 9 * 60, owner: .me
        )
        let atMidnight = makePhoto(
            id: "000000", countryCode: "JP", cityName: "Kyoto",
            date: Date(timeIntervalSince1970: 1_759_503_600), timeZoneOffsetMinutes: 9 * 60, owner: .partner
        )
        XCTAssertEqual((atMidnight.dayOrdinal ?? 0) - (beforeMidnight.dayOrdinal ?? 0), 1)
        XCTAssertTrue(TogetherFootprintsFilter.evaluate(photos: [beforeMidnight, atMidnight]).togetherPhotoIDs.isEmpty)
    }

    func testResolveDayOrdinalDSTAwareTimeZoneIdentifierDayKeyPrecedenceAndEdgeDates() {
        // Untrimmed dayKey takes precedence over a conflicting UTC date.
        let trimmedOverride = TogetherFootprintsPhoto.resolveDayOrdinal(
            dayKey: "  2025-10-04 \n",
            date: Date(timeIntervalSince1970: 1_759_449_600), // 2025-10-03 00:00:00 UTC
            timeZoneOffsetMinutes: 0
        )
        XCTAssertEqual(trimmedOverride, PhotoStop.dayOrdinal(from: "2025-10-04"))

        // DST-aware America/Los_Angeles:
        // Summer (PDT, UTC-7): 2025-07-02 06:30:00 UTC == 2025-07-01 23:30:00 PDT
        let summerUTC = Date(timeIntervalSince1970: 1_751_437_800)
        XCTAssertEqual(
            TogetherFootprintsPhoto.resolveDayOrdinal(date: summerUTC, timeZoneIdentifier: "America/Los_Angeles"),
            PhotoStop.dayOrdinal(from: "2025-07-01")
        )
        // Winter (PST, UTC-8): 2025-01-02 07:30:00 UTC == 2025-01-01 23:30:00 PST
        let winterUTC = Date(timeIntervalSince1970: 1_735_803_000)
        XCTAssertEqual(
            TogetherFootprintsPhoto.resolveDayOrdinal(date: winterUTC, timeZoneIdentifier: "America/Los_Angeles"),
            PhotoStop.dayOrdinal(from: "2025-01-01")
        )
        // Explicit timeZoneOffsetMinutes takes precedence over timeZoneIdentifier when both exist.
        XCTAssertEqual(
            TogetherFootprintsPhoto.resolveDayOrdinal(
                date: summerUTC,
                timeZoneOffsetMinutes: 0,
                timeZoneIdentifier: "America/Los_Angeles"
            ),
            PhotoStop.dayOrdinal(from: "2025-07-02")
        )
        // Unknown timeZoneIdentifier falls back safely to UTC.
        XCTAssertEqual(
            TogetherFootprintsPhoto.resolveDayOrdinal(date: summerUTC, timeZoneIdentifier: "Mars/Olympus"),
            PhotoStop.dayOrdinal(from: "2025-07-02")
        )

        // Pre-1970 floor rounding: 1969-12-31 00:30 UTC (-84600s) and 1969-12-31 23:30 UTC (-1800s) -> -1;
        // 1970-01-01 00:00 UTC (0s) -> 0.
        let pre1970Early = makePhoto(id: "pre-early", countryCode: "DE", cityName: "Berlin", date: Date(timeIntervalSince1970: -84_600), owner: .me)
        let pre1970Late = makePhoto(id: "pre-late", countryCode: "DE", cityName: "Berlin", date: Date(timeIntervalSince1970: -1_800), owner: .partner)
        let epochStart = makePhoto(id: "epoch", countryCode: "DE", cityName: "Berlin", date: Date(timeIntervalSince1970: 0), owner: .partner)
        XCTAssertEqual(pre1970Early.dayOrdinal, -1)
        XCTAssertEqual(pre1970Late.dayOrdinal, -1)
        XCTAssertEqual(epochStart.dayOrdinal, 0)
        XCTAssertEqual(
            TogetherFootprintsFilter.evaluate(photos: [pre1970Early, pre1970Late, epochStart]).togetherPhotoIDs,
            ["pre-early", "pre-late"]
        )

        // Non-finite dates and sentinel dates must return nil without trapping.
        XCTAssertNil(TogetherFootprintsPhoto.resolveDayOrdinal(date: Date(timeIntervalSince1970: .nan)))
        XCTAssertNil(TogetherFootprintsPhoto.resolveDayOrdinal(date: Date(timeIntervalSince1970: .infinity)))
        XCTAssertNil(TogetherFootprintsPhoto.resolveDayOrdinal(date: Date(timeIntervalSince1970: -.infinity)))
        XCTAssertNil(TogetherFootprintsPhoto.resolveDayOrdinal(date: .distantPast))
        XCTAssertNil(TogetherFootprintsPhoto.resolveDayOrdinal(date: .distantFuture))
    }

    func testUnknownAndBlankCountryCodesAreIgnored() {
        let photos = [
            makePhoto(id: "u1", isInSharedChapter: true, countryCode: "unknown", cityName: "  "),
            makePhoto(id: "u2", isInSharedChapter: true, countryCode: "  ", cityName: nil),
            makePhoto(id: "u3", isInSharedChapter: true, countryCode: nil, cityName: "Kyoto")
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
            makePhoto(id: "near-1", tripID: "   ", countryCode: "JP", cityName: "Near Kyoto", cityClusterID: "c-near-kyoto", dayKey: "2025-09-01", owner: .me, isUnnamedPlace: true),
            makePhoto(id: "near-2", tripID: "", countryCode: "JP", cityName: "Near Kyoto", cityClusterID: "c-near-kyoto", dayKey: "2025-09-01", owner: .partner, isUnnamedPlace: true),
            makePhoto(id: "blank-trip-solo", tripID: "   ", countryCode: "DE", cityName: "Berlin", cityClusterID: "c-berlin", dayKey: "2025-09-02", owner: .me)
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
