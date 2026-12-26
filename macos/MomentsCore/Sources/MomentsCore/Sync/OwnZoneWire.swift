// high-risk: the own zone: the CloudKit record type each record takes in each space
import Foundation

/// How a record is spelled in CloudKit in each space.
///
/// The shared zone keeps today's record types and plain fields: CloudKit can
/// encrypt only fields that are new to the schema, and the Production schema
/// already has those types with plain fields. The own zones get record types
/// of their own (`Own` in front of the name) whose every field is an
/// encrypted one, so with Advanced Data Protection on, what a person keeps in
/// their own zone (words, places, coordinates, and later face data) is
/// readable only on their own devices. Assets are always encrypted by
/// CloudKit; record names never are. ``SyncRecordName`` writes a safe ID
/// out as it is (a trip's ID can come from a place name) and its digests can
/// be reversed for short names, so own-zone record names must be keyed
/// hashes, with the key in iCloud Keychain: the package that builds the own
/// zone (M2) adds them (own-zone design note, section 4).
///
/// Decided in the own-zone design (iPhone plan package M1). The schema file
/// and the CloudKit coder pick these up when the own zone is built.
public enum SyncWireNames {
    public static let ownPrefix = "Own"

    /// The exact set of record types that may ever enter or leave a `.circle`
    /// zone (`moments-circle-*`). Library, photo, memory, comment, preview,
    /// place, tag and people/face types are strictly forbidden.
    public static let circleAllowedTypes: Set<SyncRecordType> = [
        .circleMeta,
        .dailyMoment,
        .dailyReply,
        .dailyReaction
    ]

    /// Whether `type` is permitted to be encoded into or decoded from `space`.
    /// For `.circle`, requires both `type.spaces.contains(.circle)` and
    /// explicit membership in ``circleAllowedTypes`` (fail-closed hard gate).
    public static func isPermitted(_ type: SyncRecordType, in space: SyncSpace) -> Bool {
        guard type.spaces.contains(space) else { return false }
        if space == .circle {
            return circleAllowedTypes.contains(type)
        }
        return true
    }

    /// Whether `zoneName` carries the daily circle zone prefix
    /// (`moments-circle-*`), including malformed suffixes, so non-daily types
    /// can never be directed at a circle zone by mis-tagging `space`.
    public static func isCircleZoneName(_ zoneName: String) -> Bool {
        zoneName.hasPrefix(SyncStateStore.circleZonePrefix)
    }

    /// The CloudKit record type for `type` in `space`, or nil when the type
    /// never goes there.
    public static func recordTypeName(_ type: SyncRecordType, in space: SyncSpace) -> String? {
        guard isPermitted(type, in: space) else { return nil }
        switch space {
        case .shared, .circle: return type.rawValue
        case .own, .ownPreviews: return ownPrefix + type.rawValue
        }
    }

    /// The type and space a CloudKit record type name stands for.
    ///
    /// Types that live in both `.shared` and `.circle` (daily records) carry
    /// the same plain wire name and resolve to `.shared` here; callers that
    /// already know the zone's space can use ``decode(recordTypeName:in:)``.
    public static func decode(recordTypeName name: String) -> (type: SyncRecordType, space: SyncSpace)? {
        if let type = SyncRecordType(rawValue: name) {
            if isPermitted(type, in: .shared) { return (type, .shared) }
            if isPermitted(type, in: .circle) { return (type, .circle) }
        }
        guard name.hasPrefix(ownPrefix), let type = SyncRecordType(rawValue: String(name.dropFirst(ownPrefix.count))) else {
            return nil
        }
        if isPermitted(type, in: .own) { return (type, .own) }
        if isPermitted(type, in: .ownPreviews) { return (type, .ownPreviews) }
        return nil
    }

    /// Decodes `name` only when it is a valid wire record type for `space`.
    public static func decode(recordTypeName name: String, in space: SyncSpace) -> SyncRecordType? {
        switch space {
        case .shared, .circle:
            guard let type = SyncRecordType(rawValue: name), isPermitted(type, in: space) else { return nil }
            return type
        case .own, .ownPreviews:
            guard name.hasPrefix(ownPrefix),
                  let type = SyncRecordType(rawValue: String(name.dropFirst(ownPrefix.count))),
                  isPermitted(type, in: space) else { return nil }
            return type
        }
    }

    /// Whether a record can carry ``SyncSchema/restsOnField``, always an
    /// encrypted one. It is not in ``encryptedFields(_:in:)``, which every
    /// record has: a save without it must not clear what is there.
    public static func hasRestsOn(_ type: SyncRecordType, in space: SyncSpace, isDeployed: Bool = SyncSchema.hasRestsOnField) -> Bool {
        isDeployed && space == .own && isPermitted(type, in: space) && WordMark.isMarked(type)
    }

    /// The fields CloudKit encrypts on the device for `type` in `space`
    /// (`CKRecord.encryptedValues`, `ENCRYPTED` types in the schema). Only
    /// `.own` and `.ownPreviews` encrypt fields (every field except assets,
    /// which CloudKit encrypts anyway, plus `mid` and `fmt`). Both `.shared`
    /// and `.circle` use zone-wide `CKShare`, where CloudKit forbids
    /// `ENCRYPTED` fields, so both return an empty set.
    public static func encryptedFields(_ type: SyncRecordType, in space: SyncSpace) -> Set<String> {
        guard (space == .own || space == .ownPreviews), isPermitted(type, in: space) else { return [] }
        var names: Set<String> = [SyncSchema.idField, SyncSchema.formatField]
        for field in type.spec.fields where field.kind != .asset {
            names.insert(field.name)
        }
        return names
    }
}

extension SyncSpace {
    /// The CloudKit custom zone name for this space (for `.circle`, the prefix
    /// shared by every circle zone; use `SyncStateStore.circleZoneName(for:)`
    /// for a concrete circle zone).
    public var defaultZoneName: String {
        switch self {
        case .shared: return SyncStateStore.defaultZoneName
        case .own: return SyncStateStore.ownZoneName
        case .ownPreviews: return SyncStateStore.ownPreviewsZoneName
        case .circle: return SyncStateStore.circleZonePrefix
        }
    }
}

/// Keyed HMAC-SHA256 record naming for `.own` and `.ownPreviews`.
///
/// CloudKit never encrypts `CKRecord.ID.recordName`, and `SyncRecordName`
/// writes safe IDs out in plaintext (a trip ID can contain a place name).
/// Own-zone records therefore use a keyed 128-bit truncated HMAC-SHA256
/// digest whose 32-byte key lives in iCloud Keychain, while the real Moments
/// ID travels inside the encrypted `mid` field. Pure Swift so Linux tests
/// share the exact implementation without CryptoKit.
public enum OwnZoneRecordName {
    public static let prefix = "ok-"

    /// Builds the CloudKit record name for `type` and `wireID` under `key`.
    /// Deterministic across all devices sharing the same iCloud Keychain key.
    public static func make(type: SyncRecordType, wireID: String, key: Data) -> String {
        let message = Data((type.rawValue + "\u{1E}" + wireID).utf8)
        let mac = hmacSHA256(key: key, message: message)
        return prefix + hex(mac.prefix(16))
    }

    /// Whether `recordName` was produced by ``make(type:wireID:key:)``.
    public static func isKeyed(_ recordName: String) -> Bool {
        recordName.hasPrefix(prefix)
    }

    /// Standard RFC 2104 HMAC-SHA256 over `message` with `key`.
    public static func hmacSHA256(key: Data, message: Data) -> Data {
        let blockSize = 64
        var normalized = key.count > blockSize ? [UInt8](sha256(key)) : [UInt8](key)
        if normalized.count < blockSize {
            normalized.append(contentsOf: repeatElement(UInt8(0), count: blockSize - normalized.count))
        }
        var inner = Data(capacity: blockSize + message.count)
        var outer = Data(capacity: blockSize + 32)
        for byte in normalized {
            inner.append(byte ^ 0x36)
            outer.append(byte ^ 0x5c)
        }
        inner.append(message)
        outer.append(sha256(inner))
        return sha256(outer)
    }

    /// Standard FIPS 180-4 SHA-256 digest.
    static func sha256(_ data: Data) -> Data {
        let k: [UInt32] = [
            0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
            0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
            0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
            0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
            0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
            0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
            0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
            0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
        ]
        var h: [UInt32] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
        ]
        var bytes = [UInt8](data)
        let bitLength = UInt64(bytes.count) &* 8
        bytes.append(0x80)
        while (bytes.count % 64) != 56 {
            bytes.append(0)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8((bitLength >> shift) & 0xff))
        }
        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 {
            (x >> n) | (x << (32 - n))
        }
        var w = [UInt32](repeating: 0, count: 64)
        for chunkStart in stride(from: 0, to: bytes.count, by: 64) {
            for i in 0..<16 {
                let offset = chunkStart + i * 4
                w[i] = (UInt32(bytes[offset]) << 24)
                    | (UInt32(bytes[offset + 1]) << 16)
                    | (UInt32(bytes[offset + 2]) << 8)
                    | UInt32(bytes[offset + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = h[0], b = h[1], c = h[2], d = h[3]
            var e = h[4], f = h[5], g = h[6], hh = h[7]
            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj
                hh = g
                g = f
                f = e
                e = d &+ temp1
                d = c
                c = b
                b = a
                a = temp1 &+ temp2
            }
            h[0] = h[0] &+ a
            h[1] = h[1] &+ b
            h[2] = h[2] &+ c
            h[3] = h[3] &+ d
            h[4] = h[4] &+ e
            h[5] = h[5] &+ f
            h[6] = h[6] &+ g
            h[7] = h[7] &+ hh
        }
        var out = Data(capacity: 32)
        for word in h {
            out.append(UInt8((word >> 24) & 0xff))
            out.append(UInt8((word >> 16) & 0xff))
            out.append(UInt8((word >> 8) & 0xff))
            out.append(UInt8(word & 0xff))
        }
        return out
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func hex(_ bytes: Data) -> String {
        var chars = [UInt8]()
        chars.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            chars.append(hexDigits[Int(byte >> 4)])
            chars.append(hexDigits[Int(byte & 0x0f)])
        }
        return String(decoding: chars, as: UTF8.self)
    }
}
