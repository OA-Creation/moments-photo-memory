// high-risk: sharing: stores the per-account HMAC key in iCloud Keychain for own-zone record names
import Foundation
import MomentsCore
import os
import Security

/// Abstraction over Keychain Services for ``OwnZoneKeychain`` so unit tests
/// verify iCloud Keychain flags, atomic creation under races, per-account
/// isolation, and unsigned-build fallback without touching the host Keychain.
protocol OwnZoneKeychainBackend: Sendable {
    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, data: Data?)
    func add(_ item: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}

private struct SystemOwnZoneKeychainBackend: OwnZoneKeychainBackend {
    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        TestDataIsolationGuard.assertSafeKeychainService(query[kSecAttrService as String] as? String ?? OwnZoneKeychain.service, purpose: "OwnZoneKeychain")
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result as? Data)
    }

    func add(_ item: [String: Any]) -> OSStatus {
        TestDataIsolationGuard.assertSafeKeychainService(item[kSecAttrService as String] as? String ?? OwnZoneKeychain.service, purpose: "OwnZoneKeychain")
        return SecItemAdd(item as CFDictionary, nil)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        TestDataIsolationGuard.assertSafeKeychainService(query[kSecAttrService as String] as? String ?? OwnZoneKeychain.service, purpose: "OwnZoneKeychain")
        return SecItemDelete(query as CFDictionary)
    }
}

#if DEBUG
/// In-memory Keychain stand-in used under unit tests and UI tests so tests
/// never read, write, or prompt the host macOS Keychain.
final class InMemoryOwnZoneKeychainBackend: OwnZoneKeychainBackend, @unchecked Sendable {
    private struct Key: Hashable {
        let service: String
        let account: String
        let synchronizable: Bool
    }

    private let lock = NSLock()
    private var storage: [Key: Data] = [:]

    private func makeKey(_ query: [String: Any]) -> Key {
        let service = query[kSecAttrService as String] as? String ?? ""
        let account = query[kSecAttrAccount as String] as? String ?? ""
        let sync = (query[kSecAttrSynchronizable as String] as? Bool) ?? false
        return Key(service: service, account: account, synchronizable: sync)
    }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        lock.withLock {
            guard let data = storage[makeKey(query)] else {
                return (errSecItemNotFound, nil)
            }
            return (errSecSuccess, data)
        }
    }

    func add(_ item: [String: Any]) -> OSStatus {
        lock.withLock {
            let key = makeKey(item)
            if storage[key] != nil { return errSecDuplicateItem }
            guard let data = item[kSecValueData as String] as? Data else { return errSecParam }
            storage[key] = data
            return errSecSuccess
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        lock.withLock {
            let key = makeKey(query)
            guard storage.removeValue(forKey: key) != nil else { return errSecItemNotFound }
            return errSecSuccess
        }
    }

    func clearAll() {
        lock.withLock { storage.removeAll() }
    }
}
#endif

enum OwnZoneKeychainError: Error, Equatable, Sendable {
    case invalidAccountID
    case randomGenerationFailed(OSStatus)
    case keychainFailure(OSStatus)
    case corruptedKeyLength(Int)
}

/// Manages the 32-byte per-account HMAC key used by ``OwnZoneRecordName``.
///
/// The key lives in an iCloud-synchronizable Data Protection Keychain item
/// (`kSecAttrSynchronizable = true`, `kSecAttrAccessibleAfterFirstUnlock`)
/// scoped by a SHA-256 hash of `accountID`. Signed Mac and iPhone builds
/// share the first `keychain-access-groups` entry automatically without
/// hardcoding `kSecAttrAccessGroup`. Unsigned dev builds that receive
/// `errSecMissingEntitlement` fall back cleanly to the local keychain; test
/// processes use an in-memory backend and never prompt the host Keychain.
enum OwnZoneKeychain {
    static let service = "Moments OwnZone"
    static let keyByteCount = 32

    private static let systemBackend = SystemOwnZoneKeychainBackend()
    private static let processLock = OSAllocatedUnfairLock()

    #if DEBUG
    static let keepsKeysInMemory = TestDataIsolationGuard.isTestProcess
    private static let inMemoryBackend = InMemoryOwnZoneKeychainBackend()

    static func resetInMemoryForTesting() {
        inMemoryBackend.clearAll()
    }
    #endif

    private static func resolvedBackend(_ backend: (any OwnZoneKeychainBackend)?) -> any OwnZoneKeychainBackend {
        if let backend { return backend }
        #if DEBUG
        if keepsKeysInMemory { return inMemoryBackend }
        #endif
        return systemBackend
    }

    /// Reads an existing 32-byte HMAC key from iCloud Keychain (or the local
    /// fallback when unsigned and `allowLocalFallback` is true) without
    /// creating a new key when none is present yet.
    static func loadExistingKey(
        accountID: String,
        backend: (any OwnZoneKeychainBackend)? = nil,
        allowLocalFallback: Bool = true
    ) throws -> Data? {
        let trimmed = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw OwnZoneKeychainError.invalidAccountID }
        let store = resolvedBackend(backend)
        let primaryQuery = syncedQuery(accountID: trimmed)

        return try processLock.withLock {
            switch readKey(query: primaryQuery, from: store) {
            case .found(let data):
                return data
            case .notFound:
                return nil
            case .missingEntitlement:
                guard allowLocalFallback else {
                    throw OwnZoneKeychainError.keychainFailure(errSecMissingEntitlement)
                }
                switch readKey(query: localFallbackQuery(accountID: trimmed), from: store) {
                case .found(let existing): return existing
                case .notFound: return nil
                case .corrupted(let count): throw OwnZoneKeychainError.corruptedKeyLength(count)
                case .missingEntitlement: throw OwnZoneKeychainError.keychainFailure(errSecMissingEntitlement)
                case .failed(let status): throw OwnZoneKeychainError.keychainFailure(status)
                }
            case .corrupted(let count):
                throw OwnZoneKeychainError.corruptedKeyLength(count)
            case .failed(let status):
                throw OwnZoneKeychainError.keychainFailure(status)
            }
        }
    }

    /// Outcome of resolving the own-zone HMAC key without racing delayed
    /// iCloud Keychain sync against an already-populated `moments-own` zone.
    enum KeyResolution: Equatable, Sendable {
        case key(Data)
        case awaitingKeychainSync
    }

    /// Returns the existing key immediately when present in Keychain. If no
    /// key is present yet, asks `remoteZoneHasKeyedRecords` whether
    /// `moments-own` already holds keyed (`ok-*`) records created by another
    /// device:
    /// - `false` (zone absent or empty): atomically creates and stores a new key.
    /// - `true` (active zone exists under another device's key) or `nil`
    ///   (cannot check right now, e.g. offline): re-checks Keychain once and
    ///   otherwise defers key creation so delayed iCloud Keychain sync is
    ///   never overwritten with a mismatched key.
    static func resolveKey(
        accountID: String,
        backend: (any OwnZoneKeychainBackend)? = nil,
        allowLocalFallback: Bool = true,
        remoteZoneHasKeyedRecords: () async -> Bool?
    ) async throws -> KeyResolution {
        if let existing = try loadExistingKey(
            accountID: accountID,
            backend: backend,
            allowLocalFallback: allowLocalFallback
        ) {
            return .key(existing)
        }
        let remoteHasKeyed = await remoteZoneHasKeyedRecords()
        if remoteHasKeyed == false {
            let key = try loadOrCreateKey(
                accountID: accountID,
                backend: backend,
                allowLocalFallback: allowLocalFallback
            )
            return .key(key)
        }
        // Re-check once in case iCloud Keychain delivered the key while
        // CloudKit was being queried.
        if let arrived = try loadExistingKey(
            accountID: accountID,
            backend: backend,
            allowLocalFallback: allowLocalFallback
        ) {
            return .key(arrived)
        }
        return .awaitingKeychainSync
    }

    /// Loads or atomically creates the 32-byte HMAC key synced via iCloud
    /// Keychain (`kSecAttrSynchronizable = true`,
    /// `kSecAttrAccessibleAfterFirstUnlock`).
    static func loadOrCreateKey(accountID: String) throws -> Data {
        try loadOrCreateKey(accountID: accountID, backend: nil)
    }

    static func loadOrCreateKey(
        accountID: String,
        backend: (any OwnZoneKeychainBackend)?,
        allowLocalFallback: Bool = true
    ) throws -> Data {
        let trimmed = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw OwnZoneKeychainError.invalidAccountID }
        let store = resolvedBackend(backend)
        let primaryQuery = syncedQuery(accountID: trimmed)

        return try processLock.withLock {
            switch readKey(query: primaryQuery, from: store) {
            case .found(let data):
                return data
            case .notFound:
                let candidate = try generateRandomKey()
                let addStatus = addKey(candidate, query: primaryQuery, accessible: kSecAttrAccessibleAfterFirstUnlock, in: store)
                if addStatus == errSecSuccess {
                    return candidate
                }
                if addStatus == errSecDuplicateItem {
                    // Another device or thread won the atomic add: return its key.
                    if case .found(let existing) = readKey(query: primaryQuery, from: store) {
                        return existing
                    }
                    throw OwnZoneKeychainError.keychainFailure(errSecDuplicateItem)
                }
                if addStatus == errSecMissingEntitlement, allowLocalFallback {
                    return try loadOrCreateLocalFallback(accountID: trimmed, candidate: candidate, in: store)
                }
                throw OwnZoneKeychainError.keychainFailure(addStatus)
            case .missingEntitlement:
                guard allowLocalFallback else {
                    throw OwnZoneKeychainError.keychainFailure(errSecMissingEntitlement)
                }
                return try loadOrCreateLocalFallback(accountID: trimmed, candidate: nil, in: store)
            case .corrupted(let count):
                throw OwnZoneKeychainError.corruptedKeyLength(count)
            case .failed(let status):
                throw OwnZoneKeychainError.keychainFailure(status)
            }
        }
    }

    /// Removes any stored key for `accountID` (used by tests and reset helpers).
    @discardableResult
    static func deleteKey(accountID: String, backend: (any OwnZoneKeychainBackend)? = nil) -> Bool {
        let trimmed = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let store = resolvedBackend(backend)
        let syncStatus = store.delete(syncedQuery(accountID: trimmed))
        let syncOK = syncStatus == errSecSuccess || syncStatus == errSecItemNotFound || syncStatus == errSecMissingEntitlement
        let localStatus = store.delete(localFallbackQuery(accountID: trimmed))
        let localOK = localStatus == errSecSuccess || localStatus == errSecItemNotFound
        return syncOK && localOK
    }

    /// Stable hashed Keychain account attribute so the raw CloudKit account ID
    /// does not appear in Keychain metadata.
    static func accountAttribute(for accountID: String) -> String {
        "own-zone-key-" + SharedPreview.sha256(Data(accountID.utf8))
    }

    /// Primary iCloud-synchronizable Data Protection Keychain query.
    /// Does not hardcode `kSecAttrAccessGroup` so signed builds automatically
    /// use the first group in `keychain-access-groups` (shared between Mac and
    /// iPhone) and ad-hoc Simulator builds work without a team ID.
    static func syncedQuery(accountID: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountAttribute(for: accountID),
            kSecAttrSynchronizable as String: kCFBooleanTrue as Any
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = kCFBooleanTrue as Any
        #endif
        return query
    }

    /// Non-synchronizable local fallback used only when the host process lacks
    /// the Data Protection Keychain entitlement (unsigned dev/CI builds).
    static func localFallbackQuery(accountID: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountAttribute(for: accountID)
        ]
    }

    private enum ReadResult {
        case found(Data)
        case notFound
        case missingEntitlement
        case corrupted(Int)
        case failed(OSStatus)
    }

    private static func readKey(query base: [String: Any], from store: any OwnZoneKeychainBackend) -> ReadResult {
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, data) = store.copyMatching(query)
        if status == errSecItemNotFound { return .notFound }
        if status == errSecMissingEntitlement { return .missingEntitlement }
        guard status == errSecSuccess, let data else { return .failed(status) }
        guard data.count == keyByteCount else { return .corrupted(data.count) }
        return .found(data)
    }

    private static func addKey(
        _ data: Data,
        query base: [String: Any],
        accessible: CFString?,
        in store: any OwnZoneKeychainBackend
    ) -> OSStatus {
        var item = base
        item[kSecValueData as String] = data
        if let accessible {
            item[kSecAttrAccessible as String] = accessible
        }
        return store.add(item)
    }

    private static func loadOrCreateLocalFallback(
        accountID: String,
        candidate: Data?,
        in store: any OwnZoneKeychainBackend
    ) throws -> Data {
        let query = localFallbackQuery(accountID: accountID)
        switch readKey(query: query, from: store) {
        case .found(let existing):
            return existing
        case .notFound:
            let key = try candidate ?? generateRandomKey()
            let addStatus = addKey(key, query: query, accessible: nil, in: store)
            if addStatus == errSecSuccess {
                return key
            }
            if addStatus == errSecDuplicateItem,
               case .found(let existing) = readKey(query: query, from: store) {
                return existing
            }
            throw OwnZoneKeychainError.keychainFailure(addStatus)
        case .corrupted(let count):
            throw OwnZoneKeychainError.corruptedKeyLength(count)
        case .missingEntitlement:
            throw OwnZoneKeychainError.keychainFailure(errSecMissingEntitlement)
        case .failed(let status):
            throw OwnZoneKeychainError.keychainFailure(status)
        }
    }

    private static func generateRandomKey() throws -> Data {
        var bytes = Data(count: keyByteCount)
        let status = bytes.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return errSecAllocate }
            return SecRandomCopyBytes(kSecRandomDefault, keyByteCount, base)
        }
        guard status == errSecSuccess else {
            throw OwnZoneKeychainError.randomGenerationFailed(status)
        }
        return bytes
    }
}
