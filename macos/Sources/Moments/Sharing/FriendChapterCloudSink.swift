// high-risk: sharing: sends to a chapter shared with friends in iCloud
import CloudKit
import Foundation
import MomentsCore
import os

extension FriendChapterZone {
    /// The only place that names the zone for CloudKit
    /// (`tests/test_friend_chapter_flag.py`).
    var cloudID: CKRecordZone.ID { CKRecordZone.ID(zoneName: zoneName, ownerName: cloudOwnerName) }
}

/// The iCloud side of `FriendSender`. Not used by either app yet.
struct FriendChapterCloudSink: FriendChapterSink {
    /// The file of a picture that was prepared for sending.
    typealias PictureFile = (SyncAssetRef) -> URL?

    private let database: CKDatabase
    private let zoneID: CKRecordZone.ID
    private let account: String
    private let pictureFile: PictureFile

    init(container: CKContainer, zone: FriendChapterZone, account: String, pictureFile: @escaping PictureFile) {
        database = zone.database == .privateDatabase ? container.privateCloudDatabase : container.sharedCloudDatabase
        zoneID = zone.cloudID
        self.account = account
        self.pictureFile = pictureFile
    }

    struct Request {
        var saves: [CKRecord]
        var deletes: [CKRecord.ID] = []
    }

    func request(_ saves: [FriendSave], deleting names: [String]) throws -> Request {
        #if os(iOS)
        try Self.checkPhone([], deleting: names, in: zoneID, account: account)
        #endif
        let records = try Self.records(saves, in: zoneID, account: account, pictureFile: pictureFile)
        let zoneID = records.first?.recordID.zoneID ?? zoneID
        let request = Request(saves: records, deletes: names.map { CKRecord.ID(recordName: $0, zoneID: zoneID) })
        try Self.checkOneZone(request.saves.map(\.recordID) + request.deletes)
        return request
    }

    /// CloudKit makes two requests of one that spells the zone's owner in two
    /// ways, takes one half without the other and still calls the whole a
    /// success (measured 12-30). Then somebody could get in without their
    /// record, or stay in with a closed one.
    nonisolated static func checkOneZone(_ ids: [CKRecord.ID]) throws {
        guard Set(ids.map(\.zoneID)).count < 2 else { throw FriendSendTrouble.other("zone spelling") }
    }

    /// Compiled in both apps, asked only on the iPhone.
    nonisolated static func checkPhone(
        _ saves: [FriendSave], deleting names: [String], in zoneID: CKRecordZone.ID, account: String
    ) throws {
        let isStarter = [account, CKCurrentUserDefaultName].contains(zoneID.ownerName)
        guard FriendPhoneRule.mayDelete(names, isStarter: isStarter), saves.allSatisfy({ (save: FriendSave) -> Bool in
            FriendPhoneRule.maySave(save, account: account, zoneName: zoneID.zoneName, isStarter: isStarter)
        }) else { throw FriendSendTrouble.other("not on iPhone") }
    }

    nonisolated static func records(
        _ saves: [FriendSave], in zoneID: CKRecordZone.ID, account: String, pictureFile: PictureFile
    ) throws -> [CKRecord] {
        #if os(iOS)
        try checkPhone(saves, deleting: [], in: zoneID, account: account)
        #endif
        // New records take the spelling of the old versions (`checkOneZone`).
        let zoneID = saves.lazy.compactMap { save in
            save.systemFields.flatMap(CloudKitRecordCoding.decodeSystemFields)?.recordID.zoneID
        }.first { CloudKitRecordCoding.matchesZone($0, zoneID, currentAccountID: account) } ?? zoneID
        return try saves.map { save in
            let record: CKRecord
            if let old = save.systemFields {
                guard let decoded = CloudKitRecordCoding.decodeSystemFields(old), decoded.recordType == save.type,
                      decoded.recordID.recordName == save.name,
                      CloudKitRecordCoding.matchesZone(decoded.recordID.zoneID, zoneID, currentAccountID: account)
                else { throw FriendSendTrouble.other("old version") }
                record = decoded
            } else {
                record = CKRecord(recordType: save.type, recordID: CKRecord.ID(recordName: save.name, zoneID: zoneID))
            }
            for (field, value) in save.fields {
                switch value {
                case .string(let text), .reference(let text): record[field] = text
                case .asset(let picture):
                    guard let file = pictureFile(picture), FileManager.default.isReadableFile(atPath: file.path) else {
                        throw FriendSendTrouble.ownFiles
                    }
                    record[field] = CKAsset(fileURL: file)
                default: throw FriendSendTrouble.other("field kind")
                }
            }
            return record
        }
    }

    func send(_ request: Request) async -> FriendAnswer {
        let names = (request.saves.map(\.recordID) + request.deletes).map(\.recordName)
        let results = OSAllocatedUnfairLock<[String: FriendAnswer.Record]>(initialState: [:])
        let operation = CKModifyRecordsOperation(recordsToSave: request.saves, recordIDsToDelete: request.deletes)
        operation.savePolicy = .ifServerRecordUnchanged
        operation.isAtomic = true
        let configuration = CKOperation.Configuration()
        configuration.qualityOfService = .userInitiated
        configuration.timeoutIntervalForRequest = 60
        // 60 pictures took 330 s on a home network (12-30).
        configuration.timeoutIntervalForResource = 1200
        operation.configuration = configuration
        operation.perRecordSaveBlock = { (id: CKRecord.ID, result: Result<CKRecord, any Error>) in
            let record: FriendAnswer.Record = switch result {
            case .success: .saved
            case .failure(let error): .refused(Self.trouble(of: error))
            }
            results.withLock { $0[id.recordName] = record }
        }
        operation.perRecordDeleteBlock = { (id: CKRecord.ID, result: Result<Void, any Error>) in
            let record: FriendAnswer.Record = switch result {
            case .success: .saved
            case .failure(let error): .refused(Self.trouble(of: error))
            }
            results.withLock { $0[id.recordName] = record }
        }
        let database = database
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<FriendAnswer, Never>) in
                operation.modifyRecordsResultBlock = { (result: Result<Void, any Error>) in
                    var whole: (any Error)?
                    if case .failure(let error) = result { whole = error }
                    continuation.resume(returning: Self.answer(results.withLock { $0 }, whole: whole, names: names))
                }
                database.add(operation)
            }
        } onCancel: {
            operation.cancel()
        }
    }

    /// Puts together what came for each record and what the whole request
    /// said. The whole may name records too; its own error counts for a
    /// record only if there was just one.
    nonisolated static func answer(
        _ records: [String: FriendAnswer.Record], whole: (any Error)?, names: [String]
    ) -> FriendAnswer {
        var records = records
        guard let whole else { return FriendAnswer(records: records, whole: nil) }
        for (id, error) in (whole as? CKError)?.partialErrorsByItemID ?? [:] {
            guard let name = (id as? CKRecord.ID)?.recordName, records[name] == nil else { continue }
            records[name] = .refused(trouble(of: error))
        }
        let trouble = trouble(of: whole)
        if names.count == 1, records[names[0]] == nil { records[names[0]] = .refused(trouble) }
        return FriendAnswer(records: records, whole: trouble)
    }

    nonisolated static func trouble(of error: any Error) -> FriendSendTrouble {
        if error is CancellationError { return .stopped }
        guard let error = error as? CKError else { return .other(FriendErrorLog.text(for: error)) }
        switch error.code {
        case .serverRecordChanged: return .conflict
        case .unknownItem: return .gone
        case .batchRequestFailed: return .together
        case .zoneNotFound, .userDeletedZone, .permissionFailure: return .noAccess
        case .quotaExceeded: return .storageFull
        case .limitExceeded: return .tooLarge
        case .notAuthenticated, .accountTemporarilyUnavailable: return .wrongAccount
        case .operationCancelled: return .stopped
        default: break
        }
        if case .wait(let seconds) = ZoneDirectRead.failure(of: error) { return .wait(seconds: seconds) }
        return .other(FriendErrorLog.text(for: error))
    }
}
