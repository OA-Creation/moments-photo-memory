import Foundation
import MomentsCore
import Security
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Turns a note into structured fields. Implementations never see the photo,
/// its coordinates or anyone else's memories: only ``NoteOrganizerContext``.
public protocol NoteOrganizing: Sendable {
    var label: String { get }
    /// The words never leave this device (Apple's on-device model). Words
    /// such a model was given are never given to any other model
    /// (`PhotoNote.staysOnDevice`).
    var staysOnDevice: Bool { get }
    func organize(_ context: NoteOrganizerContext) async throws -> NoteOrganizerResult
    /// The same, for a person waiting (words just written) or for work that
    /// goes on by itself (words kept from failed tries): a cloud model is
    /// asked through `AIThrottle`, which never keeps a person waiting.
    func organize(_ context: NoteOrganizerContext, for priority: AIPriority) async throws -> NoteOrganizerResult
}

extension NoteOrganizing {
    public var staysOnDevice: Bool { false }

    public func organize(_ context: NoteOrganizerContext, for priority: AIPriority) async throws -> NoteOrganizerResult {
        try await organize(context)
    }
}

// MARK: - Settings

public enum AIEngine: String, CaseIterable, Sendable {
    case onDevice
    case cloud
}

public enum CloudProvider: String, CaseIterable, Sendable {
    case claude
    case openAICompatible

    public var defaultModel: String {
        switch self {
        // Haiku did as well as Opus on our note test set, at about 1/40 the cost.
        case .claude: return ClaudeModel.haiku.rawValue
        case .openAICompatible: return ""
        }
    }
}

/// The AI model choice, kept in UserDefaults. The API key lives in the Keychain.
public struct AISettings: Equatable, Sendable {
    public static let engineKey = "moments.ai.engine"
    public static let providerKey = "moments.ai.cloudProvider"
    public static let modelKey = "moments.ai.cloudModel"
    public static let baseURLKey = "moments.ai.cloudBaseURL"
    /// Stored reasoning effort override (`""` for automatic recommended default,
    /// or `none`, `enabled`, `low`, `medium`, `high`).
    public static let reasoningEffortKey = "moments.ai.reasoningEffort"
    /// On unless the person turns it off. The words are the memory either
    /// way; AI only adds next to them, marked and undoable.
    public static let enabledKey = "moments.ai.enabled"
    /// How many requests at once each service took lately (`AIThrottle`):
    /// a lane count and a time under a fingerprint of the address and model,
    /// never the key.
    public static let lanesKey = "moments.ai.lanes"
    /// The host of the address the custom model's key was typed for: the
    /// key goes there only, whatever address is kept (12-05 review, item 25).
    public static let keyHostKey = "moments.ai.keyHost"
    /// Revision of the last iCloud Keychain custom AI setup applied on this
    /// device, so remote updates from the person's other device apply once
    /// without clobbering an in-progress local edit to another host.
    public static let syncedRevisionKey = "moments.ai.syncedRevision"

    /// Where the choice is kept. UI tests keep theirs in a suite of their
    /// own, emptied at each launch, so no test changes the Mac's real setup.
    public static let store: UserDefaults = chosenStore()

    /// When Settings › AI last found the setup working (`aiSetupWorks`),
    /// for what waits on it while its page is closed: chapters the model
    /// missed are asked again (12-05 review, item 7).
    public static let setupWorksAtKey = "moments.ai.setupWorksAt"

    public static var setupWorksAt: Date? { store.object(forKey: setupWorksAtKey) as? Date }

    /// Settings › AI found the setup working: noted for later (only while
    /// chapters the model missed are asked again, `ChapterJudgeMisses`), and
    /// said to whatever is open now.
    @MainActor
    public static func noteSetupWorks(now: Date = .now) {
        if ChapterJudgeMisses.isEnabled { store.set(now, forKey: setupWorksAtKey) }
        NotificationCenter.default.post(name: .aiSetupWorks, object: nil)
    }

    private static func chosenStore() -> UserDefaults {
        #if DEBUG
        if underUITests, let suite = UserDefaults(suiteName: testSuiteName) {
            if !ProcessInfo.processInfo.arguments.contains("-MomentsUITestKeepAISettings") {
                suite.removePersistentDomain(forName: testSuiteName)
            }
            return suite
        }
        #endif
        return .standard
    }

    #if DEBUG
    /// A UI test's app: its AI keys stay in memory and its AI settings in a
    /// suite of their own, whichever test launch argument it has.
    static let underUITests = ProcessInfo.processInfo.arguments.contains("-MomentsUITesting")
        || ProcessInfo.processInfo.arguments.contains("-MomentsUITestStoreDirectory")
        || ProcessInfo.processInfo.arguments.contains("-MomentsPhoneScenario")
    static let testSuiteName = "com.momentsphotomemory.Moments.ui-testing.ai"

    /// Each UI test starts at the default AI setup, whatever address or
    /// model an earlier test typed (its key was only ever kept in memory).
    static func emptyTestStore() {
        guard store !== UserDefaults.standard else { return }
        store.removePersistentDomain(forName: testSuiteName)
    }
    #endif

    public var enabled = true
    public var engine: AIEngine = .onDevice
    /// `.claude` only for a key saved before the custom model; a custom
    /// model is `.openAICompatible`, whatever service its address names.
    public var provider: CloudProvider = .claude
    public var model: String = ""
    public var baseURL: String = ""
    /// Stored reasoning effort preference (`""` means automatic recommended tier).
    public var reasoningEffort: String = ""
    /// The host the custom model's key was typed for, "" when it was typed
    /// before any address (`AIKeyGuard.fits`).
    public var keyHost: String?

    public init() {}

    /// The on-device model when this Mac can run it, otherwise the cloud
    /// model (e.g. where Apple Intelligence isn't offered yet).
    public static var defaultEngine: AIEngine {
        AppleOnDeviceOrganizer.unavailableReason() == nil ? .onDevice : .cloud
    }

    /// A key saved for Anthropic before the custom model becomes the custom
    /// model's, with Anthropic's address, so nothing has to be typed again.
    /// Nothing changes when the Keychain can't be read (it is tried again
    /// next time), so a working setup is never dropped.
    public static func moveOldAnthropicSetup(
        defaults: UserDefaults = AISettings.store,
        lookup: (CloudProvider) -> AIKeychain.Lookup = AIKeychain.lookup(for:),
        store: ((String, CloudProvider) -> Bool)? = nil
    ) {
        let provider = defaults.string(forKey: providerKey).flatMap(CloudProvider.init(rawValue:)) ?? .claude
        guard provider == .claude else { return }
        switch lookup(.claude) {
        case .failed:
            return
        case .notFound:
            break
        case .found(let key):
            let rawModel = defaults.string(forKey: modelKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let effectiveModel = rawModel.isEmpty ? CloudProvider.claude.defaultModel : rawModel
            if let store {
                guard keepKey(key, forAddress: anthropicAddress, defaults: defaults, store: store) else { return }
            } else {
                guard keepKey(key, forAddress: anthropicAddress, model: effectiveModel, defaults: defaults) else { return }
            }
            defaults.set(anthropicAddress, forKey: baseURLKey)
            if rawModel.isEmpty { defaults.set(effectiveModel, forKey: modelKey) }
        }
        defaults.set(CloudProvider.openAICompatible.rawValue, forKey: providerKey)
    }

    static let anthropicAddress = "https://api.anthropic.com/v1"

    /// The custom model's key, just kept, is for `address`'s host only.
    public static func tieKey(toAddress address: String, defaults: UserDefaults = AISettings.store) {
        defaults.set(AIKeyGuard.tie(for: address), forKey: keyHostKey)
    }

    /// Keeps `key` as the custom model's, for `address`'s host only. While
    /// it goes into the keychain it is tied to no host, so the app stopping
    /// in between sends neither key anywhere new; if the keychain says no,
    /// the key kept before stays tied as it was.
    @discardableResult
    public static func keepKey(
        _ key: String,
        forAddress address: String,
        defaults: UserDefaults = AISettings.store,
        store: (String, CloudProvider) -> Bool = AIKeychain.setKey(_:for:)
    ) -> Bool {
        let before = defaults.string(forKey: keyHostKey)
        defaults.set(AIKeyGuard.keyBeingKept, forKey: keyHostKey)
        guard store(key, .openAICompatible) else {
            if let before { defaults.set(before, forKey: keyHostKey) } else { defaults.removeObject(forKey: keyHostKey) }
            return false
        }
        tieKey(toAddress: address, defaults: defaults)
        return true
    }

    /// Keeps `key` together with `address`, `model` and its host tie in the
    /// iCloud-synchronizable Keychain item so the person's Mac and iPhone
    /// share the custom setup. Preserves item 25's crash-safe host tie: while
    /// writing, `keyHost` is set to `AIKeyGuard.keyBeingKept`, and restored if
    /// the keychain refuses the write.
    @discardableResult
    public static func keepKey(
        _ key: String,
        forAddress address: String,
        model: String,
        reasoningEffort: String? = nil,
        defaults: UserDefaults = AISettings.store,
        backend: (any AIKeychainBackend)? = nil
    ) -> Bool {
        let beforeHost = defaults.string(forKey: keyHostKey)
        defaults.set(AIKeyGuard.keyBeingKept, forKey: keyHostKey)
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveEffort = (reasoningEffort ?? defaults.string(forKey: reasoningEffortKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedKey.isEmpty {
            guard AIKeychain.deleteSyncedSetup(backend: backend) else {
                restoreKeyHost(beforeHost, in: defaults)
                return false
            }
            defaults.removeObject(forKey: syncedRevisionKey)
            tieKey(toAddress: trimmedAddress, defaults: defaults)
            return true
        }
        let tie = AIKeyGuard.tie(for: trimmedAddress)
        let setup = SyncedAISetup(
            baseURL: trimmedAddress,
            model: trimmedModel,
            apiKey: trimmedKey,
            keyHost: tie,
            reasoningEffort: effectiveEffort.isEmpty ? nil : effectiveEffort
        )
        let saveOutcome = AIKeychain.saveSyncedSetup(setup, backend: backend)
        switch saveOutcome {
        case .failed:
            restoreKeyHost(beforeHost, in: defaults)
            return false
        case .savedSynced:
            AIKeychain.deleteLegacyKey(for: .openAICompatible, backend: backend)
            defaults.set(setup.revision, forKey: syncedRevisionKey)
            tieKey(toAddress: trimmedAddress, defaults: defaults)
            return true
        case .savedLocalFallback:
            // An unsigned build wrote the local fallback; remove any stale
            // legacy raw item so a later clear cannot resurrect an older key.
            AIKeychain.deleteLegacyKey(for: .openAICompatible, backend: backend)
            defaults.set(setup.revision, forKey: syncedRevisionKey)
            tieKey(toAddress: trimmedAddress, defaults: defaults)
            return true
        }
    }

    /// Updates the synced Keychain item's address, model name and reasoning effort
    /// when the person edited them on the *same* host the saved key belongs to.
    /// Never pairs a saved key with a different host (item 25).
    @discardableResult
    public static func syncMetadataToKeychain(
        address: String,
        model: String,
        reasoningEffort: String? = nil,
        defaults: UserDefaults = AISettings.store,
        backend: (any AIKeychainBackend)? = nil
    ) -> Bool {
        let keptHost = defaults.string(forKey: keyHostKey)
        let trimmedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEffort = (reasoningEffort ?? defaults.string(forKey: reasoningEffortKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedEffort: String? = trimmedEffort.isEmpty ? nil : trimmedEffort
        guard AIKeyGuard.fits(keyHost: keptHost, address: trimmedAddress) else { return false }
        let effectiveHost = keptHost ?? AIKeyGuard.tie(for: trimmedAddress)
        switch AIKeychain.lookupSyncedSetupWithOrigin(backend: backend) {
        case .failed:
            return false
        case .foundSynced(let existing):
            if existing.baseURL == trimmedAddress,
               existing.model == trimmedModel,
               existing.keyHost == effectiveHost,
               (existing.reasoningEffort ?? "") == trimmedEffort {
                return true
            }
            let updated = SyncedAISetup(
                baseURL: trimmedAddress,
                model: trimmedModel,
                apiKey: existing.apiKey,
                keyHost: effectiveHost,
                reasoningEffort: normalizedEffort
            )
            let saved = AIKeychain.saveSyncedSetup(updated, backend: backend)
            guard saved != .failed else { return false }
            defaults.set(updated.revision, forKey: syncedRevisionKey)
            return true
        case .foundLocalFallback(let existing):
            let updated = SyncedAISetup(
                baseURL: trimmedAddress,
                model: trimmedModel,
                apiKey: existing.apiKey,
                keyHost: effectiveHost,
                reasoningEffort: normalizedEffort
            )
            let saved = AIKeychain.saveSyncedSetup(updated, backend: backend)
            guard saved != .failed else { return false }
            if saved == .savedSynced {
                AIKeychain.deleteLocalFallbackSetup(backend: backend)
                AIKeychain.deleteLegacyKey(for: .openAICompatible, backend: backend)
            }
            defaults.set(updated.revision, forKey: syncedRevisionKey)
            return true
        case .notFound:
            guard case .found(let legacyKey) = AIKeychain.lookupLegacyKey(for: .openAICompatible, backend: backend) else {
                return false
            }
            let migrated = SyncedAISetup(
                baseURL: trimmedAddress,
                model: trimmedModel,
                apiKey: legacyKey,
                keyHost: effectiveHost,
                reasoningEffort: normalizedEffort
            )
            let saved = AIKeychain.saveSyncedSetup(migrated, backend: backend)
            guard saved != .failed else { return false }
            if saved == .savedSynced {
                AIKeychain.deleteLegacyKey(for: .openAICompatible, backend: backend)
            }
            defaults.set(migrated.revision, forKey: syncedRevisionKey)
            return true
        }
    }

    /// Outcome of reconciling local defaults with the iCloud Keychain item.
    public enum SyncOutcome: Equatable, Sendable {
        case appliedFromKeychain(SyncedAISetup)
        case migratedToSynced(SyncedAISetup)
        case promotedLocalFallback(SyncedAISetup)
        case keptLocalFallback
        case upToDate
        case none
        case skippedUnsafeTie
        case failed
    }

    /// Keeps `defaults` and the iCloud-synchronizable Keychain item in step:
    /// - Applies a newer synced setup from the person's other device into
    ///   `defaults` (never weakening item 25's host tie).
    /// - Promotes an unsigned build's local fallback item to synchronizable
    ///   once running signed.
    /// - Migrates a legacy local `.openAICompatible` key into the
    ///   synchronizable item without losing it; leaves everything untouched
    ///   if the Keychain cannot be read.
    @discardableResult
    public static func syncWithKeychain(
        defaults: UserDefaults = AISettings.store,
        backend: (any AIKeychainBackend)? = nil
    ) -> SyncOutcome {
        switch AIKeychain.lookupSyncedSetupWithOrigin(backend: backend) {
        case .failed:
            return .failed
        case .foundSynced(let synced):
            if defaults.string(forKey: syncedRevisionKey) != synced.revision {
                applySynced(synced, to: defaults)
                return .appliedFromKeychain(synced)
            }
            return .upToDate
        case .foundLocalFallback(let localSetup):
            if AIKeychain.saveSyncedSetup(localSetup, allowLocalFallback: false, backend: backend) == .savedSynced {
                AIKeychain.deleteLocalFallbackSetup(backend: backend)
                AIKeychain.deleteLegacyKey(for: .openAICompatible, backend: backend)
                if defaults.string(forKey: syncedRevisionKey) != localSetup.revision {
                    applySynced(localSetup, to: defaults)
                }
                return .promotedLocalFallback(localSetup)
            }
            if defaults.string(forKey: syncedRevisionKey) != localSetup.revision {
                applySynced(localSetup, to: defaults)
                return .appliedFromKeychain(localSetup)
            }
            return .keptLocalFallback
        case .notFound:
            switch AIKeychain.lookupLegacyKey(for: .openAICompatible, backend: backend) {
            case .failed:
                return .failed
            case .notFound:
                return .none
            case .found(let legacyKey):
                tieKeptKey(defaults: defaults)
                let baseURL = (defaults.string(forKey: baseURLKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let model = (defaults.string(forKey: modelKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let keyHost = defaults.string(forKey: keyHostKey) ?? AIKeyGuard.tie(for: baseURL)
                if keyHost == AIKeyGuard.keyBeingKept {
                    return .skippedUnsafeTie
                }
                // Never pair a legacy key with an address on another host (item 25).
                let matchesAddress = AIKeyGuard.isFor(keyHost: keyHost, address: baseURL)
                let storedEffort = (defaults.string(forKey: reasoningEffortKey) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let migrated = SyncedAISetup(
                    baseURL: matchesAddress ? baseURL : "",
                    model: matchesAddress ? model : "",
                    apiKey: legacyKey,
                    keyHost: keyHost,
                    reasoningEffort: (matchesAddress && !storedEffort.isEmpty) ? storedEffort : nil
                )
                switch AIKeychain.saveSyncedSetup(migrated, allowLocalFallback: false, backend: backend) {
                case .savedSynced:
                    AIKeychain.deleteLegacyKey(for: .openAICompatible, backend: backend)
                    defaults.set(migrated.revision, forKey: syncedRevisionKey)
                    return .migratedToSynced(migrated)
                case .savedLocalFallback:
                    // Keep the legacy item untouched until a signed build can
                    // migrate it into iCloud Keychain.
                    return .keptLocalFallback
                case .failed:
                    return .failed
                }
            }
        }
    }

    private static func applySynced(_ synced: SyncedAISetup, to defaults: UserDefaults) {
        defaults.set(synced.baseURL, forKey: baseURLKey)
        defaults.set(synced.model, forKey: modelKey)
        defaults.set(synced.reasoningEffort ?? "", forKey: reasoningEffortKey)
        defaults.set(synced.keyHost, forKey: keyHostKey)
        defaults.set(CloudProvider.openAICompatible.rawValue, forKey: providerKey)
        if defaults.object(forKey: engineKey) == nil, synced.keyFitsAddress, !synced.model.isEmpty {
            defaults.set(AIEngine.cloud.rawValue, forKey: engineKey)
        }
        defaults.set(synced.revision, forKey: syncedRevisionKey)
    }

    private static func restoreKeyHost(_ before: String?, in defaults: UserDefaults) {
        if let before {
            defaults.set(before, forKey: keyHostKey)
        } else {
            defaults.removeObject(forKey: keyHostKey)
        }
    }

    /// Reconciles `defaults` with iCloud Keychain (migrating a legacy Mac key
    /// or pulling a newer setup synced from another device), then loads.
    public static func loadSynced(
        from defaults: UserDefaults = AISettings.store,
        backend: (any AIKeychainBackend)? = nil
    ) -> AISettings {
        syncWithKeychain(defaults: defaults, backend: backend)
        return load(from: defaults)
    }

    /// A key kept before keys were tied stays with the address it was used
    /// with. At launch, without reading the keychain.
    public static func tieKeptKey(defaults: UserDefaults = AISettings.store) {
        guard defaults.object(forKey: keyHostKey) == nil else { return }
        tieKey(toAddress: defaults.string(forKey: baseURLKey) ?? "", defaults: defaults)
    }

    public static func load(from defaults: UserDefaults = AISettings.store) -> AISettings {
        var settings = AISettings()
        settings.enabled = defaults.object(forKey: enabledKey) as? Bool ?? true
        settings.engine = defaults.string(forKey: engineKey).flatMap(AIEngine.init(rawValue:)) ?? defaultEngine
        settings.provider = defaults.string(forKey: providerKey).flatMap(CloudProvider.init(rawValue:)) ?? .claude
        settings.model = defaults.string(forKey: modelKey) ?? ""
        settings.baseURL = defaults.string(forKey: baseURLKey) ?? ""
        settings.reasoningEffort = defaults.string(forKey: reasoningEffortKey) ?? ""
        settings.keyHost = defaults.string(forKey: keyHostKey)
        return settings
    }

    /// Localized display label for a reasoning effort option, appending
    /// `(Recommended)` when it matches the capability's recommended default.
    public static func reasoningEffortLabel(
        for effort: AIReasoningEffort,
        capability: AIReasoningCapability
    ) -> String {
        let isRecommended = capability.recommended == effort
        switch effort {
        case .none:
            return isRecommended ? String(localized: "Off (Recommended)") : String(localized: "Off")
        case .enabled:
            return String(localized: "On")
        case .low:
            return isRecommended ? String(localized: "Low (Recommended)") : String(localized: "Low")
        case .medium:
            return String(localized: "Medium")
        case .high:
            return String(localized: "High")
        }
    }
}

/// The custom AI setup kept together in one iCloud-synchronizable Keychain
/// item so the address, model name, API key and key-host tie travel together
/// between a person's Mac and iPhone without changing CloudKit records.
public struct SyncedAISetup: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var revision: String
    public var baseURL: String
    public var model: String
    public var apiKey: String
    /// The host `apiKey` was typed for (12-05 review, item 25).
    public var keyHost: String
    /// Optional reasoning effort override (`nil` means automatic recommended tier).
    /// Existing keychain payloads without this key decode cleanly as `nil`.
    public var reasoningEffort: String?

    public init(
        baseURL: String,
        model: String,
        apiKey: String,
        keyHost: String? = nil,
        revision: String = UUID().uuidString,
        reasoningEffort: String? = nil
    ) {
        self.version = Self.currentVersion
        self.revision = revision
        self.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.keyHost = keyHost ?? AIKeyGuard.tie(for: self.baseURL)
        let trimmedEffort = reasoningEffort?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.reasoningEffort = trimmedEffort.isEmpty ? nil : trimmedEffort
    }

    /// True only when the key is non-empty and tied to `baseURL`'s own host
    /// (item 25: the key goes nowhere else).
    public var keyFitsAddress: Bool {
        !apiKey.isEmpty && AIKeyGuard.fits(keyHost: keyHost, address: baseURL)
    }
}

/// Abstraction over Keychain Services so unit tests verify the exact queries
/// (including `kSecAttrSynchronizable`, `kSecUseDataProtectionKeychain`,
/// `kSecAttrAccessible`, legacy migration and `errSecMissingEntitlement`
/// fallback) without touching the real Keychain.
public protocol AIKeychainBackend: Sendable {
    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, data: Data?)
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus
    func add(_ item: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}

private struct SystemKeychainBackend: AIKeychainBackend {
    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result as? Data)
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func add(_ item: [String: Any]) -> OSStatus {
        SecItemAdd(item as CFDictionary, nil)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}

#if DEBUG
/// In-memory stand-in for Keychain Services used under UI tests and unit tests
/// so no test ever reads or writes the host's real Keychain.
final class InMemoryKeychainBackend: AIKeychainBackend, @unchecked Sendable {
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

/// Stores cloud API keys and the synced custom AI setup in the Keychain.
/// The custom setup uses an iCloud-synchronizable Data Protection Keychain
/// item (`kSecAttrSynchronizable = true`, `kSecAttrAccessibleAfterFirstUnlock`)
/// so a setup configured on the Mac arrives automatically on the person's
/// iPhone. Unsigned builds without the Data Protection Keychain entitlement
/// (`errSecMissingEntitlement`) fall back cleanly to the local keychain.
public enum AIKeychain {
    public static let service = "Moments AI"
    public static let syncedSetupAccount = "syncedCustomSetup"

    private static let systemBackend = SystemKeychainBackend()

    #if DEBUG
    /// UI tests and unit tests keep keys in memory, never in the host's real
    /// keychain: a test build can't read an item an earlier build saved
    /// without asking, and a test must leave no key behind.
    static let keepsKeysInMemory = AISettings.underUITests || UnitTestHostDelegate.isUnitTestHost
    private static let inMemoryBackend = InMemoryKeychainBackend()

    static func resetInMemoryForTesting() {
        inMemoryBackend.clearAll()
    }
    #endif

    private static func resolvedBackend(_ backend: (any AIKeychainBackend)?) -> any AIKeychainBackend {
        if let backend { return backend }
        #if DEBUG
        if keepsKeysInMemory { return inMemoryBackend }
        #endif
        return systemBackend
    }

    /// A key, no key, or a Keychain that could not be read (locked, or
    /// access denied), which is not the same as no key.
    public enum Lookup: Equatable, Sendable {
        case found(String)
        case notFound
        case failed
    }

    /// Result of reading the synced custom setup item.
    public enum SyncedLookup: Equatable, Sendable {
        case foundSynced(SyncedAISetup)
        case foundLocalFallback(SyncedAISetup)
        case notFound
        case failed
    }

    /// Result of saving the synced custom setup item.
    public enum SaveOutcome: Equatable, Sendable {
        case savedSynced
        case savedLocalFallback
        case failed
    }

    public static func lookup(for provider: CloudProvider) -> Lookup {
        lookup(for: provider, backend: nil)
    }

    public static func lookup(
        for provider: CloudProvider,
        backend: (any AIKeychainBackend)?
    ) -> Lookup {
        if provider == .openAICompatible {
            switch lookupSyncedSetupWithOrigin(backend: backend) {
            case .foundSynced(let setup), .foundLocalFallback(let setup):
                return setup.apiKey.isEmpty ? .notFound : .found(setup.apiKey)
            case .failed:
                return .failed
            case .notFound:
                return lookupLegacyKey(for: .openAICompatible, backend: backend)
            }
        }
        return lookupLegacyKey(for: provider, backend: backend)
    }

    public static func key(for provider: CloudProvider) -> String? {
        if case .found(let value) = lookup(for: provider) { return value }
        return nil
    }

    public static func lookupSyncedSetup(backend: (any AIKeychainBackend)? = nil) -> SyncedAISetup? {
        switch lookupSyncedSetupWithOrigin(backend: backend) {
        case .foundSynced(let setup), .foundLocalFallback(let setup):
            return setup
        case .notFound, .failed:
            return nil
        }
    }

    public static func lookupSyncedSetupWithOrigin(backend: (any AIKeychainBackend)? = nil) -> SyncedLookup {
        let store = resolvedBackend(backend)
        let primary = readSyncedItem(query: syncedSetupQuery(), from: store)
        switch primary {
        case .found(let setup):
            return .foundSynced(setup)
        case .failed:
            return .failed
        case .notFound, .missingEntitlement:
            let fallback = readSyncedItem(query: localFallbackSetupQuery(), from: store)
            switch fallback {
            case .found(let setup):
                return .foundLocalFallback(setup)
            case .notFound, .missingEntitlement:
                return .notFound
            case .failed:
                return .failed
            }
        }
    }

    @discardableResult
    public static func saveSyncedSetup(
        _ setup: SyncedAISetup,
        allowLocalFallback: Bool = true,
        backend: (any AIKeychainBackend)? = nil
    ) -> SaveOutcome {
        guard let data = try? JSONEncoder().encode(setup) else { return .failed }
        let store = resolvedBackend(backend)
        let syncStatus = upsert(data: data, query: syncedSetupQuery(), accessible: kSecAttrAccessibleAfterFirstUnlock, in: store)
        if syncStatus == errSecSuccess {
            return .savedSynced
        }
        if syncStatus == errSecMissingEntitlement, allowLocalFallback {
            let localStatus = upsert(data: data, query: localFallbackSetupQuery(), accessible: nil, in: store)
            return localStatus == errSecSuccess ? .savedLocalFallback : .failed
        }
        return .failed
    }

    @discardableResult
    public static func deleteSyncedSetup(backend: (any AIKeychainBackend)? = nil) -> Bool {
        let store = resolvedBackend(backend)
        let syncStatus = store.delete(syncedSetupQuery())
        let syncOK = syncStatus == errSecSuccess || syncStatus == errSecItemNotFound || syncStatus == errSecMissingEntitlement
        let localStatus = store.delete(localFallbackSetupQuery())
        let localOK = localStatus == errSecSuccess || localStatus == errSecItemNotFound
        let legacyStatus = store.delete(legacyQuery(.openAICompatible))
        let legacyOK = legacyStatus == errSecSuccess || legacyStatus == errSecItemNotFound
        return syncOK && localOK && legacyOK
    }

    static func deleteLocalFallbackSetup(backend: (any AIKeychainBackend)? = nil) {
        _ = resolvedBackend(backend).delete(localFallbackSetupQuery())
    }

    public static func lookupLegacyKey(
        for provider: CloudProvider,
        backend: (any AIKeychainBackend)? = nil
    ) -> Lookup {
        let store = resolvedBackend(backend)
        var query = legacyQuery(provider)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, data) = store.copyMatching(query)
        if status == errSecItemNotFound { return .notFound }
        guard status == errSecSuccess, let data,
              let value = String(data: data, encoding: .utf8) else { return .failed }
        return value.isEmpty ? .notFound : .found(value)
    }

    static func deleteLegacyKey(
        for provider: CloudProvider,
        backend: (any AIKeychainBackend)? = nil
    ) {
        _ = resolvedBackend(backend).delete(legacyQuery(provider))
    }

    @discardableResult
    public static func setKey(_ value: String, for provider: CloudProvider) -> Bool {
        setKey(value, for: provider, backend: nil)
    }

    @discardableResult
    public static func setKey(
        _ value: String,
        for provider: CloudProvider,
        backend: (any AIKeychainBackend)?
    ) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let store = resolvedBackend(backend)
        if provider == .openAICompatible {
            if trimmed.isEmpty {
                return deleteSyncedSetup(backend: store)
            }
            // Direct single-key writes (e.g. UI-test launch argument) replace
            // any previous synced setup so `lookup(for: .openAICompatible)`
            // reads back the key just written.
            _ = store.delete(syncedSetupQuery())
            _ = store.delete(localFallbackSetupQuery())
        }
        _ = store.delete(legacyQuery(provider))
        guard !trimmed.isEmpty else { return true }
        var item = legacyQuery(provider)
        item[kSecValueData as String] = Data(trimmed.utf8)
        return store.add(item) == errSecSuccess
    }

    private enum RawRead {
        case found(SyncedAISetup)
        case notFound
        case missingEntitlement
        case failed
    }

    private static func readSyncedItem(query base: [String: Any], from store: any AIKeychainBackend) -> RawRead {
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, data) = store.copyMatching(query)
        if status == errSecItemNotFound { return .notFound }
        if status == errSecMissingEntitlement { return .missingEntitlement }
        guard status == errSecSuccess, let data,
              let setup = try? JSONDecoder().decode(SyncedAISetup.self, from: data) else {
            return .failed
        }
        return setup.apiKey.isEmpty ? .notFound : .found(setup)
    }

    private static func upsert(
        data: Data,
        query: [String: Any],
        accessible: CFString?,
        in store: any AIKeychainBackend
    ) -> OSStatus {
        var attributes: [String: Any] = [kSecValueData as String: data]
        if let accessible {
            attributes[kSecAttrAccessible as String] = accessible
        }
        let updateStatus = store.update(query, attributes: attributes)
        if updateStatus == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            if let accessible {
                item[kSecAttrAccessible as String] = accessible
            }
            return store.add(item)
        }
        return updateStatus
    }

    /// Primary iCloud-synchronizable Data Protection Keychain query.
    /// Does not hardcode `kSecAttrAccessGroup` so signed builds automatically
    /// use the first group in `keychain-access-groups` (shared between Mac and
    /// iPhone) and ad-hoc Simulator builds work without a team ID.
    public static func syncedSetupQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: syncedSetupAccount,
            kSecAttrSynchronizable as String: kCFBooleanTrue as Any
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = kCFBooleanTrue as Any
        #endif
        return query
    }

    /// Non-synchronizable local fallback used only when the host process lacks
    /// the Data Protection Keychain entitlement (unsigned dev/CI builds).
    public static func localFallbackSetupQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: syncedSetupAccount
        ]
    }

    /// Legacy local login keychain query (identical to pre-S5 `AIKeychain`).
    public static func legacyQuery(_ provider: CloudProvider) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.rawValue
        ]
    }
}

// MARK: - Choosing a model

public enum NoteOrganizerFactory {
    /// The organizers to try, in order: none while AI is turned off. A
    /// model that isn't set up, can't run here or can't be reached moves on
    /// to the next; any other failure stops (see `PhotoNoteService`). With
    /// the on-device model chosen, the custom model is tried when this Mac
    /// can't run Apple's (it fails as not set up when none was).
    public static func organizers(
        settings: AISettings = .loadSynced(),
        apiKey: (CloudProvider) -> String? = AIKeychain.key(for:)
    ) -> [any NoteOrganizing] {
        guard settings.enabled else { return [] }
        let cloud = cloudOrganizer(settings: settings, apiKey: apiKey)
        switch settings.engine {
        case .cloud:
            return [cloud]
        case .onDevice:
            return [AppleOnDeviceOrganizer(), cloud]
        }
    }

    /// The custom model, asked like every other question (`AIService`).
    static func cloudOrganizer(settings: AISettings, apiKey: (CloudProvider) -> String?) -> CloudOrganizer {
        CloudOrganizer(endpoint: cloudEndpoint(settings: settings, apiKey: apiKey))
    }

    /// Where the custom model is: an address, a model name and a key the
    /// person typed, spoken to as an OpenAI-compatible chat API, or as
    /// Anthropic's own API when the address is Anthropic's. A key saved for
    /// Anthropic before the custom model keeps working until Settings moves
    /// it over. `.notSetUp` while something is missing, and while the key
    /// kept was typed for another host than the address's.
    static func cloudEndpoint(
        settings: AISettings,
        apiKey: (CloudProvider) -> String? = AIKeychain.key(for:)
    ) -> Result<AIEndpoint, AIFailure> {
        if settings.provider == .claude {
            // Set up before the custom model; an address left from trying
            // another service then was never in use.
            let key = apiKey(.claude)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !key.isEmpty else { return .failure(AIFailure(.notSetUp, detail: "no key")) }
            let trimmedModel = settings.model.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveModel = trimmedModel.isEmpty ? ClaudeModel.haiku.rawValue : trimmedModel
            let effort = AIReasoning.wireEffort(
                baseURL: AISettings.anthropicAddress,
                model: effectiveModel,
                stored: settings.reasoningEffort
            )
            return .success(.anthropic(apiKey: key, model: settings.model, reasoningEffort: effort))
        }
        // The key goes only where it was typed for (12-05 review, item 25).
        let fits: Bool = AIKeyGuard.fits(keyHost: settings.keyHost, address: settings.baseURL)
        let effort = AIReasoning.wireEffort(
            baseURL: settings.baseURL,
            model: settings.model,
            stored: settings.reasoningEffort
        )
        return AIEndpoint.custom(
            address: settings.baseURL,
            model: settings.model,
            apiKey: fits ? apiKey(.openAICompatible) : nil,
            reasoningEffort: effort
        )
    }
}

// MARK: - Apple on-device model

public struct AppleOnDeviceOrganizer: NoteOrganizing {
    public init() {}

    public var label: String { String(localized: "On-device model") }
    public var staysOnDevice: Bool { true }

    /// nil when the model can run now, otherwise why not.
    public static func unavailableReason() -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return nil
            case .unavailable(.appleIntelligenceNotEnabled):
                return String(localized: "Turn on Apple Intelligence in System Settings to use the on-device model.")
            case .unavailable(.modelNotReady):
                return String(localized: "The on-device model is still downloading. Try again later.")
            case .unavailable(.deviceNotEligible):
                // Also what a Mac reports where Apple Intelligence isn't
                // offered yet, such as Macs sold in mainland China.
                return String(localized: "Not available yet for this Mac's region or model. Use a cloud model for now.")
            case .unavailable:
                return String(localized: "Not available on this Mac right now. Use a cloud model for now.")
            }
        }
        #endif
        return String(localized: "The on-device model needs macOS 26 or later with Apple Intelligence.")
    }

    public func organize(_ context: NoteOrganizerContext) async throws -> NoteOrganizerResult {
        if let reason = Self.unavailableReason() { throw AIFailure(.unavailable, detail: reason) }
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *) {
            let session = LanguageModelSession(instructions: NotePrompt.instructions)
            let response = try await session.respond(to: NotePrompt.message(for: context), generating: GeneratedNote.self)
            let note = response.content
            func clean(_ value: String) -> String? {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            return NoteOrganizerResult(
                placeName: clean(note.placeName),
                placeDescription: clean(note.placeDescription),
                memory: clean(note.memory),
                memoryScope: clean(note.memoryScope)
            )
        }
        #endif
        throw AIFailure(.unavailable, detail: String(localized: "The on-device model needs macOS 26 or later with Apple Intelligence."))
    }
}

#if canImport(FoundationModels)
@available(macOS 26.0, iOS 26.0, *)
@Generable
struct GeneratedNote {
    @Guide(description: "Correct name of the place where the photo was taken, only if the note corrects or names it; otherwise empty")
    var placeName: String
    @Guide(description: "What the place is like or tips about it, one or two neutral sentences; otherwise empty")
    var placeDescription: String
    @Guide(description: "The person's own experience in their voice and mostly their own words; when part of the note is about the whole day or trip, only that part; otherwise empty")
    var memory: String
    @Guide(description: "photo, day or trip: what the memory is about")
    var memoryScope: String
}
#endif

// MARK: - Cloud model

/// The custom model. The request, the answer's text and what a failure
/// means are `AIService`'s, the same for every question the app asks.
struct CloudOrganizer: NoteOrganizing {
    /// Where to ask, or why it can't be asked yet.
    let endpoint: Result<AIEndpoint, AIFailure>
    /// Seconds to wait for the whole answer.
    var wait: Double = AIConnection.organizingWait
    var send: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { request in
        try await AIConnection.organizing.data(for: request)
    }
    var throttle: AIThrottle = .shared

    var label: String {
        switch endpoint {
        case .success(let endpoint):
            return endpoint.style == .anthropic ? "Anthropic" : endpoint.model
        case .failure:
            return String(localized: "Cloud model")
        }
    }

    func organize(_ context: NoteOrganizerContext) async throws -> NoteOrganizerResult {
        try await organize(context, for: .person)
    }

    func organize(_ context: NoteOrganizerContext, for priority: AIPriority) async throws -> NoteOrganizerResult {
        let endpoint = try endpoint.get()
        let question = NotePrompt.question(for: context, wait: wait)
        let send = self.send
        let text = try await throttle.ask(endpoint, priority) {
            try await AIService.ask(question, of: endpoint, send: send)
        }
        return try NoteOrganizerParser.parse(text)
    }
}

extension AIThrottle {
    /// The one throttle every request to a cloud model goes through, so a
    /// service's lanes are shared by chapter kinds, chapter covers, words
    /// tried again and what a person waits for (the 12-06 throttling plan).
    /// What it learns is kept with the AI settings for a day; a unit-test
    /// host keeps nothing.
    static let shared: AIThrottle = {
        #if DEBUG
        if UnitTestHostDelegate.isUnitTestHost { return AIThrottle() }
        #endif
        return AIThrottle(memory: .defaults(AISettings.store, key: AISettings.lanesKey))
    }()
}

/// The connections questions to a cloud model go through. A question may
/// go `…Wait` seconds without a byte back. A busy service may hold it longer
/// while it sends keep-alive blank lines (DeepSeek does, and closes a
/// question it hasn't started within ten minutes), up to `longest` in all.
/// Settings' test is told within half a minute either way. Chapter kinds
/// and chapter covers share `judging`. Each takes as many connections to a
/// service at once as its throttle may send (`AIThrottle`): left at the
/// system's few, a service on plain HTTP/1.1 would have the rest wait
/// unseen in the session.
enum AIConnection {
    static let organizingWait: Double = 120
    static let judgingWait: Double = 60
    static let testingWait: Double = 30
    /// The longest a whole answer may take: ten minutes in a queue, then
    /// the answer itself.
    static let longest: Double = 15 * 60

    static let organizing = session(silence: organizingWait, whole: longest)
    static let judging = session(silence: judgingWait, whole: longest)
    static let testing = session(silence: testingWait, whole: testingWait)

    /// Connections to one service at once: every lane the throttle may
    /// open, and the ones it keeps for a person.
    static let connectionsPerService = AILanes.most + AILanes.forPeople

    static func session(silence: Double, whole: Double) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = silence
        configuration.timeoutIntervalForResource = whole
        configuration.httpMaximumConnectionsPerHost = connectionsPerService
        return URLSession(configuration: configuration)
    }
}
