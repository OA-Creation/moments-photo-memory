import Foundation
import MomentsCore
import Security
import SwiftUI
import UIKit
import XCTest
@testable import MomentsPhone

/// Verifies iPhone-side adaptive reasoning effort capability classification,
/// iCloud Keychain sync of `reasoningEffort`, and `PhoneAIModelSheet` hosting.
final class PhoneAIAdaptiveReasoningTests: XCTestCase {
    private func makeDefaults() throws -> UserDefaults {
        let name = "PhoneAIAdaptiveReasoningTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    func testMacSyncedReasoningEffortArrivesOnIPhoneAndFlowsIntoEndpoint() throws {
        let sharedKeychain = PhoneAdaptiveMockKeychainBackend()
        let macDefaults = try makeDefaults()
        let phoneDefaults = try makeDefaults()

        XCTAssertTrue(
            AISettings.keepKey(
                "fake-mac-key-reasoning",
                forAddress: "https://api.openai.com/v1",
                model: "gpt-5",
                reasoningEffort: "medium",
                defaults: macDefaults,
                backend: sharedKeychain
            )
        )

        let phoneSettings = AISettings.loadSynced(from: phoneDefaults, backend: sharedKeychain)
        XCTAssertEqual(phoneSettings.reasoningEffort, "medium")

        let endpoint = try NoteOrganizerFactory.cloudEndpoint(
            settings: phoneSettings,
            apiKey: { AIKeychain.lookup(for: $0, backend: sharedKeychain).keyValue }
        ).get()
        XCTAssertEqual(endpoint.reasoningEffort, .medium)

        // Resetting back to automatic ("") clears the keychain override cleanly.
        XCTAssertTrue(
            AISettings.syncMetadataToKeychain(
                address: "https://api.openai.com/v1",
                model: "gpt-5",
                reasoningEffort: "",
                defaults: macDefaults,
                backend: sharedKeychain
            )
        )
        let refreshed = AISettings.loadSynced(from: phoneDefaults, backend: sharedKeychain)
        XCTAssertEqual(refreshed.reasoningEffort, "")
        let refreshedEndpoint = try NoteOrganizerFactory.cloudEndpoint(
            settings: refreshed,
            apiKey: { AIKeychain.lookup(for: $0, backend: sharedKeychain).keyValue }
        ).get()
        XCTAssertEqual(refreshedEndpoint.reasoningEffort, .low)
    }

    func testLegacySyncedKeychainPayloadWithoutReasoningEffortDefaultsToAutomatic() throws {
        let sharedKeychain = PhoneAdaptiveMockKeychainBackend()
        let phoneDefaults = try makeDefaults()
        let legacyJSON = Data(#"""
        {
          "version": 1,
          "revision": "rev-old-1",
          "baseURL": "https://generativelanguage.googleapis.com/v1beta/openai",
          "model": "gemini-2.5-flash",
          "apiKey": "fake-legacy-gemini-key",
          "keyHost": "generativelanguage.googleapis.com"
        }
        """#.utf8)
        var item = AIKeychain.syncedSetupQuery()
        item[kSecValueData as String] = legacyJSON
        XCTAssertEqual(sharedKeychain.add(item), errSecSuccess)

        let phoneSettings = AISettings.loadSynced(from: phoneDefaults, backend: sharedKeychain)
        XCTAssertEqual(phoneSettings.reasoningEffort, "")

        let endpoint = try NoteOrganizerFactory.cloudEndpoint(
            settings: phoneSettings,
            apiKey: { AIKeychain.lookup(for: $0, backend: sharedKeychain).keyValue }
        ).get()
        XCTAssertEqual(endpoint.reasoningEffort, AIReasoningEffort.none)
    }

    @MainActor
    func testPhoneAIModelSheetConstructsCleanlyAcrossCapabilityCategories() {
        let previousURL = AISettings.store.string(forKey: AISettings.baseURLKey)
        let previousModel = AISettings.store.string(forKey: AISettings.modelKey)
        let previousEffort = AISettings.store.string(forKey: AISettings.reasoningEffortKey)
        let previousEngine = AISettings.store.string(forKey: AISettings.engineKey)
        defer {
            if let previousURL { AISettings.store.set(previousURL, forKey: AISettings.baseURLKey) } else { AISettings.store.removeObject(forKey: AISettings.baseURLKey) }
            if let previousModel { AISettings.store.set(previousModel, forKey: AISettings.modelKey) } else { AISettings.store.removeObject(forKey: AISettings.modelKey) }
            if let previousEffort { AISettings.store.set(previousEffort, forKey: AISettings.reasoningEffortKey) } else { AISettings.store.removeObject(forKey: AISettings.reasoningEffortKey) }
            if let previousEngine { AISettings.store.set(previousEngine, forKey: AISettings.engineKey) } else { AISettings.store.removeObject(forKey: AISettings.engineKey) }
        }

        AISettings.store.set(AIEngine.cloud.rawValue, forKey: AISettings.engineKey)
        for (url, model) in [
            ("https://api.deepseek.com/v1", "deepseek-chat"),
            ("https://generativelanguage.googleapis.com/v1beta/openai", "gemini-2.5-flash"),
            ("https://api.openai.com/v1", "o3"),
            ("https://open.bigmodel.cn/api/paas/v4", "glm-4.5"),
        ] {
            AISettings.store.set(url, forKey: AISettings.baseURLKey)
            AISettings.store.set(model, forKey: AISettings.modelKey)
            AISettings.store.set("", forKey: AISettings.reasoningEffortKey)
            let host = UIHostingController(rootView: PhoneAIModelSheet())
            XCTAssertNotNil(host.view)
        }
    }
}

private extension AIKeychain.Lookup {
    var keyValue: String? {
        if case .found(let value) = self { return value }
        return nil
    }
}

private final class PhoneAdaptiveMockKeychainBackend: AIKeychainBackend, @unchecked Sendable {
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
