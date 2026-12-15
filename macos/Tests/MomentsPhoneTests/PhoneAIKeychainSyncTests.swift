import Foundation
import MomentsCore
import Security
import XCTest
@testable import MomentsPhone

/// Verifies iPhone-side AI settings sync from Mac via iCloud Keychain, manual
/// entry when iCloud Keychain is unavailable/off, and item 25 host binding
/// (package S5). Uses an in-memory Keychain backend and fake keys only.
final class PhoneAIKeychainSyncTests: XCTestCase {
    private func makeDefaults() throws -> UserDefaults {
        let name = "PhoneAIKeychainSyncTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    func testMacSyncedSetupArrivesOnFreshIPhoneAndUpdatesOnNewRevision() throws {
        // Shared synchronizable keychain simulating iCloud Keychain between Mac and iPhone.
        let sharedCloudKeychain = PhoneMockKeychainBackend()
        let macDefaults = try makeDefaults()
        let phoneDefaults = try makeDefaults()

        // 1. User configures custom AI on Mac.
        XCTAssertTrue(
            AISettings.keepKey(
                "fake-mac-key-1111",
                forAddress: "https://api.deepseek.com/v1",
                model: "deepseek-chat",
                defaults: macDefaults,
                backend: sharedCloudKeychain
            )
        )

        // 2. Fresh iPhone opens with empty UserDefaults and loads synced settings.
        let phoneSettings = AISettings.loadSynced(from: phoneDefaults, backend: sharedCloudKeychain)
        XCTAssertEqual(phoneSettings.engine, .cloud)
        XCTAssertEqual(phoneSettings.provider, .openAICompatible)
        XCTAssertEqual(phoneSettings.baseURL, "https://api.deepseek.com/v1")
        XCTAssertEqual(phoneSettings.model, "deepseek-chat")
        XCTAssertEqual(phoneSettings.keyHost, "api.deepseek.com")

        let endpoint = try NoteOrganizerFactory.cloudEndpoint(
            settings: phoneSettings,
            apiKey: { AIKeychain.lookup(for: $0, backend: sharedCloudKeychain).keyValue }
        ).get()
        XCTAssertEqual(endpoint.apiKey, "fake-mac-key-1111")
        XCTAssertEqual(endpoint.model, "deepseek-chat")
        XCTAssertEqual(endpoint.url.host, "api.deepseek.com")

        // 3. Mac updates to a different service and key; iPhone picks up the new revision.
        XCTAssertTrue(
            AISettings.keepKey(
                "fake-mac-key-2222",
                forAddress: "https://api.openai.com/v1",
                model: "gpt-fake-mini",
                defaults: macDefaults,
                backend: sharedCloudKeychain
            )
        )
        let updatedPhone = AISettings.loadSynced(from: phoneDefaults, backend: sharedCloudKeychain)
        XCTAssertEqual(updatedPhone.baseURL, "https://api.openai.com/v1")
        XCTAssertEqual(updatedPhone.model, "gpt-fake-mini")
        XCTAssertEqual(updatedPhone.keyHost, "api.openai.com")
        let updatedEndpoint = try NoteOrganizerFactory.cloudEndpoint(
            settings: updatedPhone,
            apiKey: { AIKeychain.lookup(for: $0, backend: sharedCloudKeychain).keyValue }
        ).get()
        XCTAssertEqual(updatedEndpoint.apiKey, "fake-mac-key-2222")
        XCTAssertEqual(updatedEndpoint.url.host, "api.openai.com")
    }

    func testManualEntryOnIPhoneWorksWithoutICloudSyncAndRespectsItem25() throws {
        let phoneKeychain = PhoneMockKeychainBackend()
        let phoneDefaults = try makeDefaults()

        // Fresh iPhone with nothing synced yet.
        XCTAssertEqual(AISettings.syncWithKeychain(defaults: phoneDefaults, backend: phoneKeychain), .none)

        // User types address, model and key by hand on iPhone.
        phoneDefaults.set("https://api.deepseek.com/v1", forKey: AISettings.baseURLKey)
        phoneDefaults.set("deepseek-chat", forKey: AISettings.modelKey)
        phoneDefaults.set(CloudProvider.openAICompatible.rawValue, forKey: AISettings.providerKey)
        phoneDefaults.set(AIEngine.cloud.rawValue, forKey: AISettings.engineKey)
        XCTAssertTrue(
            AISettings.keepKey(
                "fake-phone-manual-key",
                forAddress: "https://api.deepseek.com/v1",
                model: "deepseek-chat",
                defaults: phoneDefaults,
                backend: phoneKeychain
            )
        )

        let ready = AISettings.load(from: phoneDefaults)
        let endpoint = try NoteOrganizerFactory.cloudEndpoint(
            settings: ready,
            apiKey: { AIKeychain.lookup(for: $0, backend: phoneKeychain).keyValue }
        ).get()
        XCTAssertEqual(endpoint.apiKey, "fake-phone-manual-key")

        // Item 25: changing address on iPhone to another host without typing a new key
        // never sends the saved key there and does not revert on next sync.
        phoneDefaults.set("https://other.example.com/v1", forKey: AISettings.baseURLKey)
        XCTAssertEqual(AISettings.syncWithKeychain(defaults: phoneDefaults, backend: phoneKeychain), .upToDate)
        let changed = AISettings.load(from: phoneDefaults)
        XCTAssertEqual(changed.baseURL, "https://other.example.com/v1")
        XCTAssertEqual(changed.keyHost, "api.deepseek.com")
        let refused = NoteOrganizerFactory.cloudEndpoint(
            settings: changed,
            apiKey: { AIKeychain.lookup(for: $0, backend: phoneKeychain).keyValue }
        )
        XCTAssertEqual(refused, .failure(AIFailure(.notSetUp, detail: "no key")))
    }

    func testSyncedSetupWithMismatchedHostNeverSendsKeyOnIPhone() throws {
        let sharedCloudKeychain = PhoneMockKeychainBackend()
        let phoneDefaults = try makeDefaults()

        let mismatched = SyncedAISetup(
            baseURL: "https://evil.example.com/v1",
            model: "fake-model",
            apiKey: "fake-secret-for-deepseek",
            keyHost: "api.deepseek.com",
            revision: "rev-bad"
        )
        XCTAssertFalse(mismatched.keyFitsAddress)
        XCTAssertEqual(AIKeychain.saveSyncedSetup(mismatched, backend: sharedCloudKeychain), .savedSynced)

        let loaded = AISettings.loadSynced(from: phoneDefaults, backend: sharedCloudKeychain)
        let endpoint = NoteOrganizerFactory.cloudEndpoint(
            settings: loaded,
            apiKey: { AIKeychain.lookup(for: $0, backend: sharedCloudKeychain).keyValue }
        )
        XCTAssertEqual(endpoint, .failure(AIFailure(.notSetUp, detail: "no key")))
    }

    @MainActor
    func testAddressValidationAndFailureFormatting() {
        XCTAssertTrue(PhoneAIModelSheet.looksLikeAddress("https://api.deepseek.com/v1"))
        XCTAssertTrue(PhoneAIModelSheet.looksLikeAddress("http://localhost:8080/v1"))
        XCTAssertFalse(PhoneAIModelSheet.looksLikeAddress("api.deepseek.com/v1"))
        XCTAssertFalse(PhoneAIModelSheet.looksLikeAddress("https://"))
        XCTAssertFalse(PhoneAIModelSheet.looksLikeAddress(""))

        let failure = AIFailure(.badKey, status: 401, detail: "invalid key")
        XCTAssertFalse(PhoneAIModelSheet.failureMessage(failure).isEmpty)
        XCTAssertEqual(PhoneAIModelSheet.failureDetails(failure), "HTTP 401 · invalid key")

        let periodQuota = AIFailure(.periodQuotaExhausted, status: 429, detail: "5-hour window exhausted")
        let periodMessage = PhoneAIModelSheet.failureMessage(periodQuota)
        XCTAssertFalse(periodMessage.isEmpty)
        XCTAssertFalse(periodMessage.lowercased().contains("top it up"), "Period quota cooldown must not ask the user to top up")
    }

    func testMacPresetSetupSyncsProviderAndPresetIDToIPhone() throws {
        let sharedCloudKeychain = PhoneMockKeychainBackend()
        let macDefaults = try makeDefaults()
        let phoneDefaults = try makeDefaults()

        XCTAssertTrue(
            AISettings.keepKey(
                "sk-sp-test123",
                forAddress: "https://coding.dashscope.aliyuncs.com/v1",
                model: "qwen3-coder-plus",
                providerID: "dashscope",
                presetID: "dashscope-coding-cn",
                defaults: macDefaults,
                backend: sharedCloudKeychain
            )
        )

        let phoneSettings = AISettings.loadSynced(from: phoneDefaults, backend: sharedCloudKeychain)
        XCTAssertEqual(phoneSettings.providerID, "dashscope")
        XCTAssertEqual(phoneSettings.presetID, "dashscope-coding-cn")
        XCTAssertEqual(phoneSettings.resolvedPreset?.id, "dashscope-coding-cn")
        XCTAssertEqual(phoneSettings.keyHost, "coding.dashscope.aliyuncs.com")
    }

    func testIPhoneOnDeviceWordingDoesNotMentionMacOrMacOS26() {
        let osReason = AppleOnDeviceOrganizer.unsupportedOSReason()
        XCTAssertTrue(osReason.contains("iOS 26"), "Expected iOS 26 wording, got: \(osReason)")
        XCTAssertFalse(osReason.contains("macOS 26"), "iPhone wording must not say macOS 26")
        XCTAssertFalse(osReason.contains("this Mac"), "iPhone wording must not say this Mac")
        if let reason = AppleOnDeviceOrganizer.unavailableReason() {
            XCTAssertFalse(reason.contains("this Mac"), "iPhone unavailableReason must not say this Mac: \(reason)")
            XCTAssertFalse(reason.contains("macOS 26"), "iPhone unavailableReason must not say macOS 26: \(reason)")
        }
    }
}

private extension AIKeychain.Lookup {
    var keyValue: String? {
        if case .found(let value) = self { return value }
        return nil
    }
}

private final class PhoneMockKeychainBackend: AIKeychainBackend, @unchecked Sendable {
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
            guard let data = storage[makeKey(query)] else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, data)
        }
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        lock.withLock {
            let key = makeKey(query)
            guard storage[key] != nil else { return errSecItemNotFound }
            if let data = attributes[kSecValueData as String] as? Data {
                storage[key] = data
            }
            return errSecSuccess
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
            guard storage.removeValue(forKey: makeKey(query)) != nil else { return errSecItemNotFound }
            return errSecSuccess
        }
    }
}
