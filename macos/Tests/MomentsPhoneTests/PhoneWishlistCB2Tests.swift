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

        // As the map asks: several times per redraw, through one kept result.
        let kept = LastResult<PhoneWishlistMatchInput, WishlistMatchResult>()
        func match() -> WishlistMatchResult {
            var result = WishlistMatchResult.empty
            for _ in 0..<5 { result = kept.value(for: uiState.matchInput(photos: world.wishlistPhotos)) { $0.evaluate() } }
            return result
        }
        let initialMatch = match()
        XCTAssertEqual(kept.runCount, 1)
        XCTAssertEqual(initialMatch.primaryPrompt?.wishID, lisbon.id)
        XCTAssertEqual(initialMatch.primaryPrompt?.suggestedTripID, "trip-lisbon")

        // Q5: "Keep for now" persists locally and suppresses re-prompting while wish stays active.
        if let prompt = initialMatch.primaryPrompt {
            _ = store.dismissArrival(prompt, now: tripDate)
        }
        uiState.reload(from: store)
        let afterDismiss = match()
        XCTAssertEqual(kept.runCount, 2)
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
        let defaults = temporaryDefaults(suiteName)!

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

    @MainActor
    func testFootprintsMapRetainsWishlistStoreAcrossParentRerender() {
        let priorFlag = UserDefaults.standard.object(forKey: CoupleRitualsFlag.defaultsKey) as? Bool
        CoupleRitualsFlag.setEnabled(true)
        defer { CoupleRitualsFlag.setEnabled(priorFlag) }

        final class RecordingStore: PhoneWishlistStoring {
            let inner = LocalDecisionWishlistStore(store: InMemoryDecisionStore())
            var loadCalls = 0
            func loadPlaces() -> [PhoneWishlistItem] { loadCalls += 1; return inner.loadPlaces() }
            func addWish(displayName: String, cityName: String?, countryCode: String?, point: GeoPoint?, proposedByAccountID: String, reason: String?, now: Date) -> PhoneWishlistItem? {
                inner.addWish(displayName: displayName, cityName: cityName, countryCode: countryCode, point: point, proposedByAccountID: proposedByAccountID, reason: reason, now: now)
            }
            func markVisited(id: String, visitedAt: Date, tripID: String?, now: Date) -> Bool { inner.markVisited(id: id, visitedAt: visitedAt, tripID: tripID, now: now) }
            func reopen(id: String, now: Date) -> Bool { inner.reopen(id: id, now: now) }
            func remove(id: String) -> Bool { inner.remove(id: id) }
            func readDismissalState() -> WishlistDismissalState { inner.readDismissalState() }
            func dismissArrival(_ match: WishlistArrivalMatch, now: Date) -> WishlistDismissalState { inner.dismissArrival(match, now: now) }
            func clearDismissal(wishID: String) -> WishlistDismissalState { inner.clearDismissal(wishID: wishID) }
        }

        final class Driver: ObservableObject {
            @Published var world: PhoneFootprintsWorld
            @Published var isOffline = false
            init(world: PhoneFootprintsWorld) { self.world = world }
        }

        struct ParentHost: View {
            @ObservedObject var driver: Driver
            let makeStore: () -> RecordingStore
            var body: some View {
                PhoneFootprintsMapView(
                    world: driver.world, isOffline: driver.isOffline, selfAvatar: nil, partnerAvatar: nil,
                    wishlistStore: makeStore(), onOpenChapter: { _ in }, onClose: {}
                )
            }
        }

        func makeWorld(photoID: String) -> PhoneFootprintsWorld {
            PhoneFootprintsWorld(
                compactBarState: FootprintsCompactBarState(isVisible: true, allCountries: 1, allCities: 1, togetherCountries: nil, wishlistCount: nil),
                showsTogetherToggle: false, allView: .empty, togetherView: .empty,
                wishlistPhotos: [WishlistPhotoEvidence(id: photoID, capturedAt: .now, countryCode: "JP", cityName: "Otaru", coordinate: GeoPoint(latitude: 43.1907, longitude: 140.9947), tripID: nil)]
            )
        }

        var created: [RecordingStore] = []
        let driver = Driver(world: makeWorld(photoID: "p1"))
        let host = UIHostingController(rootView: ParentHost(driver: driver) {
            let store = RecordingStore()
            created.append(store)
            return store
        })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        XCTAssertGreaterThanOrEqual(created.count, 1)
        let firstStore = created[0]
        let loadsAfterMount = firstStore.loadCalls
        XCTAssertGreaterThanOrEqual(loadsAfterMount, 1, "Initial mount should load from the first store")
        _ = firstStore.addWish(displayName: "Otaru", cityName: "Otaru", countryCode: "JP", point: nil, proposedByAccountID: MomentsAccount.localID, reason: nil, now: .now)

        // Force parent re-render that calls PhoneFootprintsMapView.init with a newly created store.
        driver.isOffline = true
        driver.world = makeWorld(photoID: "p2")
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))

        XCTAssertGreaterThanOrEqual(created.count, 2, "Parent re-render must invoke PhoneFootprintsMapView.init again")
        XCTAssertGreaterThan(firstStore.loadCalls, loadsAfterMount, "Retained @State store must handle subsequent world updates")
        for replacement in created.dropFirst() {
            XCTAssertEqual(replacement.loadCalls, 0, "Replacement store passed to init on parent re-render must never replace @State wishlistStore")
        }
        XCTAssertEqual(firstStore.inner.loadPlaces().map(\.displayName), ["Otaru"])
    }
}
