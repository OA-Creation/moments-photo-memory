import Foundation
import XCTest
@testable import MomentsCore

/// Tests for S1 step-3 pure logic:
/// - `CircleZoneDiscovery` prefix extraction, invitation routing, and isolation from `ShareRoleDiscovery`
/// - `CircleMemberMap` multi-member role resolution, edit ownership, and `memberNamesJSON` merge
/// - `DailyRecipientPolicy` 30-minute memory / fallback rules and 5-second true-undo state machine
final class DailyCirclePolicyAndDiscoveryTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_765_000_000)

    // MARK: - CircleZoneDiscovery & ShareRoleDiscovery isolation

    func testInvitationRoutingStrictlySeparatesCoupleShareCirclesAndReservedZones() {
        XCTAssertEqual(
            CircleZoneDiscovery.routeInvitation(zoneName: SyncStateStore.defaultZoneName),
            .partnerShared(zoneName: "moments-shared")
        )
        XCTAssertEqual(
            CircleZoneDiscovery.routeInvitation(zoneName: "moments-circle-friends-42"),
            .circle(circleID: "friends-42", zoneName: "moments-circle-friends-42")
        )
        XCTAssertEqual(
            CircleZoneDiscovery.routeInvitation(zoneName: SyncStateStore.ownZoneName),
            .unknown(zoneName: "moments-own")
        )
        XCTAssertEqual(
            CircleZoneDiscovery.routeInvitation(zoneName: SyncStateStore.ownPreviewsZoneName),
            .unknown(zoneName: "moments-own-previews")
        )
        XCTAssertEqual(
            CircleZoneDiscovery.routeInvitation(zoneName: "moments-circle-"),
            .unknown(zoneName: "moments-circle-")
        )
        XCTAssertEqual(
            CircleZoneDiscovery.routeInvitation(zoneName: "moments-circle-   "),
            .unknown(zoneName: "moments-circle-   ")
        )
        XCTAssertEqual(
            CircleZoneDiscovery.routeInvitation(zoneName: "moments-circle-bad id"),
            .unknown(zoneName: "moments-circle-bad id")
        )
    }

    func testCircleDiscoveryFindsOwnedAndJoinedCirclesWhileIgnoringPartnerAndOwnZones() {
        let snapshot = ShareRoleDiscovery.Snapshot(
            currentAccountID: "acct-me",
            privateZones: [
                ShareRoleDiscovery.PrivateZone(
                    zoneName: SyncStateStore.defaultZoneName,
                    hasShare: true,
                    participants: [
                        ShareRoleDiscovery.Participant(accountID: "acct-me", isOwner: true, isAccepted: true),
                        ShareRoleDiscovery.Participant(accountID: "acct-partner", isOwner: false, isAccepted: true)
                    ],
                    shareCreatedAt: t0,
                    tripIDs: ["trip-1"]
                ),
                ShareRoleDiscovery.PrivateZone(zoneName: SyncStateStore.ownZoneName, hasShare: false),
                ShareRoleDiscovery.PrivateZone(
                    zoneName: "moments-circle-b-coffee",
                    hasShare: true,
                    participants: [
                        ShareRoleDiscovery.Participant(accountID: "acct-me", isOwner: true, isAccepted: true),
                        ShareRoleDiscovery.Participant(accountID: "acct-friend-2", isOwner: false, isAccepted: true),
                        ShareRoleDiscovery.Participant(accountID: "acct-friend-1", isOwner: false, isAccepted: true),
                        ShareRoleDiscovery.Participant(accountID: "acct-pending", isOwner: false, isAccepted: false)
                    ],
                    shareCreatedAt: t0.addingTimeInterval(60)
                ),
                ShareRoleDiscovery.PrivateZone(
                    zoneName: "moments-circle-draft-unshared",
                    hasShare: false
                )
            ],
            sharedZones: [
                ShareRoleDiscovery.SharedZone(
                    zoneName: "moments-circle-a-family",
                    ownerName: "acct-mom",
                    hasShare: true,
                    shareOwnerAccountID: "acct-mom",
                    shareCreatedAt: t0.addingTimeInterval(120)
                ),
                // Self-owned or defaultOwner entries in shared DB are ignored.
                ShareRoleDiscovery.SharedZone(
                    zoneName: "moments-circle-invalid",
                    ownerName: ShareRoleDiscovery.defaultZoneOwnerName,
                    hasShare: true
                ),
                ShareRoleDiscovery.SharedZone(
                    zoneName: "moments-circle-self",
                    ownerName: "acct-me",
                    hasShare: true
                )
            ]
        )

        // Partner role discovery is completely unaffected by circle zones.
        let partnerOutcome = ShareRoleDiscovery.infer(from: snapshot)
        XCTAssertEqual(
            partnerOutcome,
            .owner(partnerAccountID: "acct-partner", partnerJoined: true, sharingSince: t0, sharedTripIDs: ["trip-1"])
        )

        // Circle discovery excludes moments-shared, moments-own, and unshared drafts by default.
        let activeCircles = CircleZoneDiscovery.discover(from: snapshot)
        XCTAssertEqual(activeCircles.count, 2)
        XCTAssertEqual(activeCircles[0].circleID, "a-family")
        XCTAssertEqual(activeCircles[0].role, .participant)
        XCTAssertEqual(activeCircles[0].zoneOwnerName, "acct-mom")
        XCTAssertEqual(activeCircles[0].acceptedMemberAccountIDs, ["acct-mom"])

        XCTAssertEqual(activeCircles[1].circleID, "b-coffee")
        XCTAssertEqual(activeCircles[1].role, .owner)
        XCTAssertEqual(activeCircles[1].zoneOwnerName, "acct-me")
        XCTAssertEqual(activeCircles[1].acceptedMemberAccountIDs, ["acct-friend-1", "acct-friend-2"])

        // Opt-in surfaces unshared locally created circles as well.
        let withDrafts = CircleZoneDiscovery.discover(from: snapshot, includeUnsharedOwned: true)
        XCTAssertEqual(withDrafts.map(\.circleID), ["a-family", "b-coffee", "draft-unshared"])
    }

    func testShareRoleDiscoveryIgnoresJoinedCircleWhenUserHasNoPartnerShare() {
        let snapshot = ShareRoleDiscovery.Snapshot(
            currentAccountID: "acct-me",
            sharedZones: [
                ShareRoleDiscovery.SharedZone(
                    zoneName: "moments-circle-friends",
                    ownerName: "acct-friend",
                    hasShare: true,
                    shareOwnerAccountID: "acct-friend"
                )
            ]
        )
        XCTAssertEqual(ShareRoleDiscovery.infer(from: snapshot), .none)
        XCTAssertEqual(CircleZoneDiscovery.discover(from: snapshot).map(\.circleID), ["friends"])
    }

    // MARK: - CircleMemberMap

    func testCircleMemberMapRolesDisplayNamesAndEditOwnership() {
        var map = CircleMemberMap(
            currentAccountID: "_me",
            ownerAccountID: "_owner",
            memberNames: ["_owner": "Alice", "_me": "Bob", "_friend": "Charlie"],
            activeMemberIDs: ["_owner", "_me", "_friend"]
        )

        XCTAssertEqual(map.role(of: CircleMemberMap.localAlias), .me)
        XCTAssertEqual(map.role(of: "_me"), .me)
        XCTAssertEqual(map.role(of: "_owner"), .owner)
        XCTAssertEqual(map.role(of: "_friend"), .member)
        XCTAssertEqual(map.role(of: "_departed"), .unknown)

        XCTAssertEqual(map.displayName(for: "local-me"), "Bob")
        XCTAssertEqual(map.displayName(for: "_owner"), "Alice")
        XCTAssertEqual(map.displayName(for: "_departed", fallback: "Former Friend"), "Former Friend")
        XCTAssertNil(map.displayName(for: "_departed", fallback: "   "))

        // Non-owner cannot remove members.
        XCTAssertFalse(map.canRemoveMember("_friend"))

        // Owner can remove other members but never themselves.
        var ownerMap = CircleMemberMap(
            currentAccountID: "_owner",
            ownerAccountID: "_owner",
            memberNames: ["_owner": "Alice", "_friend": "Charlie"]
        )
        XCTAssertTrue(ownerMap.canRemoveMember("_friend"))
        XCTAssertFalse(ownerMap.canRemoveMember("_owner"))
        ownerMap.removeMember("_friend")
        XCTAssertEqual(ownerMap.role(of: "_friend"), .unknown)

        // Author-only editing: me can edit my own DailyMoment, never another member's.
        let myMoment = SyncRecord(type: .dailyMoment, id: "dm-1", fields: [
            "authorAccountID": .string("local-me"),
            "updatedAt": .date(t0)
        ])
        let friendMoment = SyncRecord(type: .dailyMoment, id: "dm-2", fields: [
            "authorAccountID": .string("_friend"),
            "updatedAt": .date(t0)
        ])
        XCTAssertTrue(map.canEdit(myMoment))
        XCTAssertFalse(map.canEdit(friendMoment))

        // Bridging to SyncAccountMap preserves strict canEdit parity.
        let bridged = map.asSyncAccountMap()
        XCTAssertTrue(bridged.canEdit(myMoment))
        XCTAssertFalse(bridged.canEdit(friendMoment))

        map.setDisplayName("  Robert  ", for: "local-me")
        XCTAssertEqual(map.displayName(for: "_me"), "Robert")
        XCTAssertEqual(map.orderedMembers.first?.accountID, "_owner")
    }

    func testMemberNamesJSONCodecAndConcurrentMerge() {
        let encoded = CircleMemberMap.encodeMemberNames([" _b ": " Beta ", "_a": "Alpha", "": "Ignored", "_empty": "   "])
        XCTAssertEqual(encoded, #"{"_a":"Alpha","_b":"Beta"}"#)
        XCTAssertEqual(CircleMemberMap.decodeMemberNames(encoded), ["_a": "Alpha", "_b": "Beta"])
        XCTAssertEqual(CircleMemberMap.decodeMemberNames("not-json"), [:])
        XCTAssertEqual(CircleMemberMap.decodeMemberNames(nil), [:])

        // Disjoint additions from two offline members both survive merge.
        let localJSON = CircleMemberMap.encodeMemberNames(["_a": "Alice New", "_b": "Bob"])
        let serverJSON = CircleMemberMap.encodeMemberNames(["_a": "Alice Old", "_c": "Clara"])
        let mergedLocalNewer = CircleMemberMap.mergeMemberNames(
            localJSON: localJSON,
            serverJSON: serverJSON,
            localStamp: t0.addingTimeInterval(20),
            serverStamp: t0.addingTimeInterval(10)
        )
        XCTAssertEqual(
            CircleMemberMap.decodeMemberNames(mergedLocalNewer),
            ["_a": "Alice New", "_b": "Bob", "_c": "Clara"]
        )

        let mergedServerNewer = CircleMemberMap.mergeMemberNames(
            localJSON: localJSON,
            serverJSON: serverJSON,
            localStamp: t0.addingTimeInterval(10),
            serverStamp: t0.addingTimeInterval(20)
        )
        XCTAssertEqual(
            CircleMemberMap.decodeMemberNames(mergedServerNewer),
            ["_a": "Alice Old", "_b": "Bob", "_c": "Clara"]
        )
    }

    // MARK: - DailyRecipientPolicy (30-minute memory & fallback)

    func testDefaultRecipientFirstSendAnd30MinuteFallback() {
        // 1. First send with partner defaults to couple.
        let first = DailyRecipientPolicy.resolveDefault(context: .init(
            hasPartnerShare: true,
            availableCircleIDs: ["friends"],
            isColdLaunch: false,
            lastSend: nil,
            now: t0
        ))
        XCTAssertEqual(first, .fallbackToCouple(reason: .firstSend))
        XCTAssertEqual(first.recipients, [.couple])

        // 2. Within 30 minutes (29m59s): remembers previous friend circle (including multi-select).
        let memory = DailyRecipientPolicy.Memory(recipients: [.couple, .circle(id: "friends")], sentAt: t0)
        let withinWindow = DailyRecipientPolicy.resolveDefault(context: .init(
            hasPartnerShare: true,
            availableCircleIDs: ["friends"],
            isColdLaunch: false,
            lastSend: memory,
            now: t0.addingTimeInterval(30 * 60 - 1)
        ))
        XCTAssertEqual(withinWindow, .remembered([.couple, .circle(id: "friends")]))

        // 3. Exactly 30 minutes (1800s): expires and safely falls back to couple.
        let atBoundary = DailyRecipientPolicy.resolveDefault(context: .init(
            hasPartnerShare: true,
            availableCircleIDs: ["friends"],
            isColdLaunch: false,
            lastSend: memory,
            now: t0.addingTimeInterval(30 * 60)
        ))
        XCTAssertEqual(atBoundary, .fallbackToCouple(reason: .expired))

        // 4. Cold launch: always falls back to couple even if last send was 1 minute ago.
        let cold = DailyRecipientPolicy.resolveDefault(context: .init(
            hasPartnerShare: true,
            availableCircleIDs: ["friends"],
            isColdLaunch: true,
            lastSend: DailyRecipientPolicy.Memory(recipients: [.circle(id: "friends")], sentAt: t0),
            now: t0.addingTimeInterval(60)
        ))
        XCTAssertEqual(cold, .fallbackToCouple(reason: .coldLaunch))

        // 5. Previous circle left/removed: falls back to couple.
        let removedCircle = DailyRecipientPolicy.resolveDefault(context: .init(
            hasPartnerShare: true,
            availableCircleIDs: [],
            isColdLaunch: false,
            lastSend: DailyRecipientPolicy.Memory(recipients: [.circle(id: "friends")], sentAt: t0),
            now: t0.addingTimeInterval(60)
        ))
        XCTAssertEqual(removedCircle, .fallbackToCouple(reason: .previousUnavailable))

        // 6. Previous send was `.onlyMe`: next open still falls back to couple (never silently traps user in private).
        let afterOnlyMe = DailyRecipientPolicy.resolveDefault(context: .init(
            hasPartnerShare: true,
            availableCircleIDs: ["friends"],
            isColdLaunch: false,
            lastSend: DailyRecipientPolicy.Memory(recipients: [.onlyMe], sentAt: t0),
            now: t0.addingTimeInterval(60)
        ))
        XCTAssertEqual(afterOnlyMe, .fallbackToCouple(reason: .previousUnavailable))

        // 7. No partner share yet and no valid remembered circle -> needsRecipientSelection.
        let noPartner = DailyRecipientPolicy.resolveDefault(context: .init(
            hasPartnerShare: false,
            availableCircleIDs: [],
            isColdLaunch: false,
            lastSend: nil,
            now: t0
        ))
        XCTAssertEqual(noPartner, .needsRecipientSelection)
        XCTAssertEqual(noPartner.recipients, [])

        // 8. Checkmark morph & fan-out target sanitization.
        XCTAssertTrue(DailyRecipientPolicy.showsCheckmarkInsteadOfPaperPlane(for: [.onlyMe]))
        XCTAssertFalse(DailyRecipientPolicy.showsCheckmarkInsteadOfPaperPlane(for: [.couple]))
        XCTAssertFalse(DailyRecipientPolicy.showsCheckmarkInsteadOfPaperPlane(for: [.couple, .onlyMe]))
        XCTAssertEqual(
            DailyRecipientPolicy.fanOutTargets(
                for: [.onlyMe, .couple, .circle(id: "friends"), .circle(id: "friends"), .circle(id: "gone")],
                hasPartnerShare: true,
                availableCircleIDs: ["friends"]
            ),
            [.couple, .circle(id: "friends")]
        )
    }

    // MARK: - DailyUndoSendStateMachine (5-second client-side true undo)

    func testUndoWithin5SecondsCancelsWithZeroUploadAndRestoresDraft() {
        var machine = DailyUndoSendStateMachine()
        let start = machine.handle(.enqueue(
            id: "draft-1",
            recipients: [.couple],
            remarkText: "Golden hour coffee",
            placeName: "Synthetic Cafe",
            at: t0
        ))
        guard case .startCountdown(let draft, let duration) = start else {
            return XCTFail("expected startCountdown, got \(start)")
        }
        XCTAssertEqual(duration, 5.0, accuracy: 0.0001)
        XCTAssertEqual(machine.remainingSeconds(at: t0.addingTimeInterval(2.0)), 3.0, accuracy: 0.0001)
        XCTAssertEqual(machine.remainingProgress(at: t0.addingTimeInterval(2.5)), 0.5, accuracy: 0.0001)

        // Mid-countdown tick does not dispatch upload.
        XCTAssertEqual(machine.handle(.tick(now: t0.addingTimeInterval(4.9))), .none)

        // Undo at 4.95s restores draft verbatim without emitting dispatchUpload.
        let undoEffect = machine.handle(.undo(at: t0.addingTimeInterval(4.95)))
        XCTAssertEqual(undoEffect, .restoreDraft(draft))
        XCTAssertEqual(machine.phase, .cancelled(draft))
        XCTAssertEqual(machine.remainingSeconds(at: t0.addingTimeInterval(4.96)), 0)

        // Later ticks after cancel remain inert.
        XCTAssertEqual(machine.handle(.tick(now: t0.addingTimeInterval(10.0))), .none)
    }

    func testCountdownExpiryDispatchesUploadAndRefusesLateUndo() {
        var machine = DailyUndoSendStateMachine()
        let start = machine.handle(.enqueue(
            id: "draft-2",
            recipients: [.circle(id: "friends")],
            remarkText: "Evening walk",
            placeName: nil,
            at: t0
        ))
        guard case .startCountdown(let draft, _) = start else {
            return XCTFail("expected startCountdown")
        }

        // At exactly 5.0s deadline, tick transitions to committing and dispatches upload.
        let dispatch = machine.handle(.tick(now: t0.addingTimeInterval(5.0)))
        XCTAssertEqual(dispatch, .dispatchUpload(draft))
        XCTAssertEqual(machine.phase, .committing(draft))

        // Late undo while committing is refused.
        XCTAssertEqual(machine.handle(.undo(at: t0.addingTimeInterval(5.1))), .alreadyCommittingCannotUndo)

        // Completing commit transitions to committed and still refuses undo.
        XCTAssertEqual(machine.handle(.markCommitted), .none)
        XCTAssertEqual(machine.phase, .committed(draft))
        XCTAssertEqual(machine.handle(.undo(at: t0.addingTimeInterval(6.0))), .alreadyCommittingCannotUndo)
    }

    func testUndoAtExactDeadlineCommitsInsteadOfCancellingAndCommitImmediatelyFlushes() {
        var machine = DailyUndoSendStateMachine()
        let start = machine.handle(.enqueue(
            id: "draft-3",
            recipients: [.couple],
            remarkText: "Boundary test",
            placeName: nil,
            at: t0
        ))
        guard case .startCountdown(let draft, _) = start else {
            return XCTFail("expected startCountdown")
        }
        // Undo arriving at >= deadline cannot cancel and flushes upload.
        XCTAssertEqual(machine.handle(.undo(at: t0.addingTimeInterval(5.0))), .dispatchUpload(draft))
        XCTAssertEqual(machine.phase, .committing(draft))
        XCTAssertEqual(machine.handle(.markFailed(reason: "offline")), .none)
        XCTAssertEqual(machine.phase, .failed(draft, reason: "offline"))

        // Background flush (`commitImmediately`) dispatches immediately during countdown.
        var bgMachine = DailyUndoSendStateMachine()
        let bgStart = bgMachine.handle(.enqueue(
            id: "draft-bg",
            recipients: [.couple],
            remarkText: "Backgrounded",
            placeName: nil,
            at: t0
        ))
        guard case .startCountdown(let bgDraft, _) = bgStart else {
            return XCTFail("expected startCountdown")
        }
        XCTAssertEqual(bgMachine.handle(.commitImmediately(at: t0.addingTimeInterval(1.5))), .dispatchUpload(bgDraft))
        XCTAssertEqual(bgMachine.phase, .committing(bgDraft))
    }
}
