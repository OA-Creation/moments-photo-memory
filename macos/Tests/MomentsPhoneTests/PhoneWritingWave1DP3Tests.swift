import MomentsCore
import SwiftUI
import UIKit
import XCTest
@testable import MomentsPhone

/// Unit tests for Wave 1-D Part 3 (clean browse initial state vs explicit write
/// entry route, safe-area photo centering, and adaptive top-bar glass).
@MainActor
final class PhoneWritingWave1DP3Tests: XCTestCase {
    func testPhoneRoutePhotoDefaultsOpensForWritingToFalseAndDistinguishesExplicitWriteEntry() {
        let browseRoute: PhoneRoute = .photo("D0028", memoryID: nil)
        let writeRoute: PhoneRoute = .photo("D0028", memoryID: nil, opensForWriting: true)
        let explicitBrowseRoute: PhoneRoute = .photo("D0028", memoryID: nil, opensForWriting: false)

        XCTAssertEqual(browseRoute, explicitBrowseRoute)
        XCTAssertNotEqual(browseRoute, writeRoute)

        if case .photo(let photoID, let memoryID, let opensForWriting) = browseRoute {
            XCTAssertEqual(photoID, "D0028")
            XCTAssertNil(memoryID)
            XCTAssertFalse(opensForWriting)
        } else {
            XCTFail("Expected .photo route")
        }

        if case .photo(let photoID, let memoryID, let opensForWriting) = writeRoute {
            XCTAssertEqual(photoID, "D0028")
            XCTAssertNil(memoryID)
            XCTAssertTrue(opensForWriting)
        } else {
            XCTFail("Expected .photo route with opensForWriting == true")
        }
    }

    func testInitialModeAndAutoFocusMatchBrowseVsExplicitWriteRoutes() {
        let browseMode = WritingPageLayout.initialMode(
            openedMemoryID: nil,
            hasActiveDraft: false,
            hasOwnMemory: false,
            opensForWriting: false
        )
        XCTAssertEqual(browseMode, .reading)
        XCTAssertFalse(WritingPageLayout.shouldAutoFocusOnOpen(initialMode: browseMode, opensForWriting: false))

        let writeMode = WritingPageLayout.initialMode(
            openedMemoryID: nil,
            hasActiveDraft: false,
            hasOwnMemory: false,
            opensForWriting: true
        )
        XCTAssertEqual(writeMode, .typing)
        XCTAssertTrue(WritingPageLayout.shouldAutoFocusOnOpen(initialMode: writeMode, opensForWriting: true))
    }

    func testSafeAreaCenteringAndTopBarContrastOnPhoneViewport() {
        // iPhone 17 viewport: 402×874, safeTop 62, topBarBottomY 114, topClearance 122
        let squareOffset = WritingComposerMetrics.readingPhotoVerticalOffset(
            windowWidth: 402,
            windowHeight: 874,
            imageAspectRatio: 1.0,
            topClearance: 122,
            bottomOverlayHeight: 244
        )
        // Resting square bottom is 638; shifted bottom is 638 + squareOffset (577) <= card top (630)
        XCTAssertLessThan(squareOffset, -50)
        XCTAssertLessThanOrEqual(638 + squareOffset, 874 - 244)
        XCTAssertFalse(WritingComposerMetrics.topBarOverlapsPhoto(
            windowWidth: 402,
            windowHeight: 874,
            imageAspectRatio: 1.0,
            photoOffsetY: squareOffset,
            topBarBottomY: 114
        ))

        // Tall 9:16 portrait extends behind the top bar -> switches top bar to .onPhoto contrast glass
        XCTAssertTrue(WritingComposerMetrics.topBarOverlapsPhoto(
            windowWidth: 402,
            windowHeight: 874,
            imageAspectRatio: 9.0 / 16.0,
            photoOffsetY: 0,
            topBarBottomY: 114
        ))
    }

    func testLeadingEdgeBandAllowsInteractivePopWhileKeyboardIsOpenWithoutHijackingCenterContent() {
        XCTAssertTrue(PhoneInteractivePopPolicy.shouldReceiveTouch(
            isEdgePopRecognizer: false,
            isInsideHorizontalScrollView: false,
            isInsideTextInputOrControl: false,
            hasActiveTextInputFirstResponder: true,
            isInLeadingEdgeBand: true
        ))
        XCTAssertFalse(PhoneInteractivePopPolicy.shouldReceiveTouch(
            isEdgePopRecognizer: false,
            isInsideHorizontalScrollView: false,
            isInsideTextInputOrControl: false,
            hasActiveTextInputFirstResponder: true,
            isInLeadingEdgeBand: false
        ))
        XCTAssertFalse(PhoneInteractivePopPolicy.shouldReceiveTouch(
            isEdgePopRecognizer: false,
            isInsideHorizontalScrollView: false,
            isInsideTextInputOrControl: true,
            hasActiveTextInputFirstResponder: true,
            isInLeadingEdgeBand: true
        ))
    }

    func testSideBySideCompactInlineHitAreasKeep44ptTargetsWithoutHorizontalOverlap() {
        var firstFrame: CGRect = .zero
        var secondFrame: CGRect = .zero

        let row = HStack(spacing: 10) {
            CompactInlineHitArea(visualMinWidth: PhoneMetrics.control, visualMinHeight: 24, alignment: .leading) {
                Text(verbatim: "回复")
                    .font(.footnote.weight(.medium))
            } control: {
                Button(action: {}) {
                    Text(verbatim: "回复")
                        .font(.footnote.weight(.medium))
                        .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control, alignment: .leading)
                        .background(
                            GeometryReader { proxy in
                                Color.clear.onAppear { firstFrame = proxy.frame(in: .global) }
                            }
                        )
                }
                .buttonStyle(.plain)
            }

            CompactInlineHitArea(visualMinWidth: PhoneMetrics.control, visualMinHeight: 24, alignment: .leading) {
                Text(verbatim: "删除")
                    .font(.footnote)
            } control: {
                Button(action: {}) {
                    Text(verbatim: "删除")
                        .font(.footnote)
                        .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control, alignment: .leading)
                        .background(
                            GeometryReader { proxy in
                                Color.clear.onAppear { secondFrame = proxy.frame(in: .global) }
                            }
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)

        let windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window: UIWindow = windowScene.map { UIWindow(windowScene: $0) }
            ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 200))
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 200)
        let host = UIHostingController(rootView: row)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        for _ in 0..<6 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }

        XCTAssertGreaterThanOrEqual(firstFrame.width, PhoneMetrics.control - 0.5)
        XCTAssertGreaterThanOrEqual(firstFrame.height, PhoneMetrics.control - 0.5)
        XCTAssertGreaterThanOrEqual(secondFrame.width, PhoneMetrics.control - 0.5)
        XCTAssertGreaterThanOrEqual(secondFrame.height, PhoneMetrics.control - 0.5)
        XCTAssertLessThanOrEqual(
            firstFrame.maxX,
            secondFrame.minX,
            "adjacent short Chinese buttons must not overlap horizontally (first=\(firstFrame), second=\(secondFrame))"
        )
    }
}
