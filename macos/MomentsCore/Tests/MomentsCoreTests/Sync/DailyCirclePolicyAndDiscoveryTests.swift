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
        // Reserved zone names and nested circle prefixes must never collide with couple or own zones.
        for reserved in [
            "moments-circle-moments-shared",
            "moments-circle-moments-own",
            "moments-circle-moments-own-previews",
            "moments-circle-moments-circle-nested"
        ] {
            XCTAssertNil(CircleZoneDiscovery.circleID(fromZoneName: reserved), "\(reserved) must be rejected")
            XCTAssertEqual(CircleZoneDiscovery.routeInvitation(zoneName: reserved), .unknown(zoneName: reserved))
        }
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
        XCTAssertEqual(activeCircles[0].ownerAccountID, "acct-mom")
        XCTAssertEqual(activeCircles[0].acceptedMemberAccountIDs, ["acct-mom"])

        XCTAssertEqual(activeCircles[1].circleID, "b-coffee")
        XCTAssertEqual(activeCircles[1].role, .owner)
        XCTAssertEqual(activeCircles[1].zoneOwnerName, ShareRoleDiscovery.defaultZoneOwnerName)
        XCTAssertEqual(activeCircles[1].ownerAccountID, "acct-me")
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
            memberNames: ["_owner": "Alice", "_friend": "Charlie"],
            activeMemberIDs: ["_owner", "_friend"]
        )
        XCTAssertTrue(ownerMap.canRemoveMember("_friend"))
        XCTAssertFalse(ownerMap.canRemoveMember("_owner"))
        ownerMap.removeMember("_friend")
        XCTAssertEqual(ownerMap.role(of: "_friend"), .unknown)

        // CircleMeta is owner-only: non-owner cannot edit CircleMeta.
        let circleMeta = SyncRecord(type: .circleMeta, id: "circle-1", fields: [
            "name": .string("Coffee"),
            "ownerAccountID": .string("_owner"),
            "updatedAt": .date(t0)
        ])
        XCTAssertFalse(map.canEdit(circleMeta))
        XCTAssertTrue(ownerMap.canEdit(circleMeta))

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

    func testCircleMemberMapDecouplesHistoricalNamesFromActiveMembership() {
        var ownerMap = CircleMemberMap(
            currentAccountID: "_owner",
            ownerAccountID: "_owner",
            memberNames: ["_owner": "Alice", "_departed": "Former Friend"],
            activeMemberIDs: ["_owner"]
        )

        // A departed member present only in `memberNames` stays `.unknown` and is never resurrected into activeMemberIDs.
        XCTAssertEqual(ownerMap.role(of: "_departed"), .unknown)
        XCTAssertFalse(ownerMap.activeMemberIDs.contains("_departed"))
        XCTAssertFalse(ownerMap.canRemoveMember("_departed"))
        XCTAssertEqual(ownerMap.orderedMembers.map(\.accountID), ["_owner"])
        // Historical display name remains resolvable for reading their older posts.
        XCTAssertEqual(ownerMap.displayName(for: "_departed"), "Former Friend")

        // Updating a cached display name never silently grants active membership.
        ownerMap.setDisplayName("Updated Former Friend", for: "_departed")
        XCTAssertEqual(ownerMap.role(of: "_departed"), .unknown)
        XCTAssertFalse(ownerMap.activeMemberIDs.contains("_departed"))
    }

    func testMemberNamesJSONCodecAndThreeWayMergeNeverResurrectsRemovedMembers() {
        let encoded = CircleMemberMap.encodeMemberNames([" _b ": " Beta ", "_a": "Alpha", "": "Ignored", "_empty": "   "])
        XCTAssertEqual(encoded, #"{"_a":"Alpha","_b":"Beta"}"#)
        XCTAssertEqual(CircleMemberMap.decodeMemberNames(encoded), ["_a": "Alpha", "_b": "Beta"])
        XCTAssertEqual(CircleMemberMap.decodeMemberNames("not-json"), [:])
        XCTAssertEqual(CircleMemberMap.decodeMemberNames(nil), [:])

        // 1. Disjoint additions from two offline owner devices both survive three-way merge.
        let baseJSON = CircleMemberMap.encodeMemberNames(["_a": "Alice"])
        let localJSON = CircleMemberMap.encodeMemberNames(["_a": "Alice New", "_b": "Bob"])
        let serverJSON = CircleMemberMap.encodeMemberNames(["_a": "Alice Old", "_c": "Clara"])
        let mergedLocalNewer = CircleMemberMap.mergeMemberNames(
            baseJSON: baseJSON,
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
            baseJSON: baseJSON,
            localJSON: localJSON,
            serverJSON: serverJSON,
            localStamp: t0.addingTimeInterval(10),
            serverStamp: t0.addingTimeInterval(20)
        )
        XCTAssertEqual(
            CircleMemberMap.decodeMemberNames(mergedServerNewer),
            ["_a": "Alice Old", "_b": "Bob", "_c": "Clara"]
        )

        // 2. Removal on local propagates cleanly even when server has a newer stamp on another entry.
        let removalBase = CircleMemberMap.encodeMemberNames(["_owner": "Alice", "_charlie": "Charlie"])
        let localRemovedCharlie = CircleMemberMap.encodeMemberNames(["_owner": "Alice"])
        let serverRenamedOwner = CircleMemberMap.encodeMemberNames(["_owner": "Alice M", "_charlie": "Charlie"])
        let mergedRemoval = CircleMemberMap.mergeMemberNames(
            baseJSON: removalBase,
            localJSON: localRemovedCharlie,
            serverJSON: serverRenamedOwner,
            localStamp: t0.addingTimeInterval(10),
            serverStamp: t0.addingTimeInterval(30)
        )
        XCTAssertEqual(
            CircleMemberMap.decodeMemberNames(mergedRemoval),
            ["_owner": "Alice M"],
            "removed member _charlie must never resurrect when server kept old base value"
        )

        // 3. Removal on server propagates cleanly when local concurrently added another member.
        let localAddedDave = CircleMemberMap.encodeMemberNames(["_owner": "Alice", "_charlie": "Charlie", "_dave": "Dave"])
        let serverRemovedCharlie = CircleMemberMap.encodeMemberNames(["_owner": "Alice"])
        let mergedServerRemoval = CircleMemberMap.mergeMemberNames(
            baseJSON: removalBase,
            localJSON: localAddedDave,
            serverJSON: serverRemovedCharlie,
            localStamp: t0.addingTimeInterval(30),
            serverStamp: t0.addingTimeInterval(10)
        )
        XCTAssertEqual(
            CircleMemberMap.decodeMemberNames(mergedServerRemoval),
            ["_owner": "Alice", "_dave": "Dave"]
        )

        // 4. Exact timestamp tie-break is strictly symmetric (commutative).
        let tieA = CircleMemberMap.encodeMemberNames(["_owner": "Alice A", "_charlie": "Charlie Renamed"])
        let tieB = CircleMemberMap.encodeMemberNames(["_owner": "Alice B"])
        let ab = CircleMemberMap.mergeMemberNames(baseJSON: removalBase, localJSON: tieA, serverJSON: tieB, localStamp: t0, serverStamp: t0)
        let ba = CircleMemberMap.mergeMemberNames(baseJSON: removalBase, localJSON: tieB, serverJSON: tieA, localStamp: t0, serverStamp: t0)
        XCTAssertEqual(ab, ba, "exact timestamp tie must converge identically regardless of local/server order")
        XCTAssertEqual(CircleMemberMap.decodeMemberNames(ab), ["_owner": "Alice A"], "removal wins symmetrically on exact tie")

        // 5. SyncMerger.merge integrates three-way memberNamesJSON merge on CircleMeta.
        let baseRecord = SyncRecord(type: .circleMeta, id: "circle-1", fields: [
            "name": .string("Coffee"),
            "ownerAccountID": .string("_owner"),
            "memberNamesJSON": .string(removalBase),
            "updatedAt": .date(t0)
        ])
        let localRecord = SyncRecord(type: .circleMeta, id: "circle-1", fields: [
            "name": .string("Coffee"),
            "ownerAccountID": .string("_owner"),
            "memberNamesJSON": .string(localRemovedCharlie),
            "updatedAt": .date(t0.addingTimeInterval(10))
        ])
        let serverRecord = SyncRecord(type: .circleMeta, id: "circle-1", fields: [
            "name": .string("Coffee"),
            "ownerAccountID": .string("_owner"),
            "memberNamesJSON": .string(serverRenamedOwner),
            "updatedAt": .date(t0.addingTimeInterval(20))
        ])
        let mergeResult = SyncMerger.merge(base: baseRecord, local: localRecord, server: serverRecord)
        XCTAssertEqual(
            CircleMemberMap.decodeMemberNames(mergeResult.merged.fields["memberNamesJSON"]?.stringValue),
            ["_owner": "Alice M"]
        )
        XCTAssertTrue(mergeResult.needsUpload)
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

    func testDefaultRecipientClockRollbackAndMultiCircleBoundaries() {
        let memory = DailyRecipientPolicy.Memory(recipients: [.circle(id: "friends")], sentAt: t0)

        // Clock rollback (now < sentAt) must safely fall back to couple instead of extending memory window.
        let rolledBack = DailyRecipientPolicy.resolveDefault(context: .init(
            hasPartnerShare: true,
            availableCircleIDs: ["friends"],
            isColdLaunch: false,
            lastSend: memory,
            now: t0.addingTimeInterval(-60)
        ))
        XCTAssertEqual(rolledBack, .fallbackToCouple(reason: .expired))

        // Zero elapsed time remembers the previous circle.
        let zeroElapsed = DailyRecipientPolicy.resolveDefault(context: .init(
            hasPartnerShare: true,
            availableCircleIDs: ["friends"],
            isColdLaunch: false,
            lastSend: memory,
            now: t0
        ))
        XCTAssertEqual(zeroElapsed, .remembered([.circle(id: "friends")]))

        // No partner share, but valid remembered circle within 30m still remembers that circle.
        let noPartnerWithCircle = DailyRecipientPolicy.resolveDefault(context: .init(
            hasPartnerShare: false,
            availableCircleIDs: ["friends"],
            isColdLaunch: false,
            lastSend: memory,
            now: t0.addingTimeInterval(120)
        ))
        XCTAssertEqual(noPartnerWithCircle, .remembered([.circle(id: "friends")]))

        // Partial multi-select expiry keeps surviving circles and strips vanished ones.
        let partial = DailyRecipientPolicy.resolveDefault(context: .init(
            hasPartnerShare: true,
            availableCircleIDs: ["alive"],
            isColdLaunch: false,
            lastSend: DailyRecipientPolicy.Memory(recipients: [.circle(id: "alive"), .circle(id: "gone")], sentAt: t0),
            now: t0.addingTimeInterval(120)
        ))
        XCTAssertEqual(partial, .remembered([.circle(id: "alive")]))
    }

    // MARK: - DailyUndoSendStateMachine (5-second client-side true undo)

    func testUndoWithin5SecondsCancelsWithZeroUploadAndRestoresDraft() {
        var machine = DailyUndoSendStateMachine()
        let start = machine.handle(.enqueue(
            id: "draft-1",
            recipients: [.couple],
            remarkText: "Golden hour coffee",
            placeName: "Synthetic Cafe",
            at: t0,
            monotonicNow: 100.0
        ))
        guard start.count == 1, case .startCountdown(let draft, let duration) = start[0] else {
            return XCTFail("expected single startCountdown, got \(start)")
        }
        XCTAssertEqual(duration, 5.0, accuracy: 0.0001)
        XCTAssertEqual(machine.remainingSeconds(monotonicNow: 102.0), 3.0, accuracy: 0.0001)
        XCTAssertEqual(machine.remainingProgress(monotonicNow: 102.5), 0.5, accuracy: 0.0001)

        // Mid-countdown tick does not dispatch upload.
        XCTAssertEqual(machine.handle(.tick(monotonicNow: 104.9)), [])

        // Undo at 4.95s restores draft verbatim without emitting dispatchUpload.
        let undoEffects = machine.handle(.undo(draftID: "draft-1", monotonicNow: 104.95))
        XCTAssertEqual(undoEffects, [.restoreDraft(draft)])
        XCTAssertEqual(machine.phase, .cancelled(draft))
        XCTAssertEqual(machine.remainingSeconds(monotonicNow: 104.96), 0)

        // Later ticks after cancel remain inert.
        XCTAssertEqual(machine.handle(.tick(monotonicNow: 110.0)), [])
    }

    func testCountdownExpiryDispatchesUploadAndRefusesLateUndo() {
        var machine = DailyUndoSendStateMachine()
        let start = machine.handle(.enqueue(
            id: "draft-2",
            recipients: [.circle(id: "friends")],
            remarkText: "Evening walk",
            placeName: nil,
            at: t0,
            monotonicNow: 200.0
        ))
        guard start.count == 1, case .startCountdown(let draft, _) = start[0] else {
            return XCTFail("expected startCountdown")
        }

        // At exactly 5.0s deadline, tick transitions to committing and dispatches upload.
        let dispatch = machine.handle(.tick(monotonicNow: 205.0))
        XCTAssertEqual(dispatch, [.dispatchUpload(draft)])
        XCTAssertEqual(machine.phase, .committing(draft))

        // Late undo while committing is refused.
        XCTAssertEqual(
            machine.handle(.undo(draftID: "draft-2", monotonicNow: 205.1)),
            [.alreadyCommittingCannotUndo(draftID: "draft-2")]
        )

        // Completing commit transitions to committed and still refuses undo.
        XCTAssertEqual(machine.handle(.markCommitted(draftID: "draft-2")), [])
        XCTAssertEqual(machine.phase, .committed(draft))
        XCTAssertEqual(
            machine.handle(.undo(draftID: "draft-2", monotonicNow: 206.0)),
            [.alreadyCommittingCannotUndo(draftID: "draft-2")]
        )
    }

    func testUndoAtExactDeadlineEmitsDispatchAndRejectionAndCommitImmediatelyFlushes() {
        var machine = DailyUndoSendStateMachine()
        let start = machine.handle(.enqueue(
            id: "draft-3",
            recipients: [.couple],
            remarkText: "Boundary test",
            placeName: nil,
            at: t0,
            monotonicNow: 300.0
        ))
        guard start.count == 1, case .startCountdown(let draft, _) = start[0] else {
            return XCTFail("expected startCountdown")
        }
        // Undo arriving at exact deadline cannot cancel: emits BOTH dispatchUpload and explicit rejection.
        XCTAssertEqual(
            machine.handle(.undo(draftID: "draft-3", monotonicNow: 305.0)),
            [.dispatchUpload(draft), .alreadyCommittingCannotUndo(draftID: "draft-3")]
        )
        XCTAssertEqual(machine.phase, .committing(draft))
        XCTAssertEqual(machine.handle(.markFailed(draftID: "draft-3", reason: "offline")), [])
        XCTAssertEqual(machine.phase, .failed(draft, reason: "offline"))

        // Background flush (`commitImmediately`) dispatches immediately during countdown.
        var bgMachine = DailyUndoSendStateMachine()
        let bgStart = bgMachine.handle(.enqueue(
            id: "draft-bg",
            recipients: [.couple],
            remarkText: "Backgrounded",
            placeName: nil,
            at: t0,
            monotonicNow: 400.0
        ))
        guard bgStart.count == 1, case .startCountdown(let bgDraft, _) = bgStart[0] else {
            return XCTFail("expected startCountdown")
        }
        // Mismatched draftID is safely ignored.
        XCTAssertEqual(bgMachine.handle(.commitImmediately(draftID: "other-draft")), [])
        XCTAssertEqual(bgMachine.phase, .countdown(bgDraft))

        XCTAssertEqual(bgMachine.handle(.commitImmediately(draftID: "draft-bg")), [.dispatchUpload(bgDraft)])
        XCTAssertEqual(bgMachine.phase, .committing(bgDraft))
    }

    func testRapidSecondEnqueueFlushesFirstDraftAndIsolatesDraftIDCallbacks() {
        var machine = DailyUndoSendStateMachine()
        let firstEffects = machine.handle(.enqueue(
            id: "draft-1",
            recipients: [.couple],
            remarkText: "First photo",
            placeName: nil,
            at: t0,
            monotonicNow: 500.0
        ))
        guard firstEffects.count == 1, case .startCountdown(let draft1, _) = firstEffects[0] else {
            return XCTFail("expected startCountdown for draft-1")
        }

        // Enqueuing draft-2 during draft-1's 5s window flushes draft-1 immediately instead of dropping it.
        let secondEffects = machine.handle(.enqueue(
            id: "draft-2",
            recipients: [.circle(id: "friends")],
            remarkText: "Second photo",
            placeName: nil,
            at: t0.addingTimeInterval(2),
            monotonicNow: 502.0
        ))
        XCTAssertEqual(secondEffects.count, 2)
        XCTAssertEqual(secondEffects[0], .dispatchUpload(draft1))
        guard case .startCountdown(let draft2, _) = secondEffects[1] else {
            return XCTFail("expected startCountdown for draft-2")
        }
        XCTAssertEqual(machine.activeCountdown, draft2)
        XCTAssertEqual(machine.committingDrafts["draft-1"], draft1)

        // Undo targeting draft-1 (already flushed) refuses without cancelling draft-2.
        XCTAssertEqual(
            machine.handle(.undo(draftID: "draft-1", monotonicNow: 502.5)),
            [.alreadyCommittingCannotUndo(draftID: "draft-1")]
        )
        XCTAssertEqual(machine.activeCountdown, draft2)

        // Undo targeting unknown draftID does nothing.
        XCTAssertEqual(machine.handle(.undo(draftID: "unknown", monotonicNow: 502.5)), [])
        XCTAssertEqual(machine.activeCountdown, draft2)

        // Late failure callback for draft-1 must not touch draft-2 (countdown or committing).
        XCTAssertEqual(machine.handle(.markFailed(draftID: "draft-1", reason: "offline")), [])
        XCTAssertNil(machine.committingDrafts["draft-1"])
        XCTAssertEqual(machine.activeCountdown, draft2)

        // Draft-2 commits cleanly, and a stale callback for draft-1 cannot corrupt draft-2.
        XCTAssertEqual(machine.handle(.tick(monotonicNow: 507.0)), [.dispatchUpload(draft2)])
        XCTAssertEqual(machine.committingDrafts["draft-2"], draft2)
        XCTAssertEqual(machine.handle(.markFailed(draftID: "draft-1", reason: "stale")), [])
        XCTAssertEqual(machine.phase, .committing(draft2))
        XCTAssertEqual(machine.handle(.markCommitted(draftID: "draft-2")), [])
        XCTAssertEqual(machine.phase, .committed(draft2))
    }

    func testUndoStateMachineGuardsBackwardClockJumpAndInvalidRecipients() {
        var machine = DailyUndoSendStateMachine()

        // Empty recipients, `.onlyMe`-only, or blank ID are rejected without mutating state.
        XCTAssertEqual(
            machine.handle(.enqueue(id: "empty", recipients: [], remarkText: "", placeName: nil, at: t0, monotonicNow: 600.0)),
            [.rejectedInvalidRecipients(draftID: "empty")]
        )
        XCTAssertEqual(
            machine.handle(.enqueue(id: "private-only", recipients: [.onlyMe], remarkText: "", placeName: nil, at: t0, monotonicNow: 600.0)),
            [.rejectedInvalidRecipients(draftID: "private-only")]
        )
        XCTAssertEqual(
            machine.handle(.enqueue(id: "   ", recipients: [.couple], remarkText: "", placeName: nil, at: t0, monotonicNow: 600.0)),
            [.rejectedInvalidRecipients(draftID: "   ")]
        )
        XCTAssertEqual(machine.phase, .idle)

        // Mixed `[.onlyMe, .couple, .couple]` strips `.onlyMe` and deduplicates.
        let start = machine.handle(.enqueue(
            id: "draft-clock",
            recipients: [.onlyMe, .couple, .couple],
            remarkText: "Clock rollback guard",
            placeName: nil,
            at: t0,
            monotonicNow: 600.0
        ))
        guard start.count == 1, case .startCountdown(let draft, _) = start[0] else {
            return XCTFail("expected startCountdown")
        }
        XCTAssertEqual(draft.recipients, [.couple])

        // If monotonicNow unexpectedly jumps backward before enqueuedMonotonic, remaining is 0 and tick commits cleanly rather than stalling at 5s forever.
        XCTAssertEqual(machine.remainingSeconds(monotonicNow: 500.0), 0)
        XCTAssertEqual(machine.remainingProgress(monotonicNow: 500.0), 0)
        XCTAssertEqual(machine.handle(.tick(monotonicNow: 500.0)), [.dispatchUpload(draft)])
        XCTAssertEqual(machine.phase, .committing(draft))
    }
}
