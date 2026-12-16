import Foundation

/// Geographic / catalog grouping for built-in AI provider presets.
public enum AIProviderRegion: String, CaseIterable, Codable, Hashable, Sendable {
    case china
    case international
}

/// Honest one-line plan terms note shown under applicable subscription plans.
public enum AIProviderTermsNotice: String, CaseIterable, Codable, Hashable, Sendable {
    /// Coding plans whose terms restrict usage to personal interactive tools
    /// (Alibaba Bailian, Volcengine Ark, Tencent Cloud, Baidu Qianfan, Kimi Code).
    case codingPlanPersonalUse
    /// Rolling-window subscription plans (5-hour / weekly / monthly quota windows).
    case periodQuotaWindow

    /// True when this plan's terms restrict unattended background or automatic
    /// AI calls, so chapter judging, AI cover picking, and retries run only
    /// when triggered manually by the user.
    public var requiresManualTriggerForAutomaticAI: Bool {
        self == .codingPlanPersonalUse
    }
}

/// One built-in cloud AI vendor / plan endpoint preset.
public struct AIProviderPreset: Identifiable, Equatable, Hashable, Sendable {
    public var id: String
    public var providerID: String
    public var region: AIProviderRegion
    /// English localization key for the vendor name.
    public var providerNameKey: String
    /// English localization key for the plan / endpoint name.
    public var planNameKey: String
    public var baseURL: String
    public var style: AIEndpoint.Style
    public var consoleURL: URL
    /// Documented API key prefixes for this endpoint (longest / most specific first).
    public var keyPrefixes: [String]
    /// Whether models on this endpoint generally support image input (used by chapter cover picking).
    public var supportsVision: Bool
    /// Optional honest plan-terms note for subscription plans.
    public var termsNotice: AIProviderTermsNotice?

    /// True when this preset's terms require manual user triggers instead of
    /// automatic or background AI calls.
    public var requiresManualTriggerForAutomaticAI: Bool {
        termsNotice?.requiresManualTriggerForAutomaticAI ?? false
    }

    public init(
        id: String,
        providerID: String,
        region: AIProviderRegion,
        providerNameKey: String,
        planNameKey: String,
        baseURL: String,
        style: AIEndpoint.Style = .openAICompatible,
        consoleURL: URL,
        keyPrefixes: [String] = [],
        supportsVision: Bool = true,
        termsNotice: AIProviderTermsNotice? = nil
    ) {
        self.id = id
        self.providerID = providerID
        self.region = region
        self.providerNameKey = providerNameKey
        self.planNameKey = planNameKey
        self.baseURL = baseURL
        self.style = style
        self.consoleURL = consoleURL
        self.keyPrefixes = keyPrefixes
        self.supportsVision = supportsVision
        self.termsNotice = termsNotice
    }
}

/// Result of matching a pasted API key against known vendor / plan prefixes.
public struct AIKeyPrefixMatch: Equatable, Sendable {
    public var prefix: String
    /// Recommended preset (keeps the user's current preset if it already matches `prefix`).
    public var primary: AIProviderPreset
    /// Every preset that uses this prefix (`count > 1` for shared prefixes such as `sk-sp-`).
    public var candidates: [AIProviderPreset]
    /// True when the person had already selected one of `candidates` before pasting.
    public var matchedCurrentSelection: Bool

    /// True when multiple presets share the same prefix and the person may want to confirm.
    public var isAmbiguous: Bool { candidates.count > 1 }

    /// True when multiple presets share this prefix and the person has NOT yet
    /// chosen one of them: never write to Keychain or send the key until confirmed.
    public var requiresConfirmation: Bool { isAmbiguous && !matchedCurrentSelection }

    public init(
        prefix: String,
        primary: AIProviderPreset,
        candidates: [AIProviderPreset],
        matchedCurrentSelection: Bool = false
    ) {
        self.prefix = prefix
        self.primary = primary
        self.candidates = candidates
        self.matchedCurrentSelection = matchedCurrentSelection
    }
}

/// Safe decision for handling a key pasted via `PasteButton` (Item 25 privacy guard).
public enum AIKeyPasteAction: Equatable, Sendable {
    /// Apply `preset` (unambiguous prefix or already-selected matching preset),
    /// bind & save the key to `preset.baseURL`, and fetch its model list.
    case applyPreset(AIProviderPreset)
    /// Ambiguous shared prefix (`sk-sp-`, `sk-cp-`, `tp-`, `bce-v3/`) without a
    /// matching preselected provider: hold the key in memory only, do NOT write
    /// to Keychain, do NOT change `baseURL`, and do NOT send any network request
    /// until the person explicitly confirms a provider from `match.candidates`.
    case confirmSharedPrefix(AIKeyPrefixMatch)
    /// Keep the current address untouched (e.g. generic `sk-` key, unknown key,
    /// or user already entered a custom non-preset gateway URL).
    case keepCurrentAddress
}

/// Moments' own self-contained catalog of domestic (China) and international
/// official cloud AI API and subscription plan presets, URL reverse lookup,
/// and API key prefix detection.
public enum AIProviderCatalog {
    /// Prefixes specific enough to identify a vendor or subscription plan.
    /// Generic `"sk-"` is intentionally excluded because many OpenAI-compatible
    /// vendors share it and auto-switching would override the user's choice.
    private struct PrefixRule: Sendable {
        let prefix: String
        let caseSensitive: Bool
        let presetIDs: [String]
    }

    public static let allPresets: [AIProviderPreset] = chinaPresets + internationalPresets

    public static let chinaPresets: [AIProviderPreset] = [
        // 1. Alibaba Bailian (DashScope)
        AIProviderPreset(
            id: "dashscope-payg",
            providerID: "dashscope",
            region: .china,
            providerNameKey: "Alibaba Bailian",
            planNameKey: "Pay-as-you-go API",
            baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            consoleURL: URL(string: "https://bailian.console.aliyun.com/?tab=model#/api-key")!,
            keyPrefixes: ["sk-"],
            supportsVision: true
        ),
        AIProviderPreset(
            id: "dashscope-coding-cn",
            providerID: "dashscope",
            region: .china,
            providerNameKey: "Alibaba Bailian",
            planNameKey: "Coding Plan (China)",
            baseURL: "https://coding.dashscope.aliyuncs.com/v1",
            consoleURL: URL(string: "https://bailian.console.aliyun.com/?tab=model#/api-key")!,
            keyPrefixes: ["sk-sp-"],
            supportsVision: true,
            termsNotice: .codingPlanPersonalUse
        ),
        AIProviderPreset(
            id: "dashscope-coding-intl",
            providerID: "dashscope",
            region: .china,
            providerNameKey: "Alibaba Bailian",
            planNameKey: "Coding Plan (International)",
            baseURL: "https://coding-intl.dashscope.aliyuncs.com/v1",
            consoleURL: URL(string: "https://bailian.console.aliyun.com/?tab=model#/api-key")!,
            keyPrefixes: ["sk-sp-"],
            supportsVision: true,
            termsNotice: .codingPlanPersonalUse
        ),
        AIProviderPreset(
            id: "dashscope-token-cn",
            providerID: "dashscope",
            region: .china,
            providerNameKey: "Alibaba Bailian",
            planNameKey: "Token Plan (China)",
            baseURL: "https://token-plan.cn-beijing.maas.aliyuncs.com/compatible-mode/v1",
            consoleURL: URL(string: "https://bailian.console.aliyun.com/?tab=model#/api-key")!,
            keyPrefixes: ["sk-sp-"],
            supportsVision: true,
            termsNotice: .periodQuotaWindow
        ),

        // 2. Volcengine Ark
        AIProviderPreset(
            id: "volcengine-ark-payg",
            providerID: "volcengine-ark",
            region: .china,
            providerNameKey: "Volcengine Ark",
            planNameKey: "Pay-as-you-go API",
            baseURL: "https://ark.cn-beijing.volces.com/api/v3",
            consoleURL: URL(string: "https://console.volcengine.com/ark/")!,
            supportsVision: true
        ),
        AIProviderPreset(
            id: "volcengine-ark-coding",
            providerID: "volcengine-ark",
            region: .china,
            providerNameKey: "Volcengine Ark",
            planNameKey: "Coding Plan",
            baseURL: "https://ark.cn-beijing.volces.com/api/coding/v3",
            consoleURL: URL(string: "https://console.volcengine.com/ark/")!,
            supportsVision: true,
            termsNotice: .codingPlanPersonalUse
        ),

        // 3. Zhipu GLM
        AIProviderPreset(
            id: "zhipu-payg",
            providerID: "zhipu",
            region: .china,
            providerNameKey: "Zhipu GLM",
            planNameKey: "Pay-as-you-go API",
            baseURL: "https://open.bigmodel.cn/api/paas/v4",
            consoleURL: URL(string: "https://bigmodel.cn/usercenter/proj-mgmt/apikeys")!,
            supportsVision: true
        ),
        AIProviderPreset(
            id: "zhipu-coding",
            providerID: "zhipu",
            region: .china,
            providerNameKey: "Zhipu GLM",
            planNameKey: "GLM Coding Plan",
            baseURL: "https://open.bigmodel.cn/api/coding/paas/v4",
            consoleURL: URL(string: "https://bigmodel.cn/usercenter/proj-mgmt/apikeys")!,
            supportsVision: true,
            termsNotice: .periodQuotaWindow
        ),

        // 4. Kimi (Moonshot)
        AIProviderPreset(
            id: "kimi-payg-cn",
            providerID: "kimi",
            region: .china,
            providerNameKey: "Kimi",
            planNameKey: "Open Platform (China)",
            baseURL: "https://api.moonshot.cn/v1",
            consoleURL: URL(string: "https://platform.moonshot.cn")!,
            keyPrefixes: ["sk-"],
            supportsVision: true
        ),
        AIProviderPreset(
            id: "kimi-payg-intl",
            providerID: "kimi",
            region: .china,
            providerNameKey: "Kimi",
            planNameKey: "Open Platform (International)",
            baseURL: "https://api.moonshot.ai/v1",
            consoleURL: URL(string: "https://platform.moonshot.ai")!,
            keyPrefixes: ["sk-"],
            supportsVision: true
        ),
        AIProviderPreset(
            id: "kimi-code",
            providerID: "kimi",
            region: .china,
            providerNameKey: "Kimi",
            planNameKey: "Kimi Code",
            baseURL: "https://api.kimi.com/coding/v1",
            consoleURL: URL(string: "https://kimi.com/code/console")!,
            keyPrefixes: ["sk-kimi-"],
            supportsVision: true,
            termsNotice: .codingPlanPersonalUse
        ),

        // 5. MiniMax
        AIProviderPreset(
            id: "minimax-cn",
            providerID: "minimax",
            region: .china,
            providerNameKey: "MiniMax",
            planNameKey: "China (Pay-as-you-go / M Plan)",
            baseURL: "https://api.minimaxi.com/v1",
            consoleURL: URL(string: "https://platform.minimaxi.com")!,
            keyPrefixes: ["sk-cp-", "sk-"],
            supportsVision: true,
            termsNotice: .periodQuotaWindow
        ),
        AIProviderPreset(
            id: "minimax-intl",
            providerID: "minimax",
            region: .china,
            providerNameKey: "MiniMax",
            planNameKey: "International (Pay-as-you-go / M Plan)",
            baseURL: "https://api.minimax.io/v1",
            consoleURL: URL(string: "https://platform.minimax.io")!,
            keyPrefixes: ["sk-cp-", "sk-"],
            supportsVision: true,
            termsNotice: .periodQuotaWindow
        ),

        // 6. Tencent Cloud
        AIProviderPreset(
            id: "tencent-hunyuan-payg",
            providerID: "tencent",
            region: .china,
            providerNameKey: "Tencent Cloud",
            planNameKey: "Hunyuan Pay-as-you-go",
            baseURL: "https://api.hunyuan.cloud.tencent.com/v1",
            consoleURL: URL(string: "https://console.cloud.tencent.com/hunyuan")!,
            keyPrefixes: ["sk-"],
            supportsVision: true
        ),
        AIProviderPreset(
            id: "tencent-lkeap-payg",
            providerID: "tencent",
            region: .china,
            providerNameKey: "Tencent Cloud",
            planNameKey: "LKEAP Pay-as-you-go",
            baseURL: "https://api.lkeap.cloud.tencent.com/v1",
            consoleURL: URL(string: "https://console.cloud.tencent.com/lkeap")!,
            keyPrefixes: ["sk-"],
            supportsVision: true
        ),
        AIProviderPreset(
            id: "tencent-coding",
            providerID: "tencent",
            region: .china,
            providerNameKey: "Tencent Cloud",
            planNameKey: "TokenHub Coding Plan",
            baseURL: "https://api.lkeap.cloud.tencent.com/coding/v3",
            consoleURL: URL(string: "https://console.cloud.tencent.com/lkeap")!,
            keyPrefixes: ["sk-sp-"],
            supportsVision: true,
            termsNotice: .codingPlanPersonalUse
        ),

        // 7. Baidu Qianfan
        AIProviderPreset(
            id: "qianfan-payg",
            providerID: "qianfan",
            region: .china,
            providerNameKey: "Baidu Qianfan",
            planNameKey: "Pay-as-you-go API",
            baseURL: "https://qianfan.baidubce.com/v2",
            consoleURL: URL(string: "https://console.bce.baidu.com/qianfan/ais/console/apiKey")!,
            keyPrefixes: ["bce-v3/"],
            supportsVision: true
        ),
        AIProviderPreset(
            id: "qianfan-token-personal",
            providerID: "qianfan",
            region: .china,
            providerNameKey: "Baidu Qianfan",
            planNameKey: "Token Plan (Personal)",
            baseURL: "https://qianfan.baidubce.com/v2/tokenplan/personal",
            consoleURL: URL(string: "https://console.bce.baidu.com/qianfan/resource/token-plan")!,
            keyPrefixes: ["bce-v3/", "sk-sp-"],
            supportsVision: true,
            termsNotice: .periodQuotaWindow
        ),
        AIProviderPreset(
            id: "qianfan-token-team",
            providerID: "qianfan",
            region: .china,
            providerNameKey: "Baidu Qianfan",
            planNameKey: "Token Plan (Team)",
            baseURL: "https://qianfan.baidubce.com/v2/tokenplan/team",
            consoleURL: URL(string: "https://console.bce.baidu.com/qianfan/resource/token-plan")!,
            keyPrefixes: ["bce-v3/", "sk-sp-"],
            supportsVision: true,
            termsNotice: .periodQuotaWindow
        ),
        AIProviderPreset(
            id: "qianfan-coding",
            providerID: "qianfan",
            region: .china,
            providerNameKey: "Baidu Qianfan",
            planNameKey: "Coding Plan",
            baseURL: "https://qianfan.baidubce.com/v2/coding",
            consoleURL: URL(string: "https://console.bce.baidu.com/qianfan/resource/token-plan")!,
            keyPrefixes: ["sk-sp-", "bce-v3/"],
            supportsVision: true,
            termsNotice: .codingPlanPersonalUse
        ),

        // 8. Xiaomi MiMo (Appendix B.2)
        AIProviderPreset(
            id: "mimo-token-cn",
            providerID: "mimo",
            region: .china,
            providerNameKey: "Xiaomi MiMo",
            planNameKey: "Token Plan (China)",
            baseURL: "https://token-plan-cn.xiaomimimo.com/v1",
            consoleURL: URL(string: "https://platform.xiaomimimo.com")!,
            keyPrefixes: ["tp-"],
            supportsVision: true,
            termsNotice: .periodQuotaWindow
        ),
        AIProviderPreset(
            id: "mimo-token-sgp",
            providerID: "mimo",
            region: .china,
            providerNameKey: "Xiaomi MiMo",
            planNameKey: "Token Plan (Singapore)",
            baseURL: "https://token-plan-sgp.xiaomimimo.com/v1",
            consoleURL: URL(string: "https://platform.xiaomimimo.com")!,
            keyPrefixes: ["tp-"],
            supportsVision: true,
            termsNotice: .periodQuotaWindow
        ),
        AIProviderPreset(
            id: "mimo-token-ams",
            providerID: "mimo",
            region: .china,
            providerNameKey: "Xiaomi MiMo",
            planNameKey: "Token Plan (Europe)",
            baseURL: "https://token-plan-ams.xiaomimimo.com/v1",
            consoleURL: URL(string: "https://platform.xiaomimimo.com")!,
            keyPrefixes: ["tp-"],
            supportsVision: true,
            termsNotice: .periodQuotaWindow
        ),
        AIProviderPreset(
            id: "mimo-payg",
            providerID: "mimo",
            region: .china,
            providerNameKey: "Xiaomi MiMo",
            planNameKey: "Pay-as-you-go API",
            baseURL: "https://api.xiaomimimo.com/v1",
            consoleURL: URL(string: "https://platform.xiaomimimo.com")!,
            keyPrefixes: ["sk-"],
            supportsVision: true
        ),
    ]

    public static let internationalPresets: [AIProviderPreset] = [
        AIProviderPreset(
            id: "openai-api",
            providerID: "openai",
            region: .international,
            providerNameKey: "OpenAI",
            planNameKey: "Official API",
            baseURL: "https://api.openai.com/v1",
            consoleURL: URL(string: "https://platform.openai.com/api-keys")!,
            keyPrefixes: ["sk-proj-", "sk-"],
            supportsVision: true
        ),
        AIProviderPreset(
            id: "anthropic-api",
            providerID: "anthropic",
            region: .international,
            providerNameKey: "Anthropic",
            planNameKey: "Official API",
            baseURL: "https://api.anthropic.com/v1",
            style: .anthropic,
            consoleURL: URL(string: "https://console.anthropic.com/settings/keys")!,
            keyPrefixes: ["sk-ant-"],
            supportsVision: true
        ),
        AIProviderPreset(
            id: "gemini-openai",
            providerID: "gemini",
            region: .international,
            providerNameKey: "Google Gemini",
            planNameKey: "OpenAI-compatible API",
            baseURL: "https://generativelanguage.googleapis.com/v1beta/openai",
            consoleURL: URL(string: "https://aistudio.google.com/apikey")!,
            keyPrefixes: ["AIza"],
            supportsVision: true
        ),
        AIProviderPreset(
            id: "openrouter-api",
            providerID: "openrouter",
            region: .international,
            providerNameKey: "OpenRouter",
            planNameKey: "Official API",
            baseURL: "https://openrouter.ai/api/v1",
            consoleURL: URL(string: "https://openrouter.ai/keys")!,
            keyPrefixes: ["sk-or-v1-"],
            supportsVision: true
        ),
        AIProviderPreset(
            id: "deepseek-api",
            providerID: "deepseek",
            region: .international,
            providerNameKey: "DeepSeek",
            planNameKey: "Official API",
            baseURL: "https://api.deepseek.com/v1",
            consoleURL: URL(string: "https://platform.deepseek.com/api_keys")!,
            keyPrefixes: ["sk-"],
            supportsVision: false
        ),
    ]

    private static let byID: [String: AIProviderPreset] = Dictionary(
        uniqueKeysWithValues: allPresets.map { ($0.id, $0) }
    )

    private static let byNormalizedBaseURL: [String: AIProviderPreset] = Dictionary(
        allPresets.map { (normalizeURL($0.baseURL), $0) },
        uniquingKeysWith: { first, _ in first }
    )

    /// Ordered longest-first so specific prefixes win over shorter ones.
    private static let detectionRules: [PrefixRule] = [
        PrefixRule(prefix: "sk-or-v1-", caseSensitive: false, presetIDs: ["openrouter-api"]),
        PrefixRule(prefix: "sk-kimi-", caseSensitive: false, presetIDs: ["kimi-code"]),
        PrefixRule(prefix: "sk-proj-", caseSensitive: false, presetIDs: ["openai-api"]),
        PrefixRule(prefix: "sk-ant-", caseSensitive: false, presetIDs: ["anthropic-api"]),
        PrefixRule(prefix: "bce-v3/", caseSensitive: false, presetIDs: [
            "qianfan-payg",
            "qianfan-token-personal",
            "qianfan-token-team",
            "qianfan-coding",
        ]),
        PrefixRule(prefix: "sk-cp-", caseSensitive: false, presetIDs: [
            "minimax-cn",
            "minimax-intl",
        ]),
        PrefixRule(prefix: "sk-sp-", caseSensitive: false, presetIDs: [
            "dashscope-coding-cn",
            "dashscope-coding-intl",
            "dashscope-token-cn",
            "tencent-coding",
            "qianfan-coding",
            "qianfan-token-personal",
            "qianfan-token-team",
        ]),
        PrefixRule(prefix: "AIza", caseSensitive: true, presetIDs: ["gemini-openai"]),
        PrefixRule(prefix: "tp-", caseSensitive: false, presetIDs: [
            "mimo-token-cn",
            "mimo-token-sgp",
            "mimo-token-ams",
        ]),
    ]

    /// Normalizes a base URL for catalog lookup (`/v1/`, `/v1/chat/completions`,
    /// `/v1/messages` and uppercase hosts all map to the same canonical base URL).
    public static func normalizeURL(_ raw: String) -> String {
        var value = AIReasoning.normalizeBaseURL(raw)
        if value.hasSuffix("/models") {
            value = String(value.dropLast("/models".count))
            while value.hasSuffix("/") { value.removeLast() }
        }
        return value
    }

    public static func preset(id: String?) -> AIProviderPreset? {
        guard let trimmed = id?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return byID[trimmed]
    }

    /// Reverse-maps an endpoint URL (such as an older `SyncedAISetup` without
    /// `presetID`) to its matching catalog preset, or `nil` for custom addresses.
    public static func preset(matchingBaseURL baseURL: String) -> AIProviderPreset? {
        let normalized = normalizeURL(baseURL)
        guard !normalized.isEmpty else { return nil }
        if let direct = byNormalizedBaseURL[normalized] {
            return direct
        }
        // Accept Anthropic bare host (`https://api.anthropic.com`) as the official preset.
        if AIService.isAnthropic(baseURL) {
            return byID["anthropic-api"]
        }
        return nil
    }

    /// Resolves the effective preset for a stored or synced AI setup:
    /// 1. Uses `presetID` when it is still valid for `baseURL` (or `baseURL` is empty).
    /// 2. Otherwise falls back to matching by `baseURL` (backward-compatible migration).
    /// 3. Returns `nil` when the address is a custom server not in the catalog.
    public static func resolvePreset(
        providerID: String? = nil,
        presetID: String?,
        baseURL: String
    ) -> AIProviderPreset? {
        let normalizedURL = normalizeURL(baseURL)
        if let stored = preset(id: presetID) {
            if normalizedURL.isEmpty || normalizeURL(stored.baseURL) == normalizedURL {
                return stored
            }
        }
        if let matched = preset(matchingBaseURL: baseURL) {
            return matched
        }
        if normalizedURL.isEmpty,
           let trimmedProvider = providerID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedProvider.isEmpty {
            return allPresets.first { $0.providerID == trimmedProvider }
        }
        return nil
    }

    /// Detects a vendor or subscription plan preset from a pasted API key's prefix.
    /// Keeps `currentPresetID` as `primary` if the person already selected one of
    /// the presets that share that prefix. Returns `nil` for unknown or generic `sk-` keys.
    public static func detectPreset(
        fromAPIKey rawKey: String,
        currentPresetID: String? = nil
    ) -> AIKeyPrefixMatch? {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        let lowered = key.lowercased()

        for rule in detectionRules {
            let matches = rule.caseSensitive
                ? key.hasPrefix(rule.prefix)
                : lowered.hasPrefix(rule.prefix.lowercased())
            guard matches else { continue }
            let candidates = rule.presetIDs.compactMap { byID[$0] }
            guard let first = candidates.first else { continue }
            let primary: AIProviderPreset
            let matchedCurrent: Bool
            if let currentID = currentPresetID?.trimmingCharacters(in: .whitespacesAndNewlines),
               let matchingCurrent = candidates.first(where: { $0.id == currentID }) {
                primary = matchingCurrent
                matchedCurrent = true
            } else {
                primary = first
                matchedCurrent = false
            }
            return AIKeyPrefixMatch(
                prefix: rule.prefix,
                primary: primary,
                candidates: candidates,
                matchedCurrentSelection: matchedCurrent
            )
        }
        return nil
    }

    /// Computes the safe action when a person pastes `rawKey`:
    /// - Preserves any manually typed custom (non-preset) `currentBaseURL`.
    /// - Requires explicit provider confirmation for shared-prefix keys when the
    ///   person has not already selected one of the matching presets (never writes
    ///   to Keychain or sends the key to a guessed third-party domain).
    /// - Applies unambiguous prefixes (or an already-selected matching preset).
    public static func planPastedKey(
        _ rawKey: String,
        currentBaseURL: String,
        currentPresetID: String?
    ) -> AIKeyPasteAction? {
        let trimmedKey = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return nil }

        let trimmedBase = currentBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCurrent = resolvePreset(presetID: currentPresetID, baseURL: trimmedBase)
        if !trimmedBase.isEmpty, resolvedCurrent == nil {
            // The person explicitly entered a custom gateway address: never overwrite it.
            return .keepCurrentAddress
        }

        guard let match = detectPreset(fromAPIKey: trimmedKey, currentPresetID: resolvedCurrent?.id) else {
            return .keepCurrentAddress
        }
        if match.requiresConfirmation {
            return .confirmSharedPrefix(match)
        }
        return .applyPreset(match.primary)
    }
}
