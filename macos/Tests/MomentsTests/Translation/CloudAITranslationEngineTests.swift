import Foundation
import MomentsCore
import XCTest
@testable import Moments

@MainActor
final class CloudAITranslationEngineTests: XCTestCase {
    private var tempRoot: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Moments-CloudAITranslationEngineTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        suiteName = "com.moments.tests.cloud-ai-translation.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempRoot)
        try super.tearDownWithError()
    }

    // MARK: - AIThrottle(.person) Priority

    func testRefineUsesAIThrottlePersonPriorityImmediatelyWithoutWaitingOrRetrying() async throws {
        let clock = TestStillClock()
        let sleepRecorder = SleepRecorder()
        let throttle = AIThrottle(
            now: { clock.now },
            sleep: { seconds in
                sleepRecorder.record(seconds)
                clock.advance(seconds)
                await Task.yield()
            }
        )

        let endpoint = AIEndpoint(
            style: .openAICompatible,
            url: URL(string: "https://api.deepseek.com/v1/chat/completions")!,
            apiKey: "synthetic-key",
            model: "deepseek-chat"
        )

        let calls = CallCounter()
        let engine = CloudAITranslationEngine(
            endpoint: .success(endpoint),
            throttle: throttle,
            detector: NaturalLanguageDetector(),
            send: { request in
                let call = calls.next()
                if call == 1 {
                    return Self.reply(
                        status: 429,
                        url: request.url!,
                        body: #"{"error":{"message":"Rate limit reached","code":"rate_limit_exceeded"}}"#,
                        headers: ["Retry-After": "60"]
                    )
                }
                return Self.openAIReply(url: request.url!, content: "我们下午坐在河边喝了咖啡。")
            }
        )

        let request = TranslationRequest(
            id: "throttle-1",
            text: "Wir haben am Nachmittag am Fluss gesessen und Kaffee getrunken.",
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified
        )

        // 1. A `.person` request facing 429 fails immediately without sleeping or
        // retrying automatically, while teaching `AIThrottle` the 60s pause for
        // background work.
        do {
            _ = try await engine.translate(request)
            XCTFail("Expected rateLimited AIFailure on first call")
        } catch let failure as AIFailure {
            XCTAssertEqual(failure.kind, .rateLimited)
        }
        XCTAssertEqual(calls.total, 1, ".person priority must never silently retry in a loop")
        XCTAssertTrue(sleepRecorder.recorded.isEmpty, ".person priority must never sleep")

        let lanes = await throttle.lanes(of: endpoint)
        XCTAssertTrue(lanes?.isPaused(now: clock.now) == true, "The 429 must still teach AIThrottle's lanes to pause background work")

        // 2. Even while background lanes are paused for 60s, the next explicit
        // user tap still goes out immediately under `.person` priority!
        let refined = try await engine.translate(request)
        XCTAssertEqual(refined.translatedText, "我们下午坐在河边喝了咖啡。")
        XCTAssertEqual(refined.engineTier, .cloudAI(modelID: "deepseek-chat"))
        XCTAssertEqual(refined.providerDisplayName, "deepseek-chat")
        XCTAssertEqual(calls.total, 2)
        XCTAssertTrue(sleepRecorder.recorded.isEmpty, "Second .person request must bypass the 60s background pause")
    }

    // MARK: - AIReasoning(.none) & Low Temperature

    func testRefineForcesAIReasoningNoneAndLowTemperatureAcrossModelFamilies() async throws {
        struct CaseSpec {
            let name: String
            let endpoint: AIEndpoint
            let expectedBodyCheck: ([String: Any]) -> Void
        }

        let cases: [CaseSpec] = [
            CaseSpec(
                name: "DashScope Qwen3 hybrid forces enable_thinking=false and low temp",
                endpoint: AIEndpoint(
                    style: .openAICompatible,
                    url: URL(string: "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions")!,
                    apiKey: "synthetic-key",
                    model: "qwen3-32b",
                    reasoningEffort: .high
                ),
                expectedBodyCheck: { body in
                    XCTAssertEqual(body["enable_thinking"] as? Bool, false)
                    XCTAssertNil(body["thinking_budget"])
                    XCTAssertEqual(body["temperature"] as? Double, AITranslationPrompt.defaultTemperature)
                }
            ),
            CaseSpec(
                name: "Gemini 2.5 Flash hybrid forces reasoning_effort=none and low temp",
                endpoint: AIEndpoint(
                    style: .openAICompatible,
                    url: URL(string: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions")!,
                    apiKey: "synthetic-key",
                    model: "gemini-2.5-flash",
                    reasoningEffort: .high
                ),
                expectedBodyCheck: { body in
                    XCTAssertEqual(body["reasoning_effort"] as? String, "none")
                    XCTAssertEqual(body["temperature"] as? Double, AITranslationPrompt.defaultTemperature)
                }
            ),
            CaseSpec(
                name: "Zhipu GLM-4.5 hybrid forces thinking.type=disabled and low temp",
                endpoint: AIEndpoint(
                    style: .openAICompatible,
                    url: URL(string: "https://open.bigmodel.cn/api/paas/v4/chat/completions")!,
                    apiKey: "synthetic-key",
                    model: "glm-4.5",
                    reasoningEffort: .enabled
                ),
                expectedBodyCheck: { body in
                    let thinking = body["thinking"] as? [String: Any]
                    XCTAssertEqual(thinking?["type"] as? String, "disabled")
                    XCTAssertEqual(body["temperature"] as? Double, AITranslationPrompt.defaultTemperature)
                }
            ),
            CaseSpec(
                name: "Claude 4.5 hybrid disables budget thinking and sets low temp",
                endpoint: AIEndpoint.anthropic(
                    apiKey: "synthetic-key",
                    model: "claude-sonnet-4-5",
                    reasoningEffort: .high
                ),
                expectedBodyCheck: { body in
                    XCTAssertNil(body["thinking"])
                    XCTAssertEqual(body["temperature"] as? Double, AITranslationPrompt.defaultTemperature)
                }
            ),
            CaseSpec(
                name: "Pure-reasoning GPT-5 lowers high -> low and omits temperature",
                endpoint: AIEndpoint(
                    style: .openAICompatible,
                    url: URL(string: "https://api.openai.com/v1/chat/completions")!,
                    apiKey: "synthetic-key",
                    model: "gpt-5",
                    reasoningEffort: .high
                ),
                expectedBodyCheck: { body in
                    XCTAssertEqual(body["reasoning_effort"] as? String, "low")
                    XCTAssertNil(body["temperature"])
                }
            ),
            CaseSpec(
                name: "Non-reasoning GPT-4o strips reasoning_effort and sends low temp",
                endpoint: AIEndpoint(
                    style: .openAICompatible,
                    url: URL(string: "https://api.openai.com/v1/chat/completions")!,
                    apiKey: "synthetic-key",
                    model: "gpt-4o",
                    reasoningEffort: .high
                ),
                expectedBodyCheck: { body in
                    XCTAssertNil(body["reasoning_effort"])
                    XCTAssertEqual(body["temperature"] as? Double, AITranslationPrompt.defaultTemperature)
                }
            ),
        ]

        let request = TranslationRequest(
            id: "reasoning-check",
            text: "Wir haben am Nachmittag am Fluss gesessen und Kaffee getrunken.",
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified
        )

        for spec in cases {
            let captured = CapturedRequestBody()
            let engine = CloudAITranslationEngine(
                endpoint: .success(spec.endpoint),
                throttle: AIThrottle(),
                detector: NaturalLanguageDetector(),
                send: { urlRequest in
                    captured.record(urlRequest)
                    if spec.endpoint.style == .anthropic {
                        return Self.anthropicReply(url: urlRequest.url!, content: "我们下午坐在河边喝了咖啡。")
                    }
                    return Self.openAIReply(url: urlRequest.url!, content: "我们下午坐在河边喝了咖啡。")
                }
            )

            let result = try await engine.translate(request)
            XCTAssertEqual(result.translatedText, "我们下午坐在河边喝了咖啡。", spec.name)
            let bodyData = try XCTUnwrap(captured.lastBodyData, spec.name)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any], spec.name)
            spec.expectedBodyCheck(json)
        }
    }

    // MARK: - Privacy Boundary End-to-End on HTTP Body

    func testHTTPBodyContainsOnlyFiveAllowedFactsAndNeverLeaksFullPeopleListOrGPS() async throws {
        let captured = CapturedRequestBody()
        let endpoint = AIEndpoint(
            style: .openAICompatible,
            url: URL(string: "https://models.example.invalid/v1/chat/completions")!,
            apiKey: "synthetic-secret-key-never-in-body",
            model: "deepseek-chat"
        )
        let engine = CloudAITranslationEngine(
            endpoint: .success(endpoint),
            throttle: AIThrottle(),
            detector: NaturalLanguageDetector(),
            send: { urlRequest in
                captured.record(urlRequest)
                return Self.openAIReply(url: urlRequest.url!, content: "和 Lukas 在慕尼黑喝了超好喝的咖啡！")
            }
        )

        let request = TranslationRequest(
            id: "privacy-http",
            text: "Mit Lukas in München richtig guten Kaffee getrunken!",
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified,
            glossary: TranslationGlossary(
                personNames: ["Lukas", "SecretUnmentionedPerson"],
                privatePlaceAliases: ["SecretHomeAddress"]
            ),
            context: TranslationContext(
                authorRoleDescription: "Partner writing in German, informal du",
                surroundingComments: ["War das direkt am Fluss?"],
                coarsePlaceName: "Munich",
                matchedProtectedTerms: ["Lukas", "AnotherUnmentionedPerson"]
            )
        )

        let result = try await engine.translate(request)
        XCTAssertEqual(result.translatedText, "和 Lukas 在慕尼黑喝了超好喝的咖啡！")

        let bodyText = try XCTUnwrap(captured.lastBodyText)
        XCTAssertTrue(bodyText.contains("Mit Lukas in München richtig guten Kaffee getrunken!"))
        XCTAssertTrue(bodyText.contains("Partner writing in German, informal du"))
        XCTAssertTrue(bodyText.contains("War das direkt am Fluss?"))
        XCTAssertTrue(bodyText.contains("Munich"))
        XCTAssertTrue(bodyText.contains("Keep unchanged: Lukas"))

        let forbiddenImageKey = ["image", "url"].joined(separator: "_")
        for forbidden in [
            "SecretUnmentionedPerson",
            "SecretHomeAddress",
            "AnotherUnmentionedPerson",
            "synthetic-secret-key-never-in-body",
            forbiddenImageKey,
            "base64",
        ] {
            XCTAssertFalse(bodyText.contains(forbidden), "Outbound HTTP body leaked forbidden token: \(forbidden)")
        }
    }

    // MARK: - Guard Rejection vs StoreOverride Integration with TranslationCoordinator

    func testGuardRejectionNeverOverwritesCachedAppleTranslation() async throws {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("cache-guard"))
        let appleEngine = StubAppleEngine(translation: "我们整个下午坐在河边的小咖啡馆里，吃了苹果卷并看着小船划过。")
        let coordinator = TranslationCoordinator(
            engine: appleEngine,
            cache: cache,
            detector: NaturalLanguageDetector(),
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { StubUnavailableCloudEngine() },
            transitionGate: nil
        )

        let source = "Wir haben den ganzen Nachmittag im kleinen Café am Fluss gesessen, Apfelstrudel gegessen und den Booten zugeschaut."
        let input = TranslationItemInput(id: "m1", text: source, author: .partner)

        // 1. Seed local cache with the Apple offline translation.
        let initialState = await coordinator.translate(input)
        guard case .translated(let appleResult) = initialState else {
            return XCTFail("Expected initial Apple translation, got \(initialState)")
        }
        XCTAssertEqual(appleResult.engineTier, .appleHighFidelity)

        // 2. Cloud AI returns bad outputs (boilerplate, summarized, wrong paragraph count).
        let badReplies = [
            "译文：我们下午坐在河边。",
            "很开心。",
            "我们下午坐在河边。\n\n注：这是直译。",
            "Wir saßen nachmittags im Café am Fluss und haben Apfelstrudel gegessen.",
        ]

        let endpoint = AIEndpoint(
            style: .openAICompatible,
            url: URL(string: "https://models.example.invalid/v1/chat/completions")!,
            apiKey: "synthetic-key",
            model: "deepseek-chat"
        )

        for badReply in badReplies {
            let cloudEngine = CloudAITranslationEngine(
                endpoint: .success(endpoint),
                throttle: AIThrottle(),
                detector: NaturalLanguageDetector(),
                send: { urlRequest in
                    Self.openAIReply(url: urlRequest.url!, content: badReply)
                }
            )

            do {
                _ = try await coordinator.refineWithCloudAI(input, using: cloudEngine)
                XCTFail("Expected outputGuardRejected for bad reply: \(badReply)")
            } catch TranslationEngineError.outputGuardRejected {
                // Expected.
            }

            // Cached Apple translation & observable state remain completely untouched!
            let cachedAfter = try XCTUnwrap(coordinator.cachedTranslation(for: input))
            XCTAssertEqual(cachedAfter.translatedText, appleResult.translatedText)
            XCTAssertEqual(cachedAfter.engineTier, .appleHighFidelity)
            XCTAssertEqual(coordinator.state(for: input), .translated(appleResult))
        }
    }

    func testAcceptedCloudAIRefinementWritesCloudAITierViaStoreOverride() async throws {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("cache-override"))
        let appleEngine = StubAppleEngine(translation: "苹果离线译文：我们下午坐在河边喝了咖啡。")
        let coordinator = TranslationCoordinator(
            engine: appleEngine,
            cache: cache,
            detector: NaturalLanguageDetector(),
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { StubUnavailableCloudEngine() },
            transitionGate: nil
        )

        let source = "Wir haben am Nachmittag am Fluss gesessen und Kaffee getrunken."
        let input = TranslationItemInput(id: "m2", text: source, author: .partner)

        _ = await coordinator.translate(input)

        let endpoint = AIEndpoint(
            style: .openAICompatible,
            url: URL(string: "https://models.example.invalid/v1/chat/completions")!,
            apiKey: "synthetic-key",
            model: "claude-haiku-5-5"
        )
        let refinedText = "我们下午在河边坐着喝了咖啡。"
        let cloudEngine = CloudAITranslationEngine(
            endpoint: .success(endpoint),
            throttle: AIThrottle(),
            detector: NaturalLanguageDetector(),
            send: { urlRequest in
                Self.openAIReply(url: urlRequest.url!, content: refinedText)
            }
        )

        let refined = try await coordinator.refineWithCloudAI(
            input,
            context: TranslationContext(coarsePlaceName: "Munich"),
            using: cloudEngine
        )

        XCTAssertEqual(refined.translatedText, refinedText)
        XCTAssertEqual(refined.engineTier, .cloudAI(modelID: "claude-haiku-5-5"))
        XCTAssertEqual(refined.providerDisplayName, "claude-haiku-5-5")

        // Observable state and L0 cache now return the cloudAI override over Apple.
        XCTAssertEqual(coordinator.state(for: input), .translated(refined))
        let bestCached = try XCTUnwrap(coordinator.cachedTranslation(for: input))
        XCTAssertEqual(bestCached.translatedText, refinedText)
        XCTAssertEqual(bestCached.engineTier, .cloudAI(modelID: "claude-haiku-5-5"))
    }

    // MARK: - Single-Item Only, Unconfigured Setup, & Period Quota

    func testBatchRefinementIsRejectedWithZeroNetworkCalls() async throws {
        let calls = CallCounter()
        let endpoint = AIEndpoint(
            style: .openAICompatible,
            url: URL(string: "https://models.example.invalid/v1/chat/completions")!,
            apiKey: "synthetic-key",
            model: "deepseek-chat"
        )
        let engine = CloudAITranslationEngine(
            endpoint: .success(endpoint),
            throttle: AIThrottle(),
            send: { req in
                calls.next()
                return Self.openAIReply(url: req.url!, content: "你好")
            }
        )

        let req1 = TranslationRequest(id: "1", text: "Guten Tag", sourceLanguage: .german, targetLanguage: .chineseSimplified)
        let req2 = TranslationRequest(id: "2", text: "Guten Abend", sourceLanguage: .german, targetLanguage: .chineseSimplified)

        do {
            _ = try await engine.translateBatch([req1, req2])
            XCTFail("CloudAITranslationEngine must refuse multi-item batches")
        } catch TranslationEngineError.engineUnavailable {
            // Expected.
        }
        XCTAssertEqual(calls.total, 0)
    }

    func testUnconfiguredEndpointIsUnsupportedAndSendsNothing() async throws {
        let calls = CallCounter()
        let engine = CloudAITranslationEngine(
            endpoint: .failure(AIFailure(.notSetUp, detail: "no key")),
            throttle: AIThrottle(),
            send: { req in
                calls.next()
                return Self.openAIReply(url: req.url!, content: "你好")
            }
        )

        let availability = await engine.availability(from: .german, to: .chineseSimplified)
        XCTAssertEqual(availability, .unsupported)

        let request = TranslationRequest(
            id: "unconfigured",
            text: "Guten Morgen!",
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified
        )
        do {
            _ = try await engine.translate(request)
            XCTFail("Expected AIFailure(.notSetUp)")
        } catch let failure as AIFailure {
            XCTAssertEqual(failure.kind, .notSetUp)
        }
        XCTAssertEqual(calls.total, 0)
    }

    func testPeriodQuotaExhaustedSurfacesCleanlyWithoutTouchingCache() async throws {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("cache-quota"))
        let appleEngine = StubAppleEngine(translation: "苹果译文：咖啡很好喝。")
        let coordinator = TranslationCoordinator(
            engine: appleEngine,
            cache: cache,
            detector: NaturalLanguageDetector(),
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { StubUnavailableCloudEngine() },
            transitionGate: nil
        )
        let input = TranslationItemInput(id: "q1", text: "Der Kaffee war sehr lecker.", author: .partner)
        _ = await coordinator.translate(input)

        let endpoint = AIEndpoint(
            style: .openAICompatible,
            url: URL(string: "https://api.minimax.chat/v1/chat/completions")!,
            apiKey: "synthetic-key",
            model: "MiniMax-M2.5"
        )
        let cloudEngine = CloudAITranslationEngine(
            endpoint: .success(endpoint),
            throttle: AIThrottle(),
            detector: NaturalLanguageDetector(),
            send: { req in
                Self.reply(
                    status: 429,
                    url: req.url!,
                    body: #"{"error":{"code":"2056","message":"5-hour rolling window quota exhausted"}}"#
                )
            }
        )

        do {
            _ = try await coordinator.refineWithCloudAI(input, using: cloudEngine)
            XCTFail("Expected periodQuotaExhausted failure")
        } catch let failure as AIFailure {
            XCTAssertEqual(failure.kind, .periodQuotaExhausted)
        }

        let cached = try XCTUnwrap(coordinator.cachedTranslation(for: input))
        XCTAssertEqual(cached.translatedText, "苹果译文：咖啡很好喝。")
        XCTAssertEqual(cached.engineTier, .appleHighFidelity)
    }

    // MARK: - Review #616 Blocking 5 & Suggestions 3/4 Regressions

    /// Regression for review #616 Blocking 5:
    /// Default endpoint resolution must respect `AISettings.engine == .cloud`
    /// and `AISettings.enabled == true` so switching to on-device mode or
    /// turning AI off never sends translation text to a stale Keychain key.
    func testDefaultEndpointResolutionRefusesOnDeviceAndDisabledSettingsWithZeroNetworkCalls() async throws {
        var baseSettings = AISettings()
        baseSettings.provider = .openAICompatible
        baseSettings.baseURL = "https://api.deepseek.com/v1"
        baseSettings.model = "deepseek-chat"
        baseSettings.keyHost = AIKeyGuard.tie(for: baseSettings.baseURL)
        let fakeKeyLookup: @Sendable (CloudProvider) -> String? = { _ in "synthetic-key" }

        let request = TranslationRequest(
            id: "mode-gate",
            text: "Der Kaffee war sehr lecker.",
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified
        )

        // 1. On-device model selected: must be `.unsupported` and send nothing.
        var onDeviceSettings = baseSettings
        onDeviceSettings.enabled = true
        onDeviceSettings.engine = .onDevice
        let onDeviceCalls = CallCounter()
        let onDeviceEngine = CloudAITranslationEngine(
            endpointProvider: { CloudAITranslationEngine.resolveEndpoint(settings: onDeviceSettings, apiKey: fakeKeyLookup) },
            throttle: AIThrottle(),
            send: { req in
                onDeviceCalls.next()
                return Self.openAIReply(url: req.url!, content: "咖啡很好喝。")
            }
        )
        let onDeviceAvailability = await onDeviceEngine.availability(from: .german, to: .chineseSimplified)
        XCTAssertEqual(onDeviceAvailability, .unsupported)
        do {
            _ = try await onDeviceEngine.translate(request)
            XCTFail("Expected AIFailure(.notSetUp) when AISettings.engine is .onDevice")
        } catch let failure as AIFailure {
            XCTAssertEqual(failure.kind, .notSetUp)
        }
        XCTAssertEqual(onDeviceCalls.total, 0)

        // 2. AI disabled: must also be `.unsupported` and send nothing.
        var disabledSettings = baseSettings
        disabledSettings.enabled = false
        disabledSettings.engine = .cloud
        let disabledCalls = CallCounter()
        let disabledEngine = CloudAITranslationEngine(
            endpointProvider: { CloudAITranslationEngine.resolveEndpoint(settings: disabledSettings, apiKey: fakeKeyLookup) },
            throttle: AIThrottle(),
            send: { req in
                disabledCalls.next()
                return Self.openAIReply(url: req.url!, content: "咖啡很好喝。")
            }
        )
        let disabledAvailability = await disabledEngine.availability(from: .german, to: .chineseSimplified)
        XCTAssertEqual(disabledAvailability, .unsupported)
        do {
            _ = try await disabledEngine.translate(request)
            XCTFail("Expected AIFailure(.notSetUp) when AISettings.enabled is false")
        } catch let failure as AIFailure {
            XCTAssertEqual(failure.kind, .notSetUp)
        }
        XCTAssertEqual(disabledCalls.total, 0)

        // 3. Enabled + cloud model selected: available and sends normally.
        var cloudSettings = baseSettings
        cloudSettings.enabled = true
        cloudSettings.engine = .cloud
        let cloudEngine = CloudAITranslationEngine(
            endpointProvider: { CloudAITranslationEngine.resolveEndpoint(settings: cloudSettings, apiKey: fakeKeyLookup) },
            throttle: AIThrottle(),
            detector: NaturalLanguageDetector(),
            send: { req in
                Self.openAIReply(url: req.url!, content: "咖啡非常好喝。")
            }
        )
        let cloudAvailability = await cloudEngine.availability(from: .german, to: .chineseSimplified)
        XCTAssertEqual(cloudAvailability, .installed)
        let result = try await cloudEngine.translate(request)
        XCTAssertEqual(result.translatedText, "咖啡非常好喝。")
    }

    /// Regression for review #616 Suggestion 3:
    /// Fallback language identification in `refineWithCloudAI` must not send
    /// same-language Chinese text to cloud AI when the detector emits a
    /// low-confidence Japanese (`ja: 0.35`) hypothesis.
    func testRefineWithCloudAIFallbackRejectsLowConfidenceJapaneseOnChineseText() async throws {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent("cache-fallback"))
        let lowConfidenceJaDetector = FixedDetector(result: LanguageDetectionResult(
            dominant: .japanese,
            hypotheses: [.japanese: 0.35, .chineseSimplified: 0.30]
        ))
        let coordinator = TranslationCoordinator(
            engine: StubAppleEngine(translation: "unused"),
            cache: cache,
            detector: lowConfidenceJaDetector,
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            cloudEngineProvider: { StubUnavailableCloudEngine() },
            transitionGate: nil
        )

        let calls = CallCounter()
        let endpoint = AIEndpoint(
            style: .openAICompatible,
            url: URL(string: "https://models.example.invalid/v1/chat/completions")!,
            apiKey: "synthetic-key",
            model: "deepseek-chat"
        )
        let cloudEngine = CloudAITranslationEngine(
            endpoint: .success(endpoint),
            throttle: AIThrottle(),
            detector: lowConfidenceJaDetector,
            send: { req in
                calls.next()
                return Self.openAIReply(url: req.url!, content: "不应该调用")
            }
        )

        let input = TranslationItemInput(id: "zh-1", text: "今天在河边散步。", author: .partner)
        do {
            _ = try await coordinator.refineWithCloudAI(input, using: cloudEngine)
            XCTFail("Expected same-language Chinese text with low-confidence ja:0.35 to be rejected")
        } catch TranslationEngineError.unsupportedLanguagePair {
            // Expected: LanguageDetectionRules recognizes pure Hanzi without strong ja evidence as zh-Hans (same as target).
        }
        XCTAssertEqual(calls.total, 0, "Must never send same-language Chinese text to cloud AI")
    }

    /// Regression for review #616 Suggestion 4:
    /// `CloudAITranslationEngine.makePhotoContext` strictly keeps only replies
    /// belonging to `photoID`, excludes the target reply itself, and bounds count.
    func testMakePhotoContextIncludesOnlyRepliesFromSamePhotoAndExcludesTarget() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let replies: [CloudAITranslationEngine.SamePhotoReply] = [
            .init(id: "r1", mediaID: "photo-A", text: "Erste Antwort", createdAt: t0),
            .init(id: "other-1", mediaID: "photo-B", text: "Reply on another photo MUST NOT leak", createdAt: t0.addingTimeInterval(5)),
            .init(id: "r2", mediaID: "photo-A", text: "Zweite Antwort", createdAt: t0.addingTimeInterval(10)),
            .init(id: "target", mediaID: "photo-A", text: "Target reply being translated", createdAt: t0.addingTimeInterval(20)),
            .init(id: "r3", mediaID: "photo-A", text: "Dritte Antwort", createdAt: t0.addingTimeInterval(30)),
            .init(id: "r4", mediaID: "photo-A", text: "Vierte Antwort", createdAt: t0.addingTimeInterval(40)),
        ]

        let context = CloudAITranslationEngine.makePhotoContext(
            forPhotoID: "photo-A",
            excludingReplyID: "target",
            replies: replies,
            authorRoleDescription: "Partner writing in German",
            coarsePlaceName: "Munich"
        )

        XCTAssertEqual(context.surroundingComments, [
            "Erste Antwort",
            "Zweite Antwort",
            "Dritte Antwort",
            "Vierte Antwort",
        ])
        XCTAssertFalse(context.surroundingComments.contains("Reply on another photo MUST NOT leak"))
        XCTAssertFalse(context.surroundingComments.contains("Target reply being translated"))
    }

    // MARK: - Helpers

    nonisolated private static func openAIReply(url: URL, content: String) -> (Data, URLResponse) {
        let object: [String: Any] = [
            "choices": [
                ["message": ["role": "assistant", "content": content]],
            ],
        ]
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return reply(status: 200, url: url, body: String(decoding: data, as: UTF8.self))
    }

    nonisolated private static func anthropicReply(url: URL, content: String) -> (Data, URLResponse) {
        let object: [String: Any] = [
            "content": [["type": "text", "text": content]],
            "stop_reason": "end_turn",
        ]
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return reply(status: 200, url: url, body: String(decoding: data, as: UTF8.self))
    }

    nonisolated private static func reply(
        status: Int,
        url: URL,
        body: String,
        headers: [String: String] = [:]
    ) -> (Data, URLResponse) {
        var fields = headers
        fields["content-type"] = "application/json"
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: fields)!
        return (Data(body.utf8), response)
    }
}

private final class StubAppleEngine: TranslationEngine, @unchecked Sendable {
    let engineTier: TranslationEngineTier = .appleHighFidelity
    let providerDisplayName: String = "Apple"
    let translation: String

    init(translation: String) {
        self.translation = translation
    }

    func availability(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationAvailability {
        .installed
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        TranslationResult(
            id: request.id,
            translatedText: translation,
            sourceLanguage: request.sourceLanguage,
            targetLanguage: request.targetLanguage,
            engineTier: engineTier,
            providerDisplayName: providerDisplayName
        )
    }
}

private final class CapturedRequestBody: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?

    var lastBodyData: Data? {
        lock.lock()
        defer { lock.unlock() }
        return data
    }

    var lastBodyText: String? {
        lastBodyData.flatMap { String(data: $0, encoding: .utf8) }
    }

    func record(_ request: URLRequest) {
        lock.lock()
        data = request.httpBody
        lock.unlock()
    }
}

private final class TestStillClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1_800_000_000)

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return time
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        time = time.addingTimeInterval(max(0, seconds))
    }
}

private final class SleepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [TimeInterval] = []

    var recorded: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }

    func record(_ seconds: TimeInterval) {
        lock.lock()
        values.append(seconds)
        lock.unlock()
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    @discardableResult
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }

    var total: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private struct StubUnavailableCloudEngine: TranslationEngine {
    let engineTier: TranslationEngineTier = .cloudAI(modelID: "")
    let providerDisplayName: String = "Cloud AI (test)"

    func availability(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationAvailability {
        .unsupported
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        throw AIFailure(.notSetUp, detail: "unit test stub")
    }
}

private struct FixedDetector: LanguageDetecting {
    let result: LanguageDetectionResult

    func detectLanguage(
        in text: String,
        hints: [TranslationLanguage: Double]
    ) -> LanguageDetectionResult {
        result
    }

    func sentenceRanges(in text: String) -> [Range<String.Index>] {
        text.isEmpty ? [] : [text.startIndex..<text.endIndex]
    }
}
