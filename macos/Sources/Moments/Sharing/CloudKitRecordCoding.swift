// high-risk: sharing: how a synced record is written to and read from CloudKit
import CloudKit
import Foundation
import MomentsCore

/// `SyncRecord` <-> `CKRecord`. Only fields `SyncSchema` lists are written;
/// a field that became nil is cleared on the server too. References are
/// stored as plain ID strings (the sync layer repairs links itself), and a
/// preview travels as a `CKAsset` file. Besides them a record carries the
/// Moments ID field and its sync format (``SyncSchema/formatField``); a
/// zone's device list travels as its own record type
/// (``SyncSchema/deviceRecordType``).
enum CloudKitRecordCoding {
    /// Builds the record to save. `systemFields` is the server's archived
    /// bookkeeping from the last save or fetch, so the save quotes the change
    /// tag CloudKit expects; without it the record is new.
    static func ckRecord(
        from record: SyncRecord,
        recordName: String,
        zoneID: CKRecordZone.ID,
        systemFields: Data?,
        assetFile: (SyncAssetRef) -> URL?
    ) -> CKRecord {
        let ckRecord = systemFields.flatMap(decodeSystemFields)
            ?? CKRecord(recordType: record.type.rawValue, recordID: CKRecord.ID(recordName: recordName, zoneID: zoneID))
        for field in record.type.spec.fields {
            ckRecord[field.name] = value(record.fields[field.name], assetFile: assetFile)
        }
        ckRecord[SyncSchema.idField] = record.fields[SyncSchema.idField]?.stringValue as NSString?
        // Only a record that says its format writes one: a save without it
        // must not clear the format another device stamped.
        if let format = record.fields[SyncSchema.formatField]?.intValue {
            ckRecord[SyncSchema.formatField] = NSNumber(value: Int64(format))
        }
        return ckRecord
    }

    /// This device's entry in a zone's device list, to save.
    static func ckRecord(device: SyncDeviceRegistration, zoneID: CKRecordZone.ID, systemFields: Data?) -> CKRecord {
        let ckRecord = systemFields.flatMap(decodeSystemFields)
            ?? CKRecord(recordType: SyncSchema.deviceRecordType, recordID: CKRecord.ID(recordName: device.recordName, zoneID: zoneID))
        for (name, value) in device.fields {
            ckRecord[name] = self.value(value, assetFile: { (_: SyncAssetRef) -> URL? in nil })
        }
        return ckRecord
    }

    /// A fetched entry of a zone's device list, as
    /// `SyncDeviceRegistry.fetchedDevice` takes it; nil for any other type.
    /// The server's save date stands for when the device was last seen.
    static func device(from ckRecord: CKRecord) -> (recordName: String, fields: [String: SyncValue], systemFields: Data, modifiedAt: Date?)? {
        guard ckRecord.recordType == SyncSchema.deviceRecordType else { return nil }
        let fields: [String: SyncValue] = values(of: ckRecord, specs: SyncSchema.deviceFields, storeAsset: { (_: URL) -> SyncAssetRef? in nil })
        return (ckRecord.recordID.recordName, fields, encodeSystemFields(ckRecord), ckRecord.modificationDate)
    }

    private static func value(_ value: SyncValue?, assetFile: (SyncAssetRef) -> URL?) -> CKRecordValue? {
        guard let value else { return nil }
        switch value {
        case .string(let string), .reference(let string): return string as NSString
        case .int(let int): return NSNumber(value: Int64(int))
        case .double(let double): return NSNumber(value: double)
        case .bool(let bool): return NSNumber(value: bool)
        case .date(let date): return date as NSDate
        case .data(let data): return data as NSData
        case .asset(let asset): return assetFile(asset).map { CKAsset(fileURL: $0) }
        }
    }

    /// The sync format a fetched record was written in (1 when it says
    /// none), read before anything of it is decoded or stored.
    static func format(of ckRecord: CKRecord) -> Int {
        (ckRecord[SyncSchema.formatField] as? NSNumber)?.intValue ?? 1
    }

    /// Reads a fetched record. Unknown record types return nil; unknown or
    /// mistyped fields are dropped. A preview's file is handed to
    /// `storeAsset`, which returns its checksum and size.
    static func syncRecord(from ckRecord: CKRecord, storeAsset: (URL) -> SyncAssetRef?) -> SyncRecord? {
        guard let type = SyncRecordType(rawValue: ckRecord.recordType) else { return nil }
        var record = SyncRecord(type: type, id: ckRecord.recordID.recordName)
        record.fields = values(of: ckRecord, specs: type.spec.fields, storeAsset: storeAsset)
        if let id = ckRecord[SyncSchema.idField] as? String {
            record.fields[SyncSchema.idField] = .string(id)
        }
        if let format = ckRecord[SyncSchema.formatField] as? NSNumber {
            record.fields[SyncSchema.formatField] = .int(format.intValue)
        }
        return record
    }

    /// The listed fields of a fetched record that have the listed kind.
    private static func values(of ckRecord: CKRecord, specs: [SyncFieldSpec], storeAsset: (URL) -> SyncAssetRef?) -> [String: SyncValue] {
        var fields: [String: SyncValue] = [:]
        for field in specs {
            guard let raw = ckRecord[field.name] else { continue }
            switch field.kind {
            case .string: if let string = raw as? String { fields[field.name] = .string(string) }
            case .reference: if let string = raw as? String { fields[field.name] = .reference(string) }
            case .int: if let number = raw as? NSNumber { fields[field.name] = .int(number.intValue) }
            case .double: if let number = raw as? NSNumber { fields[field.name] = .double(number.doubleValue) }
            case .bool: if let number = raw as? NSNumber { fields[field.name] = .bool(number.boolValue) }
            case .date: if let date = raw as? Date { fields[field.name] = .date(date) }
            case .data: if let data = raw as? Data { fields[field.name] = .data(data) }
            case .asset:
                if let asset = raw as? CKAsset, let url = asset.fileURL, let ref = storeAsset(url) {
                    fields[field.name] = .asset(ref)
                }
            }
        }
        return fields
    }

    static func encodeSystemFields(_ record: CKRecord) -> Data {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return coder.encodedData
    }

    static func decodeSystemFields(_ data: Data) -> CKRecord? {
        guard let coder = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        coder.requiresSecureCoding = true
        defer { coder.finishDecoding() }
        return CKRecord(coder: coder)
    }
}
