import CloudKit
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Unit tests for `SharingLabRemote`'s `daily-circle` commands: flag gating,
/// development-environment enforcement, 5-second undo persistence guarantee,
/// promotion, person bindings, and redacted snapshots. In-memory store and
/// temporary folder only.
@MainActor
final class DailyCircleSharingLabTests: XCTestCase {
    private var container: ModelContainer?
    private var folder: URL?

    override func tearDown() {
        container = nil
        if let folder { try? FileManager.default.removeItem(at: folder) }
        folder = nil
        super.tearDown()
    }

    private func makeRemote(environment: String = "development") throws -> (SharingLabRemote, SharingController, ModelContainer, SharedPreviewFiles) {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let folder = FileManager.default.temporaryDirectory.appending(path: "daily-lab-\(UUID().uuidString)", directoryHint: .isDirectory)
        self.folder = folder
        let sharing = SharingController()
        let previews = SharedPreviewFiles(folder: folder.appending(path: "previews"))
        let remote = SharingLabRemote(
            mailbox: SharingLabMailbox(folder: folder.appending(path: "mailbox")),
            sharing: sharing,
            container: container,
            originals: folder.appending(path: "originals"),
            previews: previews,
            avatars: PersonAvatarFiles(folder: folder.appending(path: "avatars")),
            environment: { environment }
        )
        return (remote, sharing, container, previews)
    }

    private func run(_ remote: SharingLabRemote, _ op: String, _ args: [String: String] = [:]) async throws -> [String: SharingLabValue] {
        try await remote.perform(SharingLabCommand(id: "1", op: op, args: args))
    }

    func testDailyCircleCommandsRequireFlagAndDevelopmentEnvironment() async throws {
        let (remote, _, _, _) = try makeRemote(environment: "development")
        let initial = try await run(remote, "ping")
        XCTAssertEqual(initial["dailyCirclesEnabled"], .bool(true))

        let disabled = try await run(remote, "setDailyCircles", ["enabled": "false"])
        XCTAssertEqual(disabled["dailyCirclesEnabled"], .bool(false))

        let flagGatedCalls: [(String, [String: String])] = [
            ("createCircle", ["id": "c1", "name": "Friends"]),
            ("inviteCircle", ["circle": "c1", "account": "friend@example.invalid"]),
            ("leaveCircle", ["circle": "c1"]),
            ("dissolveCircle", ["circle": "c1"]),
            ("sendDailyMoment", ["id": "m1", "target": "circle:c1", "undoAfterMs": "10"]),
            ("seedDailyReply", ["moment": "m1", "text": "Hi"]),
            ("seedDailyReaction", ["moment": "m1", "liked": "true"]),
            ("promoteDailyMoment", ["moment": "m1", "chapterName": "Chapter"]),
            ("setPersonBinding", ["person": "p1", "target": "partner"]),
        ]
        for (op, args) in flagGatedCalls {
            do {
                _ = try await run(remote, op, args)
                XCTFail("Expected \(op) to refuse when DailyCirclesFlag is off")
            } catch let error as SharingLabError {
                XCTAssertTrue("\(error)".contains("DailyCirclesFlag is off"), "\(op): \(error)")
            }
        }

        let (prodRemote, _, _, _) = try makeRemote(environment: "production")
        _ = try await run(prodRemote, "setDailyCircles", ["enabled": "true"])
        for (op, args) in [
            ("createCircle", ["id": "c1", "name": "Friends"]),
            ("inviteCircle", ["circle": "c1", "account": "friend@example.invalid"]),
            ("leaveCircle", ["circle": "c1"]),
            ("dissolveCircle", ["circle": "c1"]),
            ("sendDailyMoment", ["id": "m1", "target": "circle:c1", "undoAfterMs": "10"]),
            ("inspectOwnZoneBinding", [:]),
        ] {
            do {
                _ = try await run(prodRemote, op, args)
                XCTFail("Expected \(op) to refuse in production")
            } catch let error as SharingLabError {
                XCTAssertTrue("\(error)".contains("development"), "\(op): \(error)")
            }
        }
    }

    func testFiveSecondUndoPersistsZeroDailyMomentsAndZeroPreviews() async throws {
        let (remote, _, container, previews) = try makeRemote(environment: "development")
        let toggled = try await run(remote, "setDailyCircles", ["enabled": "true"])
        XCTAssertEqual(toggled["dailyCirclesEnabled"], .bool(true))

        let undone = try await run(remote, "sendDailyMoment", [
            "id": "lab-undo-1",
            "target": "circle:lab-circle-1",
            "remark": "Undo before send",
            "undoAfterMs": "50",
        ])
        XCTAssertEqual(undone["undone"], .bool(true))
        XCTAssertEqual(undone["sent"], .bool(false))
        if case .array(let moments)? = undone["dailyMoments"] {
            XCTAssertTrue(moments.isEmpty)
        } else {
            XCTFail("Expected dailyMoments array in snapshot")
        }
        let persisted = try ModelContext(container).fetch(FetchDescriptor<DailyMoment>())
        XCTAssertTrue(persisted.isEmpty)
        let previewURL = previews.url(mediaID: SharedPreview.dailyMomentPreviewKey(momentID: "lab-undo-1"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: previewURL.path))
    }

    func testDailyCircleCommandsPromoteBindingsAndRedactedSnapshot() async throws {
        let (remote, _, container, previews) = try makeRemote(environment: "development")
        _ = try await run(remote, "setDailyCircles", ["enabled": "true"])

        let tripsJSON = #"[{"id":"lab-trip-1","name":"Lab Trip 1","photos":1}]"#
        _ = try await run(remote, "seed", ["trips": tripsJSON])
        let afterMemory = try await run(remote, "writeMemory", ["photo": "lab-trip-1-p0", "text": "Synthetic lab memory"])
        guard case .array(let mems)? = afterMemory["memories"],
              case .object(let firstMem)? = mems.first,
              case .string(let memoryID)? = firstMem["id"] else {
            return XCTFail("Expected seeded memory")
        }
        _ = try await run(remote, "writeComment", ["memory": memoryID, "id": "lab-comment-1", "text": "Synthetic comment"])
        _ = try await run(remote, "seedOwnZone", ["photo": "lab-trip-1-p0", "person": "lab-person-1"])
        _ = try await run(remote, "setPersonBinding", ["person": "lab-person-1", "target": "partner", "autoSend": "false"])

        // Insert a received friend-circle DailyMoment + sealed TimeCapsule directly to verify redaction & promotion.
        let context = container.mainContext
        context.insert(DailyCircle(
            id: "lab-circle-1", zoneName: "moments-circle-lab-circle-1", zoneOwnerName: "friend-owner",
            isSharedDatabase: true, name: "SECRET_CIRCLE_NAME", kind: .group, ownerAccountID: "friend-owner",
            memberNamesJSON: #"{"friend-owner":"SECRET_MEMBER_NAME"}"#
        ))
        context.insert(DailyMoment(
            id: "lab-daily-1", circleID: "lab-circle-1", authorAccountID: "friend-owner",
            authorDisplayName: "SECRET_AUTHOR_NAME", captureDate: .now,
            placeName: "Synthetic Harbor", remarkText: "SECRET_REMARK_TEXT", aiPlaceNote: "SECRET_AI_PLACE_NOTE"
        ))
        context.insert(TimeCapsule(
            id: "lab-sealed-1", authorAccountID: MomentsAccount.localID, title: "SECRET_CAPSULE_TITLE",
            text: "SECRET_CAPSULE_TEXT", unlockDayKey: "2029-01-01"
        ))
        context.insert(DailyReply(
            id: "lab-friend-reply-1", dailyMomentID: "lab-daily-1", authorAccountID: "friend-owner",
            authorDisplayName: "SECRET_AUTHOR_NAME", text: "SECRET_FRIEND_REPLY"
        ))
        try context.save()
        let previewURL = previews.url(mediaID: SharedPreview.dailyMomentPreviewKey(momentID: "lab-daily-1"))
        try FileManager.default.createDirectory(at: previewURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try SharingLabRemote.writeImage(to: previewURL, hue: 0.4)

        let afterReply = try await run(remote, "seedDailyReply", ["moment": "lab-daily-1", "id": "lab-reply-1", "text": "OWN_DAILY_REPLY_TEXT"])
        let prePromoteJSON = String(decoding: try JSONEncoder().encode(afterReply), as: UTF8.self)
        XCTAssertFalse(prePromoteJSON.contains("OWN_DAILY_REPLY_TEXT"), "dailyReplies must not expose reply text")

        _ = try await run(remote, "seedDailyReaction", ["moment": "lab-daily-1", "liked": "true"])
        let promoted = try await run(remote, "promoteDailyMoment", [
            "moment": "lab-daily-1",
            "chapterName": "Lab Promoted Chapter",
            "allowOthers": "true",
        ])
        guard case .string(let promotedTripID)? = promoted["promotedTripID"], !promotedTripID.isEmpty,
              case .string(let promotedMediaID)? = promoted["promotedMediaID"], !promotedMediaID.isEmpty else {
            return XCTFail("Expected promotedTripID and promotedMediaID")
        }
        XCTAssertEqual(promoted["createdNewChapter"], .bool(true))
        XCTAssertEqual(promoted["commentCount"], .int(1))
        XCTAssertEqual(promoted["faceObservationCount"], .int(1))
        XCTAssertEqual(promoted["mediaItemCount"], .int(2))

        if case .array(let groups)? = promoted["peopleGroups"] {
            let groupIDs: [String] = groups.compactMap {
                guard case .object(let obj) = $0, case .string(let id)? = obj["id"] else { return nil }
                return id
            }
            XCTAssertFalse(groupIDs.contains(CrossDeviceSyncKeys.personRecipientBindingsRecordID))
        }
        if case .array(let bindings)? = promoted["personBindings"],
           case .object(let firstBinding)? = bindings.first {
            XCTAssertEqual(firstBinding["personID"], .string("lab-person-1"))
            XCTAssertEqual(firstBinding["target"], .string("partner"))
            XCTAssertEqual(firstBinding["autoSend"], .bool(false))
        } else {
            XCTFail("Expected personBindings in snapshot")
        }

        let encoded = try JSONEncoder().encode(promoted)
        let rawJSON = String(decoding: encoded, as: UTF8.self)
        for secret in [
            "SECRET_CIRCLE_NAME", "SECRET_MEMBER_NAME", "SECRET_AUTHOR_NAME",
            "SECRET_REMARK_TEXT", "SECRET_AI_PLACE_NOTE", "SECRET_FRIEND_REPLY",
            "SECRET_CAPSULE_TITLE", "SECRET_CAPSULE_TEXT",
            "\"remarkText\"", "\"memberNamesJSON\"", "\"aiPlaceNote\"",
        ] {
            XCTAssertFalse(rawJSON.contains(secret), "Snapshot exposed forbidden content: \(secret)")
        }
    }

    func testInspectOwnZoneBindingRecordHandlesEncryptedValuesAndCatchesLeaks() throws {
        let bindings = try PersonRecipientBindings().setting(
            .partner,
            autoSend: false,
            for: "lab-person-1",
            relation: .kind(.partner),
            updatedAt: Date(timeIntervalSince1970: 1_750_000_000)
        )
        let payload = try XCTUnwrap(bindings.encodeJSONString())
        let syncRecord = SyncModelCoding.syncedDecisionRecord(
            key: CrossDeviceSyncKeys.personRecipientBindingsKey,
            payload: payload,
            updatedAt: Date(timeIntervalSince1970: 1_750_000_000)
        )
        var ownRecord = syncRecord
        ownRecord.set(SyncSchema.idField, syncRecord.id)
        ownRecord.set(SyncSchema.formatField, SyncFormat.current)
        let key = Data(repeating: 0x5A, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let keyedName = OwnZoneRecordName.make(type: .peopleGroup, wireID: syncRecord.id, key: key)
        let encryptedCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: ownRecord,
            space: .own,
            recordName: keyedName,
            zoneID: ownZoneID,
            systemFields: nil,
            assetFile: { _ in nil }
        ))

        // CloudKit's CKRecord.allKeys() includes encryptedValues keys; inspection must not treat them as plaintext.
        XCTAssertEqual(encryptedCK.allKeys().count, 7)
        let clean = SharingController.inspectOwnZoneBindingRecord(encryptedCK)
        XCTAssertTrue(clean.presentInOwnZone)
        XCTAssertTrue(clean.isKeyedRecordName)
        XCTAssertEqual(clean.recordType, "OwnPeopleGroup")
        XCTAssertEqual(clean.plaintextFields, [])
        XCTAssertEqual(clean.encryptedFieldCount, 7)
        XCTAssertFalse(clean.presentInSharedOrCircle)

        // An unkeyed sibling copy in moments-own must fail isKeyedRecordName.
        let withUnkeyedSibling = SharingController.inspectOwnZoneBindingRecord(
            encryptedCK,
            hasUnkeyedCopyInOwnZone: true
        )
        XCTAssertFalse(withUnkeyedSibling.isKeyedRecordName)

        // Moving an encrypted key to plaintext or adding an extra plaintext key must surface in plaintextFields.
        encryptedCK.encryptedValues["name"] = nil
        encryptedCK["name"] = "plaintext-leak" as NSString
        encryptedCK["extraPlain"] = "leak" as NSString
        let leakedPlain = SharingController.inspectOwnZoneBindingRecord(encryptedCK)
        XCTAssertEqual(leakedPlain.plaintextFields, ["extraPlain", "name"])
        XCTAssertEqual(leakedPlain.encryptedFieldCount, 6)

        // An unkeyed record name must fail isKeyedRecordName immediately.
        let plainName = SyncRecordName.make(type: .peopleGroup, id: syncRecord.id)
        let unkeyedCK = try XCTUnwrap(CloudKitRecordCoding.ckRecord(
            from: ownRecord,
            space: .own,
            recordName: plainName,
            zoneID: ownZoneID,
            systemFields: nil,
            assetFile: { _ in nil }
        ))
        let unkeyedResult = SharingController.inspectOwnZoneBindingRecord(unkeyedCK)
        XCTAssertTrue(unkeyedResult.presentInOwnZone)
        XCTAssertFalse(unkeyedResult.isKeyedRecordName)
        XCTAssertEqual(unkeyedResult.plaintextFields, [])
    }
}
