import Foundation
import XCTest
@testable import MomentsCore

final class AIProviderCatalogTests: XCTestCase {
    func testCatalogCoversDomesticSevenPlusOverseasWithValidURLsAndUniqueIDs() {
        let presets = AIProviderCatalog.allPresets
        let ids = presets.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "Every preset must have a unique id")

        // All domestic 7 vendors + overseas 4 official APIs are present.
        let providers = Set(presets.map(\.providerID))
        for required in [
            "dashscope", "volcengine-ark", "zhipu", "kimi", "minimax", "tencent", "qianfan",
            "openai", "anthropic", "gemini", "openrouter",
        ] {
            XCTAssertTrue(providers.contains(required), "Missing required vendor: \(required)")
        }

        // Every endpoint and console URL is HTTPS with a valid host.
        for preset in presets {
            let base = URL(string: preset.baseURL)
            XCTAssertEqual(base?.scheme, "https", "\(preset.id) baseURL must use https")
            XCTAssertNotNil(base?.host, "\(preset.id) baseURL must have a host")
            XCTAssertEqual(preset.consoleURL.scheme, "https", "\(preset.id) consoleURL must use https")
            XCTAssertNotNil(preset.consoleURL.host, "\(preset.id) consoleURL must have a host")
        }

        // Anthropic uses its native Messages API style; others are OpenAI-compatible.
        XCTAssertEqual(AIProviderCatalog.preset(id: "anthropic-api")?.style, .anthropic)
        XCTAssertEqual(AIProviderCatalog.preset(id: "openai-api")?.style, .openAICompatible)
        XCTAssertEqual(AIProviderCatalog.preset(id: "gemini-openai")?.style, .openAICompatible)

        // Coding Plan presets carry the honest personal-use terms notice.
        for codingID in [
            "dashscope-coding-cn",
            "dashscope-coding-intl",
            "volcengine-ark-coding",
            "kimi-code",
            "tencent-coding",
            "qianfan-coding",
        ] {
            XCTAssertEqual(
                AIProviderCatalog.preset(id: codingID)?.termsNotice,
                .codingPlanPersonalUse,
                "\(codingID) must carry honest coding-plan terms notice"
            )
        }

        // DeepSeek is text-only; major vision-capable presets advertise vision support.
        XCTAssertEqual(AIProviderCatalog.preset(id: "deepseek-api")?.supportsVision, false)
        XCTAssertEqual(AIProviderCatalog.preset(id: "dashscope-coding-cn")?.supportsVision, true)
        XCTAssertEqual(AIProviderCatalog.preset(id: "openai-api")?.supportsVision, true)
    }

    func testReverseLookupMatchesBaseURLVariantsAndReturnsNilForCustom() {
        XCTAssertEqual(
            AIProviderCatalog.preset(matchingBaseURL: "https://coding.dashscope.aliyuncs.com/v1")?.id,
            "dashscope-coding-cn"
        )
        XCTAssertEqual(
            AIProviderCatalog.preset(matchingBaseURL: "https://coding.dashscope.aliyuncs.com/v1/")?.id,
            "dashscope-coding-cn"
        )
        XCTAssertEqual(
            AIProviderCatalog.preset(matchingBaseURL: "https://coding.dashscope.aliyuncs.com/v1/chat/completions")?.id,
            "dashscope-coding-cn"
        )
        XCTAssertEqual(
            AIProviderCatalog.preset(matchingBaseURL: "HTTPS://OPEN.BIGMODEL.CN/api/coding/paas/v4/models")?.id,
            "zhipu-coding"
        )
        XCTAssertEqual(
            AIProviderCatalog.preset(matchingBaseURL: "https://api.anthropic.com")?.id,
            "anthropic-api"
        )
        XCTAssertEqual(
            AIProviderCatalog.preset(matchingBaseURL: "https://api.anthropic.com/v1/messages")?.id,
            "anthropic-api"
        )
        XCTAssertEqual(
            AIProviderCatalog.preset(matchingBaseURL: "https://generativelanguage.googleapis.com/v1beta/openai")?.id,
            "gemini-openai"
        )
        XCTAssertNil(AIProviderCatalog.preset(matchingBaseURL: "https://my-private-gateway.example.com/v1"))
        XCTAssertNil(AIProviderCatalog.preset(matchingBaseURL: ""))
    }

    func testResolvePresetMigratesOldRecordsAndRejectsStalePresetID() {
        // Explicit valid presetID matches directly.
        XCTAssertEqual(
            AIProviderCatalog.resolvePreset(
                providerID: "tencent",
                presetID: "tencent-coding",
                baseURL: "https://api.lkeap.cloud.tencent.com/coding/v3"
            )?.id,
            "tencent-coding"
        )

        // Legacy record with nil presetID falls back cleanly to baseURL matching.
        XCTAssertEqual(
            AIProviderCatalog.resolvePreset(
                providerID: nil,
                presetID: nil,
                baseURL: "https://ark.cn-beijing.volces.com/api/coding/v3"
            )?.id,
            "volcengine-ark-coding"
        )

        // Edited baseURL away from stored presetID falls back to the new URL (or nil for custom).
        XCTAssertEqual(
            AIProviderCatalog.resolvePreset(
                providerID: "dashscope",
                presetID: "dashscope-coding-cn",
                baseURL: "https://api.openai.com/v1"
            )?.id,
            "openai-api"
        )
        XCTAssertNil(
            AIProviderCatalog.resolvePreset(
                providerID: "dashscope",
                presetID: "dashscope-coding-cn",
                baseURL: "https://custom.example.com/v1"
            )
        )
    }

    func testKeyPrefixDetectionMatchesSpecificPrefixesAndPreservesMatchingSelection() {
        // Synthetic short keys (kept short to stay strictly synthetic).
        let anthropic = AIProviderCatalog.detectPreset(fromAPIKey: "  sk-ant-test123\n")
        XCTAssertEqual(anthropic?.primary.id, "anthropic-api")
        XCTAssertEqual(anthropic?.isAmbiguous, false)

        let openRouter = AIProviderCatalog.detectPreset(fromAPIKey: "sk-or-v1-test123")
        XCTAssertEqual(openRouter?.primary.id, "openrouter-api")
        XCTAssertEqual(openRouter?.isAmbiguous, false)

        let kimi = AIProviderCatalog.detectPreset(fromAPIKey: "sk-kimi-test123")
        XCTAssertEqual(kimi?.primary.id, "kimi-code")
        XCTAssertEqual(kimi?.isAmbiguous, false)

        let openAI = AIProviderCatalog.detectPreset(fromAPIKey: "sk-proj-test123")
        XCTAssertEqual(openAI?.primary.id, "openai-api")
        XCTAssertEqual(openAI?.isAmbiguous, false)

        let gemini = AIProviderCatalog.detectPreset(fromAPIKey: "AIzaSyTest12345")
        XCTAssertEqual(gemini?.primary.id, "gemini-openai")
        XCTAssertEqual(gemini?.isAmbiguous, false)

        // Case-sensitive Gemini prefix: lowercase `aiza` does not falsely match.
        XCTAssertNil(AIProviderCatalog.detectPreset(fromAPIKey: "aiza-not-gemini"))

        // MiniMax `sk-cp-` defaults to China, but preserves International if already selected.
        let miniMaxDefault = AIProviderCatalog.detectPreset(fromAPIKey: "sk-cp-test123")
        XCTAssertEqual(miniMaxDefault?.primary.id, "minimax-cn")
        XCTAssertEqual(miniMaxDefault?.isAmbiguous, true)
        let miniMaxIntl = AIProviderCatalog.detectPreset(fromAPIKey: "sk-cp-test123", currentPresetID: "minimax-intl")
        XCTAssertEqual(miniMaxIntl?.primary.id, "minimax-intl")

        // Shared `sk-sp-` defaults to Bailian Coding Plan (China), includes Tencent & Qianfan,
        // and preserves Tencent Coding Plan if already selected.
        let sharedDefault = AIProviderCatalog.detectPreset(fromAPIKey: "sk-sp-test123")
        XCTAssertEqual(sharedDefault?.primary.id, "dashscope-coding-cn")
        XCTAssertEqual(sharedDefault?.isAmbiguous, true)
        XCTAssertTrue(sharedDefault?.candidates.contains(where: { $0.id == "tencent-coding" }) == true)
        XCTAssertTrue(sharedDefault?.candidates.contains(where: { $0.id == "qianfan-coding" }) == true)

        let sharedKeepTencent = AIProviderCatalog.detectPreset(fromAPIKey: "sk-sp-test123", currentPresetID: "tencent-coding")
        XCTAssertEqual(sharedKeepTencent?.primary.id, "tencent-coding")

        // Qianfan `bce-v3/` and Xiaomi MiMo `tp-`.
        XCTAssertEqual(AIProviderCatalog.detectPreset(fromAPIKey: "bce-v3/ALTAK-test")?.primary.id, "qianfan-payg")
        XCTAssertEqual(
            AIProviderCatalog.detectPreset(fromAPIKey: "bce-v3/ALTAK-test", currentPresetID: "qianfan-token-personal")?.primary.id,
            "qianfan-token-personal"
        )
        XCTAssertEqual(AIProviderCatalog.detectPreset(fromAPIKey: "tp-test123")?.primary.id, "mimo-token-cn")

        // Generic `sk-` and arbitrary keys never hijack the user's selected vendor.
        XCTAssertNil(AIProviderCatalog.detectPreset(fromAPIKey: "sk-generic123"))
        XCTAssertNil(AIProviderCatalog.detectPreset(fromAPIKey: "random-token-value"))
        XCTAssertNil(AIProviderCatalog.detectPreset(fromAPIKey: "   "))
    }

    func testPastePlanRequiresConfirmationForUnselectedSharedPrefixAndPreservesCustomURL() {
        // Shared prefixes without a preselected matching provider MUST require confirmation
        // (never auto-bind or send to a default third-party domain).
        for rawKey in ["sk-sp-test123", "sk-cp-test123", "tp-test123", "bce-v3/ALTAK-test"] {
            let action = AIProviderCatalog.planPastedKey(rawKey, currentBaseURL: "", currentPresetID: nil)
            guard case .confirmSharedPrefix(let match) = action else {
                return XCTFail("Expected confirmation for unselected shared prefix \(rawKey), got \(String(describing: action))")
            }
            XCTAssertTrue(match.requiresConfirmation)
            XCTAssertFalse(match.matchedCurrentSelection)
        }

        // Switching from a non-matching preset (e.g. OpenAI) when pasting `sk-sp-` also requires confirmation.
        let fromOpenAI = AIProviderCatalog.planPastedKey(
            "sk-sp-test123",
            currentBaseURL: "https://api.openai.com/v1",
            currentPresetID: "openai-api"
        )
        guard case .confirmSharedPrefix(let spMatch) = fromOpenAI else {
            return XCTFail("Expected confirmation when pasting sk-sp- under OpenAI preset")
        }
        XCTAssertTrue(spMatch.requiresConfirmation)

        // When the person ALREADY selected a matching candidate, apply it without extra prompt.
        let preselectedTencent = AIProviderCatalog.planPastedKey(
            "sk-sp-test123",
            currentBaseURL: "https://api.lkeap.cloud.tencent.com/coding/v3",
            currentPresetID: "tencent-coding"
        )
        XCTAssertEqual(preselectedTencent, .applyPreset(AIProviderCatalog.preset(id: "tencent-coding")!))

        let preselectedMiniMaxIntl = AIProviderCatalog.planPastedKey(
            "sk-cp-test123",
            currentBaseURL: "https://api.minimax.io/v1",
            currentPresetID: "minimax-intl"
        )
        XCTAssertEqual(preselectedMiniMaxIntl, .applyPreset(AIProviderCatalog.preset(id: "minimax-intl")!))

        // Unambiguous prefix with empty address applies directly.
        let anthropic = AIProviderCatalog.planPastedKey("sk-ant-test123", currentBaseURL: "", currentPresetID: nil)
        XCTAssertEqual(anthropic, .applyPreset(AIProviderCatalog.preset(id: "anthropic-api")!))

        // Manually typed custom gateway URL is NEVER overwritten on paste.
        for key in ["sk-proj-test123", "sk-ant-test123", "sk-sp-test123", "AIzaSyTest12345"] {
            XCTAssertEqual(
                AIProviderCatalog.planPastedKey(
                    key,
                    currentBaseURL: "https://my-gateway.example.com/v1",
                    currentPresetID: nil
                ),
                .keepCurrentAddress,
                "Custom gateway URL must not be overwritten when pasting \(key)"
            )
        }
    }

    func testPersonalCodingPlansRequireManualTriggerWhilePayAsYouGoKeepsFullAutomation() {
        let expectedManualIDs: Set<String> = [
            "dashscope-coding-cn",
            "dashscope-coding-intl",
            "volcengine-ark-coding",
            "kimi-code",
            "tencent-coding",
            "qianfan-coding",
        ]
        XCTAssertTrue(AIProviderTermsNotice.codingPlanPersonalUse.requiresManualTriggerForAutomaticAI)
        XCTAssertFalse(AIProviderTermsNotice.periodQuotaWindow.requiresManualTriggerForAutomaticAI)

        for preset in AIProviderCatalog.allPresets {
            let expected = expectedManualIDs.contains(preset.id)
            XCTAssertEqual(
                preset.requiresManualTriggerForAutomaticAI,
                expected,
                "\(preset.id) manual-trigger policy mismatch"
            )
        }
    }
}
