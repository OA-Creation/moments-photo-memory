import CoreGraphics
import Foundation
import MomentsCore
import SwiftUI
import UIKit
import XCTest
@testable import MomentsPhone

/// Regression tests for Item 85 W6c (`85-W6c-iPhoneUIAndA11yRTL`):
/// - `SIM3-04` / `SIM3-09`: non-edge content pop yields to text inputs,
///   controls, and active first-responder text editors while leading-edge pop
///   remains enabled;
/// - `Sim-1 A1` / `SIM2-05`: `WritingPanelMetrics` hugs short memories tightly
///   and caps AX5 / expanded "About this place" below top glass controls;
/// - `SIM2-08`: `RecentPhotosController` invalidates change observers on
///   revoked permission and prevents slow stale `reloadAssets()` races from
///   overwriting newer results;
/// - `SIM2-06`: `LiveRecentPhotosProvider` populates `isVideo` and evicts
///   stale cached thumbnails on change/delete events;
/// - `SIM2-10`: `RecentPartnerCommentActivity` traces `parentCommentID`
///   ancestor chains so nested partner replies are never silently dropped.
@MainActor
final class PhoneUIAndA11yRTLW6cTests: XCTestCase {
    // MARK: - SIM3-04 & SIM3-09: Non-edge content pop exclusions

    func testInteractivePopPolicyYieldsContentPopForTextInputsAndControls() {
        // Non-edge content pop yields to text inputs, controls, horizontal
        // scroll views, or an active text-input first responder.
        XCTAssertTrue(PhoneInteractivePopPolicy.shouldReceiveTouch(
            isEdgePopRecognizer: false,
            isInsideHorizontalScrollView: false,
            isInsideTextInputOrControl: false,
            hasActiveTextInputFirstResponder: false
        ))
        XCTAssertFalse(PhoneInteractivePopPolicy.shouldReceiveTouch(
            isEdgePopRecognizer: false,
            isInsideHorizontalScrollView: false,
            isInsideTextInputOrControl: true,
            hasActiveTextInputFirstResponder: false
        ))
        XCTAssertFalse(PhoneInteractivePopPolicy.shouldReceiveTouch(
            isEdgePopRecognizer: false,
            isInsideHorizontalScrollView: false,
            isInsideTextInputOrControl: false,
            hasActiveTextInputFirstResponder: true
        ))
        XCTAssertFalse(PhoneInteractivePopPolicy.shouldReceiveTouch(
            isEdgePopRecognizer: false,
            isInsideHorizontalScrollView: true,
            isInsideTextInputOrControl: false,
            hasActiveTextInputFirstResponder: false
        ))

        // Leading-edge interactive pop remains enabled so edge swipe-back
        // works everywhere without hijacking in-editor horizontal drags.
        XCTAssertTrue(PhoneInteractivePopPolicy.shouldReceiveTouch(
            isEdgePopRecognizer: true,
            isInsideHorizontalScrollView: true,
            isInsideTextInputOrControl: true,
            hasActiveTextInputFirstResponder: true
        ))
    }

    func testCoordinatorDetectsTextInputsControlsAndActiveFirstResponder() {
        let root = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let plainChild = UIView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        root.addSubview(plainChild)
        XCTAssertFalse(PhoneInteractivePopCoordinator.isInsideTextInputOrControl(plainChild))

        let textView = UITextView(frame: CGRect(x: 16, y: 100, width: 320, height: 120))
        let nestedInTextView = UIView(frame: CGRect(x: 0, y: 0, width: 50, height: 20))
        textView.addSubview(nestedInTextView)
        root.addSubview(textView)
        XCTAssertTrue(PhoneInteractivePopCoordinator.isInsideTextInputOrControl(textView))
        XCTAssertTrue(PhoneInteractivePopCoordinator.isInsideTextInputOrControl(nestedInTextView))

        let textField = UITextField(frame: CGRect(x: 16, y: 240, width: 320, height: 44))
        root.addSubview(textField)
        XCTAssertTrue(PhoneInteractivePopCoordinator.isInsideTextInputOrControl(textField))

        let button = UIButton(type: .system)
        let buttonLabel = UIView()
        button.addSubview(buttonLabel)
        root.addSubview(button)
        XCTAssertTrue(PhoneInteractivePopCoordinator.isInsideTextInputOrControl(button))
        XCTAssertTrue(PhoneInteractivePopCoordinator.isInsideTextInputOrControl(buttonLabel))

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let vc = UIViewController()
        vc.view = root
        window.rootViewController = vc
        window.makeKeyAndVisible()

        XCTAssertFalse(PhoneInteractivePopCoordinator.hasActiveTextInputFirstResponder(in: window))
        textView.becomeFirstResponder()
        XCTAssertTrue(PhoneInteractivePopCoordinator.hasActiveTextInputFirstResponder(in: window))
        textView.resignFirstResponder()
        XCTAssertFalse(PhoneInteractivePopCoordinator.hasActiveTextInputFirstResponder(in: window))
    }

    // MARK: - Sim-1 A1 & SIM2-05: WritingPage panel sizing

    func testWritingPanelMetricsHugsShortMemoryAndCapsExpandedAX5BelowTopBar() {
        let screenHeight: CGFloat = 844
        let maxPanel: CGFloat = WritingPanelMetrics.maxPanelHeight(containerHeight: screenHeight)
        XCTAssertEqual(maxPanel, screenHeight - PhoneMetrics.control - 36)
        XCTAssertLessThan(maxPanel, screenHeight - PhoneMetrics.control)

        // Short 1-line memory hugs its measured intrinsic height (SIM2-05)
        // instead of stretching to 48% screen height.
        let normalReadingCap: CGFloat = WritingPanelMetrics.maxScrollContentHeight(
            containerHeight: screenHeight,
            isTyping: false,
            isShowingPlaceDescription: false,
            isAccessibilitySize: false
        )
        XCTAssertEqual(normalReadingCap, screenHeight * 0.48, accuracy: 0.5)
        XCTAssertEqual(
            WritingPanelMetrics.resolvedScrollHeight(measuredContentHeight: 112, maxContentHeight: normalReadingCap),
            112
        )

        // Long memory caps at normalReadingCap so it scrolls smoothly.
        XCTAssertEqual(
            WritingPanelMetrics.resolvedScrollHeight(measuredContentHeight: 920, maxContentHeight: normalReadingCap),
            normalReadingCap
        )

        // Expanded "About this place" at AX5 (Sim-1 A1) allows scrolling up to
        // the top-safe inner cap and never pushes Back/Favorite off screen.
        let ax5Cap: CGFloat = WritingPanelMetrics.maxScrollContentHeight(
            containerHeight: screenHeight,
            isTyping: false,
            isShowingPlaceDescription: true,
            isAccessibilitySize: true
        )
        XCTAssertEqual(ax5Cap, maxPanel - 34)
        XCTAssertEqual(
            WritingPanelMetrics.resolvedScrollHeight(measuredContentHeight: 1100, maxContentHeight: ax5Cap),
            ax5Cap
        )
        XCTAssertNil(
            WritingPanelMetrics.resolvedScrollHeight(measuredContentHeight: 0, maxContentHeight: ax5Cap)
        )
    }

    // MARK: - SIM2-08: RecentPhotosController observer hygiene & reload race

    func testRecentPhotosControllerInvalidatesObserverOnPermissionRevocation() async {
        let provider = W6cControllableRecentProvider(status: .authorized)
        provider.nextResults = [[
            RecentSystemAsset(localIdentifier: "p1", creationDate: Date(timeIntervalSince1970: 1_764_750_000)),
        ]]
        let controller = RecentPhotosController(provider: provider)

        await controller.startIfNeeded()
        XCTAssertEqual(controller.assets.map(\.localIdentifier), ["p1"])
        XCTAssertEqual(provider.activeObserverCount, 1)
        XCTAssertEqual(provider.invalidatedObserverCount, 0)

        // Revoking Photos access and returning to foreground must invalidate
        // the observation token and clear cached assets.
        provider.authorizationStatus = .denied
        await controller.refreshFromForeground()
        XCTAssertEqual(controller.authorization, .denied)
        XCTAssertTrue(controller.assets.isEmpty)
        XCTAssertEqual(provider.activeObserverCount, 0)
        XCTAssertEqual(provider.invalidatedObserverCount, 1)

        // Re-granting access registers a fresh observer cleanly.
        provider.authorizationStatus = .authorized
        provider.nextResults = [[
            RecentSystemAsset(localIdentifier: "p2", creationDate: Date(timeIntervalSince1970: 1_764_753_600)),
        ]]
        await controller.refreshFromForeground()
        XCTAssertEqual(controller.assets.map(\.localIdentifier), ["p2"])
        XCTAssertEqual(provider.activeObserverCount, 1)
    }

    func testRecentPhotosControllerNewerReloadWinsOverSlowStaleReload() async {
        let provider = W6cRacingRecentProvider(status: .authorized)
        let controller = RecentPhotosController(provider: provider)

        let slowTask = Task { @MainActor in
            await controller.reloadAssets()
        }
        // Let the slow request enter fetchRecentAssets.
        try? await Task.sleep(for: .milliseconds(25))

        let fastTask = Task { @MainActor in
            await controller.reloadAssets()
        }
        await fastTask.value
        XCTAssertEqual(controller.assets.map(\.localIdentifier), ["FRESH-NEW"])

        // Wait for the stale slow request to settle and verify it never
        // overwrites the newer result.
        await slowTask.value
        XCTAssertEqual(controller.assets.map(\.localIdentifier), ["FRESH-NEW"])
        XCTAssertFalse(controller.isLoading)
    }

    // MARK: - SIM2-06: LiveRecentPhotosProvider video flags & cache eviction

    func testLiveRecentPhotosProviderPopulatesVideoFlagAndEvictsChangedThumbnails() async {
        let source = W6cMockPhotosAssetSource()
        let baseDate = Date(timeIntervalSince1970: 1_764_750_000)
        source.candidates = [
            PhotosLibraryCandidate(localIdentifier: "still-1", creationDate: baseDate),
            PhotosLibraryCandidate(localIdentifier: "video-1", creationDate: baseDate.addingTimeInterval(60)),
        ]
        source.descriptorsByID = [
            "still-1": PhotosAssetDescriptor(
                localIdentifier: "still-1",
                creationDate: baseDate,
                mediaType: .image,
                pixelWidth: 800,
                pixelHeight: 600
            ),
            "video-1": PhotosAssetDescriptor(
                localIdentifier: "video-1",
                creationDate: baseDate.addingTimeInterval(60),
                mediaType: .video,
                duration: 4.5,
                pixelWidth: 1920,
                pixelHeight: 1080
            ),
        ]

        let provider = LiveRecentPhotosProvider(source: source)
        let fetched: [RecentSystemAsset] = await provider.fetchRecentAssets(limit: 10)
        XCTAssertEqual(fetched.count, 2)
        XCTAssertEqual(fetched[0].localIdentifier, "video-1")
        XCTAssertTrue(fetched[0].isVideo)
        XCTAssertEqual(fetched[1].localIdentifier, "still-1")
        XCTAssertFalse(fetched[1].isVideo)

        // Load and cache a thumbnail for both items.
        let thumbSize = CGSize(width: 120, height: 120)
        let loadedStill: UIImage? = await provider.thumbnail(forLocalIdentifier: "still-1", pixelSize: thumbSize)
        let loadedVideo: UIImage? = await provider.thumbnail(forLocalIdentifier: "video-1", pixelSize: thumbSize)
        XCTAssertNotNil(loadedStill)
        XCTAssertNotNil(loadedVideo)
        XCTAssertNotNil(provider.cachedThumbnail(forLocalIdentifier: "still-1", pixelSize: thumbSize))
        XCTAssertNotNil(provider.cachedThumbnail(forLocalIdentifier: "video-1", pixelSize: thumbSize))

        // Delivering a change event evicts only the changed/deleted asset.
        let observation = provider.observeChanges {}
        defer { observation?.invalidate() }
        source.deliver(PhotosChangeEvent(
            contentChangedLocalIdentifiers: ["still-1"],
            deletedLocalIdentifiers: []
        ))
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(provider.cachedThumbnail(forLocalIdentifier: "still-1", pixelSize: thumbSize))
        XCTAssertNotNil(provider.cachedThumbnail(forLocalIdentifier: "video-1", pixelSize: thumbSize))

        // Verify mediaCount separates photos and videos.
        let mixedText: String = RecentDayDateFormat.mediaCount(photos: 2, videos: 1)
        XCTAssertTrue(mixedText.contains("2"))
        XCTAssertTrue(mixedText.contains("1"))
    }

    // MARK: - SIM2-10: Nested partner replies in Recent "What's new"

    func testNestedPartnerRepliesInThreadAreAllReportedInWhatsNew() {
        let base = Date(timeIntervalSince1970: 1_764_750_000)
        var comments: [PhoneComment] = [
            PhoneComment(
                id: "c0",
                memoryID: "mem-partner",
                parentCommentID: nil,
                text: "Love this photo!",
                isOwn: true,
                createdAt: base,
                updatedAt: base
            ),
        ]
        var previousID = "c0"
        for idx in 1...10 {
            let replyID = "r\(idx)"
            let time = base.addingTimeInterval(Double(idx) * 30)
            comments.append(PhoneComment(
                id: replyID,
                memoryID: "mem-partner",
                parentCommentID: previousID,
                text: "Partner follow-up \(idx)",
                isOwn: false,
                createdAt: time,
                updatedAt: time
            ))
            previousID = replyID
        }

        let activities: [RecentActivityInput] = RecentPartnerCommentActivity.activities(
            from: comments,
            memoryID: "mem-partner",
            memoryIsOwn: false,
            chapterID: "ch-1",
            chapterName: "Trip",
            photoID: "photo-1"
        )
        XCTAssertEqual(activities.count, 10)
        XCTAssertTrue(activities.allSatisfy { $0.kind == .reply })
        XCTAssertEqual(Set(activities.map(\.id)), Set((1...10).map { "r\($0)" }))
    }

    func testOwnMemoryIncludesPartnerCommentAndChainedFollowUpWhileUnrelatedPartnerThreadIsExcluded() {
        let base = Date(timeIntervalSince1970: 1_764_750_000)
        let ownMemoryComments: [PhoneComment] = [
            PhoneComment(id: "p0", memoryID: "mem-own", parentCommentID: nil, text: "First", isOwn: false, createdAt: base, updatedAt: base),
            PhoneComment(id: "p1", memoryID: "mem-own", parentCommentID: "p0", text: "Second", isOwn: false, createdAt: base.addingTimeInterval(10), updatedAt: base.addingTimeInterval(10)),
        ]
        let ownActivities: [RecentActivityInput] = RecentPartnerCommentActivity.activities(
            from: ownMemoryComments,
            memoryID: "mem-own",
            memoryIsOwn: true,
            chapterID: "ch-1",
            chapterName: "Trip",
            photoID: "photo-1"
        )
        XCTAssertEqual(ownActivities.count, 2)
        XCTAssertEqual(ownActivities.first(where: { $0.id == "p0" })?.kind, .comment)
        XCTAssertEqual(ownActivities.first(where: { $0.id == "p1" })?.kind, .reply)

        // Partner-only thread on partner's own memory with zero user
        // involvement should not falsely show as replies to the user.
        let partnerOnlyActivities: [RecentActivityInput] = RecentPartnerCommentActivity.activities(
            from: ownMemoryComments,
            memoryID: "mem-partner",
            memoryIsOwn: false,
            chapterID: "ch-1",
            chapterName: "Trip",
            photoID: "photo-1"
        )
        XCTAssertTrue(partnerOnlyActivities.isEmpty)

        // Cyclic parent references terminate safely without hanging.
        let cyclic: [PhoneComment] = [
            PhoneComment(id: "a", memoryID: "mem-partner", parentCommentID: "b", text: "A", isOwn: false, createdAt: base, updatedAt: base),
            PhoneComment(id: "b", memoryID: "mem-partner", parentCommentID: "a", text: "B", isOwn: false, createdAt: base.addingTimeInterval(1), updatedAt: base.addingTimeInterval(1)),
        ]
        XCTAssertTrue(RecentPartnerCommentActivity.activities(
            from: cyclic,
            memoryID: "mem-partner",
            memoryIsOwn: false,
            chapterID: "ch-1",
            chapterName: "Trip",
            photoID: "photo-1"
        ).isEmpty)
    }
}

// MARK: - Test doubles

@MainActor
private final class W6cControllableRecentProvider: RecentPhotosProvider {
    final class ObservationToken: PhotosChangeObservation {
        let onInvalidate: () -> Void
        private var invalidated = false
        init(onInvalidate: @escaping () -> Void) { self.onInvalidate = onInvalidate }
        func invalidate() {
            guard !invalidated else { return }
            invalidated = true
            onInvalidate()
        }
    }

    var authorizationStatus: RecentPhotoAuthorization
    var nextResults: [[RecentSystemAsset]] = []
    private(set) var activeObserverCount = 0
    private(set) var invalidatedObserverCount = 0

    init(status: RecentPhotoAuthorization) {
        self.authorizationStatus = status
    }

    func requestAuthorization() async -> RecentPhotoAuthorization { authorizationStatus }

    func fetchRecentAssets(limit: Int) async -> [RecentSystemAsset] {
        guard !nextResults.isEmpty else { return [] }
        return Array(nextResults.removeFirst().prefix(limit))
    }

    func cachedThumbnail(forLocalIdentifier localIdentifier: String, pixelSize: CGSize) -> UIImage? { nil }
    func thumbnail(forLocalIdentifier localIdentifier: String, pixelSize: CGSize) async -> UIImage? { nil }

    func observeChanges(_ handler: @escaping @Sendable () -> Void) -> (any PhotosChangeObservation)? {
        activeObserverCount += 1
        return ObservationToken { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.activeObserverCount = max(0, self.activeObserverCount - 1)
                self.invalidatedObserverCount += 1
            }
        }
    }

    func presentLimitedLibraryPicker() {}
    func openAppSettings() {}
}

@MainActor
private final class W6cRacingRecentProvider: RecentPhotosProvider {
    var authorizationStatus: RecentPhotoAuthorization
    private var callIndex = 0

    init(status: RecentPhotoAuthorization) {
        self.authorizationStatus = status
    }

    func requestAuthorization() async -> RecentPhotoAuthorization { authorizationStatus }

    func fetchRecentAssets(limit: Int) async -> [RecentSystemAsset] {
        callIndex += 1
        let thisCall: Int = callIndex
        if thisCall == 1 {
            try? await Task.sleep(for: .milliseconds(160))
            return [RecentSystemAsset(localIdentifier: "STALE-OLD", creationDate: Date(timeIntervalSince1970: 1_764_750_000))]
        }
        try? await Task.sleep(for: .milliseconds(15))
        return [RecentSystemAsset(localIdentifier: "FRESH-NEW", creationDate: Date(timeIntervalSince1970: 1_764_753_600))]
    }

    func cachedThumbnail(forLocalIdentifier localIdentifier: String, pixelSize: CGSize) -> UIImage? { nil }
    func thumbnail(forLocalIdentifier localIdentifier: String, pixelSize: CGSize) async -> UIImage? { nil }
    func observeChanges(_ handler: @escaping @Sendable () -> Void) -> (any PhotosChangeObservation)? { nil }
    func presentLimitedLibraryPicker() {}
    func openAppSettings() {}
}

private final class W6cMockPhotosAssetSource: PhotosAssetSource, @unchecked Sendable {
    final class Token: PhotosChangeObservation {
        let onInvalidate: () -> Void
        init(onInvalidate: @escaping () -> Void) { self.onInvalidate = onInvalidate }
        func invalidate() { onInvalidate() }
    }

    var authorizationStatus: PhotosAuthorizationStatus = .authorized
    var candidates: [PhotosLibraryCandidate] = []
    var descriptorsByID: [String: PhotosAssetDescriptor] = [:]
    private var handler: (@Sendable (PhotosChangeEvent) -> Void)?

    func requestAuthorization() async -> PhotosAuthorizationStatus { authorizationStatus }

    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] {
        switch selection {
        case .identifiers(let ids):
            return ids.compactMap { descriptorsByID[$0] }
        default:
            return Array(descriptorsByID.values)
        }
    }

    func importableAssets(in selection: PhotosImportSelection) async throws -> [PhotosLibraryCandidate] {
        candidates
    }

    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        self.handler = handler
        return Token { [weak self] in self?.handler = nil }
    }

    func deliver(_ event: PhotosChangeEvent) {
        handler?(event)
    }

    func assetFacts(for identifiers: [String]) async throws -> [PhotosAssetFacts] { [] }

    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? {
        nil
    }

    func thumbnailImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async -> CGImage? {
        let width: Int = max(1, Int(targetSize.width.rounded()))
        let height: Int = max(1, Int(targetSize.height.rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.setFillColor(red: 0.7, green: 0.5, blue: 0.4, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    func currentChangeToken() -> Data? { nil }
    func history(since token: Data) async throws -> PhotosHistory { throw PhotosHistoryError.unavailable }
    func presentLocalIdentifiers(_ identifiers: [String]) async throws -> Set<String> { Set(candidates.map(\.localIdentifier)) }
    func localIdentifiers(forCloudIdentifiers identifiers: [String]) async -> [String: String] { [:] }
}
