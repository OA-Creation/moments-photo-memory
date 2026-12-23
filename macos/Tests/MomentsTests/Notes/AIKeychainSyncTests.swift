import Foundation
import MomentsCore
import Security
import XCTest
@testable import Moments

/// Verifies iCloud Keychain sync and lossless legacy migration for custom AI
/// settings (package S5), while keeping item 25's host-binding invariant intact.
/// Uses an in-memory Keychain backend and synthetic fake keys only; never reads
/// or writes the host Mac's real Keychain.
final class AIKeychainSyncTests: XCTestCase {
    private func makeDefaults() throws -> UserDefaults {
        let name = "AIKeychainSyncTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(temporaryDefaults(name))
        return defaults
    }

    func testSyncedQueryUsesSynchronizableDataProtectionAttributes() {
        let query = AIKeychain.syncedSetupQuery()
        XCTAssertEqual(query[kSecClass as String] as? String, kSecClassGenericPassword as String)
        XCTAssertEqual(query[kSecAttrService as String] as? String, AIKeychain.service)
        XCTAssertEqual(query[kSecAttrAccount as String] as? String, AIKeychain.syncedSetupAccount)
        XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, true)
        XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, true)
        XCTAssertNil(query[kSecAttrAccessGroup as String], "Access group is inherited from entitlements so unsigned/simulator builds do not fail")
    }

    func testSaveSyncedSetupSetsAfterFirstUnlockAndUpdatesInPlace() throws {
        let backend = MockKeychainBackend()
        let first = SyncedAISetup(
            baseURL: "https://api.deepseek.com/v1",
            model: "deepseek-chat",
            apiKey: "fake-key-ds-1111",
            keyHost: "api.deepseek.com",
            revision: "rev-1"
        )
        XCTAssertEqual(AIKeychain.saveSyncedSetup(first, backend: backend), .savedSynced)
        XCTAssertEqual(backend.lastAddItem?[kSecAttrSynchronizable as String] as? Bool, true)
        XCTAssertEqual(
            backend.lastAddItem?[kSecAttrAccessible as String] as? String,
            kSecAttrAccessibleAfterFirstUnlock as String,
            "Synchronizable items must not use ...ThisDeviceOnly"
        )
        XCTAssertEqual(AIKeychain.lookupSyncedSetup(backend: backend), first)

        let second = SyncedAISetup(
            baseURL: "https://api.deepseek.com/v1",
            model: "deepseek-reasoner",
            apiKey: "fake-key-ds-2222",
            keyHost: "api.deepseek.com",
            revision: "rev-2"
        )
        XCTAssertEqual(AIKeychain.saveSyncedSetup(second, backend: backend), .savedSynced)
        XCTAssertEqual(backend.updateCallCount, 2, "Second save updates in place rather than deleting first")
        XCTAssertEqual(backend.addCallCount, 1)
        XCTAssertEqual(AIKeychain.lookupSyncedSetup(backend: backend), second)
    }

    func testLegacyLocalKeyMigratesLosslesslyToSynchronizableItem() throws {
        let backend = MockKeychainBackend()
        let defaults = try makeDefaults()
        defaults.set("https://api.deepseek.com/v1", forKey: AISettings.baseURLKey)
        defaults.set("deepseek-chat", forKey: AISettings.modelKey)
        defaults.set(CloudProvider.openAICompatible.rawValue, forKey: AISettings.providerKey)
        // Simulate a pre-#459 Mac (no keyHost yet) with a legacy local login keychain entry.
        backend.seedLegacy(provider: .openAICompatible, key: "fake-legacy-key-0001")

        let outcome = AISettings.syncWithKeychain(defaults: defaults, backend: backend)
        guard case .migratedToSynced(let migrated) = outcome else {
            return XCTFail("Expected legacy migration, got \(outcome)")
        }
        XCTAssertEqual(migrated.baseURL, "https://api.deepseek.com/v1")
        XCTAssertEqual(migrated.model, "deepseek-chat")
        XCTAssertEqual(migrated.apiKey, "fake-legacy-key-0001")
        XCTAssertEqual(migrated.keyHost, "api.deepseek.com")
        XCTAssertTrue(migrated.keyFitsAddress)

        // Legacy item is removed once safely stored in the synchronizable item.
        XCTAssertEqual(AIKeychain.lookupLegacyKey(for: .openAICompatible, backend: backend), .notFound)
        XCTAssertEqual(AIKeychain.lookup(for: .openAICompatible, backend: backend), .found("fake-legacy-key-0001"))
        XCTAssertEqual(defaults.string(forKey: AISettings.keyHostKey), "api.deepseek.com")
        XCTAssertEqual(defaults.string(forKey: AISettings.syncedRevisionKey), migrated.revision)

        // A second sync on the same Mac is a no-op.
        XCTAssertEqual(AISettings.syncWithKeychain(defaults: defaults, backend: backend), .upToDate)
    }

    /// Films and words use different Claude models while none is named, so
    /// Settings must not write one down as if the person had chosen it.
    func testNoClaudeModelIsFilledInAndTheSetupWorksWithoutOne() throws {
        let listed = [AIModelOption(id: "newest"), AIModelOption(id: "older")]
        let claude = "https://api.anthropic.com/v1"
        let other = "https://api.deepseek.com/v1"
        XCTAssertNil(AISettings.modelToFillIn(from: listed, model: "", address: claude))
        XCTAssertEqual(AISettings.modelToFillIn(from: listed, model: " ", address: other), "newest")
        XCTAssertNil(AISettings.modelToFillIn(from: listed, model: "chosen", address: other))
        XCTAssertNil(AISettings.modelToFillIn(from: [], model: "", address: other))
        XCTAssertTrue(AISettings.isFilledIn(address: claude, model: "", key: "fake-key"))
        XCTAssertFalse(AISettings.isFilledIn(address: claude, model: "", key: " "))
        XCTAssertFalse(AISettings.isFilledIn(address: other, model: "", key: "fake-key"))
        XCTAssertFalse(AISettings.isFilledIn(address: "", model: "chosen", key: "fake-key"))
        XCTAssertTrue(AISettings.keySettlesModel(address: claude, model: " ", key: "fake-key"))
        XCTAssertFalse(AISettings.keySettlesModel(address: claude, model: "chosen", key: "fake-key"))
        XCTAssertFalse(AISettings.keySettlesModel(address: other, model: "", key: "fake-key"))
        XCTAssertFalse(AISettings.keySettlesModel(address: claude, model: "", key: ""))

        // The person's other device: still no name, and ready to use.
        let backend = MockKeychainBackend()
        XCTAssertTrue(AISettings.keepKey("fake-key", forAddress: claude, model: "", defaults: try makeDefaults(), backend: backend))
        let phone = try makeDefaults()
        _ = AISettings.syncWithKeychain(defaults: phone, backend: backend)
        let settings: AISettings = AISettings.load(from: phone)
        XCTAssertEqual(settings.model, "")
        XCTAssertEqual(phone.string(forKey: AISettings.engineKey), AIEngine.cloud.rawValue)
        let words: AIEndpoint = try NoteOrganizerFactory.cloudEndpoint(settings: settings, apiKey: { _ in "fake-key" }).get()
        XCTAssertEqual(words.model, "claude-haiku-5-5")
    }

    func testLegacyMigrationNeverPairsKeyWithMismatchedHost() throws {
        let backend = MockKeychainBackend()
        let defaults = try makeDefaults()
        // Key was tied to api.deepseek.com, but user edited baseURL to another host before upgrading.
        defaults.set("https://other.example.com/v1", forKey: AISettings.baseURLKey)
        defaults.set("other-model", forKey: AISettings.modelKey)
        defaults.set("api.deepseek.com", forKey: AISettings.keyHostKey)
        defaults.set(CloudProvider.openAICompatible.rawValue, forKey: AISettings.providerKey)
        backend.seedLegacy(provider: .openAICompatible, key: "fake-legacy-ds-only")

        let outcome = AISettings.syncWithKeychain(defaults: defaults, backend: backend)
        guard case .migratedToSynced(let migrated) = outcome else {
            return XCTFail("Expected migration preserving host tie, got \(outcome)")
        }
        XCTAssertEqual(migrated.apiKey, "fake-legacy-ds-only")
        XCTAssertEqual(migrated.keyHost, "api.deepseek.com", "Original host tie stays intact")
        XCTAssertEqual(migrated.baseURL, "", "Mismatched address is never paired with the old host's key")
        XCTAssertFalse(migrated.keyFitsAddress)

        // Local endpoint check refuses to send the key to other.example.com (item 25).
        let settings = AISettings.load(from: defaults)
        let endpoint = NoteOrganizerFactory.cloudEndpoint(
            settings: settings,
            apiKey: { AIKeychain.lookup(for: $0, backend: backend).keyValue }
        )
        XCTAssertEqual(endpoint, .failure(AIFailure(.notSetUp, detail: "no key")))
    }

    func testLockedKeychainLeavesLegacyEntryAndDefaultsUntouched() throws {
        let backend = MockKeychainBackend()
        backend.forcedStatus = errSecInteractionNotAllowed
        let defaults = try makeDefaults()
        defaults.set("https://api.deepseek.com/v1", forKey: AISettings.baseURLKey)
        defaults.set("deepseek-chat", forKey: AISettings.modelKey)
        defaults.set("api.deepseek.com", forKey: AISettings.keyHostKey)

        XCTAssertEqual(AISettings.syncWithKeychain(defaults: defaults, backend: backend), .failed)
        XCTAssertEqual(AIKeychain.lookup(for: .openAICompatible, backend: backend), .failed)
        XCTAssertEqual(defaults.string(forKey: AISettings.baseURLKey), "https://api.deepseek.com/v1")
        XCTAssertEqual(defaults.string(forKey: AISettings.keyHostKey), "api.deepseek.com")
    }

    func testUnsignedBuildFallsBackToLocalAndSignedBuildPromotesToSynced() throws {
        let backend = MockKeychainBackend()
        backend.synchronizableStatus = errSecMissingEntitlement
        let defaults = try makeDefaults()
        defaults.set("https://api.deepseek.com/v1", forKey: AISettings.baseURLKey)
        defaults.set("deepseek-chat", forKey: AISettings.modelKey)

        // Unsigned build saves to local fallback cleanly without losing the key.
        XCTAssertTrue(
            AISettings.keepKey(
                "fake-unsigned-key-1",
                forAddress: "https://api.deepseek.com/v1",
                model: "deepseek-chat",
                defaults: defaults,
                backend: backend
            )
        )
        XCTAssertEqual(AIKeychain.lookup(for: .openAICompatible, backend: backend), .found("fake-unsigned-key-1"))
        if case .foundLocalFallback(let local) = AIKeychain.lookupSyncedSetupWithOrigin(backend: backend) {
            XCTAssertEqual(local.apiKey, "fake-unsigned-key-1")
            XCTAssertEqual(local.keyHost, "api.deepseek.com")
        } else {
            XCTFail("Expected local fallback entry when synchronizable returns errSecMissingEntitlement")
        }

        // Later running a signed build promotes the local fallback to iCloud Keychain.
        backend.synchronizableStatus = nil
        let outcome = AISettings.syncWithKeychain(defaults: defaults, backend: backend)
        guard case .promotedLocalFallback(let promoted) = outcome else {
            return XCTFail("Expected promotion to synchronizable, got \(outcome)")
        }
        XCTAssertEqual(promoted.apiKey, "fake-unsigned-key-1")
        if case .foundSynced(let synced) = AIKeychain.lookupSyncedSetupWithOrigin(backend: backend) {
            XCTAssertEqual(synced, promoted)
        } else {
            XCTFail("Expected item in synchronizable keychain after promotion")
        }
    }

    func testSameHostMetadataSyncUpdatesModelWhileDifferentHostRefuses() throws {
        let backend = MockKeychainBackend()
        let defaults = try makeDefaults()
        XCTAssertTrue(
            AISettings.keepKey(
                "fake-key-ds-3333",
                forAddress: "https://api.deepseek.com/v1",
                model: "deepseek-chat",
                defaults: defaults,
                backend: backend
            )
        )
        let rev1 = try XCTUnwrap(AIKeychain.lookupSyncedSetup(backend: backend)?.revision)

        // Updating model on the same host updates the synced keychain item.
        XCTAssertTrue(
            AISettings.syncMetadataToKeychain(
                address: "https://api.deepseek.com/v2",
                model: "deepseek-reasoner",
                defaults: defaults,
                backend: backend
            )
        )
        let updated = try XCTUnwrap(AIKeychain.lookupSyncedSetup(backend: backend))
        XCTAssertEqual(updated.baseURL, "https://api.deepseek.com/v2")
        XCTAssertEqual(updated.model, "deepseek-reasoner")
        XCTAssertEqual(updated.apiKey, "fake-key-ds-3333")
        XCTAssertEqual(updated.keyHost, "api.deepseek.com")
        XCTAssertNotEqual(updated.revision, rev1)

        // Changing to a different host without typing a new key NEVER touches the synced item (item 25).
        XCTAssertFalse(
            AISettings.syncMetadataToKeychain(
                address: "https://evil.example.com/v1",
                model: "other-model",
                defaults: defaults,
                backend: backend
            )
        )
        let untouched = try XCTUnwrap(AIKeychain.lookupSyncedSetup(backend: backend))
        XCTAssertEqual(untouched, updated)
    }

    func testClearingKeyDeletesSyncedLocalAndLegacyEntries() throws {
        let backend = MockKeychainBackend()
        let defaults = try makeDefaults()
        backend.seedLegacy(provider: .openAICompatible, key: "fake-old-legacy")
        XCTAssertTrue(
            AISettings.keepKey(
                "fake-new-synced",
                forAddress: "https://api.deepseek.com/v1",
                model: "deepseek-chat",
                defaults: defaults,
                backend: backend
            )
        )
        // Even if a legacy item were somehow present again, clearing wipes all copies.
        backend.seedLegacy(provider: .openAICompatible, key: "fake-stale-legacy")
        XCTAssertTrue(
            AISettings.keepKey(
                "",
                forAddress: "https://api.deepseek.com/v1",
                model: "deepseek-chat",
                defaults: defaults,
                backend: backend
            )
        )
        XCTAssertEqual(AIKeychain.lookup(for: .openAICompatible, backend: backend), .notFound)
        XCTAssertEqual(AIKeychain.lookupLegacyKey(for: .openAICompatible, backend: backend), .notFound)
        XCTAssertNil(AIKeychain.lookupSyncedSetup(backend: backend))
    }

    func testKeepKeyFailureRestoresPreviousHostTie() throws {
        let backend = MockKeychainBackend()
        let defaults = try makeDefaults()
        AISettings.tieKey(toAddress: "https://api.deepseek.com/v1", defaults: defaults)
        backend.forcedStatus = errSecAuthFailed

        XCTAssertFalse(
            AISettings.keepKey(
                "fake-key-new",
                forAddress: "https://api.openai.com/v1",
                model: "gpt-fake",
                defaults: defaults,
                backend: backend
            )
        )
        XCTAssertEqual(
            AISettings.load(from: defaults).keyHost,
            "api.deepseek.com",
            "Refused keychain write leaves the previous host tie untouched"
        )
    }

    func testSyncedAISetupDecodesLegacyV1PayloadAndMapsByBaseURLOrCustom() throws {
        // Legacy v1 keychain payload written before providerID / presetID existed.
        let legacyBailianJSON = Data("""
        {
          "version": 1,
          "revision": "rev-legacy-1",
          "baseURL": "https://coding.dashscope.aliyuncs.com/v1",
          "model": "qwen3-coder-plus",
          "apiKey": "sk-sp-legacy",
          "keyHost": "coding.dashscope.aliyuncs.com"
        }
        """.utf8)
        let decodedBailian = try JSONDecoder().decode(SyncedAISetup.self, from: legacyBailianJSON)
        XCTAssertNil(decodedBailian.providerID)
        XCTAssertNil(decodedBailian.presetID)
        XCTAssertEqual(decodedBailian.resolvedPreset?.id, "dashscope-coding-cn")
        XCTAssertEqual(decodedBailian.resolvedPreset?.providerID, "dashscope")

        // Unknown self-hosted URL decodes cleanly and resolves as custom (`nil`).
        let legacyCustomJSON = Data("""
        {
          "version": 1,
          "revision": "rev-legacy-2",
          "baseURL": "https://gateway.example.com/v1",
          "model": "custom-llm",
          "apiKey": "fake-custom-key",
          "keyHost": "gateway.example.com"
        }
        """.utf8)
        let decodedCustom = try JSONDecoder().decode(SyncedAISetup.self, from: legacyCustomJSON)
        XCTAssertNil(decodedCustom.resolvedPreset)

        // Applying the legacy synced setup populates providerID / presetID automatically.
        let backend = MockKeychainBackend()
        let defaults = try makeDefaults()
        XCTAssertEqual(AIKeychain.saveSyncedSetup(decodedBailian, backend: backend), .savedSynced)
        let loaded = AISettings.loadSynced(from: defaults, backend: backend)
        XCTAssertEqual(loaded.providerID, "dashscope")
        XCTAssertEqual(loaded.presetID, "dashscope-coding-cn")
        XCTAssertEqual(loaded.resolvedPreset?.id, "dashscope-coding-cn")
    }

    func testKeepKeyStoresPresetMetadataAndClearsItWhenBaseURLChangesToCustom() throws {
        let backend = MockKeychainBackend()
        let defaults = try makeDefaults()
        XCTAssertTrue(
            AISettings.keepKey(
                "sk-kimi-test12",
                forAddress: "https://api.kimi.com/coding/v1",
                model: "kimi-for-coding",
                providerID: "kimi",
                presetID: "kimi-code",
                defaults: defaults,
                backend: backend
            )
        )
        let saved = try XCTUnwrap(AIKeychain.lookupSyncedSetup(backend: backend))
        XCTAssertEqual(saved.providerID, "kimi")
        XCTAssertEqual(saved.presetID, "kimi-code")

        // Editing to a custom URL on a new key clears preset metadata instead of keeping stale IDs.
        XCTAssertTrue(
            AISettings.keepKey(
                "fake-custom-key",
                forAddress: "https://private.example.com/v1",
                model: "my-model",
                providerID: "kimi",
                presetID: "kimi-code",
                defaults: defaults,
                backend: backend
            )
        )
        let custom = try XCTUnwrap(AIKeychain.lookupSyncedSetup(backend: backend))
        XCTAssertNil(custom.providerID)
        XCTAssertNil(custom.presetID)
        XCTAssertNil(custom.resolvedPreset)
    }

    func testMacOnDeviceUnsupportedOSReasonNamesMacOS26() {
        XCTAssertTrue(AppleOnDeviceOrganizer.unsupportedOSReason().contains("macOS 26"))
    }
}

private extension AIKeychain.Lookup {
    var keyValue: String? {
        if case .found(let value) = self { return value }
        return nil
    }
}

/// Recording in-memory Keychain backend for unit tests.
private final class MockKeychainBackend: AIKeychainBackend, @unchecked Sendable {
    private struct Key: Hashable {
        let service: String
        let account: String
        let synchronizable: Bool
    }

    private let lock = NSLock()
    private var storage: [Key: Data] = [:]
    var forcedStatus: OSStatus?
    var synchronizableStatus: OSStatus?
    private(set) var lastAddItem: [String: Any]?
    private(set) var addCallCount = 0
    private(set) var updateCallCount = 0

    func seedLegacy(provider: CloudProvider, key: String) {
        lock.withLock {
            storage[Key(service: AIKeychain.service, account: provider.rawValue, synchronizable: false)] = Data(key.utf8)
        }
    }

    private func makeKey(_ query: [String: Any]) -> Key {
        let service = query[kSecAttrService as String] as? String ?? ""
        let account = query[kSecAttrAccount as String] as? String ?? ""
        let sync = (query[kSecAttrSynchronizable as String] as? Bool) ?? false
        return Key(service: service, account: account, synchronizable: sync)
    }

    private func errorFor(_ key: Key) -> OSStatus? {
        if let forcedStatus { return forcedStatus }
        if key.synchronizable, let synchronizableStatus { return synchronizableStatus }
        return nil
    }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        lock.withLock {
            let key = makeKey(query)
            if let error = errorFor(key) { return (error, nil) }
            guard let data = storage[key] else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, data)
        }
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        lock.withLock {
            updateCallCount += 1
            let key = makeKey(query)
            if let error = errorFor(key) { return error }
            guard storage[key] != nil else { return errSecItemNotFound }
            if let data = attributes[kSecValueData as String] as? Data {
                storage[key] = data
            }
            return errSecSuccess
        }
    }

    func add(_ item: [String: Any]) -> OSStatus {
        lock.withLock {
            addCallCount += 1
            lastAddItem = item
            let key = makeKey(item)
            if let error = errorFor(key) { return error }
            if storage[key] != nil { return errSecDuplicateItem }
            guard let data = item[kSecValueData as String] as? Data else { return errSecParam }
            storage[key] = data
            return errSecSuccess
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        lock.withLock {
            let key = makeKey(query)
            if let error = errorFor(key) { return error }
            guard storage.removeValue(forKey: key) != nil else { return errSecItemNotFound }
            return errSecSuccess
        }
    }
}
