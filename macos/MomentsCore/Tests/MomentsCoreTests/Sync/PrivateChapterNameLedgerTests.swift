import Foundation
import XCTest
@testable import MomentsCore

final class PrivateChapterNameLedgerTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_720_000_000)
    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    func testLedgerPerTripLWWMergeRestoreWinsAndClockSkew() throws {
        var dev1 = PrivateChapterNameLedger()
        XCTAssertTrue(dev1.setAlias("  My Kyoto  ", for: "tA", realName: "Kyoto Autumn", viewerIsOwner: false, at: at(10)))
        XCTAssertEqual(dev1.alias(for: "tA"), "My Kyoto")

        var dev2 = PrivateChapterNameLedger()
        XCTAssertTrue(dev2.setAlias("My Paris", for: "tB", realName: "Paris Spring", viewerIsOwner: false, at: at(12)))

        // Concurrent edits on distinct trips merge cleanly (commutative, associative, idempotent).
        let merged = PrivateChapterNameLedger.merge(dev1, dev2)
        XCTAssertEqual(merged.activeNames, ["tA": "My Kyoto", "tB": "My Paris"])
        XCTAssertEqual(merged, PrivateChapterNameLedger.merge(dev2, dev1))
        XCTAssertEqual(merged, merged.merged(with: merged))

        // Restore removes the key from activeNames and beats older alias in merge.
        var dev1Restored = merged
        XCTAssertTrue(dev1Restored.restore(tripID: "tA", at: at(30)))
        XCTAssertNil(dev1Restored.alias(for: "tA"))
        XCTAssertNil(dev1Restored.activeNames["tA"])
        XCTAssertEqual(dev1Restored.activeNames, ["tB": "My Paris"])

        let afterRestore = PrivateChapterNameLedger.merge(dev1, dev1Restored)
        XCTAssertNil(afterRestore.alias(for: "tA"))
        XCTAssertEqual(afterRestore.activeNames, ["tB": "My Paris"])
        XCTAssertEqual(afterRestore, PrivateChapterNameLedger.merge(dev1Restored, dev1))

        // Associativity check across 3 states.
        let assoc1 = PrivateChapterNameLedger.merge(PrivateChapterNameLedger.merge(dev1, dev2), dev1Restored)
        let assoc2 = PrivateChapterNameLedger.merge(dev1, PrivateChapterNameLedger.merge(dev2, dev1Restored))
        XCTAssertEqual(assoc1, assoc2)

        // Exact timestamp tie: restore (`nil`) wins over non-nil alias in both orders.
        var tieAlias = PrivateChapterNameLedger()
        tieAlias.entries["tTie"] = .init(alias: "Competing", updatedAt: at(40))
        var tieRestore = PrivateChapterNameLedger()
        tieRestore.entries["tTie"] = .init(alias: nil, updatedAt: at(40))
        XCTAssertNil(PrivateChapterNameLedger.merge(tieAlias, tieRestore).alias(for: "tTie"))
        XCTAssertNil(PrivateChapterNameLedger.merge(tieRestore, tieAlias).alias(for: "tTie"))

        // Clock-skewed / same-tick local restore still wins LWW merge over synced alias.
        var dev2SkewedRestore = dev1
        XCTAssertTrue(dev2SkewedRestore.restore(tripID: "tA", at: at(8)))
        XCTAssertNil(PrivateChapterNameLedger.merge(dev1, dev2SkewedRestore).alias(for: "tA"))

        // Setting blank or equal-to-real-name restores and removes the active key.
        var sameAsReal = merged
        XCTAssertTrue(sameAsReal.setAlias("  Paris Spring ", for: "tB", realName: "Paris Spring", viewerIsOwner: false, at: at(50)))
        XCTAssertNil(sameAsReal.alias(for: "tB"))
        XCTAssertFalse(sameAsReal.restore(tripID: "never-aliased", at: at(55)))

        // Re-aliasing after restore at a newer timestamp succeeds.
        XCTAssertTrue(afterRestore.merged(with: dev1Restored).alias(for: "tA") == nil)
        var reAliased = afterRestore
        XCTAssertTrue(reAliased.setAlias("Kyoto Again", for: "tA", realName: "Kyoto Autumn", viewerIsOwner: false, at: at(60)))
        XCTAssertEqual(PrivateChapterNameLedger.merge(afterRestore, reAliased).alias(for: "tA"), "Kyoto Again")

        // JSON round-trip preserves ms precision and does not keep old alias string after restore.
        let encoded = try XCTUnwrap(SyncMerger.encodePrivateChapterNames(dev1Restored))
        XCTAssertFalse(encoded.contains("My Kyoto"), "Restored entry must not retain old alias text")
        let decoded = try XCTUnwrap(SyncMerger.decodePrivateChapterNames(encoded))
        XCTAssertEqual(decoded, dev1Restored)
    }

    func testOwnerCannotSetAliasAndResolverAlwaysShowsRealTitleToOwner() {
        var ledger = PrivateChapterNameLedger()
        XCTAssertFalse(ledger.setAlias("Owner Attempt", for: "t1", realName: "Kyoto", viewerIsOwner: true, at: at(10)))
        XCTAssertTrue(ledger.entries.isEmpty)

        XCTAssertTrue(ledger.setAlias("Our Maple Trip", for: "t1", realName: "Kyoto", viewerIsOwner: false, at: at(10)))
        XCTAssertFalse(ledger.restore(tripID: "t1", viewerIsOwner: true, at: at(20)))
        XCTAssertEqual(ledger.alias(for: "t1"), "Our Maple Trip")

        let target = ChapterTitleTarget(tripID: "t1", realTitle: "Kyoto")
        XCTAssertEqual(ChapterDisplayTitleResolver.displayTitle(for: target, viewer: .owner), "Kyoto")
        XCTAssertEqual(ChapterDisplayTitleResolver.displayTitle(for: target, viewer: .partner(ledger)), "Our Maple Trip")
        XCTAssertEqual(ChapterDisplayTitleResolver.realTitleForSharing(target), "Kyoto")

        let unaliased = ChapterTitleTarget(tripID: "t2", realTitle: "Osaka")
        XCTAssertEqual(ChapterDisplayTitleResolver.displayTitle(for: unaliased, viewer: .partner(ledger)), "Osaka")

        XCTAssertTrue(ledger.restore(tripID: "t1", viewerIsOwner: false, at: at(30)))
        XCTAssertEqual(ChapterDisplayTitleResolver.displayTitle(for: target, viewer: .partner(ledger)), "Kyoto")
    }

    func testOwnerGreyLineProvidesBothLocalizedVariantsAndHidesForOwnerOrUnaliased() {
        let named = ChapterDisplayTitleResolver.ownerGreyLine(real: "Kyoto Autumn", ownerDisplayName: "Lin")
        XCTAssertEqual(named, OwnerGreyLine(
            localizationKey: "Named by %@: %@",
            arguments: ["Lin", "Kyoto Autumn"],
            fallbackText: "Named by Lin: Kyoto Autumn"
        ))

        let unnamed = ChapterDisplayTitleResolver.ownerGreyLine(real: "Kyoto Autumn", ownerDisplayName: nil)
        XCTAssertEqual(unnamed, OwnerGreyLine(
            localizationKey: "Shared chapter name: %@",
            arguments: ["Kyoto Autumn"],
            fallbackText: "Shared chapter name: Kyoto Autumn"
        ))
        XCTAssertEqual(ChapterDisplayTitleResolver.ownerGreyLine(real: "Kyoto Autumn", ownerDisplayName: "   "), unnamed)
        XCTAssertNil(ChapterDisplayTitleResolver.ownerGreyLine(real: "   ", ownerDisplayName: "Lin"))

        var ledger = PrivateChapterNameLedger()
        let target = ChapterTitleTarget(tripID: "t1", realTitle: "Kyoto Autumn")
        XCTAssertNil(ChapterDisplayTitleResolver.ownerGreyLine(for: target, viewer: .owner, ownerDisplayName: "Lin"))
        XCTAssertNil(ChapterDisplayTitleResolver.ownerGreyLine(for: target, viewer: .partner(ledger), ownerDisplayName: "Lin"))

        ledger.setAlias("My Autumn", for: "t1", viewerIsOwner: false, at: at(10))
        XCTAssertNil(ChapterDisplayTitleResolver.ownerGreyLine(for: target, viewer: .owner, ownerDisplayName: "Lin"))
        XCTAssertEqual(ChapterDisplayTitleResolver.ownerGreyLine(for: target, viewer: .partner(ledger), ownerDisplayName: "Lin"), named)
    }

    func testSyncMergerMergesPrivateChapterNamesPerTripAndRestoreWins() throws {
        var baseLedger = PrivateChapterNameLedger()
        baseLedger.setAlias("Old Kyoto", for: "t1", viewerIsOwner: false, at: at(10))

        var localLedger = baseLedger
        localLedger.restore(tripID: "t1", at: at(25))

        var serverLedger = baseLedger
        serverLedger.setAlias("My Osaka", for: "t2", viewerIsOwner: false, at: at(20))

        func makeRecord(_ ledger: PrivateChapterNameLedger, stamp: Date) throws -> SyncRecord {
            var rec = SyncRecord(type: .peopleGroup, id: SyncMerger.privateChapterNamesRecordID)
            rec["name"] = .string(SyncMerger.privateChapterNamesDecisionKey)
            rec["memberPersonIDs"] = .string(try XCTUnwrap(SyncMerger.encodePrivateChapterNames(ledger)))
            rec["sortOrder"] = .int(-1)
            rec["ownerAccountID"] = .string(SyncAccountMap.localAlias)
            rec["updatedAt"] = .date(stamp)
            return rec
        }

        let result = SyncMerger.merge(
            base: try makeRecord(baseLedger, stamp: at(10)),
            local: try makeRecord(localLedger, stamp: at(25)),
            server: try makeRecord(serverLedger, stamp: at(20))
        )
        XCTAssertTrue(result.conflictingFields.isEmpty)
        XCTAssertTrue(result.needsUpload)
        let merged = try XCTUnwrap(SyncMerger.decodePrivateChapterNames(result.merged.fields["memberPersonIDs"]?.stringValue))
        XCTAssertNil(merged.alias(for: "t1"), "Restore must win over base alias during merge")
        XCTAssertEqual(merged.alias(for: "t2"), "My Osaka", "Concurrent edit on another trip must survive")
    }

    func testPrivateChapterNamesRecordRestrictedToOwnZoneNeverSharedOrCircle() throws {
        var ledger = PrivateChapterNameLedger()
        ledger.setAlias("Secret Name", for: "t1", viewerIsOwner: false, at: at(10))
        var record = SyncRecord(type: .peopleGroup, id: SyncMerger.privateChapterNamesRecordID)
        record["name"] = .string(SyncMerger.privateChapterNamesDecisionKey)
        record["memberPersonIDs"] = .string(try XCTUnwrap(SyncMerger.encodePrivateChapterNames(ledger)))
        record["sortOrder"] = .int(-1)
        record["ownerAccountID"] = .string(SyncAccountMap.localAlias)
        record["updatedAt"] = .date(at(10))

        let partnerAccounts = SyncAccountMap(currentAccountID: SyncFixtures.partnerAccount, partnerAccountID: SyncFixtures.ownerAccount)
        let ownScope = OwnZoneScope(accounts: partnerAccounts, othersTrips: ["t1"])
        XCTAssertEqual(ownScope.verdict(for: record, lookup: { _ in nil }), .belongs)

        let emptyZone = FakeZoneCopy([])
        let ownRule = PhoneWriteRule(accounts: partnerAccounts, zone: .own(belongs: { ownScope.verdict(for: $0, lookup: { _ in nil }) == .belongs }), libraryWritePolicy: .stage3(isOwner: false))
        let sharedRulePartner = PhoneWriteRule(accounts: partnerAccounts, zone: .shared, libraryWritePolicy: .stage3(isOwner: false))
        let sharedRuleOwner = PhoneWriteRule(accounts: partnerAccounts, zone: .shared, libraryWritePolicy: .stage3(isOwner: true, ownerSharedTripIDs: ["t1"]))
        let circleRule = PhoneWriteRule(accounts: partnerAccounts, zone: .circle(id: "c1", belongs: { _ in true }), libraryWritePolicy: .stage3(isOwner: true))

        XCTAssertTrue(ownRule.maySend(record, in: emptyZone), "Must be allowed in moments-own")
        XCTAssertFalse(sharedRulePartner.maySend(record, in: emptyZone), "Must NEVER enter moments-shared (partner)")
        XCTAssertFalse(sharedRuleOwner.maySend(record, in: emptyZone), "Must NEVER enter moments-shared (owner)")
        XCTAssertFalse(circleRule.maySend(record, in: emptyZone), "Must NEVER enter moments-circle-*")

        let includedShared = SharingScopeResolver.includedKeys(scope: .wholeLibrary, records: [SyncFixtures.trip("t1"), record])
        XCTAssertFalse(includedShared.contains(record.key), "SharingScopeResolver must never include privateChapterNames")
    }

    func testEntryDecodingNormalizesWhitespaceAndSubMsDatesAndRepeatOpsAreNoOps() throws {
        // Whitespace-only alias in raw JSON must decode as nil (never an active blank alias).
        let blankJSON = #"{"entries":{"t1":{"alias":"   \n\t ","updatedAt":1720000010000},"t2":{"alias":"  My Kyoto  ","updatedAt":1720000010000}}}"#
        var decoded = try XCTUnwrap(SyncMerger.decodePrivateChapterNames(blankJSON))
        XCTAssertNil(decoded.entries["t1"]?.alias)
        XCTAssertNil(decoded.alias(for: "t1"))
        XCTAssertEqual(decoded.alias(for: "t2"), "My Kyoto")
        XCTAssertEqual(decoded.activeNames, ["t2": "My Kyoto"])

        // Entry.init normalizes sub-millisecond dates like SyncRecord.normalizedDate.
        let subMs = at(10.0004)
        let entry = PrivateChapterNameLedger.Entry(alias: "  Trimmed  ", updatedAt: subMs)
        XCTAssertEqual(entry.alias, "Trimmed")
        XCTAssertEqual(entry.updatedAt, SyncRecord.normalizedDate(subMs))

        // Repeat restore on an already-restored entry is a no-op even at a later timestamp.
        let beforeRestoreStamp = decoded.entries["t1"]?.updatedAt
        XCTAssertFalse(decoded.restore(tripID: "t1", at: at(30)))
        XCTAssertEqual(decoded.entries["t1"]?.updatedAt, beforeRestoreStamp)

        // Setting the exact same alias at a later timestamp is also a no-op.
        let beforeSetStamp = decoded.entries["t2"]?.updatedAt
        XCTAssertFalse(decoded.setAlias("  My Kyoto ", for: "t2", viewerIsOwner: false, at: at(30)))
        XCTAssertEqual(decoded.entries["t2"]?.updatedAt, beforeSetStamp)

        // restoreAll tombstones all active entries once and is a no-op when repeated.
        XCTAssertTrue(decoded.restoreAll(at: at(40)))
        XCTAssertTrue(decoded.isEmpty)
        XCTAssertNil(decoded.alias(for: "t2"))
        XCTAssertEqual(decoded.entries["t2"]?.updatedAt, at(40))
        XCTAssertFalse(decoded.restoreAll(at: at(50)))
    }

    func testOwnerGreyLineReturnsNilWhenAliasEqualsRealTitle() {
        var ledger = PrivateChapterNameLedger()
        ledger.setAlias("Autumn Trip", for: "t1", viewerIsOwner: false, at: at(10))

        // Owner later renames the chapter to match the partner's alias -> hide duplicate grey line.
        let sameTitle = ChapterTitleTarget(tripID: "t1", realTitle: "Autumn Trip")
        XCTAssertNil(ChapterDisplayTitleResolver.ownerGreyLine(for: sameTitle, viewer: .partner(ledger), ownerDisplayName: "Lin"))
        let paddedSameTitle = ChapterTitleTarget(tripID: "t1", realTitle: "  Autumn Trip  ")
        XCTAssertNil(ChapterDisplayTitleResolver.ownerGreyLine(for: paddedSameTitle, viewer: .partner(ledger), ownerDisplayName: "Lin"))

        // Different real title still shows the owner grey line.
        let diffTitle = ChapterTitleTarget(tripID: "t1", realTitle: "Kyoto Autumn")
        XCTAssertNotNil(ChapterDisplayTitleResolver.ownerGreyLine(for: diffTitle, viewer: .partner(ledger), ownerDisplayName: "Lin"))
    }
}
