import Foundation
import MomentsCore
import SwiftUI
import UIKit
import XCTest
@testable import MomentsPhone

final class PhoneWishlistCB2Tests: XCTestCase {
    func testPolicyRespectsCoupleRitualsFlagAndThreeInputLimit() {
        let policy = PhoneWishlistPolicy.current
        XCTAssertFalse(policy.isAvailable(featureEnabled: false))
        XCTAssertTrue(policy.isAvailable(featureEnabled: true))
        XCTAssertTrue(policy.displayPolicy.showsDashedPinsByDefault)
        XCTAssertTrue(policy.displayPolicy.showsCountInFullScreenMap)
        XCTAssertTrue(policy.displayPolicy.promptsBeforeArchiving)
        XCTAssertFalse(policy.displayPolicy.allowsSeasonTag)
        XCTAssertFalse(policy.displayPolicy.allowsReferencePhoto)
    }

    @MainActor
    func testLocalDecisionStoreCRUDAndLocalOnlyDismissalState() {
        let backing = InMemoryDecisionStore()
        let store = LocalDecisionWishlistStore(store: backing)
        let now = Date(timeIntervalSince1970: 1_760_000_000)

        XCTAssertNil(store.addWish(displayName: "   ", cityName: nil, countryCode: nil, point: nil, reason: nil, now: now))

        let added = store.addWish(
            displayName: "  Otaru  ",
            cityName: "Otaru",
            countryCode: "jp",
            point: GeoPoint(latitude: 43.1907, longitude: 140.9947),
            proposedByAccountID: PhoneWishlistFormatting.partnerAccountID,
            reason: "  Watch the snow fall.  ",
            now: now
        )
        XCTAssertNotNil(added)
        XCTAssertEqual(added?.displayName, "Otaru")
        XCTAssertEqual(added?.countryCode, "JP")
        XCTAssertEqual(added?.proposedByAccountID, PhoneWishlistFormatting.partnerAccountID)
        XCTAssertEqual(added?.reason, "Watch the snow fall.")
        XCTAssertEqual(store.loadPlaces().count, 1)

        guard let id = added?.id else { return }
        let match = WishlistArrivalMatch(
            wishID: id, displayName: "Otaru", matchedCityKey: "jp:otaru",
            matchedCountrylessCityKey: "otaru", matchKind: .cityKey,
            photoIDs: ["p1"], suggestedTripID: "trip-snow",
            earliestPhotoDate: now, latestPhotoDate: now
        )
        let dismissed = store.dismissArrival(match, now: now)
        XCTAssertTrue(dismissed.contains(wishID: id))
        XCTAssertNotNil(backing.string(forKey: WishlistDismissalState.decisionKey))
        XCTAssertTrue(store.readDismissalState().contains(wishID: id))

        XCTAssertTrue(store.markVisited(id: id, visitedAt: now, tripID: "trip-snow", now: now))
        let visited = store.loadPlaces().first
        XCTAssertTrue(visited?.isVisited == true)
        XCTAssertEqual(visited?.visitedTripID, "trip-snow")

        XCTAssertTrue(store.reopen(id: id, now: now))
        let reopened = store.loadPlaces().first
        XCTAssertFalse(reopened?.isVisited ?? true)
        XCTAssertNil(reopened?.visitedTripID)
        XCTAssertFalse(store.readDismissalState().contains(wishID: id))

        _ = store.dismissArrival(match, now: now)
        XCTAssertTrue(store.remove(id: id))
        XCTAssertTrue(store.loadPlaces().isEmpty)
        XCTAssertFalse(store.readDismissalState().contains(wishID: id))
    }

    @MainActor
    func testFootprintsWorldFeedsWishlistMatcherAndArrivalArchiveLoop() {
        let earlier = Date(timeIntervalSince1970: 1_750_000_000)
        let tripDate = Date(timeIntervalSince1970: 1_760_000_000)
        let chapterRef = PhoneFootprintsWorld.ChapterRef(
            id: "trip-lisbon", name: "Lisbon Autumn", coverPhotoID: nil, photoCount: 12, isShared: true
        )
        let input = PhoneFootprintsBuildInput(
            items: [
                PhoneFootprintsPhotoSignal(
                    id: "p-lisbon-1", tripID: "trip-lisbon", isSharedChapter: true,
                    date: tripDate, latitude: 38.722, longitude: -9.139, dayKey: "2025-10-09", cityName: "Lisbon"
                ),
            ],
            chaptersByID: ["trip-lisbon": chapterRef],
            sharedTripIDs: ["trip-lisbon"],
            hasPartnerOrSharing: true,
            preloadedGeocoding: [
                FootprintsGeocodeCache.key(for: GeoPoint(latitude: 38.722, longitude: -9.139)): FootprintsGeocodeResult(
                    countryCode: "PT", countryName: "Portugal", cityName: "Lisbon"
                ),
            ],
            language: "en",
            readsDiskCache: false
        )
        let world = PhoneFootprintsBuilder.build(input: input)
        XCTAssertEqual(world.wishlistPhotos.count, 1)
        XCTAssertEqual(world.chaptersByID["trip-lisbon"]?.name, "Lisbon Autumn")

        let store = LocalDecisionWishlistStore(store: InMemoryDecisionStore())
        let lisbon = store.addWish(
            displayName: "Lisbon", cityName: "Lisbon", countryCode: "PT",
            point: GeoPoint(latitude: 38.722, longitude: -9.139),
            proposedByAccountID: PhoneWishlistFormatting.partnerAccountID,
            reason: "Ride the yellow tram", now: earlier
        )!
        let zurich = store.addWish(
            displayName: "Zurich", cityName: "Zurich", countryCode: "CH",
            point: GeoPoint(latitude: 47.3769, longitude: 8.5417),
            proposedByAccountID: MomentsAccount.localID,
            reason: nil, now: earlier
        )!

        var uiState = PhoneWishlistUIState(showsPins: true)
        uiState.reload(from: store)
        XCTAssertEqual(uiState.visibleCount(), 2)
        XCTAssertEqual(Set(uiState.visiblePins().map(\.id)), Set([lisbon.id, zurich.id]))

        let initialMatch = uiState.matchResult(against: world.wishlistPhotos)
        XCTAssertEqual(initialMatch.primaryPrompt?.wishID, lisbon.id)
        XCTAssertEqual(initialMatch.primaryPrompt?.suggestedTripID, "trip-lisbon")

        // Q5: "Keep for now" persists locally and suppresses re-prompting while wish stays active.
        if let prompt = initialMatch.primaryPrompt {
            _ = store.dismissArrival(prompt, now: tripDate)
        }
        uiState.reload(from: store)
        let afterDismiss = uiState.matchResult(against: world.wishlistPhotos)
        XCTAssertNil(afterDismiss.primaryPrompt)
        XCTAssertEqual(afterDismiss.dismissedMatches.map(\.wishID), [lisbon.id])
        XCTAssertEqual(uiState.visibleCount(), 2)

        // Accepting / archiving marks visited, removes dashed pin, and decrements active count.
        XCTAssertTrue(store.markVisited(id: lisbon.id, visitedAt: tripDate, tripID: "trip-lisbon", now: tripDate))
        _ = store.clearDismissal(wishID: lisbon.id)
        uiState.reload(from: store)
        XCTAssertEqual(uiState.visibleCount(), 1)
        XCTAssertEqual(uiState.visiblePins().map(\.id), [zurich.id])

        // Toggling dashed pins off hides markers without affecting active count.
        uiState.showsPins = false
        XCTAssertTrue(uiState.visiblePins().isEmpty)
        XCTAssertEqual(uiState.visibleCount(), 1)
    }

    func testShowsPinsPersistenceAndUITestIsolation() {
        let suiteName = "PhoneWishlistCB2Tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(PhoneWishlistDefaults.initialShowsPins(defaults: defaults, arguments: []))
        PhoneWishlistDefaults.saveShowsPins(false, defaults: defaults, arguments: [])
        XCTAssertFalse(PhoneWishlistDefaults.initialShowsPins(defaults: defaults, arguments: []))

        // Under -MomentsUITesting with UserDefaults.standard, defaults must remain untouched.
        XCTAssertTrue(PhoneWishlistDefaults.initialShowsPins(defaults: .standard, arguments: ["-MomentsUITesting"]))
    }

    func testFormattingHelpers() {
        XCTAssertNil(PhoneWishlistFormatting.normalizedReason("   \n  "))
        XCTAssertEqual(PhoneWishlistFormatting.normalizedReason("  Sunset  "), "Sunset")
        XCTAssertEqual(PhoneWishlistFormatting.proposerInitial(for: "lina"), "L")
        XCTAssertEqual(PhoneWishlistFormatting.proposerInitial(for: "  "), "?")
        XCTAssertNotNil(PhoneWishlistFormatting.localizedCountryName(for: "jp", locale: Locale(identifier: "en_US")))
        XCTAssertNil(PhoneWishlistFormatting.localizedCountryName(for: " "))
    }

    func testArrivalBannerContrastAndTapTargetHeight() {
        func luminance(_ color: Color, style: UIUserInterfaceStyle) -> Double {
            let resolved = UIColor(color).resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            XCTAssertTrue(resolved.getRed(&r, green: &g, blue: &b, alpha: &a))
            func linear(_ c: CGFloat) -> Double {
                let v = Double(c)
                return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        }
        func contrast(_ fg: Color, on bg: Color, style: UIUserInterfaceStyle) -> Double {
            let l1 = luminance(fg, style: style), l2 = luminance(bg, style: style)
            return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
        }

        XCTAssertGreaterThanOrEqual(PhoneWishlistArrivalBanner.actionButtonMinHeight, 44)
        XCTAssertGreaterThanOrEqual(
            contrast(PhoneWishlistArrivalBanner.acceptForeground(for: .light), on: Paper.positive, style: .light),
            4.5,
            "Light-mode Add to footprints CTA must meet WCAG AA 4.5:1 contrast"
        )
        XCTAssertGreaterThanOrEqual(
            contrast(PhoneWishlistArrivalBanner.acceptForeground(for: .dark), on: Paper.positive, style: .dark),
            4.5,
            "Dark-mode Add to footprints CTA must meet WCAG AA 4.5:1 contrast"
        )
    }
}
