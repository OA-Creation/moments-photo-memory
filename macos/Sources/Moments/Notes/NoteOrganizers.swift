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
        store: (String, CloudProvider) -> Bool = AIKeychain.setKey(_:for:)
    ) {
        let provider = defaults.string(forKey: providerKey).flatMap(CloudProvider.init(rawValue:)) ?? .claude
        guard provider == .claude else { return }
        switch lookup(.claude) {
        case .failed:
            return
        case .notFound:
            break
        case .found(let key):
            guard keepKey(key, forAddress: anthropicAddress, defaults: defaults, store: store) else { return }
            defaults.set(anthropicAddress, forKey: baseURLKey)
            let model = defaults.string(forKey: modelKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if model.isEmpty { defaults.set(CloudProvider.claude.defaultModel, forKey: modelKey) }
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
        settings.keyHost = defaults.string(forKey: keyHostKey)
        return settings
    }
}

/// Stores cloud API keys as generic passwords in the login keychain.
public enum AIKeychain {
    static let service = "Moments AI"

    #if DEBUG
    /// UI tests keep keys in memory, never in the Mac's keychain: a test
    /// build can't read an item an earlier build saved without asking, and
    /// a test must leave no key behind.
    static let keepsKeysInMemory = AISettings.underUITests
    private static let keysInMemory = KeysInMemory()

    private final class KeysInMemory: @unchecked Sendable {
        private let lock = NSLock()
        private var keys: [String: String] = [:]

        subscript(account: String) -> String? {
            get { lock.withLock { keys[account] } }
            set { lock.withLock { keys[account] = newValue } }
        }
    }
    #endif

    /// A key, no key, or a Keychain that could not be read (locked, or
    /// access denied), which is not the same as no key.
    public enum Lookup: Equatable, Sendable {
        case found(String)
        case notFound
        case failed
    }

    public static func lookup(for provider: CloudProvider) -> Lookup {
        #if DEBUG
        if keepsKeysInMemory { return keysInMemory[provider.rawValue].map(Lookup.found) ?? .notFound }
        #endif
        var query = baseQuery(provider)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return .notFound }
        guard status == errSecSuccess, let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else { return .failed }
        return value.isEmpty ? .notFound : .found(value)
    }

    public static func key(for provider: CloudProvider) -> String? {
        if case .found(let value) = lookup(for: provider) { return value }
        return nil
    }

    @discardableResult
    public static func setKey(_ value: String, for provider: CloudProvider) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        #if DEBUG
        if keepsKeysInMemory {
            keysInMemory[provider.rawValue] = trimmed.isEmpty ? nil : trimmed
            return true
        }
        #endif
        SecItemDelete(baseQuery(provider) as CFDictionary)
        guard !trimmed.isEmpty else { return true }
        var item = baseQuery(provider)
        item[kSecValueData as String] = Data(trimmed.utf8)
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    private static func baseQuery(_ provider: CloudProvider) -> [String: Any] {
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
        settings: AISettings = .load(),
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
            return .success(.anthropic(apiKey: key, model: settings.model))
        }
        // The key goes only where it was typed for (12-05 review, item 25).
        let fits: Bool = AIKeyGuard.fits(keyHost: settings.keyHost, address: settings.baseURL)
        return AIEndpoint.custom(address: settings.baseURL, model: settings.model, apiKey: fits ? apiKey(.openAICompatible) : nil)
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
