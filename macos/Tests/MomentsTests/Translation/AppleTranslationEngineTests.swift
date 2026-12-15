import XCTest
import MomentsCore
import Translation
@testable import Moments

private final class StubAppleBackend: AppleTranslationBackend, @unchecked Sendable {
    private let lock = NSLock()
    var supportsDirectBackgroundSession: Bool
    var supportsHighFidelityStrategy: Bool
    var supportsNativeSkipsTranslation: Bool
    var availabilityByPair: [String: TranslationAvailability] = [:]
    var directBatchCallCount = 0
    var receivedPayloads: [[TranslationSessionPayload]] = []
    var translator: ([TranslationSessionPayload], TranslationLanguage, TranslationLanguage) throws -> [String: String]

    init(
        supportsDirect: Bool = true,
        supportsHighFidelity: Bool = true,
        supportsSkips: Bool = true,
        availabilityByPair: [String: TranslationAvailability] = [:],
        translator: @escaping ([TranslationSessionPayload], TranslationLanguage, TranslationLanguage) throws -> [String: String]
    ) {
        self.supportsDirectBackgroundSession = supportsDirect
        self.supportsHighFidelityStrategy = supportsHighFidelity
        self.supportsNativeSkipsTranslation = supportsSkips
        self.availabilityByPair = availabilityByPair
        self.translator = translator
    }

    func availability(
        from source: TranslationLanguage,
        to target: TranslationLanguage,
        preferHighFidelity: Bool
    ) async -> TranslationAvailability {
        lock.lock()
        defer { lock.unlock() }
        return availabilityByPair["\(source.canonicalCode)->\(target.canonicalCode)"] ?? .installed
    }

    func translateBatchDirect(
        _ payloads: [TranslationSessionPayload],
        source: TranslationLanguage,
        target: TranslationLanguage,
        preferHighFidelity: Bool
    ) async throws -> [String: String] {
        lock.lock()
        directBatchCallCount += 1
        receivedPayloads.append(payloads)
        let fn = translator
        lock.unlock()
        return try fn(payloads, source, target)
    }
}

private final class StubSessionBridge: TranslationSessionBridging, @unchecked Sendable {
    private let lock = NSLock()
    var prepareCallCount = 0
    var preparedPairs: [(TranslationLanguage, TranslationLanguage)] = []
    var hostBatchCallCount = 0
    var hostTranslator: ([TranslationSessionPayload], TranslationLanguage, TranslationLanguage) throws -> [String: String]

    init(
        hostTranslator: @escaping ([TranslationSessionPayload], TranslationLanguage, TranslationLanguage) throws -> [String: String] = { _, _, _ in [:] }
    ) {
        self.hostTranslator = hostTranslator
    }

    func prepareLanguagePack(from source: TranslationLanguage, to target: TranslationLanguage) async throws {
        lock.lock()
        prepareCallCount += 1
        preparedPairs.append((source, target))
        lock.unlock()
    }

    func translateBatchViaHost(
        _ payloads: [TranslationSessionPayload],
        source: TranslationLanguage,
        target: TranslationLanguage,
        preferHighFidelity: Bool
    ) async throws -> [String: String] {
        lock.lock()
        hostBatchCallCount += 1
        let fn = hostTranslator
        lock.unlock()
        return try fn(payloads, source, target)
    }
}

final class AppleTranslationEngineTests: XCTestCase {
    func testDirectBackgroundBatchTranslationPreservesOrderAcrossSourceBuckets() async throws {
        let backend = StubAppleBackend(
            supportsDirect: true,
            supportsHighFidelity: true,
            supportsSkips: true,
            translator: { payloads, source, target in
                var out: [String: String] = [:]
                for payload in payloads {
                    out[payload.id] = "[\(source.canonicalCode)->\(target.canonicalCode)] \(payload.protectedText.originalText)"
                }
                return out
            }
        )
        let bridge = StubSessionBridge()
        let engine = AppleTranslationEngine(preferHighFidelity: true, hostBridge: bridge, backend: backend)

        XCTAssertEqual(engine.engineTier, .appleHighFidelity)
        XCTAssertEqual(engine.providerDisplayName, "Apple")

        let requests = [
            TranslationRequest(id: "r1", text: "Guten Morgen", sourceLanguage: .german, targetLanguage: .chineseSimplified),
            TranslationRequest(id: "r2", text: "Good evening", sourceLanguage: .english, targetLanguage: .chineseSimplified),
            TranslationRequest(id: "r3", text: "Bis bald", sourceLanguage: .german, targetLanguage: .chineseSimplified),
        ]

        let results = try await engine.translateBatch(requests)
        XCTAssertEqual(results.map(\.id), ["r1", "r2", "r3"])
        XCTAssertEqual(results[0].translatedText, "[de->zh-Hans] Guten Morgen")
        XCTAssertEqual(results[1].translatedText, "[en->zh-Hans] Good evening")
        XCTAssertEqual(results[2].translatedText, "[de->zh-Hans] Bis bald")
        // Two source languages (de and en) -> exactly 2 homogeneous batches, 0 host bridge calls.
        XCTAssertEqual(backend.directBatchCallCount, 2)
        XCTAssertEqual(bridge.hostBatchCallCount, 0)
        XCTAssertEqual(bridge.prepareCallCount, 0)
    }

    func testUninstalledLanguagePackThrowsWithoutTriggeringBackgroundDownload() async {
        let backend = StubAppleBackend(
            supportsDirect: true,
            availabilityByPair: ["de->zh-Hans": .supported],
            translator: { _, _, _ in XCTFail("Must not translate uninstalled language pair"); return [:] }
        )
        let bridge = StubSessionBridge()
        let engine = AppleTranslationEngine(hostBridge: bridge, backend: backend)

        let request = TranslationRequest(
            id: "r1",
            text: "Wir waren in München.",
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified
        )

        do {
            _ = try await engine.translate(request)
            XCTFail("Expected languagePackNotInstalled error")
        } catch let error as TranslationEngineError {
            XCTAssertEqual(error, .languagePackNotInstalled(source: .german, target: .chineseSimplified))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // Strict guarantee: background translation NEVER invokes prepareTranslation().
        XCTAssertEqual(bridge.prepareCallCount, 0)
        XCTAssertEqual(backend.directBatchCallCount, 0)

        // Only explicit user action invokes prepareLanguagePack.
        do {
            try await engine.prepareLanguagePack(from: .german, to: .chineseSimplified)
        } catch {
            XCTFail("Explicit prepareLanguagePack failed: \(error)")
        }
        XCTAssertEqual(bridge.prepareCallCount, 1)
    }

    func testMacOS15HostBridgeRestoresPlaceholdersAndRecoversFromCorruption() async throws {
        let backend = StubAppleBackend(
            supportsDirect: false,
            supportsHighFidelity: false,
            supportsSkips: false,
            translator: { _, _, _ in XCTFail("Direct path must not be used on macOS 15"); return [:] }
        )
        let bridge = StubSessionBridge { payloads, _, _ in
            var output: [String: String] = [:]
            for payload in payloads {
                if payload.id == "corrupt" && !payload.bypassProtection {
                    // Simulate NMT dropping a placeholder token.
                    output[payload.id] = "我们和一起去了慕尼黑"
                } else if payload.bypassProtection {
                    output[payload.id] = "我们和 Lukas 一起去了慕尼黑（降级直译）"
                } else {
                    // Normal NMT preserving placeholder tokens.
                    let replaced = payload.protectedText.placeholderText
                        .replacingOccurrences(of: "Mit ", with: "和 ")
                        .replacingOccurrences(of: " in München", with: " 在慕尼黑")
                    output[payload.id] = replaced
                }
            }
            return output
        }

        let engine = AppleTranslationEngine(preferHighFidelity: true, hostBridge: bridge, backend: backend)
        XCTAssertEqual(engine.engineTier, .appleLowLatency)

        let glossary = TranslationGlossary(personNames: ["Lukas"], nicknames: ["小满"])
        let requests = [
            TranslationRequest(
                id: "intact",
                text: "Mit Lukas und 小满 in München 🌅",
                sourceLanguage: .german,
                targetLanguage: .chineseSimplified,
                glossary: glossary
            ),
            TranslationRequest(
                id: "corrupt",
                text: "Mit Lukas in München",
                sourceLanguage: .german,
                targetLanguage: .chineseSimplified,
                glossary: glossary
            ),
        ]

        let results = try await engine.translateBatch(requests)
        XCTAssertEqual(results.count, 2)
        XCTAssertTrue(results[0].translatedText.contains("Lukas"))
        XCTAssertTrue(results[0].translatedText.contains("小满"))
        XCTAssertTrue(results[0].translatedText.contains("🌅"))
        XCTAssertFalse(results[0].translatedText.contains("⟪"))

        // Corrupted placeholder retried cleanly without leaking raw tokens.
        XCTAssertEqual(results[1].translatedText, "我们和 Lukas 一起去了慕尼黑（降级直译）")
        XCTAssertFalse(results[1].translatedText.contains("⟪"))
        // 1 initial batch + 1 corruption retry batch.
        XCTAssertEqual(bridge.hostBatchCallCount, 2)
        XCTAssertEqual(bridge.prepareCallCount, 0)
    }

    func testNativeSkipsTranslationAttributesMarkOnlyProtectedSpans() {
        guard #available(macOS 26.4, iOS 26.4, *) else {
            return
        }
        let glossary = TranslationGlossary(
            personNames: ["Lukas"],
            nicknames: ["小满"],
            privatePlaceAliases: ["老地方"]
        )
        let text = "Mit Lukas und 小满 in Schloss Neuschwanstein und München 🌅"
        let protected = GlossaryProtector.protect(
            text,
            glossary: glossary,
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified
        )
        let attributed = AppleTranslationEngine.buildProtectedAttributedString(from: protected)

        var skippedSlices: [String] = []
        for run in attributed.runs {
            if run.skipsTranslation == true {
                skippedSlices.append(String(attributed[run.range].characters))
            }
        }

        XCTAssertTrue(skippedSlices.contains("Lukas"))
        XCTAssertTrue(skippedSlices.contains("小满"))
        XCTAssertTrue(skippedSlices.contains("🌅"))
        // Well-known landmarks and cities must NOT be locked.
        XCTAssertFalse(skippedSlices.contains { $0.contains("Schloss Neuschwanstein") || $0.contains("München") })
    }

    @MainActor
    func testSessionHostControllerRejectsWhenDetachedAndSerializesAndInvalidatesSamePair() async throws {
        let controller = TranslationSessionHostController()

        // Fails fast when no SwiftUI host is attached.
        do {
            try await controller.prepareLanguagePack(from: .german, to: .chineseSimplified)
            XCTFail("Expected engineUnavailable when host is detached")
        } catch let error as TranslationEngineError {
            if case .engineUnavailable = error {
                // expected
            } else {
                XCTFail("Unexpected TranslationEngineError: \(error)")
            }
        }

        controller.attachHost()
        XCTAssertTrue(controller.isHostAttached)

        let task1 = Task {
            try await controller.prepareLanguagePack(from: .german, to: .chineseSimplified)
        }
        let task2 = Task {
            try await controller.prepareLanguagePack(from: .german, to: .chineseSimplified)
        }

        await Task.yield()
        let firstVersion = controller.configuration?.version
        XCTAssertEqual(controller.configurationActivationCount, 1)

        var prepareRuns = 0
        await controller.completeActiveJobForTesting(prepare: {
            prepareRuns += 1
        })
        try await task1.value

        // Second identical language pair must invalidate Configuration so SwiftUI re-runs `.translationTask`.
        let secondVersion = controller.configuration?.version
        XCTAssertEqual(controller.configurationActivationCount, 2)
        if let firstVersion, let secondVersion {
            XCTAssertGreaterThan(secondVersion, firstVersion)
        }

        await controller.completeActiveJobForTesting(prepare: {
            prepareRuns += 1
        })
        try await task2.value
        XCTAssertEqual(prepareRuns, 2)
        XCTAssertNil(controller.activeDownloadPair)
    }
}
