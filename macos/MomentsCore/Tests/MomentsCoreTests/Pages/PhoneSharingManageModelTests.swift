import Foundation
import XCTest
@testable import MomentsCore

final class PhoneSharingManageModelTests: XCTestCase {
    func testNotSharedAndInvitedButtonStatesAndOfflineBusyGuards() {
        let empty = PhoneSharingManageModel.evaluate(.init(
            account: .signedIn, phase: .none, role: .none,
            ownChapterIDs: ["t1", "t2"], selectedTripIDs: []
        ))
        XCTAssertEqual(empty.mode, .notShared)
        XCTAssertTrue(empty.canOfferSharing)
        XCTAssertFalse(empty.canInvite, "invite requires at least one selected own chapter")

        // Partner-only chapter IDs in selectedTripIDs are filtered out against ownChapterIDs.
        let nonOwnSelected = PhoneSharingManageModel.evaluate(.init(
            account: .signedIn, phase: .none, role: .none,
            ownChapterIDs: ["t1"], selectedTripIDs: ["partner-only"]
        ))
        XCTAssertFalse(nonOwnSelected.canInvite)

        let readyToInvite = PhoneSharingManageModel.evaluate(.init(
            account: .signedIn, phase: .none, role: .none,
            ownChapterIDs: ["t1", "t2"], selectedTripIDs: ["t1"]
        ))
        XCTAssertTrue(readyToInvite.canInvite)

        let offlineNotShared = PhoneSharingManageModel.evaluate(.init(
            account: .signedIn, phase: .none, role: .none,
            ownChapterIDs: ["t1"], selectedTripIDs: ["t1"], isOffline: true
        ))
        XCTAssertFalse(offlineNotShared.canInvite)

        let invited = PhoneSharingManageModel.evaluate(.init(
            account: .signedIn, phase: .invited, role: .owner,
            ownChapterIDs: ["t1"], sharedTripIDs: ["t1"]
        ))
        XCTAssertEqual(invited.mode, .invited)
        XCTAssertTrue(invited.canResendInvitation)
        XCTAssertTrue(invited.canWithdrawInvitation)
        XCTAssertEqual(invited.exitPrompt(for: .withdrawInvitation), .confirmDirect)
        XCTAssertEqual(invited.exitPrompt(for: .leave), .unavailable)

        let invitedOffline = PhoneSharingManageModel.evaluate(.init(
            account: .signedIn, phase: .invited, role: .owner, isOffline: true
        ))
        XCTAssertFalse(invitedOffline.canResendInvitation)
        XCTAssertEqual(invitedOffline.exitPrompt(for: .withdrawInvitation), .blockedOffline)

        let signedOut = PhoneSharingManageModel.evaluate(.init(account: .signedOut, phase: .none, role: .none))
        XCTAssertEqual(signedOut.mode, .unavailable)
        XCTAssertFalse(signedOut.canOfferSharing)
    }

    func testOwnerAndPartnerModesExitPromptsCollapseAndSelectionDelta() {
        let owner = PhoneSharingManageModel.evaluate(.init(
            account: .signedIn, phase: .joined, role: .owner,
            ownChapterIDs: ["t1", "t2", "t3"], sharedTripIDs: ["t1"],
            collapseThreshold: 2, isChapterListExpanded: false
        ))
        XCTAssertEqual(owner.mode, .owner)
        XCTAssertTrue(owner.canOfferSharing)
        XCTAssertTrue(owner.canAddChapters)
        XCTAssertEqual(owner.unsharedOwnChapterIDs, ["t2", "t3"])
        XCTAssertTrue(owner.canUnshareChapter)
        XCTAssertTrue(owner.canStopSharing)
        XCTAssertFalse(owner.canLeaveSharing)
        XCTAssertEqual(owner.exitPrompt(for: .stopSharing), .confirmDirect)
        XCTAssertEqual(owner.exitPrompt(for: .leave), .unavailable)

        // Collapse policy.
        XCTAssertEqual(owner.visibleChapterCount(total: 5), 2)
        XCTAssertEqual(owner.hiddenChapterCount(total: 5), 3)
        XCTAssertTrue(owner.showsExpandToggle(total: 5))
        XCTAssertFalse(owner.showsExpandToggle(total: 2))

        let expanded = PhoneSharingManageModel.evaluate(.init(
            account: .signedIn, phase: .joined, role: .owner,
            collapseThreshold: 2, isChapterListExpanded: true
        ))
        XCTAssertEqual(expanded.visibleChapterCount(total: 5), 5)
        XCTAssertFalse(expanded.showsExpandToggle(total: 5))

        // Partner mode: never offered sharing, leave prompt reflects unsent count & offline state.
        let partnerUnsent = PhoneSharingManageModel.evaluate(.init(
            account: .signedIn, phase: .joined, role: .partner, unsentCount: 3
        ))
        XCTAssertEqual(partnerUnsent.mode, .partner)
        XCTAssertFalse(partnerUnsent.canOfferSharing, "partner must never be offered share initiation")
        XCTAssertTrue(partnerUnsent.canLeaveSharing)
        XCTAssertFalse(partnerUnsent.canStopSharing)
        XCTAssertEqual(partnerUnsent.exitPrompt(for: .leave), .confirmWithUnsent(3))
        XCTAssertEqual(partnerUnsent.exitPrompt(for: .stopSharing), .unavailable)

        let partnerClean = PhoneSharingManageModel.evaluate(.init(
            account: .signedIn, phase: .joined, role: .partner, unsentCount: 0
        ))
        XCTAssertEqual(partnerClean.exitPrompt(for: .leave), .confirmDirect)

        let partnerOffline = PhoneSharingManageModel.evaluate(.init(
            account: .signedIn, phase: .joined, role: .partner, unsentCount: 2, isOffline: true
        ))
        XCTAssertFalse(partnerOffline.canLeaveSharing)
        XCTAssertEqual(partnerOffline.exitPrompt(for: .leave), .blockedOffline)

        let partnerBusy = PhoneSharingManageModel.evaluate(.init(
            account: .signedIn, phase: .joined, role: .partner, isBusy: true
        ))
        XCTAssertEqual(partnerBusy.exitPrompt(for: .leave), .unavailable)

        // Picker selection delta detects additions and unshare confirmations, ignoring non-own IDs.
        let delta = PhoneSharingManageModel.selectionDelta(
            initialShared: ["t1", "t2", "foreign"],
            draftSelection: ["t2", "t3", "foreign2"],
            ownChapterIDs: ["t1", "t2", "t3"]
        )
        XCTAssertEqual(delta.toShare, ["t3"])
        XCTAssertEqual(delta.toUnshare, ["t1"])
        XCTAssertTrue(delta.requiresUnshareConfirmation)
        XCTAssertFalse(delta.isEmpty)
    }
}
