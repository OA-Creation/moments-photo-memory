import XCTest
@testable import MomentsCore

final class TranslationCacheKeyAndProtocolTests: XCTestCase {
    func testCacheKeyUsesStandardSHA256AndInvalidatesOnEveryDimension() {
        // Known FIPS 180-4 SHA-256 test vector for "abc".
        XCTAssertEqual(
            TranslationCacheKey.hashText("abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )

        let glossaryA = TranslationGlossary(personNames: ["Lukas", "Anna"], nicknames: ["小满"])
        let glossaryAReordered = TranslationGlossary(personNames: ["Anna", "Lukas"], nicknames: ["小满"])
        let glossaryB = TranslationGlossary(personNames: ["Lukas"], nicknames: ["小满", "阿明"])

        let base = TranslationCacheKey(
            sourceText: "Heute waren wir am See.",
            targetLanguage: .chineseSimplified,
            engineTier: .appleLowLatency,
            glossary: glossaryA
        )
        let sameOrderIndependent = TranslationCacheKey(
            sourceText: "Heute waren wir am See.",
            targetLanguage: .chineseSimplified,
            engineTier: .appleLowLatency,
            glossary: glossaryAReordered
        )
        XCTAssertEqual(base, sameOrderIndependent)
        XCTAssertEqual(base.storageKey, sameOrderIndependent.storageKey)

        // Editing even one character invalidates the key.
        let editedText = TranslationCacheKey(
            sourceText: "Heute waren wir am See!",
            targetLanguage: .chineseSimplified,
            engineTier: .appleLowLatency,
            glossary: glossaryA
        )
        XCTAssertNotEqual(base.sourceTextSHA256, editedText.sourceTextSHA256)
        XCTAssertNotEqual(base.storageKey, editedText.storageKey)

        // Switching target language creates an independent entry.
        let switchedLanguage = TranslationCacheKey(
            sourceText: "Heute waren wir am See.",
            targetLanguage: .english,
            engineTier: .appleLowLatency,
            glossary: glossaryA
        )
        XCTAssertNotEqual(base.storageKey, switchedLanguage.storageKey)

        // Upgrading engine tier or cloud model creates an independent entry.
        let highFidelity = TranslationCacheKey(
            sourceText: "Heute waren wir am See.",
            targetLanguage: .chineseSimplified,
            engineTier: .appleHighFidelity,
            glossary: glossaryA
        )
        let cloudModel = TranslationCacheKey(
            sourceText: "Heute waren wir am See.",
            targetLanguage: .chineseSimplified,
            engineTier: .cloudAI(modelID: "claude-sonnet"),
            glossary: glossaryA
        )
        XCTAssertNotEqual(base.storageKey, highFidelity.storageKey)
        XCTAssertNotEqual(highFidelity.storageKey, cloudModel.storageKey)
        XCTAssertTrue(base.engineTier.isOnDevice)
        XCTAssertFalse(cloudModel.engineTier.isOnDevice)

        let transcript = "Hallo! Heute sind wir am See gewesen."
        let oldFormattedText = "voice|7|voice.v|\(transcript)"
        let ordinaryCollision = TranslationCacheKey(
            sourceText: oldFormattedText,
            targetLanguage: .chineseSimplified,
            engineTier: .cloudAI(modelID: "stub")
        )
        let typedTranscript = TranslationCacheKey(
            sourceText: transcript,
            targetLanguage: .chineseSimplified,
            engineTier: .cloudAI(modelID: "stub"),
            sourceKind: .voiceTranscript(id: "voice.v")
        )
        XCTAssertNotEqual(ordinaryCollision, typedTranscript)
        XCTAssertNotEqual(ordinaryCollision.storageKey, typedTranscript.storageKey)

        // Changing glossary invalidates the key.
        let differentGlossary = TranslationCacheKey(
            sourceText: "Heute waren wir am See.",
            targetLanguage: .chineseSimplified,
            engineTier: .appleLowLatency,
            glossary: glossaryB
        )
        XCTAssertNotEqual(base.glossaryHash, differentGlossary.glossaryHash)
        XCTAssertNotEqual(base.storageKey, differentGlossary.storageKey)
    }

    func testCodableRoundTripsForCacheKeyResultAndContext() throws {
        let key = TranslationCacheKey(
            sourceText: "Guten Morgen!",
            targetLanguage: .chineseSimplified,
            engineTier: .cloudAI(modelID: "gpt-4o-mini"),
            glossary: TranslationGlossary(personNames: ["Lukas"])
        )
        let encodedKey = try JSONEncoder().encode(key)
        let decodedKey = try JSONDecoder().decode(TranslationCacheKey.self, from: encodedKey)
        XCTAssertEqual(decodedKey, key)

        let transcriptKey = TranslationCacheKey(
            sourceText: "voice text",
            targetLanguage: .chineseSimplified,
            engineTier: .cloudAI(modelID: "gpt-4o-mini"),
            sourceKind: .voiceTranscript(id: "voice-item")
        )
        XCTAssertEqual(try JSONDecoder().decode(TranslationCacheKey.self, from: JSONEncoder().encode(transcriptKey)), transcriptKey)

        let result = TranslationResult(
            id: "seg-1",
            translatedText: "早上好！",
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified,
            engineTier: .appleHighFidelity,
            providerDisplayName: "Apple"
        )
        let encodedResult = try JSONEncoder().encode(result)
        let decodedResult = try JSONDecoder().decode(TranslationResult.self, from: encodedResult)
        XCTAssertEqual(decodedResult, result)

        let context = TranslationContext(
            authorRoleDescription: "  partner (de)  ",
            surroundingComments: ["  Ja!  ", "   "],
            coarsePlaceName: "  München ",
            matchedProtectedTerms: ["Lukas", "  "]
        )
        XCTAssertEqual(context.authorRoleDescription, "partner (de)")
        XCTAssertEqual(context.surroundingComments, ["Ja!"])
        XCTAssertEqual(context.coarsePlaceName, "München")
        XCTAssertEqual(context.matchedProtectedTerms, ["Lukas"])
    }

    func testTranslationEngineProtocolDefaultBatchPreservesOrderAndErrors() async throws {
        struct StubEngine: TranslationEngine {
            let engineTier: TranslationEngineTier = .appleLowLatency
            let providerDisplayName: String = "Apple"
            let failOnID: String?

            func availability(
                from source: TranslationLanguage,
                to target: TranslationLanguage
            ) async -> TranslationAvailability {
                source.isSupportedByAppleTranslation && target.isSupportedByAppleTranslation
                    ? .installed
                    : .unsupported
            }

            func translate(_ request: TranslationRequest) async throws -> TranslationResult {
                if request.id == failOnID {
                    throw TranslationEngineError.languagePackNotInstalled(
                        source: request.sourceLanguage,
                        target: request.targetLanguage
                    )
                }
                return TranslationResult(
                    id: request.id,
                    translatedText: "[\(request.targetLanguage.canonicalCode)] \(request.text)",
                    sourceLanguage: request.sourceLanguage,
                    targetLanguage: request.targetLanguage,
                    engineTier: engineTier,
                    providerDisplayName: providerDisplayName
                )
            }
        }

        let engine = StubEngine(failOnID: nil)
        let availability = await engine.availability(from: .german, to: .chineseSimplified)
        XCTAssertEqual(availability, .installed)

        let requests = [
            TranslationRequest(id: "r1", text: "Hallo", sourceLanguage: .german, targetLanguage: .chineseSimplified),
            TranslationRequest(id: "r2", text: "Welt", sourceLanguage: .german, targetLanguage: .chineseSimplified),
        ]
        let results = try await engine.translateBatch(requests)
        XCTAssertEqual(results.map(\.id), ["r1", "r2"])
        XCTAssertEqual(results.map(\.translatedText), ["[zh-Hans] Hallo", "[zh-Hans] Welt"])

        let failingEngine = StubEngine(failOnID: "r2")
        do {
            _ = try await failingEngine.translateBatch(requests)
            XCTFail("Expected languagePackNotInstalled error")
        } catch let error as TranslationEngineError {
            XCTAssertEqual(error, .languagePackNotInstalled(source: .german, target: .chineseSimplified))
        }
    }

    func testCloudAITierEqualityHashingStorageKeyAndCodableNormalizationAgree() throws {
        let tierA = TranslationEngineTier.cloudAI(modelID: "GPT-4o")
        let tierB = TranslationEngineTier.cloudAI(modelID: "  gpt-4o  ")
        XCTAssertEqual(tierA, tierB)
        XCTAssertEqual(tierA.hashValue, tierB.hashValue)
        XCTAssertEqual(tierA.cacheIdentifier, tierB.cacheIdentifier)

        let keyA = TranslationCacheKey(
            sourceText: "Heute waren wir am See.",
            targetLanguage: .chineseSimplified,
            engineTier: tierA
        )
        let keyB = TranslationCacheKey(
            sourceText: "Heute waren wir am See.",
            targetLanguage: .chineseSimplified,
            engineTier: tierB
        )
        XCTAssertEqual(keyA, keyB)
        XCTAssertEqual(keyA.hashValue, keyB.hashValue)
        XCTAssertEqual(keyA.storageKey, keyB.storageKey)

        var dict: [TranslationCacheKey: String] = [:]
        dict[keyA] = "今天我们去了湖边。"
        XCTAssertEqual(dict[keyB], "今天我们去了湖边。")

        // Decoding raw JSON with uppercase/padded fields normalizes identically.
        let rawJSON = """
        {
          "sourceTextSHA256": " \(keyA.sourceTextSHA256.uppercased()) ",
          "targetLanguage": "zh-Hans",
          "engineTier": {"cloudAI": {"modelID": "  GPT-4o  "}},
          "glossaryHash": "  ",
          "formatVersion": 1
        }
        """
        let decoded = try JSONDecoder().decode(TranslationCacheKey.self, from: Data(rawJSON.utf8))
        XCTAssertEqual(decoded, keyA)
        XCTAssertEqual(decoded.storageKey, keyA.storageKey)
    }
}
