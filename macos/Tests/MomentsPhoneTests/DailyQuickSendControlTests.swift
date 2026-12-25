import MomentsCore
import SwiftUI
import UIKit
import XCTest
@testable import MomentsPhone

@MainActor
final class DailyQuickSendControlTests: XCTestCase {
    private func hostSize(of view: some View, colorScheme: ColorScheme = .light, width: CGFloat = 360) -> CGSize {
        let controller = UIHostingController(rootView: view.environment(\.colorScheme, colorScheme))
        controller.view.frame = CGRect(x: 0, y: 0, width: width, height: 120)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        return controller.sizeThatFits(in: CGSize(width: width, height: 240))
    }

    func testRecipientSendControlRendersAllModesInLightAndDark() {
        let couple = DailyRecipientOption(recipient: .couple, name: "Us", kind: .couple, memberCount: 2, avatarInitials: ["M", "L"])
        let friends = DailyRecipientOption(recipient: .circle(id: "friends"), name: "Close Friends", kind: .group, memberCount: 3, avatarInitials: ["J", "A"])
        let modes: [RecipientSendControlMode] = [
            .onlyMe,
            .chooseRecipient,
            .single(couple),
            .multiple([couple, friends]),
            .autoPreselectChips([couple, friends])
        ]
        for scheme in [ColorScheme.light, ColorScheme.dark] {
            for mode in modes {
                let size = hostSize(
                    of: RecipientSendControl(mode: mode, audience: .bothOfUs, onOpenPicker: {}, onRemoveAutoChip: { _ in }, onSend: {}),
                    colorScheme: scheme
                )
                XCTAssertGreaterThan(size.width, 44)
                XCTAssertGreaterThanOrEqual(size.height, 36)
            }
        }
    }

    func testUndoSendBannerRendersActiveAndRejectedStates() {
        let active = UndoSendBannerState(
            draftID: "draft-1",
            recipientNames: ["Us", "Close Friends"],
            avatarInitials: ["M", "J"],
            remainingSeconds: 3.4,
            progress: 0.68
        )
        let rejected = UndoSendBannerState(
            draftID: "draft-1",
            recipientNames: ["Us"],
            avatarInitials: ["M", "L"],
            remainingSeconds: 0,
            progress: 0,
            undoRejected: true
        )
        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let activeSize = hostSize(of: UndoSendBanner(state: active, onUndo: {}), colorScheme: scheme)
            XCTAssertGreaterThan(activeSize.width, 200)
            XCTAssertGreaterThan(activeSize.height, 44)

            let rejectedSize = hostSize(of: UndoSendBanner(state: rejected, onUndo: {}), colorScheme: scheme)
            XCTAssertGreaterThan(rejectedSize.width, 200)
            XCTAssertGreaterThan(rejectedSize.height, 44)
        }
    }

    func testLongPressSuppressesSubsequentSendTapAndAllowsLaterNormalTap() {
        var gate = RecipientSendTapGate()
        var sendCount = 0
        var pickerCount = 0

        // Normal tap fires send.
        if gate.shouldFireSendOnTap() { sendCount += 1 }
        XCTAssertEqual(sendCount, 1)

        // Long-press opens picker and suppresses the trailing button tap on finger lift.
        gate.noteLongPressTriggered()
        pickerCount += 1
        if gate.shouldFireSendOnTap() { sendCount += 1 }
        XCTAssertEqual(pickerCount, 1)
        XCTAssertEqual(sendCount, 1, "Long-press release must never also fire onSend()")

        // Subsequent normal tap works again.
        if gate.shouldFireSendOnTap() { sendCount += 1 }
        XCTAssertEqual(sendCount, 2)
    }

    func testUndoBannerSubtitleNeverShowsZeroSecondCountdown() {
        let expiredNotRejected = UndoSendBannerState(
            draftID: "draft-expired",
            recipientNames: ["Us"],
            remainingSeconds: 0,
            progress: 0,
            undoRejected: false
        )
        XCTAssertFalse(expiredNotRejected.canUndo)
        XCTAssertEqual(UndoSendBanner.subtitleKind(for: expiredNotRejected), .none)

        let active = UndoSendBannerState(
            draftID: "draft-active",
            recipientNames: ["Us"],
            remainingSeconds: 2.3,
            progress: 0.46,
            undoRejected: false
        )
        XCTAssertEqual(UndoSendBanner.subtitleKind(for: active), .countdown(3))

        let rejected = UndoSendBannerState(
            draftID: "draft-rejected",
            recipientNames: ["Us"],
            remainingSeconds: 0,
            progress: 0,
            undoRejected: true
        )
        XCTAssertEqual(UndoSendBanner.subtitleKind(for: rejected), .rejected)
    }

    /// The rule for "Only me", which is off for now (`PhotoAudience.saysOnlyMe`).
    func testSavingWithoutSendingSaysOnlyMeOnlyWhenItIs() {
        XCTAssertEqual(KeepWordsCopy.pill(.onlyMe, saysOnlyMe: true), "Only me")
        XCTAssertEqual(KeepWordsCopy.action(.onlyMe, saysOnlyMe: true), "Save for Only Me")
        XCTAssertEqual(KeepWordsCopy.explanation(.onlyMe, saysOnlyMe: true), "Keep in your own memories without sending")
        XCTAssertEqual(KeepWordsCopy.symbol(.onlyMe, saysOnlyMe: true), "lock")
        for audience in [WordsAudience.bothOfUs, .unsure] {
            XCTAssertEqual(KeepWordsCopy.pill(audience, saysOnlyMe: true), "Not in Daily")
            XCTAssertEqual(KeepWordsCopy.action(audience, saysOnlyMe: true), "Keep with the photo")
            XCTAssertEqual(KeepWordsCopy.symbol(audience, saysOnlyMe: true), "photo")
        }
        XCTAssertEqual(KeepWordsCopy.explanation(.bothOfUs, saysOnlyMe: true), "You can both see it. Not sent to Daily.")
        XCTAssertEqual(KeepWordsCopy.explanation(.unsure, saysOnlyMe: true), "Not sent to Daily")
    }

    /// Another device can have shared the chapter a moment ago, so the app
    /// promises nothing, not even where it knows of nobody else.
    func testTheAppNeverPromisesThatSavedWordsArePrivate() {
        for audience in [WordsAudience.onlyMe, .bothOfUs, .unsure] {
            XCTAssertEqual(KeepWordsCopy.pill(audience), "Not in Daily")
            XCTAssertEqual(KeepWordsCopy.action(audience), "Keep with the photo")
            XCTAssertEqual(KeepWordsCopy.symbol(audience), "photo")
            XCTAssertFalse(KeepWordsCopy.promisesPrivacy(audience))
        }
        XCTAssertEqual(KeepWordsCopy.explanation(.onlyMe), "Not sent to Daily")
        XCTAssertEqual(KeepWordsCopy.explanation(.bothOfUs), "You can both see it. Not sent to Daily.")
        XCTAssertEqual(KeepWordsCopy.explanation(.unsure), "Not sent to Daily")
    }

    /// Neither name may sound private: once the chapter is shared, the other
    /// person reads the words. The share sheet reads the same catalog.
    func testKeepingWithoutSendingIsNamedForWhatItDoesInThreeLanguages() throws {
        let expected: [(language: String, notInDaily: String, keepForNow: String)] = [
            ("en", "Not in Daily", "Keep for now, not in a chapter"),
            ("zh-Hans", "不发到日常", "先存着，不放进篇章"),
            ("de", "Nicht in „Alltag“", "Erst mal sichern, ohne Kapitel"),
        ]
        for (language, notInDaily, keepForNow) in expected {
            let path: String = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"), "Missing \(language).lproj")
            let bundle: Bundle = try XCTUnwrap(Bundle(path: path))
            XCTAssertEqual(bundle.localizedString(forKey: "Not in Daily", value: "", table: "Recent"), notInDaily)
            XCTAssertEqual(bundle.localizedString(forKey: "Keep for now, not in a chapter", value: "", table: "Recent"), keepForNow)
        }
    }

    func testShareStateIsSettledOnlyAfterICloudAnswered() {
        let settled: [SharingController.Phase] = [.notShared, .invited, .shared(isOwner: true), .shared(isOwner: false)]
        for phase in settled {
            XCTAssertTrue(PhoneStatus.isShareStateSettled(phase: phase, connection: .connected))
            XCTAssertFalse(PhoneStatus.isShareStateSettled(phase: phase, connection: .unknown))
        }
        for phase in [SharingController.Phase.unavailable, .checking, .signedOut] {
            XCTAssertFalse(PhoneStatus.isShareStateSettled(phase: phase, connection: .connected))
        }
    }

    func testQuickSendStringsResolveFromRecentCatalog() {
        let keys = [
            "Us", "Only me", "Choose…", "Send to", "Undo Send",
            "New Daily Circle", "Manage Circles", "Leave Circle", "Dissolve Circle",
            "Save for Only Me", "Share with Other Friends…", "Includes others · Tap Send",
            "Not in Daily", "Keep with the photo", "You can both see it. Not sent to Daily.", "Not sent to Daily"
        ]
        for key in keys {
            let value = L10nTable.recent.localized(key)
            XCTAssertFalse(value.isEmpty, "Missing Recent catalog entry for \(key)")
        }
    }
}
