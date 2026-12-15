import Foundation

/// Selectable or wire-level reasoning effort tiers across AI providers.
public enum AIReasoningEffort: String, CaseIterable, Codable, Hashable, Sendable {
    /// Thinking explicitly disabled (supported only on hybrid models).
    case none
    /// Binary thinking toggle ON (for providers that only support Off/On).
    case enabled
    case low
    case medium
    case high
}

/// Model reasoning category determining UI visibility and allowed effort tiers.
public enum AIReasoningCategory: String, Codable, Hashable, Sendable {
    /// Does not perform reasoning; selector stays hidden.
    case nonReasoning
    /// Always reasons at a single fixed tier that cannot be disabled or tuned; selector stays hidden.
    case fixedReasoning
    /// Supports toggling thinking off (`none`) and choosing effort (or binary `enabled`).
    case hybrid
    /// Always reasons, supports tuning effort (`low`/`medium`/`high` or `low`/`high`), never `none`.
    case pureReasoning
    /// Unrecognized custom model name; exposes controls with Level-3 strip-and-retry protection.
    case unknown
}

/// Where a resolved `AIReasoningCapability` came from.
public enum AIReasoningCapabilitySource: String, Codable, Hashable, Sendable {
    /// Live provider metadata parsed from `/v1/models`, `/models`, or `/api/show`.
    case apiMetadata
    /// Zero-network offline model catalog.
    case offlineCatalog
}

/// Resolved reasoning capability for a `(baseURL, model)` pair.
public struct AIReasoningCapability: Equatable, Hashable, Sendable {
    public var category: AIReasoningCategory
    public var supported: Bool
    public var options: [AIReasoningEffort]
    public var recommended: AIReasoningEffort?
    public var source: AIReasoningCapabilitySource

    public init(
        category: AIReasoningCategory,
        supported: Bool,
        options: [AIReasoningEffort],
        recommended: AIReasoningEffort?,
        source: AIReasoningCapabilitySource = .offlineCatalog
    ) {
        self.category = category
        self.supported = supported
        self.options = options
        self.recommended = recommended
        self.source = source
    }

    public static func nonReasoning(source: AIReasoningCapabilitySource = .offlineCatalog) -> AIReasoningCapability {
        AIReasoningCapability(category: .nonReasoning, supported: false, options: [], recommended: nil, source: source)
    }

    public static func fixedReasoning(source: AIReasoningCapabilitySource = .offlineCatalog) -> AIReasoningCapability {
        AIReasoningCapability(category: .fixedReasoning, supported: false, options: [], recommended: nil, source: source)
    }

    public static func hybrid(
        options: [AIReasoningEffort] = [.none, .low, .medium, .high],
        source: AIReasoningCapabilitySource = .offlineCatalog
    ) -> AIReasoningCapability {
        let recommended: AIReasoningEffort? = options.contains(.none) ? AIReasoningEffort.none : options.first
        return AIReasoningCapability(category: .hybrid, supported: !options.isEmpty, options: options, recommended: recommended, source: source)
    }

    public static func pureReasoning(
        options: [AIReasoningEffort] = [.low, .medium, .high],
        source: AIReasoningCapabilitySource = .offlineCatalog
    ) -> AIReasoningCapability {
        let recommended: AIReasoningEffort? = options.contains(.low) ? .low : options.first
        return AIReasoningCapability(category: .pureReasoning, supported: !options.isEmpty, options: options, recommended: recommended, source: source)
    }

    public static let emptyUnknown = AIReasoningCapability(
        category: .unknown,
        supported: false,
        options: [],
        recommended: nil,
        source: .offlineCatalog
    )

    public static let customUnknown = AIReasoningCapability(
        category: .unknown,
        supported: true,
        options: [.none, .low, .medium, .high],
        recommended: AIReasoningEffort.none,
        source: .offlineCatalog
    )
}

/// Wire parameter dialect used for OpenAI-compatible endpoints.
public enum AIReasoningWireDialect: String, Equatable, Sendable {
    case ollama
    case dashScope
    case thinkingTypeObject
    case geminiOpenAICompat
    case standard
}

/// Three-tier cross-provider adaptive reasoning capability & wire engine:
/// - Level 1: Native API metadata parsers + thread-safe in-memory cache.
/// - Level 2: Zero-network offline model catalog (instant Frame-0 UI).
/// - Level 3: Cross-provider wire mapping, `<think>` tag hygiene, and
///   silent HTTP 400/422 rejection detection + cache.
public enum AIReasoning {
    private struct CacheKey: Hashable, Sendable {
        let baseURL: String
        let model: String
    }

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var capabilities: [CacheKey: AIReasoningCapability] = [:]
        private var rejected: Set<CacheKey> = []
        private var temperatureRejected: Set<CacheKey> = []

        func capability(for key: CacheKey) -> AIReasoningCapability? {
            lock.lock()
            defer { lock.unlock() }
            return capabilities[key]
        }

        func setCapability(_ capability: AIReasoningCapability, for key: CacheKey) {
            lock.lock()
            defer { lock.unlock() }
            capabilities[key] = capability
        }

        func clearCapabilities() {
            lock.lock()
            defer { lock.unlock() }
            capabilities.removeAll()
        }

        func isRejected(_ key: CacheKey) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return rejected.contains(key)
        }

        func markRejected(_ key: CacheKey) {
            lock.lock()
            defer { lock.unlock() }
            rejected.insert(key)
        }

        func isTemperatureRejected(_ key: CacheKey) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return temperatureRejected.contains(key)
        }

        func markTemperatureRejected(_ key: CacheKey) {
            lock.lock()
            defer { lock.unlock() }
            temperatureRejected.insert(key)
        }

        func clearRejected() {
            lock.lock()
            defer { lock.unlock() }
            rejected.removeAll()
            temperatureRejected.removeAll()
        }
    }

    private static let state = State()

    private static let knownVendorDotPrefixes = [
        "us.anthropic.",
        "eu.anthropic.",
        "apac.anthropic.",
        "global.anthropic.",
        "anthropic.",
        "openai.",
        "google.",
        "deepseek.",
        "qwen.",
        "zhipu.",
        "bytedance.",
    ]

    // MARK: - Normalization & Host Helpers

    /// Vendor-agnostic model ID normalization:
    /// lowercases, strips `models/` and gateway `<vendor>/` path segments,
    /// strips Bedrock/provider dot prefixes, and strips Ollama `:tag` suffixes.
    public static func normalizeModelID(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !value.isEmpty else { return "" }

        if value.hasPrefix("models/") {
            value = String(value.dropFirst("models/".count))
        }
        if let slash = value.lastIndex(of: "/") {
            let tail = String(value[value.index(after: slash)...])
            if !tail.isEmpty { value = tail }
        }
        for prefix in knownVendorDotPrefixes where value.hasPrefix(prefix) {
            value = String(value.dropFirst(prefix.count))
            break
        }
        if let colon = value.firstIndex(of: ":") {
            let head = String(value[..<colon])
            if !head.isEmpty { value = head }
        }
        return value
    }

    /// Normalizes a base URL for cache keys so `/v1` and `/v1/chat/completions`
    /// map to the same endpoint entry.
    public static func normalizeBaseURL(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while value.hasSuffix("/") { value.removeLast() }
        for suffix in ["/chat/completions", "/v1/messages", "/messages"] where value.hasSuffix(suffix) {
            value = String(value.dropLast(suffix.count))
            while value.hasSuffix("/") { value.removeLast() }
            break
        }
        return value
    }

    /// Extracts the lowercased host name from `baseURL`, or `""` when unparseable.
    public static func baseURLHost(_ baseURL: String) -> String {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let host = URL(string: trimmed)?.host?.lowercased(), !host.isEmpty {
            return host
        }
        if !trimmed.contains("://"),
           let host = URL(string: "https://" + trimmed)?.host?.lowercased(), !host.isEmpty {
            return host
        }
        return ""
    }

    /// True when `baseURL` points at a local or remote Ollama server.
    public static func isOllama(baseURL: String) -> Bool {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let parsed = URL(string: trimmed) ?? (!trimmed.contains("://") ? URL(string: "http://" + trimmed) : nil)
        guard let url = parsed, let host = url.host?.lowercased() else { return false }
        if host.contains("ollama") { return true }
        let isLocal = host == "localhost" || host == "127.0.0.1" || host == "::1"
        if isLocal && url.port == 11434 { return true }
        let path = url.path.lowercased()
        if isLocal && (path == "/api" || path.hasPrefix("/api/")) { return true }
        return false
    }

    // MARK: - Level 1: Capability Cache & Native API Metadata Parsers

    public static func cacheCapability(_ capability: AIReasoningCapability, baseURL: String, model: String) {
        let normalizedModel = normalizeModelID(model)
        guard !normalizedModel.isEmpty else { return }
        let key = CacheKey(baseURL: normalizeBaseURL(baseURL), model: normalizedModel)
        state.setCapability(capability, for: key)
    }

    public static func cacheCapabilities(_ capabilities: [String: AIReasoningCapability], baseURL: String) {
        for (model, capability) in capabilities {
            cacheCapability(capability, baseURL: baseURL, model: model)
        }
    }

    public static func cachedCapability(baseURL: String, model: String) -> AIReasoningCapability? {
        let normalizedModel = normalizeModelID(model)
        guard !normalizedModel.isEmpty else { return nil }
        let key = CacheKey(baseURL: normalizeBaseURL(baseURL), model: normalizedModel)
        return state.capability(for: key)
    }

    public static func clearCapabilityCacheForTesting() {
        state.clearCapabilities()
    }

    /// Parses Anthropic `/v1/models` JSON into normalized model capabilities.
    public static func parseAnthropicModelsMetadata(_ data: Data) -> [String: AIReasoningCapability] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let items = root["data"] as? [[String: Any]] else {
            return [:]
        }
        var results: [String: AIReasoningCapability] = [:]
        for item in items {
            guard let id = item["id"] as? String else { continue }
            let normalized = normalizeModelID(id)
            guard !normalized.isEmpty else { continue }
            guard let capabilities = item["capabilities"] as? [String: Any] else { continue }

            let effortObj = capabilities["effort"] as? [String: Any]
            let effortArray = capabilities["effort"] as? [String]
            let thinkingObj = capabilities["thinking"] as? [String: Any]

            let effortSupported: Bool = {
                if let arr = effortArray { return !arr.isEmpty }
                if let supported = effortObj?["supported"] as? Bool { return supported }
                return effortObj != nil
            }()
            let thinkingSupported: Bool = (thinkingObj?["supported"] as? Bool) ?? false

            if !effortSupported && !thinkingSupported {
                results[normalized] = .nonReasoning(source: .apiMetadata)
                continue
            }

            var parsedOptions: [AIReasoningEffort] = []
            if let arr = effortArray {
                parsedOptions = parseEffortStrings(arr)
            } else if let obj = effortObj {
                if let levels = obj["levels"] as? [String] {
                    parsedOptions = parseEffortStrings(levels)
                } else {
                    for (name, tier): (String, AIReasoningEffort) in [
                        ("none", .none), ("low", .low), ("medium", .medium), ("high", .high),
                    ] {
                        if let nested = obj[name] as? [String: Any], nested["supported"] as? Bool == true {
                            parsedOptions.append(tier)
                        } else if obj[name] as? Bool == true {
                            parsedOptions.append(tier)
                        }
                    }
                }
            }

            if parsedOptions.isEmpty && (effortSupported || thinkingSupported) {
                parsedOptions = [.low, .medium, .high]
            }

            let offline = classifyModelOffline(baseURL: "https://api.anthropic.com/v1", model: id)
            let canDisable: Bool = {
                if parsedOptions.contains(.none) { return true }
                if offline.category == .pureReasoning { return false }
                if let types = thinkingObj?["types"] as? [String: Any],
                   let enabled = types["enabled"] as? [String: Any],
                   enabled["supported"] as? Bool == true {
                    return true
                }
                return offline.category == .hybrid
            }()

            if canDisable {
                if !parsedOptions.contains(.none) {
                    parsedOptions.insert(.none, at: 0)
                }
                results[normalized] = .hybrid(options: canonicalEffortOrder(parsedOptions), source: .apiMetadata)
            } else {
                let withoutNone = parsedOptions.filter { $0 != .none }
                results[normalized] = .pureReasoning(
                    options: canonicalEffortOrder(withoutNone.isEmpty ? [.low, .medium, .high] : withoutNone),
                    source: .apiMetadata
                )
            }
        }
        return results
    }

    /// Parses OpenRouter or LiteLLM `/models` JSON into normalized model capabilities.
    public static func parseOpenRouterModelsMetadata(_ data: Data) -> [String: AIReasoningCapability] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let items = root["data"] as? [[String: Any]] else {
            return [:]
        }
        var results: [String: AIReasoningCapability] = [:]
        for item in items {
            guard let id = item["id"] as? String else { continue }
            let normalized = normalizeModelID(id)
            guard !normalized.isEmpty else { continue }

            if let reasoning = item["reasoning"] as? [String: Any],
               let rawEfforts = reasoning["supported_efforts"] as? [String],
               !rawEfforts.isEmpty {
                let options = parseEffortStrings(rawEfforts)
                if !options.isEmpty {
                    if options.contains(.none) {
                        results[normalized] = .hybrid(options: options, source: .apiMetadata)
                    } else {
                        results[normalized] = .pureReasoning(options: options, source: .apiMetadata)
                    }
                    continue
                }
            }

            if let supportedParams = item["supported_parameters"] as? [String] {
                let lowered = Set(supportedParams.map { $0.lowercased() })
                let hasReasoning = lowered.contains("reasoning")
                    || lowered.contains("include_reasoning")
                    || lowered.contains("reasoning_effort")
                if hasReasoning {
                    let offline = classifyModelOffline(baseURL: "https://openrouter.ai/api/v1", model: id)
                    switch offline.category {
                    case .pureReasoning:
                        results[normalized] = .pureReasoning(options: offline.options, source: .apiMetadata)
                    case .hybrid:
                        results[normalized] = .hybrid(options: offline.options, source: .apiMetadata)
                    case .fixedReasoning:
                        results[normalized] = .fixedReasoning(source: .apiMetadata)
                    case .nonReasoning, .unknown:
                        results[normalized] = .hybrid(options: [.none, .low, .medium, .high], source: .apiMetadata)
                    }
                } else if !supportedParams.isEmpty {
                    results[normalized] = .nonReasoning(source: .apiMetadata)
                }
            }
        }
        return results
    }

    /// Parses Google Gemini native `/models` JSON (`models[].thinking: Bool`).
    public static func parseGeminiModelsMetadata(_ data: Data) -> [String: AIReasoningCapability] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let models = root["models"] as? [[String: Any]] else {
            return [:]
        }
        var results: [String: AIReasoningCapability] = [:]
        for entry in models {
            guard let rawName = (entry["name"] as? String) ?? (entry["id"] as? String),
                  let thinking = entry["thinking"] as? Bool else { continue }
            let normalized = normalizeModelID(rawName)
            guard !normalized.isEmpty else { continue }
            if !thinking {
                results[normalized] = .nonReasoning(source: .apiMetadata)
            } else {
                let offline = classifyModelOffline(baseURL: "https://generativelanguage.googleapis.com/v1beta/openai", model: rawName)
                switch offline.category {
                case .pureReasoning:
                    results[normalized] = .pureReasoning(options: offline.options, source: .apiMetadata)
                case .fixedReasoning:
                    results[normalized] = .fixedReasoning(source: .apiMetadata)
                case .hybrid, .nonReasoning, .unknown:
                    results[normalized] = .hybrid(options: [.none, .low, .medium, .high], source: .apiMetadata)
                }
            }
        }
        return results
    }

    /// Parses Ollama `/api/show` JSON (`capabilities` array containing `"thinking"`).
    public static func parseOllamaShowMetadata(_ data: Data, model: String) -> AIReasoningCapability? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let capabilities = root["capabilities"] as? [String] else {
            return nil
        }
        let lowered = Set(capabilities.map { $0.lowercased() })
        if lowered.contains("thinking") {
            return .hybrid(options: [.none, .enabled], source: .apiMetadata)
        }
        return .nonReasoning(source: .apiMetadata)
    }

    private static func parseEffortStrings(_ raw: [String]) -> [AIReasoningEffort] {
        var found: [AIReasoningEffort] = []
        for entry in raw {
            switch entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "none", "off", "disabled":
                found.append(.none)
            case "enabled", "on":
                found.append(.enabled)
            case "low", "minimal":
                found.append(.low)
            case "medium", "default":
                found.append(.medium)
            case "high", "max", "xhigh":
                found.append(.high)
            default:
                break
            }
        }
        return canonicalEffortOrder(found)
    }

    private static func canonicalEffortOrder(_ values: [AIReasoningEffort]) -> [AIReasoningEffort] {
        let order: [AIReasoningEffort] = [.none, .enabled, .low, .medium, .high]
        let set = Set(values)
        return order.filter { set.contains($0) }
    }

    // MARK: - Level 2: Synchronous Capability Resolution & Offline Catalog

    /// Synchronous Frame-0 capability lookup: Level 1 cache hit, falling back
    /// immediately to the Level 2 offline catalog.
    public static func capability(baseURL: String, model: String) -> AIReasoningCapability {
        let effectiveModel = resolvedModelForClassification(baseURL: baseURL, model: model)
        if !effectiveModel.isEmpty, let cached = cachedCapability(baseURL: baseURL, model: effectiveModel) {
            return cached
        }
        return classifyModelOffline(baseURL: baseURL, model: model)
    }

    /// Zero-network offline model classification covering 10+ vendor families.
    public static func classifyModelOffline(baseURL: String, model: String) -> AIReasoningCapability {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedModel.isEmpty {
            if AIService.isAnthropic(baseURL) {
                return classifyNormalizedModel(normalizeModelID(ClaudeModel.haiku.rawValue), baseURL: baseURL)
            }
            return .emptyUnknown
        }
        let normalized = normalizeModelID(trimmedModel)
        guard !normalized.isEmpty else { return .emptyUnknown }
        return classifyNormalizedModel(normalized, baseURL: baseURL)
    }

    private static func resolvedModelForClassification(baseURL: String, model: String) -> String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty, AIService.isAnthropic(baseURL) {
            return ClaudeModel.haiku.rawValue
        }
        return trimmed
    }

    private static func classifyNormalizedModel(_ id: String, baseURL: String) -> AIReasoningCapability {
        // 1. Fixed single-tier reasoning models (cannot toggle off or tune)
        if isFixedReasoningModel(id) {
            return .fixedReasoning()
        }

        // 2. Anthropic Claude family
        if id.hasPrefix("claude-") {
            return classifyClaude(id)
        }

        // 3. Pure-reasoning models (cannot turn thinking OFF; never show `none`)
        if id.hasPrefix("grok-3-mini") {
            return .pureReasoning(options: [.low, .high])
        }
        if isPureReasoningStandardModel(id) {
            return .pureReasoning(options: [.low, .medium, .high])
        }

        // 4. Hybrid binary toggle-only models (Off / On)
        if isBinaryHybridModel(id, baseURL: baseURL) {
            return .hybrid(options: [.none, .enabled])
        }

        // 5. Hybrid multi-tier models (Off / Low / Medium / High)
        if isMultiTierHybridModel(id) {
            return .hybrid(options: [.none, .low, .medium, .high])
        }

        // 6. Known non-reasoning models (selector completely hidden)
        if isNonReasoningModel(id) {
            return .nonReasoning()
        }

        // 7. Unknown custom model name
        return .customUnknown
    }

    private static func isFixedReasoningModel(_ id: String) -> Bool {
        let prefixes = [
            "deepseek-reasoner",
            "deepseek-r1",
            "qwq",
            "glm-z1",
            "doubao-1-5-thinking",
            "doubao-1.5-thinking",
            "doubao-thinking",
            "gemini-2.0-flash-thinking",
            "gemini-2-0-flash-thinking",
            "o1-mini",
            "o1-preview",
            "kimi-k2-thinking",
        ]
        return prefixes.contains { id.hasPrefix($0) }
    }

    private static func isPureReasoningStandardModel(_ id: String) -> Bool {
        if id == "o1" || id.hasPrefix("o1-") { return true }
        if id == "o3" || id.hasPrefix("o3-") { return true }
        if id == "o4" || id.hasPrefix("o4-") { return true }
        if id == "gpt-5" || id.hasPrefix("gpt-5-") || id.hasPrefix("gpt-5.") { return true }
        if id.hasPrefix("gemini-2.5-pro") || id.hasPrefix("gemini-2-5-pro") { return true }
        if (id.hasPrefix("gemini-3") || id.hasPrefix("gemini-4")) && id.contains("-pro") { return true }
        if id.hasPrefix("grok-4") { return true }
        return false
    }

    private static func isZhipuHybridModel(_ id: String) -> Bool {
        id.hasPrefix("glm-4.5") || id.hasPrefix("glm-4-5")
            || id.hasPrefix("glm-4.6") || id.hasPrefix("glm-4-6")
    }

    private static func isDoubaoHybridModel(_ id: String) -> Bool {
        id.hasPrefix("doubao-seed-1-6") || id.hasPrefix("doubao-seed-1.6")
    }

    private static func isBinaryHybridModel(_ id: String, baseURL: String) -> Bool {
        if isZhipuHybridModel(id) || isDoubaoHybridModel(id) { return true }
        if id.hasPrefix("qwen3") && isOllama(baseURL: baseURL) { return true }
        return false
    }

    private static func isMultiTierHybridModel(_ id: String) -> Bool {
        if id.hasPrefix("gemini-2.5-flash") || id.hasPrefix("gemini-2-5-flash") { return true }
        if id.hasPrefix("gemini-3") && id.contains("-flash") { return true }
        if id.hasPrefix("gemini-4") { return true }
        if id.hasPrefix("deepseek-v4") || id.hasPrefix("deepseek-flash") || id.hasPrefix("deepseek-pro") { return true }
        if id.hasPrefix("qwen3") { return true }
        return false
    }

    private static func isNonReasoningModel(_ id: String) -> Bool {
        let exactOrPrefix: [String] = [
            "gpt-4o", "chatgpt-4o", "gpt-4.1", "gpt-4-turbo", "gpt-4-", "gpt-4.5", "gpt-3.5",
            "gemini-1.", "gemini-1-", "gemini-2.0-", "gemini-2-0-",
            "deepseek-chat", "deepseek-v3", "deepseek-v2", "deepseek-coder",
            "qwen-plus", "qwen-max", "qwen-turbo", "qwen-long", "qwen2", "qwen1", "qwen-vl",
            "glm-4-", "glm-4.", "glm-3",
            "doubao-1-5-pro", "doubao-1.5-pro", "doubao-1-5-lite", "doubao-1.5-lite",
            "doubao-pro", "doubao-lite",
            "grok-2", "grok-3-",
            "moonshot-v1",
            "llama-3", "llama3", "llama-4", "llama4",
            "mistral-", "mixtral-", "gemma", "phi-3",
        ]
        if id == "gpt-4" || id == "glm-4" || id == "grok-3" || id == "gemini-2.0" { return true }
        return exactOrPrefix.contains { id.hasPrefix($0) }
    }

    /// Parses Claude major/minor version (e.g., `claude-3-7-sonnet` -> `(3, 7)`,
    /// `claude-sonnet-4-5-20250929` -> `(4, 5)`, `claude-opus-5-5` -> `(5, 5)`).
    internal static func parseClaudeVersion(_ normalized: String) -> (major: Int, minor: Int)? {
        guard normalized.hasPrefix("claude-") else { return nil }
        let rest = String(normalized.dropFirst("claude-".count))
        var tokens = rest.split(whereSeparator: { $0 == "-" || $0 == "." }).map(String.init)
        if let first = tokens.first, ["sonnet", "opus", "haiku", "instant"].contains(first) {
            tokens.removeFirst()
        }
        guard let majorStr = tokens.first, majorStr.count <= 2, let major = Int(majorStr) else {
            return nil
        }
        if tokens.count >= 2, tokens[1].count <= 2, let minor = Int(tokens[1]) {
            return (major, minor)
        }
        return (major, 0)
    }

    private static func classifyClaude(_ id: String) -> AIReasoningCapability {
        if id.contains("fable") || id.contains("mythos") {
            return .pureReasoning(options: [.low, .medium, .high])
        }
        guard let version = parseClaudeVersion(id) else {
            return .customUnknown
        }
        if version.major < 3 || (version.major == 3 && version.minor < 7) {
            return .nonReasoning()
        }
        let isOpus = id.contains("opus")
        if isOpus && (version.major > 5 || (version.major == 5 && version.minor >= 5)) {
            return .pureReasoning(options: [.low, .medium, .high])
        }
        return .hybrid(options: [.none, .low, .medium, .high])
    }

    /// True for Anthropic Claude 3.7 through 4.6, which use `thinking: {type, budget_tokens}`
    /// rather than Claude 4.7+/5.x `output_config.effort`.
    public static func claudeUsesBudgetThinking(_ model: String) -> Bool {
        let id = normalizeModelID(model)
        guard id.hasPrefix("claude-"), !id.contains("fable"), !id.contains("mythos"),
              let version = parseClaudeVersion(id) else {
            return false
        }
        if version.major == 3 && version.minor >= 7 { return true }
        if version.major == 4 && version.minor <= 6 { return true }
        return false
    }

    // MARK: - Effective & Wire Effort Resolution

    /// Resolves the UI / effective effort for `(baseURL, model, storedPreference)`:
    /// returns `nil` when unsupported; otherwise returns the stored preference if
    /// valid for the model, or the scenario-recommended default (`.none` for
    /// hybrid, `.low` for pure-reasoning).
    public static func effectiveEffort(
        baseURL: String,
        model: String,
        stored: String?
    ) -> AIReasoningEffort? {
        let cap = capability(baseURL: baseURL, model: model)
        guard cap.supported, !cap.options.isEmpty else { return nil }
        let trimmed = (stored ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let explicit = AIReasoningEffort(rawValue: trimmed), cap.options.contains(explicit) {
            return explicit
        }
        if cap.options.contains(.none) { return AIReasoningEffort.none }
        return cap.recommended ?? (cap.options.contains(.low) ? .low : cap.options.first)
    }

    /// Resolves the effort to attach to an outbound `AIEndpoint`:
    /// - Unsupported models -> `nil`
    /// - Known `.hybrid` / `.pureReasoning` (or Level-1 confirmed models) -> `effectiveEffort(...)`
    /// - `.unknown` custom models -> `nil` while left at automatic/`none` so plain custom
    ///   gateways receive a clean request; explicit `.low`/`.medium`/`.high` are forwarded
    ///   (protected by Level-3 400/422 strip-and-retry).
    public static func wireEffort(
        baseURL: String,
        model: String,
        stored: String?
    ) -> AIReasoningEffort? {
        let cap = capability(baseURL: baseURL, model: model)
        guard cap.supported, !cap.options.isEmpty else { return nil }
        let resolved = effectiveEffort(baseURL: baseURL, model: model, stored: stored)
        if cap.category == .unknown {
            guard let resolved, resolved != .none else { return nil }
            return resolved
        }
        return resolved
    }

    // MARK: - Level 3: Cross-Provider Wire Mapping

    /// Determines the wire parameter dialect for an OpenAI-compatible endpoint.
    public static func openAICompatibleDialect(baseURL: String, model: String) -> AIReasoningWireDialect {
        if isOllama(baseURL: baseURL) { return .ollama }
        let host = baseURLHost(baseURL)
        let id = normalizeModelID(model)

        if host.contains("openrouter.ai") {
            return .standard
        }
        if host.contains("dashscope") || id.hasPrefix("qwen3") {
            return .dashScope
        }
        if host.contains("bigmodel.cn")
            || host.contains("z.ai")
            || host.contains("volces.com")
            || host.contains("volcengine")
            || isZhipuHybridModel(id)
            || isDoubaoHybridModel(id) {
            return .thinkingTypeObject
        }
        if host.contains("generativelanguage.googleapis.com") || id.hasPrefix("gemini-") {
            return .geminiOpenAICompat
        }
        return .standard
    }

    /// Applies provider-appropriate reasoning parameters onto an OpenAI-compatible
    /// JSON request body. Returns `true` if any reasoning parameter was injected.
    @discardableResult
    public static func applyOpenAICompatibleReasoning(
        to body: inout [String: Any],
        effort: AIReasoningEffort,
        baseURL: String,
        model: String
    ) -> Bool {
        let dialect = openAICompatibleDialect(baseURL: baseURL, model: model)
        let cap = capability(baseURL: baseURL, model: model)
        let normalizedID = normalizeModelID(model)

        switch dialect {
        case .ollama:
            body["think"] = (effort != .none)
            return true

        case .dashScope:
            if effort == .none {
                body["enable_thinking"] = false
            } else {
                body["enable_thinking"] = true
                let budget: Int
                switch effort {
                case .low: budget = 1_024
                case .medium, .enabled: budget = 4_096
                case .high: budget = 12_000
                case .none: budget = 0
                }
                body["thinking_budget"] = budget
            }
            return true

        case .thinkingTypeObject:
            body["thinking"] = ["type": effort == .none ? "disabled" : "enabled"]
            return true

        case .geminiOpenAICompat:
            let wire: String
            switch effort {
            case .none:
                wire = cap.category == .pureReasoning ? "low" : "none"
            case .enabled:
                wire = "medium"
            case .low:
                wire = "low"
            case .medium:
                wire = "medium"
            case .high:
                wire = "high"
            }
            body["reasoning_effort"] = wire
            return true

        case .standard:
            let wire: String
            switch effort {
            case .none:
                wire = cap.category == .pureReasoning ? "low" : "none"
            case .enabled:
                wire = normalizedID.hasPrefix("grok-3-mini") ? "high" : "medium"
            case .low:
                wire = "low"
            case .medium:
                wire = normalizedID.hasPrefix("grok-3-mini") ? "high" : "medium"
            case .high:
                wire = "high"
            }
            body["reasoning_effort"] = wire
            return true
        }
    }

    /// Applies Anthropic Messages API reasoning parameters onto `body` / `outputConfig`.
    /// Returns `true` if any reasoning parameter was injected.
    @discardableResult
    public static func applyAnthropicReasoning(
        to body: inout [String: Any],
        outputConfig: inout [String: Any],
        effort: AIReasoningEffort,
        model: String,
        questionMaxTokens: Int
    ) -> Bool {
        if claudeUsesBudgetThinking(model) {
            if effort == .none {
                return false
            }
            let budget: Int
            switch effort {
            case .low: budget = 1_024
            case .medium, .enabled: budget = 4_096
            case .high: budget = 12_000
            case .none: budget = 0
            }
            body["thinking"] = ["type": "enabled", "budget_tokens": budget]
            let currentMax = (body["max_tokens"] as? Int) ?? questionMaxTokens
            let requiredMax = budget + max(questionMaxTokens, 256)
            if currentMax < requiredMax {
                body["max_tokens"] = requiredMax
            }
            return true
        }

        // Anthropic adaptive models (Claude >= 4.7 / 5.x): `output_config.effort`
        // accepts `"low"`, `"medium"`, or `"high"` (never `"none"`).
        let wire: String
        switch effort {
        case .none, .low: wire = "low"
        case .medium, .enabled: wire = "medium"
        case .high: wire = "high"
        }
        outputConfig["effort"] = wire
        return true
    }

    // MARK: - Level 3: `<think>` Hygiene & HTTP 400/422 Rejection Cache

    private static let thinkTagRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"<think\b[^>]*>[\s\S]*?</think>"#,
        options: [.caseInsensitive]
    )

    /// Removes `<think>...</think>` reasoning blocks (case-insensitive, multiline)
    /// emitted inline by models such as DeepSeek, Qwen3, Ollama or OpenRouter.
    /// Returns `text` unchanged when no `<think>` block is present.
    public static func stripThinkTags(from text: String) -> String {
        guard let regex = thinkTagRegex else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard regex.firstMatch(in: text, options: [], range: range) != nil else {
            return text
        }
        let stripped = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
        return stripped.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let specificReasoningParameterTerms = [
        "reasoning_effort",
        "reasoning",
        "enable_thinking",
        "thinking_budget",
        "thinking_config",
        "thinking",
        "output_config",
        "effort",
        "think",
    ]

    private static let genericRejectionParameterTerms = [
        "parameter",
        "extra_forbidden",
    ]

    private static let rejectionReasonTerms = [
        "unsupported",
        "not supported",
        "unknown",
        "unrecognized",
        "invalid",
        "not permitted",
        "not allowed",
        "unexpected",
        "extra",
    ]

    private static let temperatureSpecificReasonTerms = [
        "only the default",
        "must be 1",
        "may only be set",
        "cannot be modified",
        "not accepted",
        "only supports default",
        "fixed at 1",
    ]

    /// True when an HTTP 400/422 body indicates the provider rejected an
    /// injected reasoning parameter. Avoids false positives when the provider
    /// only rejected `temperature` using generic wording such as
    /// `"Unsupported parameter: temperature..."`.
    public static func looksLikeReasoningRejection(_ responseText: String) -> Bool {
        let lowered = responseText.lowercased()
        guard !lowered.isEmpty else { return false }
        let hasSpecificReasoning = specificReasoningParameterTerms.contains { lowered.contains($0) }
        if hasSpecificReasoning {
            return rejectionReasonTerms.contains { lowered.contains($0) }
        }
        // Generic "parameter" / "extra_forbidden" wording must not blame
        // reasoning when the error is actually about `temperature`.
        if lowered.contains("temperature") {
            return false
        }
        let hasGeneric = genericRejectionParameterTerms.contains { lowered.contains($0) }
        guard hasGeneric else { return false }
        return rejectionReasonTerms.contains { lowered.contains($0) }
    }

    /// True when an HTTP 400/422 body indicates the provider rejected an
    /// injected `temperature` parameter (for example on reasoning-only models).
    public static func looksLikeTemperatureRejection(_ responseText: String) -> Bool {
        let lowered = responseText.lowercased()
        guard lowered.contains("temperature") else { return false }
        return rejectionReasonTerms.contains { lowered.contains($0) }
            || temperatureSpecificReasonTerms.contains { lowered.contains($0) }
    }

    public static func isReasoningRejected(url: URL, model: String) -> Bool {
        let key = CacheKey(baseURL: normalizeBaseURL(url.absoluteString), model: normalizeModelID(model))
        return state.isRejected(key)
    }

    public static func markReasoningRejected(url: URL, model: String) {
        let key = CacheKey(baseURL: normalizeBaseURL(url.absoluteString), model: normalizeModelID(model))
        state.markRejected(key)
    }

    public static func isTemperatureRejected(url: URL, model: String) -> Bool {
        let key = CacheKey(baseURL: normalizeBaseURL(url.absoluteString), model: normalizeModelID(model))
        return state.isTemperatureRejected(key)
    }

    public static func markTemperatureRejected(url: URL, model: String) {
        let key = CacheKey(baseURL: normalizeBaseURL(url.absoluteString), model: normalizeModelID(model))
        state.markTemperatureRejected(key)
    }

    public static func clearRejectionCacheForTesting() {
        state.clearRejected()
    }
}
