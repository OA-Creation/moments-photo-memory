import Foundation
import MomentsCore
import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import MomentsPhone

@MainActor
final class PhoneSharingManageTests: XCTestCase {
    func testPhoneStatusFixedSharingStateAndActionCallbacks() async {
        let joinedDate = Date(timeIntervalSince1970: 1_778_000_000)
        let status = PhoneStatus(
            fixed: SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: true, unsent: 2),
            ownZoneActive: true
        )
        XCTAssertEqual(status.sharingRole, .partner)
        XCTAssertFalse(status.isShareOwner)
        XCTAssertFalse(status.canOfferSharing)

        status.updateFixedSharing(
            role: .owner,
            partnerJoinedAt: .some(joinedDate),
            sharedTripIDs: ["t1", "t2"]
        )
        XCTAssertEqual(status.sharingRole, .owner)
        XCTAssertTrue(status.isShareOwner)
        XCTAssertTrue(status.canOfferSharing)
        XCTAssertEqual(status.partnerJoinedAt, joinedDate)
        XCTAssertEqual(status.sharedTripIDs, ["t1", "t2"])

        var toggled: (String, Bool)?
        var stopped = false
        var leftSendingFirst: Bool?
        var invitedIDs: Set<String>?
        status.onUnsentChanges = { 5 }
        status.onSetTripShared = { id, shared in toggled = (id, shared) }
        status.onStopSharing = { stopped = true }
        status.onLeave = { sendingFirst in leftSendingFirst = sendingFirst }
        status.onPrepareShareInvitation = { ids in invitedIDs = ids }

        let unsent = await status.unsentChanges()
        XCTAssertEqual(unsent, 5)
        status.setTrip("t1", shared: false)
        XCTAssertEqual(toggled?.0, "t1")
        XCTAssertEqual(toggled?.1, false)
        await status.stopSharing()
        XCTAssertTrue(stopped)
        await status.leave(sendingFirst: true)
        XCTAssertEqual(leftSendingFirst, true)
        await status.prepareShareInvitation(tripIDs: ["t2"])
        XCTAssertEqual(invitedIDs, ["t2"])
    }

    func testPhoneSessionConfigureSharingDemoHandlesOwnerInvitedAndOfflinePartner() async throws {
        let session = try PhoneSession.openInMemory(scenario: .threeChapters)
        let chapterIDs = try XCTUnwrap(session.demo?.chapterIDs)
        XCTAssertEqual(chapterIDs.count, 3)

        // Owner sharing: unshare one chapter, then stop sharing.
        PhoneSession.configureSharingDemo(mode: "ownerSharing", session: session, chapterIDs: chapterIDs)
        XCTAssertEqual(session.status.sharingRole, .owner)
        XCTAssertEqual(session.status.sharedTripIDs, Set(chapterIDs))
        XCTAssertNotNil(session.status.partnerJoinedAt)

        session.status.setTrip(chapterIDs[0], shared: false)
        XCTAssertFalse(session.status.sharedTripIDs.contains(chapterIDs[0]))
        XCTAssertEqual(session.status.sharedTripIDs.count, 2)

        await session.status.stopSharing()
        XCTAssertEqual(session.status.facts.sharing, .none)
        XCTAssertEqual(session.status.sharingRole, .none)
        XCTAssertTrue(session.status.sharedTripIDs.isEmpty)

        // Invited waiting: 2 chapters selected, withdraw returns to notShared.
        PhoneSession.configureSharingDemo(mode: "invitedWaiting", session: session, chapterIDs: chapterIDs)
        XCTAssertEqual(session.status.facts.sharing, .invited)
        XCTAssertEqual(session.status.sharingRole, .owner)
        XCTAssertEqual(session.status.sharedTripIDs.count, 2)
        await session.status.stopSharing()
        XCTAssertEqual(session.status.facts.sharing, .none)

        // Partner offline with 3 unsent changes: leave refuses offline and preserves chapters.
        PhoneSession.configureSharingDemo(mode: "partnerOfflineUnsent", session: session, chapterIDs: chapterIDs)
        XCTAssertEqual(session.status.sharingRole, .partner)
        XCTAssertFalse(session.status.facts.isOnline)
        let unsent = await session.status.unsentChanges()
        XCTAssertEqual(unsent, 3)

        await session.status.leave(sendingFirst: true)
        XCTAssertEqual(session.status.exitProblem, .offline)
        XCTAssertNotNil(session.status.lastSharingError)
        XCTAssertEqual(session.status.facts.sharing, .joined)
        XCTAssertEqual(session.status.sharedTripIDs, Set(chapterIDs))
    }

    func testPhoneSharingManageViewHostsCleanlyAcrossModesAndAccessibilitySize() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let store = LibraryStore()
        store.start(context: container.mainContext)
        let shelf = ChapterShelf(store: store, decisions: LibraryDecisions.shared)
        let status = PhoneStatus(
            fixed: SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: false, unsent: 3),
            ownZoneActive: true
        )
        status.updateFixedSharing(role: .partner, exitProblem: .some(.offline))

        let host = UIHostingController(
            rootView: NavigationStack {
                PhoneSharingManageView()
            }
            .environment(status)
            .environment(shelf)
            .environment(\.dynamicTypeSize, .accessibility2)
        )
        host.loadViewIfNeeded()
        XCTAssertNotNil(host.view)
    }

    func testPhoneCloudShareSheetFactoryAndRouterSharingRequest() async throws {
        let provider = NSItemProvider(object: "https://example.invalid/share" as NSString)
        let controller = PhoneCloudShareSheet.makeActivityViewController(itemProvider: provider)
        XCTAssertNotNil(controller)

        let router = PhoneRouter()
        router.showSharingSettings(preselectedTripID: "journeyB")
        XCTAssertTrue(router.isShowingSettings)
        XCTAssertEqual(router.consumePendingSettingsSubpageRequest(), .sharingManage(preselectedTripID: "journeyB"))
        XCTAssertNil(router.consumePendingSettingsSubpageRequest())

        let session = try PhoneSession.openInMemory(scenario: .threeChapters)
        let chapterIDs = try XCTUnwrap(session.demo?.chapterIDs)
        PhoneSession.configureSharingDemo(mode: "notSharedOwnChapters", session: session, chapterIDs: chapterIDs)
        XCTAssertEqual(session.status.facts.sharing, .none)
        XCTAssertTrue(session.status.canOfferSharing)

        let picked: Set<String> = [chapterIDs[0], chapterIDs[1]]
        let payload = await session.status.prepareShareInvitationPayload(tripIDs: picked)
        XCTAssertEqual(payload?.isSimulatedForTesting, true)
        XCTAssertEqual(payload?.tripIDs, picked)
        XCTAssertEqual(session.status.facts.sharing, .invited)
        XCTAssertEqual(session.status.sharedTripIDs, picked)

        let resendPayload = await session.status.prepareShareInvitationPayload(tripIDs: [chapterIDs[2]])
        XCTAssertEqual(resendPayload?.tripIDs, picked, "resending must keep existing shared chapters")
        XCTAssertEqual(session.status.sharedTripIDs, picked)
    }
}
