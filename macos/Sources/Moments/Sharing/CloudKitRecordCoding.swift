// high-risk: sharing: how a synced record is written to and read from CloudKit
import CloudKit
import Foundation
import MomentsCore

/// `SyncRecord` <-> `CKRecord`. Only fields `SyncSchema` lists are written;
/// a field that became nil is cleared on the server too. References are
/// stored as plain ID strings (the sync layer repairs links itself), and a
/// preview travels as a `CKAsset` file. Besides them a record carries the
/// Moments ID field and its sync format (``SyncSchema/formatField``), and in
/// the own zone whom words rest on (``SyncSchema/restsOnField``); a
/// zone's device list travels as its own record type
/// (``SyncSchema/deviceRecordType``).
enum CloudKitRecordCoding {
    /// Explicit L5 allowlist for `.circle` zones (`moments-circle-*`), kept
    /// independently at the CloudKit coding boundary so non-daily library,
    /// photo, memory, comment, preview, place, tag and people/face types can
    /// never be encoded into or decoded from a `.circle` zone.
    static let circleAllowedTypes: Set<SyncRecordType> = [
        .circleMeta,
        .dailyMoment,
        .dailyReply,
        .dailyReaction
    ]

    /// Outbound L5 hard gate:
    /// - `type` must be permitted in `space` (`SyncWireNames.isPermitted`).
    /// - When `space == .circle`, `type` must be in ``circleAllowedTypes`` and
    ///   `zoneID.zoneName` must be a valid circle zone (`moments-circle-<id>`).
    /// - When `space != .circle`, `zoneID.zoneName` must never carry the
    ///   `moments-circle-` prefix, preventing mis-tagged `.shared`/`.own`
    ///   writes from leaking into a circle zone.
    static func canEncode(_ type: SyncRecordType, in space: SyncSpace, zoneID: CKRecordZone.ID) -> Bool {
        guard SyncWireNames.isPermitted(type, in: space) else { return false }
        if space == .circle {
            return circleAllowedTypes.contains(type)
                && CircleZoneDiscovery.circleID(fromZoneName: zoneID.zoneName) != nil
        }
        return !SyncWireNames.isCircleZoneName(zoneID.zoneName)
    }

    /// Inbound L5 hard gate:
    /// - `type` must be permitted in `expectedSpace` (`SyncWireNames.isPermitted`).
    /// - When `expectedSpace == .circle`, `type` must be in ``circleAllowedTypes``
    ///   and `ckRecord.recordID.zoneID.zoneName` must be a valid circle zone.
    /// - When `expectedSpace != .circle`, `ckRecord.recordID.zoneID.zoneName`
    ///   must never carry the `moments-circle-` prefix (including malformed
    ///   names such as `moments-circle-`), symmetric with ``canEncode(_:in:zoneID:)``.
    static func canDecode(_ type: SyncRecordType, from ckRecord: CKRecord, expectedSpace: SyncSpace) -> Bool {
        guard SyncWireNames.isPermitted(type, in: expectedSpace) else { return false }
        let zoneName = ckRecord.recordID.zoneID.zoneName
        if expectedSpace == .circle {
            return circleAllowedTypes.contains(type)
                && CircleZoneDiscovery.circleID(fromZoneName: zoneName) != nil
        }
        return !SyncWireNames.isCircleZoneName(zoneName)
    }

    /// Whether archived `systemFields`' zone matches the target `zoneID`.
    /// Requires exact `zoneName` equality and exact `ownerName` equality,
    /// except that when `currentAccountID` is provided, the current user's
    /// real record name and `CKCurrentUserDefaultName` are normalized to the
    /// same owner while other owners remain strictly isolated.
    private static func matchesZone(
        _ lhs: CKRecordZone.ID,
        _ rhs: CKRecordZone.ID,
        currentAccountID: String? = nil
    ) -> Bool {
        guard lhs.zoneName == rhs.zoneName else { return false }
        if lhs.ownerName == rhs.ownerName { return true }
        guard let currentAccountID,
              !currentAccountID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        let lhsNormalized = (lhs.ownerName == currentAccountID) ? CKCurrentUserDefaultName : lhs.ownerName
        let rhsNormalized = (rhs.ownerName == currentAccountID) ? CKCurrentUserDefaultName : rhs.ownerName
        return lhsNormalized == rhsNormalized
    }

    /// Builds the record to save for `space`. Returns nil whenever the L5 hard
    /// gate blocks `(record.type, space, zoneID)` — private-only types can
    /// never be instantiated for `.shared`, and non-daily types can never be
    /// instantiated for `.circle` or any `moments-circle-*` zone.
    /// For `.own` and `.ownPreviews`, every field listed in
    /// `SyncWireNames.encryptedFields` (including `mid` and `fmt`) is written
    /// into `ckRecord.encryptedValues`; `.asset` fields travel as `CKAsset`.
    /// `systemFields` is the server's archived bookkeeping from the last save
    /// or fetch, so the save quotes the change tag CloudKit expects (reused
    /// only when both its record type and zone ID match the target).
    static func ckRecord(
        from record: SyncRecord,
        space: SyncSpace,
        recordName: String,
        zoneID: CKRecordZone.ID,
        systemFields: Data?,
        currentAccountID: String? = nil,
        assetFileByField: (String, SyncAssetRef) -> URL?
    ) -> CKRecord? {
        guard canEncode(record.type, in: space, zoneID: zoneID),
              let wireType = SyncWireNames.recordTypeName(record.type, in: space) else { return nil }
        let ckRecord: CKRecord
        let reusedSystemFields: Bool
        if let decoded = systemFields.flatMap(decodeSystemFields),
           decoded.recordType == wireType,
           matchesZone(decoded.recordID.zoneID, zoneID, currentAccountID: currentAccountID) {
            ckRecord = decoded
            reusedSystemFields = true
        } else {
            ckRecord = CKRecord(recordType: wireType, recordID: CKRecord.ID(recordName: recordName, zoneID: zoneID))
            reusedSystemFields = false
        }
        let encrypted = SyncWireNames.encryptedFields(record.type, in: space)
        for field in record.type.spec.fields {
            if field.kind == .asset && field.merge == .immutable {
                if reusedSystemFields {
                    // Existing server record: never write `.immutable` assets on update
                    // so local cache eviction + metadata edits (e.g. transcript) cannot
                    // clear the server CKAsset or re-upload audio bytes.
                    continue
                }
                guard case .asset(let ref)? = record.fields[field.name],
                      let url = assetFileByField(field.name, ref),
                      isUploadableImmutableAssetFile(url, expectedRef: ref, for: record.type) else {
                    return nil
                }
                write(CKAsset(fileURL: url), forKey: field.name, encrypted: encrypted.contains(field.name), to: ckRecord)
                continue
            }
            let encoded = value(record.fields[field.name], assetFile: { assetFileByField(field.name, $0) })
            write(encoded, forKey: field.name, encrypted: encrypted.contains(field.name), to: ckRecord)
        }
        let midValue = record.fields[SyncSchema.idField]?.stringValue as NSString?
        write(midValue, forKey: SyncSchema.idField, encrypted: encrypted.contains(SyncSchema.idField), to: ckRecord)
        // Only a record that says its format writes one: a save without it
        // must not clear the format another device stamped.
        if let format = record.fields[SyncSchema.formatField]?.intValue {
            write(NSNumber(value: Int64(format)), forKey: SyncSchema.formatField, encrypted: encrypted.contains(SyncSchema.formatField), to: ckRecord)
        }
        // So does whom the words rest on, in the own zone alone.
        if SyncWireNames.hasRestsOn(record.type, in: space), let restsOn = record.string(SyncSchema.restsOnField) {
            write(restsOn as NSString, forKey: SyncSchema.restsOnField, encrypted: true, to: ckRecord)
        }
        return ckRecord
    }

    static func ckRecord(
        from record: SyncRecord,
        space: SyncSpace,
        recordName: String,
        zoneID: CKRecordZone.ID,
        systemFields: Data?,
        currentAccountID: String? = nil,
        assetFile: (SyncAssetRef) -> URL?
    ) -> CKRecord? {
        ckRecord(
            from: record,
            space: space,
            recordName: recordName,
            zoneID: zoneID,
            systemFields: systemFields,
            currentAccountID: currentAccountID,
            assetFileByField: { _, asset in assetFile(asset) }
        )
    }

    /// Convenience overload for `.shared` callers and legacy tests.
    static func ckRecord(
        from record: SyncRecord,
        recordName: String,
        zoneID: CKRecordZone.ID,
        systemFields: Data?,
        assetFile: (SyncAssetRef) -> URL?
    ) -> CKRecord {
        guard let built = ckRecord(
            from: record,
            space: .shared,
            recordName: recordName,
            zoneID: zoneID,
            systemFields: systemFields,
            assetFile: assetFile
        ) else {
            preconditionFailure("Could not encode \(record.type.rawValue) for SyncSpace.shared (space gate or missing immutable asset)")
        }
        return built
    }

    /// This device's entry in a zone's device list, to save.
    static func ckRecord(
        device: SyncDeviceRegistration,
        zoneID: CKRecordZone.ID,
        systemFields: Data?,
        currentAccountID: String? = nil
    ) -> CKRecord {
        let ckRecord: CKRecord
        if let decoded = systemFields.flatMap(decodeSystemFields),
           decoded.recordType == SyncSchema.deviceRecordType,
           matchesZone(decoded.recordID.zoneID, zoneID, currentAccountID: currentAccountID) {
            ckRecord = decoded
        } else {
            ckRecord = CKRecord(recordType: SyncSchema.deviceRecordType, recordID: CKRecord.ID(recordName: device.recordName, zoneID: zoneID))
        }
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
        let fields: [String: SyncValue] = values(
            of: ckRecord,
            specs: SyncSchema.deviceFields,
            encrypted: [],
            storeAsset: { (_: String, _: URL) -> SyncAssetRef? in nil }
        )
        return (ckRecord.recordID.recordName, fields, encodeSystemFields(ckRecord), ckRecord.modificationDate)
    }

    private static func isUploadableImmutableAssetFile(
        _ url: URL,
        expectedRef: SyncAssetRef,
        for type: SyncRecordType
    ) -> Bool {
        guard url.isFileURL else { return false }
        let resolved = url.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize,
              size > 0,
              size == expectedRef.byteCount else {
            return false
        }
        if type == .voiceMemory {
            guard VoiceMemoryRules.isValidByteCount(size),
                  VoiceMemoryRules.isValidSHA256Hex(expectedRef.sha256),
                  let data = try? Data(contentsOf: resolved, options: [.mappedIfSafe]),
                  data.count == expectedRef.byteCount,
                  SharedPreview.sha256(data) == expectedRef.sha256 else {
                return false
            }
        }
        return true
    }

    private static func write(_ value: CKRecordValue?, forKey key: String, encrypted: Bool, to ckRecord: CKRecord) {
        if encrypted {
            ckRecord.encryptedValues[key] = value
        } else {
            ckRecord[key] = value
        }
    }

    private static func readRaw(forKey key: String, encrypted: Bool, from ckRecord: CKRecord) -> Any? {
        encrypted ? ckRecord.encryptedValues[key] : ckRecord[key]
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

    /// Reads a string field from `ckRecord`, checking `encryptedValues` when
    /// `space` encrypts that field for `type`. Returns nil whenever the L5
    /// hard gate blocks `(type, ckRecord, space)`.
    static func stringField(_ name: String, in ckRecord: CKRecord, type: SyncRecordType, space: SyncSpace) -> String? {
        guard canDecode(type, from: ckRecord, expectedSpace: space) else { return nil }
        let encrypted = SyncWireNames.encryptedFields(type, in: space).contains(name)
        return readRaw(forKey: name, encrypted: encrypted, from: ckRecord) as? String
    }

    /// The sync format a fetched record was written in (1 when it says
    /// none), read before anything of it is decoded or stored. Checks both
    /// plaintext (`shared`) and encrypted (`own` / `ownPreviews`) values.
    static func format(of ckRecord: CKRecord) -> Int {
        if let number = ckRecord[SyncSchema.formatField] as? NSNumber {
            return number.intValue
        }
        if let number = ckRecord.encryptedValues[SyncSchema.formatField] as? NSNumber {
            return number.intValue
        }
        return 1
    }

    /// Reads a fetched record for `expectedSpace`. Unknown record types,
    /// records from another space, or non-daily types in a `.circle` zone
    /// return nil before `storeAsset` is invoked; unknown or mistyped fields
    /// are dropped. An asset's file is handed to `storeAsset` with the decoded
    /// `SyncRecordType` and Moments record ID, returning its checksum and size.
    static func syncRecord(
        from ckRecord: CKRecord,
        expectedSpace: SyncSpace,
        storeAssetByField: (URL, SyncRecordType, String, String) -> SyncAssetRef?
    ) -> SyncRecord? {
        guard let type = SyncWireNames.decode(recordTypeName: ckRecord.recordType, in: expectedSpace),
              canDecode(type, from: ckRecord, expectedSpace: expectedSpace) else { return nil }
        let encrypted = SyncWireNames.encryptedFields(type, in: expectedSpace)
        let explicitID = readRaw(forKey: SyncSchema.idField, encrypted: encrypted.contains(SyncSchema.idField), from: ckRecord) as? String
        let resolvedRecordID = explicitID
            ?? SyncRecordName.id(fromPlain: ckRecord.recordID.recordName, type: type)
            ?? ckRecord.recordID.recordName
        var record = SyncRecord(type: type, id: ckRecord.recordID.recordName)
        record.fields = values(
            of: ckRecord,
            specs: type.spec.fields,
            encrypted: encrypted,
            storeAsset: { fieldName, url in storeAssetByField(url, type, resolvedRecordID, fieldName) }
        )
        if let explicitID {
            record.fields[SyncSchema.idField] = .string(explicitID)
        }
        if let format = readRaw(forKey: SyncSchema.formatField, encrypted: encrypted.contains(SyncSchema.formatField), from: ckRecord) as? NSNumber {
            record.fields[SyncSchema.formatField] = .int(format.intValue)
        }
        if SyncWireNames.hasRestsOn(type, in: expectedSpace),
           let restsOn = readRaw(forKey: SyncSchema.restsOnField, encrypted: true, from: ckRecord) as? String {
            record.fields[SyncSchema.restsOnField] = .string(restsOn)
        }
        return record
    }

    static func syncRecord(
        from ckRecord: CKRecord,
        expectedSpace: SyncSpace,
        storeAsset: (URL, SyncRecordType, String) -> SyncAssetRef?
    ) -> SyncRecord? {
        syncRecord(
            from: ckRecord,
            expectedSpace: expectedSpace,
            storeAssetByField: { url, type, recordID, _ in storeAsset(url, type, recordID) }
        )
    }

    /// Convenience overload for `.shared` callers and legacy tests.
    static func syncRecord(from ckRecord: CKRecord, storeAsset: (URL) -> SyncAssetRef?) -> SyncRecord? {
        syncRecord(from: ckRecord, expectedSpace: .shared, storeAsset: { url, _, _ in storeAsset(url) })
    }

    /// The listed fields of a fetched record that have the listed kind.
    private static func values(
        of ckRecord: CKRecord,
        specs: [SyncFieldSpec],
        encrypted: Set<String>,
        storeAsset: (String, URL) -> SyncAssetRef?
    ) -> [String: SyncValue] {
        var fields: [String: SyncValue] = [:]
        for field in specs {
            guard let raw = readRaw(forKey: field.name, encrypted: encrypted.contains(field.name), from: ckRecord) else { continue }
            switch field.kind {
            case .string: if let string = raw as? String { fields[field.name] = .string(string) }
            case .reference: if let string = raw as? String { fields[field.name] = .reference(string) }
            case .int: if let number = raw as? NSNumber { fields[field.name] = .int(number.intValue) }
            case .double: if let number = raw as? NSNumber { fields[field.name] = .double(number.doubleValue) }
            case .bool: if let number = raw as? NSNumber { fields[field.name] = .bool(number.boolValue) }
            case .date: if let date = raw as? Date { fields[field.name] = .date(date) }
            case .data: if let data = raw as? Data { fields[field.name] = .data(data) }
            case .asset:
                if let asset = raw as? CKAsset, let url = asset.fileURL, let ref = storeAsset(field.name, url) {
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
