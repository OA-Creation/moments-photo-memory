import Foundation
import MomentsCore
import Security
import XCTest
@testable import Moments

/// Verifies adaptive reasoning effort persistence, backward-compatible iCloud
/// Keychain sync, endpoint wiring, and localized labels on macOS.
final class AIAdaptiveReasoningSettingsTests: XCTestCase {
    private func makeDefaults() throws -> UserDefaults {
        let name = "AIAdaptiveReasoningSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    func testReasoningEffortDefaultsAndPersistsInUserDefaults() throws {
        let defaults = try makeDefaults()
        XCTAssertEqual(AISettings.load(from: defaults).reasoningEffort, "")

        defaults.set("high", forKey: AISettings.reasoningEffortKey)
        XCTAssertEqual(AISettings.load(from: defaults).reasoningEffort, "high")
    }

    func testSyncedAISetupDecodesLegacyPayloadWithoutReasoningEffort() throws {
        let legacyJSON = Data(#"""
        {
          "version": 1,
          "revision": "legacy-rev-1",
          "baseURL": "https://api.openai.com/v1",
          "model": "o3",
          "apiKey": "fake-legacy-key",
          "keyHost": "api.openai.com"
        }
        """#.utf8)
        let decoded = try JSONDecoder().decode(SyncedAISetup.self, from: legacyJSON)
        XCTAssertEqual(decoded.baseURL, "https://api.openai.com/v1")
        XCTAssertEqual(decoded.model, "o3")
        XCTAssertNil(decoded.reasoningEffort)
    }

    func testReasoningEffortSyncsViaKeychainOnSameHostAndRespectsItem25() throws {
        let backend = AdaptiveMockKeychainBackend()
        let defaults = try makeDefaults()

        XCTAssertTrue(
            AISettings.keepKey(
                "fake-openai-key",
                forAddress: "https://api.openai.com/v1",
                model: "o3",
                reasoningEffort: "medium",
                defaults: defaults,
                backend: backend
            )
        )
        XCTAssertEqual(AIKeychain.lookupSyncedSetup(backend: backend)?.reasoningEffort, "medium")

        // Updating reasoning effort on the same host updates the synced Keychain item.
        XCTAssertTrue(
            AISettings.syncMetadataToKeychain(
                address: "https://api.openai.com/v1",
                model: "o3",
                reasoningEffort: "high",
                defaults: defaults,
                backend: backend
            )
        )
        XCTAssertEqual(AIKeychain.lookupSyncedSetup(backend: backend)?.reasoningEffort, "high")

        // Another device applying the synced setup receives reasoningEffort.
        let otherDefaults = try makeDefaults()
        let loaded = AISettings.loadSynced(from: otherDefaults, backend: backend)
        XCTAssertEqual(loaded.reasoningEffort, "high")

        // Different host refuses to mutate the synced keychain item (item 25).
        XCTAssertFalse(
            AISettings.syncMetadataToKeychain(
                address: "https://other.example.com/v1",
                model: "o3",
                reasoningEffort: "low",
                defaults: defaults,
                backend: backend
            )
        )
        XCTAssertEqual(AIKeychain.lookupSyncedSetup(backend: backend)?.reasoningEffort, "high")
    }

    func testCloudEndpointAppliesAdaptiveEffortPerModelFamily() throws {
        var settings = AISettings()
        settings.provider = .openAICompatible

        // Non-reasoning model -> nil reasoningEffort.
        settings.baseURL = "https://api.openai.com/v1"
        settings.model = "gpt-4o"
        settings.keyHost = "api.openai.com"
        let gpt4o = try NoteOrganizerFactory.cloudEndpoint(settings: settings, apiKey: { _ in "fake-k" }).get()
        XCTAssertNil(gpt4o.reasoningEffort)

        // Pure reasoning model with empty preference -> .low (Recommended).
        settings.model = "o3"
        let o3Default = try NoteOrganizerFactory.cloudEndpoint(settings: settings, apiKey: { _ in "fake-k" }).get()
        XCTAssertEqual(o3Default.reasoningEffort, .low)

        // Explicit override -> .high.
        settings.reasoningEffort = "high"
        let o3High = try NoteOrganizerFactory.cloudEndpoint(settings: settings, apiKey: { _ in "fake-k" }).get()
        XCTAssertEqual(o3High.reasoningEffort, .high)

        // Hybrid model with automatic preference -> .none (Off Recommended).
        settings.baseURL = "https://generativelanguage.googleapis.com/v1beta/openai"
        settings.keyHost = "generativelanguage.googleapis.com"
        settings.model = "gemini-2.5-flash"
        settings.reasoningEffort = ""
        let flashDefault = try NoteOrganizerFactory.cloudEndpoint(settings: settings, apiKey: { _ in "fake-k" }).get()
        XCTAssertEqual(flashDefault.reasoningEffort, AIReasoningEffort.none)

        // Binary hybrid model with invalid stored "high" falls back to .none (Recommended).
        settings.baseURL = "https://open.bigmodel.cn/api/paas/v4"
        settings.keyHost = "open.bigmodel.cn"
        settings.model = "glm-4.5"
        settings.reasoningEffort = "high"
        let glmFallback = try NoteOrganizerFactory.cloudEndpoint(settings: settings, apiKey: { _ in "fake-k" }).get()
        XCTAssertEqual(glmFallback.reasoningEffort, AIReasoningEffort.none)
    }

    func testLocalizedLabelsMarkRecommendedOptionOnly() {
        let hybrid = AIReasoning.classifyModelOffline(baseURL: "https://generativelanguage.googleapis.com/v1beta/openai", model: "gemini-2.5-flash")
        let hybridNone = AISettings.reasoningEffortLabel(for: .none, capability: hybrid)
        let hybridLow = AISettings.reasoningEffortLabel(for: .low, capability: hybrid)
        XCTAssertNotEqual(hybridNone, hybridLow)
        XCTAssertFalse(hybridNone.isEmpty)

        let pure = AIReasoning.classifyModelOffline(baseURL: "https://api.openai.com/v1", model: "o3")
        let pureLow = AISettings.reasoningEffortLabel(for: .low, capability: pure)
        let pureHigh = AISettings.reasoningEffortLabel(for: .high, capability: pure)
        XCTAssertNotEqual(pureLow, pureHigh)
        XCTAssertNotEqual(pureLow, hybridLow, "Pure reasoning Low includes (Recommended), hybrid Low does not")
    }
}

private final class AdaptiveMockKeychainBackend: AIKeychainBackend, @unchecked Sendable {
    private struct Key: Hashable {
        let service: String
        let account: String
        let synchronizable: Bool
    }

    private let lock = NSLock()
    private var storage: [Key: Data] = [:]

    private func makeKey(_ query: [String: Any]) -> Key {
        Key(
            service: query[kSecAttrService as String] as? String ?? "",
            account: query[kSecAttrAccount as String] as? String ?? "",
            synchronizable: (query[kSecAttrSynchronizable as String] as? Bool) ?? false
        )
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
            if let data = attributes[kSecValueData as String] as? Data { storage[key] = data }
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
