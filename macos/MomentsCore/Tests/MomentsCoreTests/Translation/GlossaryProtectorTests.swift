import XCTest
@testable import MomentsCore

final class GlossaryProtectorTests: XCTestCase {
    func testLocksPersonNamesNicknamesPrivateAliasesAndEmojisButNotCitiesOrLandmarks() {
        // Decision D4: person names, nicknames, private aliases, emojis stay locked;
        // well-known cities and landmarks ("München", "Schloss Neuschwanstein")
        // translate naturally.
        let glossary = TranslationGlossary(
            personNames: ["Lukas", "Anna Maria"],
            nicknames: ["小满"],
            privatePlaceAliases: ["Omas Garten"]
        )
        let text = "Mit Lukas und 小满 in München bei Schloss Neuschwanstein und Omas Garten 🏰✨"

        let protected = GlossaryProtector.protect(
            text,
            glossary: glossary,
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified
        )

        let spanPairs = protected.spans.map { ($0.kind, $0.text) }
        XCTAssertEqual(spanPairs.count, 4)
        XCTAssertEqual(spanPairs[0].0, .personName)
        XCTAssertEqual(spanPairs[0].1, "Lukas")
        XCTAssertEqual(spanPairs[1].0, .nickname)
        XCTAssertEqual(spanPairs[1].1, "小满")
        XCTAssertEqual(spanPairs[2].0, .privatePlaceAlias)
        XCTAssertEqual(spanPairs[2].1, "Omas Garten")
        XCTAssertEqual(spanPairs[3].0, .emoji)
        XCTAssertEqual(spanPairs[3].1, "🏰✨")

        // Verify München and Schloss Neuschwanstein remain translatable in placeholderText.
        XCTAssertTrue(protected.placeholderText.contains("München"))
        XCTAssertTrue(protected.placeholderText.contains("Schloss Neuschwanstein"))
        XCTAssertFalse(protected.placeholderText.contains("Lukas"))
        XCTAssertFalse(protected.placeholderText.contains("小满"))
        XCTAssertFalse(protected.placeholderText.contains("Omas Garten"))
        XCTAssertFalse(protected.placeholderText.contains("🏰"))

        // Only matched glossary terms are exposed (never unused "Anna Maria").
        XCTAssertEqual(protected.matchedGlossaryTerms, ["Lukas", "小满", "Omas Garten"])
    }

    func testWordBoundariesPreventPartialWordHijacking() {
        let glossary = TranslationGlossary(
            personNames: ["Max", "Ann", "a"],
            nicknames: ["Al"]
        )
        let text = "Maximum kann alles, aber Max und Ann waren da."

        let protected = GlossaryProtector.protect(text, glossary: glossary)
        let matchedTexts = protected.spans.map(\.text)

        XCTAssertEqual(matchedTexts, ["Max", "Ann"])
        XCTAssertTrue(protected.placeholderText.contains("Maximum"))
        XCTAssertTrue(protected.placeholderText.contains("kann"))
        XCTAssertTrue(protected.placeholderText.contains("alles"))
    }

    func testLongestGlossaryTermWinsOverShorterPrefix() {
        let glossary = TranslationGlossary(personNames: ["Anna", "Anna Maria"])
        let text = "Anna Maria und Anna kamen zusammen."

        let protected = GlossaryProtector.protect(text, glossary: glossary)
        XCTAssertEqual(protected.spans.map(\.text), ["Anna Maria", "Anna"])
    }

    func testPlainDigitsAreNotTreatedAsEmojiWhileKeycapEmojiIs() {
        let text = "Bewertung 10/10 und 1️⃣ Platz ❤️"
        let protected = GlossaryProtector.protect(text)

        XCTAssertEqual(protected.spans.map(\.text), ["1️⃣", "❤️"])
        XCTAssertTrue(protected.placeholderText.contains("10/10"))
    }

    func testInlineTargetLanguageChinesePhraseIsProtectedInsideGermanSentence() {
        let text = "Heute haben wir 糖醋排骨 gekocht!"
        let protected = GlossaryProtector.protect(
            text,
            glossary: .empty,
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified
        )

        XCTAssertEqual(protected.spans.count, 1)
        XCTAssertEqual(protected.spans[0].kind, .inlineTargetLanguage)
        XCTAssertEqual(protected.spans[0].text, "糖醋排骨")
    }

    func testExactAndTolerantPlaceholderRestoration() {
        let glossary = TranslationGlossary(personNames: ["Lukas"], nicknames: ["小满"])
        let protected = GlossaryProtector.protect("Mit Lukas und 小满 🌅", glossary: glossary)

        // Exact restoration.
        let simulatedExact = "和 ⟪MT0⟫ 还有 ⟪MT1⟫ 一起 ⟪MT2⟫"
        let exact = protected.restore(translatedText: simulatedExact)
        XCTAssertEqual(exact.status, .exact)
        XCTAssertTrue(exact.isIntact)
        XCTAssertEqual(exact.text, "和 Lukas 还有 小满 一起 🌅")

        // Tolerant recovery when an engine lowercases or inserts spaces inside brackets.
        let simulatedDrift = "和 ⟪ mt0 ⟫ 还有 ⟪MT1 ⟫ 一起 ⟪mt2⟫"
        let recovered = protected.restore(translatedText: simulatedDrift)
        XCTAssertEqual(recovered.status, .recovered)
        XCTAssertTrue(recovered.isIntact)
        XCTAssertEqual(recovered.text, "和 Lukas 还有 小满 一起 🌅")
    }

    func testCorruptedOrMissingPlaceholderFallsBackWithoutLeakingTokens() {
        let glossary = TranslationGlossary(personNames: ["Lukas"], nicknames: ["小满"])
        let original = "Mit Lukas und 小满"
        let protected = GlossaryProtector.protect(original, glossary: glossary)

        // Missing ⟪MT1⟫.
        let droppedResult = protected.restore(
            translatedText: "和 ⟪MT0⟫ 一起",
            fallback: "和卢卡斯和小满一起"
        )
        XCTAssertFalse(droppedResult.isIntact)
        XCTAssertEqual(droppedResult.text, "和卢卡斯和小满一起")
        XCTAssertFalse(droppedResult.text.contains("⟪"))
        if case .corrupted(let missing, let duplicates) = droppedResult.status {
            XCTAssertEqual(missing, ["⟪MT1⟫"])
            XCTAssertTrue(duplicates.isEmpty)
        } else {
            XCTFail("Expected corrupted status, got \(droppedResult.status)")
        }

        // Duplicated ⟪MT0⟫, default fallback to originalText.
        let duplicatedResult = protected.restore(translatedText: "和 ⟪MT0⟫ ⟪MT0⟫ 和 ⟪MT1⟫")
        XCTAssertFalse(duplicatedResult.isIntact)
        XCTAssertEqual(duplicatedResult.text, original)
        if case .corrupted(let missing, let duplicates) = duplicatedResult.status {
            XCTAssertTrue(missing.isEmpty)
            XCTAssertEqual(duplicates, ["⟪MT0⟫"])
        } else {
            XCTFail("Expected corrupted status, got \(duplicatedResult.status)")
        }
    }

    func testPlaceholderPrefixAvoidsCollisionWithLiteralSourceText() {
        let glossary = TranslationGlossary(personNames: ["Lukas"])
        let text = "Note ⟪MT0⟫ and ⟪mt1⟫ from Lukas"
        let protected = GlossaryProtector.protect(text, glossary: glossary)

        XCTAssertEqual(protected.mappings.count, 1)
        XCTAssertNotEqual(protected.mappings[0].token, "⟪MT0⟫")
        XCTAssertTrue(protected.placeholderText.contains("⟪MT0⟫"))
        XCTAssertTrue(protected.placeholderText.contains("⟪mt1⟫"))

        let restored = protected.restore(translatedText: protected.placeholderText)
        XCTAssertEqual(restored.status, .exact)
        XCTAssertEqual(restored.text, text)
    }

    func testJapaneseToChineseDoesNotLockJapaneseKanji() {
        let text = "今日は東京で美味しいラーメンを食べました。"
        let protectedWithSource = GlossaryProtector.protect(
            text,
            glossary: .empty,
            sourceLanguage: .japanese,
            targetLanguage: .chineseSimplified
        )
        XCTAssertTrue(protectedWithSource.spans.isEmpty)
        XCTAssertEqual(protectedWithSource.placeholderText, text)

        // Even when sourceLanguage is nil, Kana script prevents locking Japanese kanji.
        let protectedWithoutSource = GlossaryProtector.protect(
            text,
            glossary: TranslationGlossary(personNames: ["Lukas"]),
            sourceLanguage: nil,
            targetLanguage: .chineseSimplified
        )
        XCTAssertTrue(protectedWithoutSource.spans.isEmpty)
    }

    func testInlineChinesePhrasePreservesEmbeddedGlossaryNicknameAndURLPrecedence() {
        let glossary = TranslationGlossary(personNames: ["Lukas"], nicknames: ["小满"])
        let text = "Mit 小满去吃饭 — https://example.com/Lukas"
        let protected = GlossaryProtector.protect(
            text,
            glossary: glossary,
            sourceLanguage: .german,
            targetLanguage: .chineseSimplified
        )

        // "小满" stays a .nickname and appears in matchedGlossaryTerms (never swallowed
        // by the longer .inlineTargetLanguage run), while "去吃饭" stays protected too.
        XCTAssertEqual(protected.matchedGlossaryTerms, ["小满"])
        XCTAssertTrue(protected.spans.contains { $0.kind == .nickname && $0.text == "小满" })
        XCTAssertTrue(protected.spans.contains { $0.kind == .inlineTargetLanguage && $0.text == "去吃饭" })
        // URL wins over person name "Lukas" inside URL path.
        XCTAssertTrue(protected.spans.contains { $0.kind == .url && $0.text == "https://example.com/Lukas" })
        XCTAssertFalse(protected.matchedGlossaryTerms.contains("Lukas"))
    }

    func testFullWidthBracketsStayOutsideProtectedURLSpan() {
        let text = "看这个（https://example.com/trip）！"
        let protected = GlossaryProtector.protect(text)

        XCTAssertEqual(protected.spans.count, 1)
        XCTAssertEqual(protected.spans[0].kind, .url)
        XCTAssertEqual(protected.spans[0].text, "https://example.com/trip")
    }

    func testStrayHallucinatedPlaceholderTriggersCorruptionFallback() {
        let glossary = TranslationGlossary(personNames: ["Lukas"])
        let protected = GlossaryProtector.protect("Hallo Lukas", glossary: glossary)

        let hallucinated = protected.restore(
            translatedText: "你好 ⟪MT0⟫ ⟪MT99⟫",
            fallback: "你好 Lukas"
        )
        XCTAssertFalse(hallucinated.isIntact)
        XCTAssertEqual(hallucinated.text, "你好 Lukas")
        XCTAssertFalse(hallucinated.text.contains("⟪"))
    }

    func testGlossaryFingerprintIsCaseAndOrderInsensitiveAndCodableNormalizes() throws {
        let first = TranslationGlossary(
            personNames: ["Lukas", "lukas", "Anna"],
            nicknames: ["  小满  "]
        )
        let second = TranslationGlossary(
            personNames: ["anna", "lukas", "Lukas"],
            nicknames: ["小满"]
        )
        XCTAssertEqual(first.fingerprint, second.fingerprint)

        // Decoding raw JSON with duplicates/whitespace normalizes cleanly.
        let rawJSON = #"{"personNames":["  Lukas  ","lukas","Anna"],"nicknames":["小满",""],"privatePlaceAliases":[]}"#
        let decoded = try JSONDecoder().decode(TranslationGlossary.self, from: Data(rawJSON.utf8))
        XCTAssertEqual(decoded.personNames.count, 2)
        XCTAssertEqual(decoded.nicknames, ["小满"])
        XCTAssertEqual(decoded.fingerprint, first.fingerprint)
    }

    func testNonLatinAlphabeticWordBoundariesWorkForCyrillic() {
        let glossary = TranslationGlossary(personNames: ["Анна"])
        let text = "Аннабель и анна пришли вместе."
        let protected = GlossaryProtector.protect(text, glossary: glossary)

        XCTAssertEqual(protected.spans.map(\.text), ["анна"])
        XCTAssertTrue(protected.placeholderText.contains("Аннабель"))
    }
}
