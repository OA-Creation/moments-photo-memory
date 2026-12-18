import Foundation
import XCTest
@testable import MomentsCore

final class OwnerSharingScopeLedgerTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    func testOwnerSharingScopeLedgerConcurrentMergeAndEpochReset() throws {
        let epoch1 = OwnerSharingScopeLedger.shareEpoch(from: t0)
        var macLedger = OwnerSharingScopeLedger(shareEpoch: epoch1)
        macLedger.record(tripID: "tA", shared: true, at: at(10))

        var phoneLedger = OwnerSharingScopeLedger(shareEpoch: epoch1)
        phoneLedger.record(tripID: "tB", shared: true, at: at(12))

        // Concurrent offline additions union cleanly without clobbering each other.
        let merged = OwnerSharingScopeLedger.merge(macLedger, phoneLedger)
        XCTAssertEqual(merged.sharedTripIDs, ["tA", "tB"])
        XCTAssertEqual(merged, OwnerSharingScopeLedger.merge(phoneLedger, macLedger), "merge must be commutative")
        XCTAssertEqual(merged, merged.merged(with: merged), "merge must be idempotent")

        // Newer unshare tombstone on Mac removes tA while keeping tB.
        var macUnsharedA = merged
        macUnsharedA.record(tripID: "tA", shared: false, at: at(30))
        let afterUnshare = OwnerSharingScopeLedger.merge(phoneLedger, macUnsharedA)
        XCTAssertEqual(afterUnshare.sharedTripIDs, ["tB"])
        XCTAssertEqual(afterUnshare.entries["tA"]?.shared, false)

        // Equal-timestamp tie prefers shared == true to avoid accidental unshare.
        var tieTrue = OwnerSharingScopeLedger(shareEpoch: epoch1)
        tieTrue.record(tripID: "tTie", shared: true, at: at(40))
        var tieFalse = OwnerSharingScopeLedger(shareEpoch: epoch1)
        tieFalse.record(tripID: "tTie", shared: false, at: at(40))
        XCTAssertEqual(OwnerSharingScopeLedger.merge(tieTrue, tieFalse).sharedTripIDs, ["tTie"])
        XCTAssertEqual(OwnerSharingScopeLedger.merge(tieFalse, tieTrue).sharedTripIDs, ["tTie"])

        // Associativity check.
        let assoc1 = OwnerSharingScopeLedger.merge(OwnerSharingScopeLedger.merge(macLedger, phoneLedger), macUnsharedA)
        let assoc2 = OwnerSharingScopeLedger.merge(macLedger, OwnerSharingScopeLedger.merge(phoneLedger, macUnsharedA))
        XCTAssertEqual(assoc1, assoc2)

        // Fresh share after stopSharing() bumps shareEpoch and wipes stale tombstones.
        let epoch2 = OwnerSharingScopeLedger.shareEpoch(from: at(500))
        var freshLedger = OwnerSharingScopeLedger(shareEpoch: epoch2)
        freshLedger.record(tripID: "tC", shared: true, at: at(501))
        let afterRestart = OwnerSharingScopeLedger.merge(afterUnshare, freshLedger)
        XCTAssertEqual(afterRestart.shareEpoch, epoch2)
        XCTAssertEqual(afterRestart.sharedTripIDs, ["tC"])
        XCTAssertNil(afterRestart.entries["tA"], "stale tombstone from prior epoch must not carry over")

        // JSON Codable round-trip.
        let data = try JSONEncoder().encode(afterUnshare)
        let decoded = try JSONDecoder().decode(OwnerSharingScopeLedger.self, from: data)
        XCTAssertEqual(decoded, afterUnshare)
    }

    func testAdoptRemoteSharedTripRespectsNewerTombstoneAndScopeConversion() {
        var ledger = OwnerSharingScopeLedger.from(scope: .selectedTrips(["t1"]), sharingSince: t0, updatedAt: at(10))
        XCTAssertEqual(ledger.sharedTripIDs, ["t1"])

        // Unseen remote trip from iPhone is adopted before moments-own syncs.
        XCTAssertTrue(ledger.adoptRemoteSharedTrip("t-new", updatedAt: at(20)))
        XCTAssertEqual(ledger.sharedTripIDs, ["t1", "t-new"])
        // Already adopted at same/newer timestamp is a no-op.
        XCTAssertFalse(ledger.adoptRemoteSharedTrip("t-new", updatedAt: at(15)))

        // Strictly newer local unshare tombstone blocks stale remote re-adoption.
        ledger.record(tripID: "t1", shared: false, at: at(30))
        XCTAssertFalse(ledger.adoptRemoteSharedTrip("t1", updatedAt: at(25)))
        XCTAssertEqual(ledger.sharedTripIDs, ["t-new"])

        // Newer remote re-share overrides older tombstone.
        XCTAssertTrue(ledger.adoptRemoteSharedTrip("t1", updatedAt: at(35)))
        XCTAssertEqual(ledger.sharedTripIDs, ["t1", "t-new"])

        // Applying ledger preserves .wholeLibrary and updates .selectedTrips.
        XCTAssertEqual(ledger.applied(to: .wholeLibrary), .wholeLibrary)
        XCTAssertEqual(ledger.applied(to: .selectedTrips(["old"])), .selectedTrips(["t1", "t-new"]))
    }

    func testLocalRecordUnshareAndReshareWinOnEqualOrSkewedTimestamps() {
        let epoch = OwnerSharingScopeLedger.shareEpoch(from: t0)
        var macLedger = OwnerSharingScopeLedger(shareEpoch: epoch)
        macLedger.record(tripID: "t1", shared: true, at: at(100))

        // Phone has the synced ledger entry, then user unshares t1 on the exact same
        // timestamp tick (or with a 2s backward NTP clock skew).
        var phoneEqual = macLedger
        phoneEqual.record(tripID: "t1", shared: false, at: at(100))
        XCTAssertEqual(phoneEqual.entries["t1"]?.shared, false, "local unshare on equal timestamp must take effect")
        XCTAssertEqual(OwnerSharingScopeLedger.merge(macLedger, phoneEqual).sharedTripIDs, [], "local unshare must win merge back onto Mac")

        var phoneSkewed = macLedger
        phoneSkewed.record(tripID: "t1", shared: false, at: at(98))
        XCTAssertEqual(phoneSkewed.entries["t1"]?.shared, false, "local unshare with backward clock skew must take effect")
        XCTAssertEqual(OwnerSharingScopeLedger.merge(macLedger, phoneSkewed).sharedTripIDs, [], "clock-skewed local unshare must win merge back onto Mac")

        // Re-sharing locally with backward clock skew also takes effect and wins merge.
        var phoneReshared = phoneSkewed
        phoneReshared.record(tripID: "t1", shared: true, at: at(97))
        XCTAssertEqual(phoneReshared.entries["t1"]?.shared, true)
        XCTAssertEqual(OwnerSharingScopeLedger.merge(phoneSkewed, phoneReshared).sharedTripIDs, ["t1"])
    }
}
