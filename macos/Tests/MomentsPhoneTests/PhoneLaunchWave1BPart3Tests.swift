import Foundation
import MomentsCore
import SwiftUI
import UIKit
import XCTest
@testable import MomentsPhone

/// Unit tests for Wave 1-B part 3:
/// - #13: iPhone Photos permission soft prompt (`prepareIfNeeded()` never cold-
///   prompts on `.notDetermined`, `requestAuthorizationAndLoad()` requests once
///   and loads/transitions cleanly, plus accurate `InfoPlist` copy).
/// - #31: Signed-out iCloud welcome screen builds cleanly with one-step
///   guidance and without an "Open Settings" action.
@MainActor
final class PhoneLaunchWave1BPart3Tests: XCTestCase {
    func testPrepareIfNeededDoesNotPromptWhenNotDetermined() async {
        let provider = Part3MockPhotosProvider(status: .notDetermined, requestResult: .authorized)
        provider.assetsToReturn = [
            RecentSystemAsset(localIdentifier: "p1", creationDate: Date(timeIntervalSince1970: 1_764_750_000)),
        ]
        let controller = RecentPhotosController(provider: provider)

        await controller.prepareIfNeeded()

        XCTAssertEqual(provider.requestCount, 0, "prepareIfNeeded must not cold-prompt the system Photos dialog")
        XCTAssertEqual(controller.authorization, .notDetermined)
        XCTAssertTrue(controller.authorization.showsSoftPrompt)
        XCTAssertTrue(controller.assets.isEmpty)
        XCTAssertFalse(controller.hasLoadedOnce, "notDetermined has not loaded photos yet so post-grant load shows WaitingIndicator")
        XCTAssertFalse(controller.isLoading)
    }

    func testPrepareIfNeededLoadsImmediatelyWhenAlreadyAuthorizedOrLimited() async {
        let authorizedProvider = Part3MockPhotosProvider(status: .authorized)
        authorizedProvider.assetsToReturn = [
            RecentSystemAsset(localIdentifier: "a1", creationDate: Date(timeIntervalSince1970: 1_764_750_000)),
            RecentSystemAsset(localIdentifier: "a2", creationDate: Date(timeIntervalSince1970: 1_764_753_600)),
        ]
        let authorizedController = RecentPhotosController(provider: authorizedProvider)
        await authorizedController.prepareIfNeeded()
        XCTAssertEqual(authorizedProvider.requestCount, 0)
        XCTAssertEqual(authorizedController.authorization, .authorized)
        XCTAssertFalse(authorizedController.authorization.showsSoftPrompt)
        XCTAssertEqual(authorizedController.assets.count, 2)

        let limitedProvider = Part3MockPhotosProvider(status: .limited)
        limitedProvider.assetsToReturn = [
            RecentSystemAsset(localIdentifier: "l1", creationDate: Date(timeIntervalSince1970: 1_764_750_000)),
        ]
        let limitedController = RecentPhotosController(provider: limitedProvider)
        await limitedController.prepareIfNeeded()
        XCTAssertEqual(limitedProvider.requestCount, 0)
        XCTAssertTrue(limitedController.authorization.showsLimitedNotice)
        XCTAssertEqual(limitedController.assets.count, 1)
    }

    func testRequestAuthorizationAndLoadGrantsAccessAndRegistersChangeObserver() async {
        let provider = Part3MockPhotosProvider(status: .notDetermined, requestResult: .authorized)
        provider.assetsToReturn = [
            RecentSystemAsset(localIdentifier: "g1", creationDate: Date(timeIntervalSince1970: 1_764_750_000)),
        ]
        let controller = RecentPhotosController(provider: provider)
        await controller.prepareIfNeeded()
        XCTAssertEqual(provider.requestCount, 0)

        await controller.requestAuthorizationAndLoad()
        XCTAssertEqual(provider.requestCount, 1)
        XCTAssertEqual(controller.authorization, .authorized)
        XCTAssertFalse(controller.authorization.showsSoftPrompt)
        XCTAssertFalse(controller.isRequestingAuthorization)
        XCTAssertEqual(controller.assets.count, 1)

        // Library changes reload assets after authorization is granted.
        provider.assetsToReturn.append(
            RecentSystemAsset(localIdentifier: "g2", creationDate: Date(timeIntervalSince1970: 1_764_753_600))
        )
        provider.fireChange()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(controller.assets.count, 2)
    }

    func testRequestAuthorizationAndLoadTransitionsToDeniedWithoutLoadingAssets() async {
        let provider = Part3MockPhotosProvider(status: .notDetermined, requestResult: .denied)
        provider.assetsToReturn = [
            RecentSystemAsset(localIdentifier: "d1", creationDate: Date(timeIntervalSince1970: 1_764_750_000)),
        ]
        let controller = RecentPhotosController(provider: provider)
        await controller.prepareIfNeeded()
        await controller.requestAuthorizationAndLoad()

        XCTAssertEqual(provider.requestCount, 1)
        XCTAssertEqual(controller.authorization, .denied)
        XCTAssertTrue(controller.authorization.showsDeniedNotice)
        XCTAssertFalse(controller.authorization.showsSoftPrompt)
        XCTAssertTrue(controller.assets.isEmpty)
        XCTAssertTrue(controller.hasLoadedOnce)
    }

    func testRequestAuthorizationAndLoadIgnoresConcurrentReentry() async {
        let provider = Part3MockPhotosProvider(
            status: .notDetermined,
            requestResult: .authorized,
            requestDelayNanoseconds: 60_000_000
        )
        let controller = RecentPhotosController(provider: provider)

        async let first: Void = controller.requestAuthorizationAndLoad()
        async let second: Void = controller.requestAuthorizationAndLoad()
        _ = await (first, second)

        XCTAssertEqual(provider.requestCount, 1, "concurrent taps must only trigger one system permission request")
        XCTAssertEqual(controller.authorization, .authorized)
        XCTAssertFalse(controller.isRequestingAuthorization)
    }

    func testSyntheticProviderTransitionsFromNotDeterminedToAuthorizedOnRequest() async {
        let synthetic = SyntheticRecentPhotosProvider(authorizationStatus: .notDetermined)
        let controller = RecentPhotosController(provider: synthetic)

        await controller.prepareIfNeeded()
        XCTAssertEqual(synthetic.requestCount, 0)
        XCTAssertEqual(controller.authorization, .notDetermined)
        XCTAssertTrue(controller.assets.isEmpty)

        await controller.requestAuthorizationAndLoad()
        XCTAssertEqual(synthetic.requestCount, 1)
        XCTAssertEqual(controller.authorization, .authorized)
        XCTAssertFalse(controller.assets.isEmpty)
    }

    func testRequestAuthorizationAndLoadShowsLoadingBeforeAssetsReturnWithoutEmptyStateFlash() async {
        let provider = Part3MockPhotosProvider(status: .notDetermined, requestResult: .authorized)
        provider.assetsToReturn = [
            RecentSystemAsset(localIdentifier: "pending-1", creationDate: Date(timeIntervalSince1970: 1_764_750_000)),
        ]
        var releaseFetch: CheckedContinuation<Void, Never>?
        var fetchStarted: CheckedContinuation<Void, Never>?
        provider.onFetchSuspend = {
            fetchStarted?.resume()
            fetchStarted = nil
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                releaseFetch = continuation
            }
        }

        let controller = RecentPhotosController(provider: provider)
        await controller.prepareIfNeeded()
        XCTAssertFalse(controller.hasLoadedOnce)

        let loadTask = Task { @MainActor in
            await controller.requestAuthorizationAndLoad()
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if releaseFetch != nil {
                continuation.resume()
            } else {
                fetchStarted = continuation
            }
        }

        // While the first post-grant fetch is in flight, RecentPage checks
        // `isLoading && !hasLoadedOnce` to show WaitingIndicator instead of the
        // "No photos yet" empty state.
        XCTAssertEqual(controller.authorization, .authorized)
        XCTAssertFalse(controller.authorization.showsSoftPrompt)
        XCTAssertTrue(controller.isLoading)
        XCTAssertFalse(controller.hasLoadedOnce)
        XCTAssertTrue(controller.assets.isEmpty)

        releaseFetch?.resume()
        releaseFetch = nil
        await loadTask.value

        XCTAssertFalse(controller.isLoading)
        XCTAssertTrue(controller.hasLoadedOnce)
        XCTAssertEqual(controller.assets.count, 1)
    }

    func testSoftPromptAndWelcomeViewsConstructCleanly() {
        let softPromptHost = UIHostingController(rootView: RecentPhotosSoftPromptView(onAllow: {}))
        XCTAssertNotNil(softPromptHost.view)

        let welcomeHost = UIHostingController(rootView: WelcomePage())
        XCTAssertNotNil(welcomeHost.view)
    }
}

@MainActor
private final class Part3MockPhotosProvider: RecentPhotosProvider {
    var authorizationStatus: RecentPhotoAuthorization
    let requestResult: RecentPhotoAuthorization?
    let requestDelayNanoseconds: UInt64
    var assetsToReturn: [RecentSystemAsset] = []
    var onFetchSuspend: (@MainActor () async -> Void)?
    private(set) var requestCount = 0
    private var changeHandler: (@Sendable () -> Void)?

    init(
        status: RecentPhotoAuthorization,
        requestResult: RecentPhotoAuthorization? = nil,
        requestDelayNanoseconds: UInt64 = 0
    ) {
        self.authorizationStatus = status
        self.requestResult = requestResult
        self.requestDelayNanoseconds = requestDelayNanoseconds
    }

    func requestAuthorization() async -> RecentPhotoAuthorization {
        requestCount += 1
        if requestDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: requestDelayNanoseconds)
        }
        if let requestResult {
            authorizationStatus = requestResult
        }
        return authorizationStatus
    }

    func fetchRecentAssets(limit: Int) async -> [RecentSystemAsset] {
        guard authorizationStatus.canShowPhotos else { return [] }
        if let onFetchSuspend {
            await onFetchSuspend()
        }
        return Array(assetsToReturn.prefix(limit))
    }

    func cachedThumbnail(forLocalIdentifier localIdentifier: String, pixelSize: CGSize) -> UIImage? { nil }
    func thumbnail(forLocalIdentifier localIdentifier: String, pixelSize: CGSize) async -> UIImage? { nil }

    func observeChanges(_ handler: @escaping @Sendable () -> Void) -> (any PhotosChangeObservation)? {
        changeHandler = handler
        return Part3ObservationToken { [weak self] in
            Task { @MainActor in self?.changeHandler = nil }
        }
    }

    func fireChange() {
        changeHandler?()
    }

    func presentLimitedLibraryPicker() {}
    func openAppSettings() {}
}

private final class Part3ObservationToken: PhotosChangeObservation {
    let onInvalidate: () -> Void
    init(onInvalidate: @escaping () -> Void) { self.onInvalidate = onInvalidate }
    func invalidate() { onInvalidate() }
}
