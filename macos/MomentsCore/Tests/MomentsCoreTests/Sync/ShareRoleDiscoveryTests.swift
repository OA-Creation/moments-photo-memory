import Foundation
import Testing
@testable import MomentsCore

struct ShareRoleDiscoveryTests {

    // MARK: No share

    @Test func emptyDatabasesInferNone() {
        let outcome = ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
            currentAccountID: "acct-me"
        ))
        #expect(outcome == .none)
    }

    @Test func unrelatedZonesInBothDatabasesAreIgnored() {
        let outcome = ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
            currentAccountID: "acct-me",
            privateZones: [
                ShareRoleDiscovery.PrivateZone(zoneName: "_defaultZone", hasShare: true),
                ShareRoleDiscovery.PrivateZone(zoneName: "moments-own", hasShare: true, participants: [
                    ShareRoleDiscovery.Participant(accountID: "acct-partner", isOwner: false, isAccepted: true),
                ]),
            ],
            sharedZones: [
                ShareRoleDiscovery.SharedZone(zoneName: "other-app-zone", ownerName: "acct-owner", hasShare: true),
            ]
        ))
        #expect(outcome == .none)
    }

    @Test func privateSharedZoneWithoutShareInfersNone() {
        let outcome = ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
            currentAccountID: "acct-me",
            privateZones: [
                ShareRoleDiscovery.PrivateZone(
                    zoneName: SyncStateStore.defaultZoneName,
                    hasShare: false,
                    tripIDs: ["trip-1"]
                ),
            ]
        ))
        #expect(outcome == .none)
    }

    // MARK: Owner

    @Test func privateZoneWithShareAndNoAcceptedPartnerInfersInvitedOwner() {
        let created = Date(timeIntervalSince1970: 1_750_000_000)
        let outcome = ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
            currentAccountID: "acct-owner",
            privateZones: [
                ShareRoleDiscovery.PrivateZone(
                    zoneName: SyncStateStore.defaultZoneName,
                    hasShare: true,
                    participants: [
                        ShareRoleDiscovery.Participant(accountID: "acct-owner", isOwner: true, isAccepted: true),
                        ShareRoleDiscovery.Participant(accountID: "acct-partner", isOwner: false, isAccepted: false),
                    ],
                    shareCreatedAt: created,
                    tripIDs: ["trip-1", "trip-2"]
                ),
            ]
        ))
        #expect(outcome == .owner(
            partnerAccountID: nil,
            partnerJoined: false,
            sharingSince: created,
            sharedTripIDs: ["trip-1", "trip-2"]
        ))
    }

    @Test func privateZoneWithAcceptedPartnerInfersActiveOwnerWithTrips() {
        let created = Date(timeIntervalSince1970: 1_750_000_100)
        let outcome = ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
            currentAccountID: "acct-owner",
            privateZones: [
                ShareRoleDiscovery.PrivateZone(
                    zoneName: SyncStateStore.defaultZoneName,
                    hasShare: true,
                    participants: [
                        ShareRoleDiscovery.Participant(accountID: "acct-owner", isOwner: true, isAccepted: true),
                        ShareRoleDiscovery.Participant(accountID: "acct-partner", isOwner: false, isAccepted: true),
                    ],
                    shareCreatedAt: created,
                    tripIDs: ["trip-1", "", "   "]
                ),
            ]
        ))
        #expect(outcome == .owner(
            partnerAccountID: "acct-partner",
            partnerJoined: true,
            sharingSince: created,
            sharedTripIDs: ["trip-1"]
        ))
    }

    @Test func acceptedPartnerWithoutRecordNameStillMarksPartnerJoined() {
        let outcome = ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
            currentAccountID: "acct-owner",
            privateZones: [
                ShareRoleDiscovery.PrivateZone(
                    zoneName: SyncStateStore.defaultZoneName,
                    hasShare: true,
                    participants: [
                        ShareRoleDiscovery.Participant(accountID: nil, isOwner: false, isAccepted: true),
                    ]
                ),
            ]
        ))
        #expect(outcome == .owner(
            partnerAccountID: nil,
            partnerJoined: true,
            sharingSince: nil,
            sharedTripIDs: []
        ))
    }

    @Test func currentAccountListedAsNonOwnerParticipantIsIgnored() {
        let outcome = ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
            currentAccountID: "acct-owner",
            privateZones: [
                ShareRoleDiscovery.PrivateZone(
                    zoneName: SyncStateStore.defaultZoneName,
                    hasShare: true,
                    participants: [
                        ShareRoleDiscovery.Participant(accountID: "acct-owner", isOwner: false, isAccepted: true),
                    ]
                ),
            ]
        ))
        #expect(outcome == .owner(
            partnerAccountID: nil,
            partnerJoined: false,
            sharingSince: nil,
            sharedTripIDs: []
        ))
    }

    // MARK: Participant

    @Test func sharedDatabaseZoneWithLiveShareInfersParticipant() {
        let outcome = ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
            currentAccountID: "acct-partner",
            sharedZones: [
                ShareRoleDiscovery.SharedZone(
                    zoneName: SyncStateStore.defaultZoneName,
                    ownerName: "acct-owner",
                    hasShare: true,
                    shareOwnerAccountID: "acct-owner"
                ),
            ]
        ))
        #expect(outcome == .participant(zoneOwnerName: "acct-owner", partnerAccountID: "acct-owner"))
    }

    @Test func sharedZoneFallsBackToZoneOwnerNameWhenShareOwnerIDMissingOrInvalid() {
        for invalid in [nil, "", "   ", ShareRoleDiscovery.defaultZoneOwnerName, "acct-partner"] {
            let outcome = ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
                currentAccountID: "acct-partner",
                sharedZones: [
                    ShareRoleDiscovery.SharedZone(
                        zoneName: SyncStateStore.defaultZoneName,
                        ownerName: "acct-owner",
                        hasShare: true,
                        shareOwnerAccountID: invalid
                    ),
                ]
            ))
            #expect(outcome == .participant(zoneOwnerName: "acct-owner", partnerAccountID: "acct-owner"))
        }
    }

    @Test func sharedZoneUsesDistinctShareOwnerAccountIDWhenValid() {
        let outcome = ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
            currentAccountID: "acct-partner",
            sharedZones: [
                ShareRoleDiscovery.SharedZone(
                    zoneName: SyncStateStore.defaultZoneName,
                    ownerName: "_zone-owner-key",
                    hasShare: true,
                    shareOwnerAccountID: "_share-owner-id"
                ),
            ]
        ))
        #expect(outcome == .participant(zoneOwnerName: "_zone-owner-key", partnerAccountID: "_share-owner-id"))
    }

    @Test func sharedZoneWithoutLiveShareIsIgnored() {
        let outcome = ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
            currentAccountID: "acct-partner",
            sharedZones: [
                ShareRoleDiscovery.SharedZone(
                    zoneName: SyncStateStore.defaultZoneName,
                    ownerName: "acct-owner",
                    hasShare: false
                ),
            ]
        ))
        #expect(outcome == .none)
    }

    @Test func sharedZoneWithInvalidOwnerNameIsIgnored() {
        let invalidOwners = ["", "   ", ShareRoleDiscovery.defaultZoneOwnerName, "acct-partner"]
        for owner in invalidOwners {
            let outcome = ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
                currentAccountID: "acct-partner",
                sharedZones: [
                    ShareRoleDiscovery.SharedZone(
                        zoneName: SyncStateStore.defaultZoneName,
                        ownerName: owner,
                        hasShare: true
                    ),
                ]
            ))
            #expect(outcome == .none)
        }
    }

    // MARK: Multi-zone and conflict boundaries

    @Test func multipleSharedZonesPickNewestShareDeterministically() {
        let older = Date(timeIntervalSince1970: 1_700_000_000)
        let newer = Date(timeIntervalSince1970: 1_760_000_000)
        let zoneOld = ShareRoleDiscovery.SharedZone(
            zoneName: SyncStateStore.defaultZoneName,
            ownerName: "acct-a",
            hasShare: true,
            shareOwnerAccountID: "acct-a",
            shareCreatedAt: older
        )
        let zoneNew = ShareRoleDiscovery.SharedZone(
            zoneName: SyncStateStore.defaultZoneName,
            ownerName: "acct-z",
            hasShare: true,
            shareOwnerAccountID: "acct-z",
            shareCreatedAt: newer
        )
        let zoneDeadNewer = ShareRoleDiscovery.SharedZone(
            zoneName: SyncStateStore.defaultZoneName,
            ownerName: "acct-dead",
            hasShare: false,
            shareOwnerAccountID: "acct-dead",
            shareCreatedAt: Date(timeIntervalSince1970: 1_790_000_000)
        )

        let forward = ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
            currentAccountID: "acct-partner",
            sharedZones: [zoneOld, zoneNew, zoneDeadNewer]
        ))
        let reversed = ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
            currentAccountID: "acct-partner",
            sharedZones: [zoneDeadNewer, zoneNew, zoneOld]
        ))
        #expect(forward == .participant(zoneOwnerName: "acct-z", partnerAccountID: "acct-z"))
        #expect(reversed == forward)
    }

    @Test func multipleSharedZonesWithSameOrMissingDatesBreakTieByOwnerNameAscending() {
        let zoneB = ShareRoleDiscovery.SharedZone(
            zoneName: SyncStateStore.defaultZoneName,
            ownerName: "acct-b",
            hasShare: true
        )
        let zoneA = ShareRoleDiscovery.SharedZone(
            zoneName: SyncStateStore.defaultZoneName,
            ownerName: "acct-a",
            hasShare: true
        )
        let forward = ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
            currentAccountID: "acct-partner",
            sharedZones: [zoneB, zoneA]
        ))
        let reversed = ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
            currentAccountID: "acct-partner",
            sharedZones: [zoneA, zoneB]
        ))
        #expect(forward == .participant(zoneOwnerName: "acct-a", partnerAccountID: "acct-a"))
        #expect(reversed == forward)
    }

    @Test func participantBeatsUnacceptedOwnerInvitation() {
        // Partner accidentally started an invitation once, never sent it, then
        // joined the owner's share.
        let outcome = ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
            currentAccountID: "acct-partner",
            privateZones: [
                ShareRoleDiscovery.PrivateZone(
                    zoneName: SyncStateStore.defaultZoneName,
                    hasShare: true,
                    participants: [
                        ShareRoleDiscovery.Participant(accountID: "acct-partner", isOwner: true, isAccepted: true),
                    ],
                    tripIDs: ["local-trip"]
                ),
            ],
            sharedZones: [
                ShareRoleDiscovery.SharedZone(
                    zoneName: SyncStateStore.defaultZoneName,
                    ownerName: "acct-owner",
                    hasShare: true,
                    shareOwnerAccountID: "acct-owner"
                ),
            ]
        ))
        #expect(outcome == .participant(zoneOwnerName: "acct-owner", partnerAccountID: "acct-owner"))
    }

    @Test func activeOwnerWithAcceptedPartnerBeatsSharedDatabaseZone() {
        let created = Date(timeIntervalSince1970: 1_750_000_500)
        let outcome = ShareRoleDiscovery.infer(from: ShareRoleDiscovery.Snapshot(
            currentAccountID: "acct-owner",
            privateZones: [
                ShareRoleDiscovery.PrivateZone(
                    zoneName: SyncStateStore.defaultZoneName,
                    hasShare: true,
                    participants: [
                        ShareRoleDiscovery.Participant(accountID: "acct-partner", isOwner: false, isAccepted: true),
                    ],
                    shareCreatedAt: created,
                    tripIDs: ["trip-1"]
                ),
            ],
            sharedZones: [
                ShareRoleDiscovery.SharedZone(
                    zoneName: SyncStateStore.defaultZoneName,
                    ownerName: "acct-other",
                    hasShare: true,
                    shareOwnerAccountID: "acct-other"
                ),
            ]
        ))
        #expect(outcome == .owner(
            partnerAccountID: "acct-partner",
            partnerJoined: true,
            sharingSince: created,
            sharedTripIDs: ["trip-1"]
        ))
    }

    // MARK: Settings builder and persistence

    @Test func settingsForOutcomesRoundTripThroughSyncStateStore() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("share-role-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try SyncStateStore(folder: folder)

        #expect(ShareRoleDiscovery.settings(for: .none, currentAccountID: "acct-1") == nil)

        let created = Date(timeIntervalSince1970: 1_750_000_000)
        let ownerSettings = try #require(ShareRoleDiscovery.settings(
            for: .owner(
                partnerAccountID: "acct-partner",
                partnerJoined: true,
                sharingSince: created,
                sharedTripIDs: ["trip-1", "trip-2"]
            ),
            currentAccountID: "acct-owner"
        ))
        try store.saveSettings(ownerSettings)
        let loadedOwner = store.loadSettings()
        #expect(loadedOwner.role == .owner)
        #expect(loadedOwner.scope == .selectedTrips(["trip-1", "trip-2"]))
        #expect(loadedOwner.zoneOwnerName == "acct-owner")
        #expect(loadedOwner.partnerAccountID == "acct-partner")
        #expect(loadedOwner.sharingSince == created)

        let participantSettings = try #require(ShareRoleDiscovery.settings(
            for: .participant(zoneOwnerName: "acct-owner", partnerAccountID: "acct-owner"),
            currentAccountID: "acct-partner"
        ))
        try store.saveSettings(participantSettings)
        let loadedParticipant = store.loadSettings()
        #expect(loadedParticipant.role == .participant)
        #expect(loadedParticipant.scope == .selectedTrips([]))
        #expect(loadedParticipant.zoneOwnerName == "acct-owner")
        #expect(loadedParticipant.partnerAccountID == "acct-owner")
        #expect(loadedParticipant.sharingSince == nil)
    }
}
