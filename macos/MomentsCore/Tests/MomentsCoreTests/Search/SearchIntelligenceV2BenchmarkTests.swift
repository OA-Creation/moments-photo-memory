import Foundation
import XCTest
@testable import MomentsCore

/// Full 25-Query Multilingual A/B Search Benchmark (Q01–Q25) + 50k Latency Benchmark.
/// 100% synthetic data; zero real photos or user paths.
final class SearchIntelligenceV2BenchmarkTests: XCTestCase {
    private struct SyntheticPhoto {
        let id: String
        let placeHierarchy: [String] // [venue/override, district, city, ...]
        let countryCode: String
        let townTrilingual: [String]
        let dayKey: String // YYYY-MM-DD in photo's capture timezone
        let people: [(name: String, relation: PersonRelation?)]
        let memories: [String]
        let comments: [String]
        let tags: [String]
        let isVideo: Bool
        let isFavorite: Bool
    }

    private func buildCorpusPhotos() -> [SyntheticPhoto] {
        let maple: (String, PersonRelation?) = ("Maple", .kind(.me))
        let sarah: (String, PersonRelation?) = ("Sarah", .kind(.partner))
        let mom: (String, PersonRelation?) = ("Mom", .kind(.mother))
        let xiaoyu: (String, PersonRelation?) = ("林小雨", .kind(.bestFriend))
        let lucas: (String, PersonRelation?) = ("Lucas", .kind(.friend))
        let partnerWithBoyfriendLabel: (String, PersonRelation?) = ("Alex", .kind(.partner))

        var photos: [SyntheticPhoto] = []

        // 1. Casablanca sunset photos (2025-10-15, last fall, Morocco) - 4 photos
        for i in 0..<4 {
            photos.append(SyntheticPhoto(
                id: "ma-casa-fall-\(i)",
                placeHierarchy: ["卡萨布兰卡"],
                countryCode: "MA",
                townTrilingual: ["Casablanca", "卡萨布兰卡", "Casablanca"],
                dayKey: "2025-10-\(10 + i)",
                people: [maple, sarah],
                memories: i < 2 ? ["海边日落太美了"] : ["老城漫步"],
                comments: [],
                tags: [],
                isVideo: i == 0,
                isFavorite: i == 0 || i == 1
            ))
        }

        // 2. Casablanca & Rabat in 2026-11 (Nov 2026) - 4 photos
        for i in 0..<4 {
            photos.append(SyntheticPhoto(
                id: "ma-nov2026-\(i)",
                placeHierarchy: i < 2 ? ["卡萨布兰卡"] : ["Rabat"],
                countryCode: "MA",
                townTrilingual: i < 2 ? ["Casablanca", "卡萨布兰卡", "Casablanca"] : ["Rabat", "拉巴特", "Rabat"],
                dayKey: "2026-11-\(12 + i)",
                people: i < 2 ? [maple, sarah] : [sarah],
                memories: ["大西洋海风"],
                comments: [],
                tags: [],
                isVideo: i == 3,
                isFavorite: i == 2
            ))
        }

        // 3. Marrakesh in 2026-01 (last winter: 2025-12-01..2026-02-28) - 3 photos
        for i in 0..<3 {
            photos.append(SyntheticPhoto(
                id: "ma-winter-\(i)",
                placeHierarchy: ["Marrakesh"],
                countryCode: "MA",
                townTrilingual: ["Marrakesh", "马拉喀什", "Marrakesch"],
                dayKey: "2026-01-\(15 + i)",
                people: [maple],
                memories: ["暖冬集市"],
                comments: [],
                tags: [],
                isVideo: false,
                isFavorite: false
            ))
        }

        // 4. Kénitra & Bétonnage diacritic tests - 2 photos
        photos.append(SyntheticPhoto(
            id: "ma-kenitra-0",
            placeHierarchy: ["Kénitra"],
            countryCode: "MA",
            townTrilingual: ["Kénitra", "盖尼特拉", "Kenitra"],
            dayKey: "2026-03-10",
            people: [maple],
            memories: ["Bétonnage au chantier du matin"],
            comments: [],
            tags: [],
            isVideo: false,
            isFavorite: false
        ))

        // 5. Chongqing + Hongyadong sub-venue + hotpot - 5 photos
        for i in 0..<5 {
            photos.append(SyntheticPhoto(
                id: "cn-cq-\(i)",
                placeHierarchy: i < 2 ? ["洪崖洞", "渝中区", "重庆"] : ["重庆"],
                countryCode: "CN",
                townTrilingual: ["Chongqing", "重庆", "Chongqing"],
                dayKey: i < 2 ? "2026-05-0\(5 + i)" : "2025-11-2\(i)",
                people: i == 0 ? [maple, xiaoyu] : [xiaoyu],
                memories: i == 0 || i == 2 ? ["江边吃火锅超辣"] : ["夜景灯光"],
                comments: i == 1 ? ["下次还要吃火锅"] : [],
                tags: [],
                isVideo: false,
                isFavorite: false
            ))
        }

        // 6. Renamed place "老码头" (Shanghai, 2026-05) - 2 photos
        for i in 0..<2 {
            photos.append(SyntheticPhoto(
                id: "cn-pier-\(i)",
                placeHierarchy: ["老码头", "上海"],
                countryCode: "CN",
                townTrilingual: ["Shanghai", "上海", "Shanghai"],
                dayKey: "2026-05-1\(i)",
                people: [maple],
                memories: ["黄浦江散步"],
                comments: [],
                tags: [],
                isVideo: false,
                isFavorite: false
            ))
        }

        // 7. Munich + Mom in October (2025-10 & 2026-10) - 3 photos
        for i in 0..<3 {
            photos.append(SyntheticPhoto(
                id: "de-munich-\(i)",
                placeHierarchy: ["München"],
                countryCode: "DE",
                townTrilingual: ["Munich", "慕尼黑", "München"],
                dayKey: i == 0 ? "2025-10-08" : "2026-10-1\(i)",
                people: [mom],
                memories: ["Autumn park walk"],
                comments: [],
                tags: [],
                isVideo: false,
                isFavorite: false
            ))
        }

        // 8. Negative-trap photos (Freund/in, mother, partner, literal "in")
        photos.append(SyntheticPhoto(
            id: "trap-friend-de",
            placeHierarchy: ["Hamburg"],
            countryCode: "DE",
            townTrilingual: ["Hamburg", "汉堡", "Hamburg"],
            dayKey: "2026-04-04",
            people: [lucas], // relation .friend ("Freund/in") — must NOT match "in"
            memories: ["Coffee terrace"],
            comments: [],
            tags: [],
            isVideo: false,
            isFavorite: false
        ))
        photos.append(SyntheticPhoto(
            id: "trap-partner-boyfriend",
            placeHierarchy: ["San Francisco"],
            countryCode: "US",
            townTrilingual: ["San Francisco", "旧金山", "San Francisco"],
            dayKey: "2026-07-04",
            people: [partnerWithBoyfriendLabel], // custom "男朋友" — must NOT match "朋友"
            memories: ["Bridge fog"],
            comments: [],
            tags: [],
            isVideo: false,
            isFavorite: false
        ))
        photos.append(SyntheticPhoto(
            id: "literal-in-prose",
            placeHierarchy: ["Tokyo"],
            countryCode: "JP",
            townTrilingual: ["Tokyo", "东京", "Tokio"],
            dayKey: "2026-08-12",
            people: [],
            memories: ["Check in at hotel"],
            comments: [],
            tags: [],
            isVideo: false,
            isFavorite: false
        ))

        // 9. Fill up to 120 synthetic distractor photos (Beijing, Paris, Kyoto)
        var fillerIndex = 0
        while photos.count < 120 {
            let month = (fillerIndex % 8) + 1
            let day = (fillerIndex % 20) + 1
            let year = fillerIndex % 2 == 0 ? 2024 : 2025
            // Avoid accidentally landing in 2025-12..2026-02 or 2026-05 or Nov
            let safeMonth = month == 5 ? 4 : (month == 11 ? 3 : month)
            photos.append(SyntheticPhoto(
                id: "filler-\(fillerIndex)",
                placeHierarchy: fillerIndex % 2 == 0 ? ["Beijing"] : ["Kyoto"],
                countryCode: fillerIndex % 2 == 0 ? "CN" : "JP",
                townTrilingual: fillerIndex % 2 == 0 ? ["Beijing", "北京", "Peking"] : ["Kyoto", "京都", "Kyoto"],
                dayKey: String(format: "%04d-%02d-%02d", year, safeMonth, day),
                people: [],
                memories: ["Quiet afternoon stroll number \(fillerIndex)"],
                comments: [],
                tags: [],
                isVideo: false,
                isFavorite: false
            ))
            fillerIndex += 1
        }
        return photos
    }

    /// Simulates legacy main baseline: only display place name, 4 rigid date
    /// strings, Chinese relation words, and whitespace-split substring search.
    private func baselineMatch(_ query: String, in photos: [SyntheticPhoto]) -> Set<String> {
        let words = query.split(whereSeparator: \.isWhitespace).map {
            String($0).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        }
        guard !words.isEmpty else { return [] }
        var matched = Set<String>()
        for photo in photos {
            var texts: [String] = []
            if let firstPlace = photo.placeHierarchy.first { texts.append(firstPlace) }
            // Legacy 4 rigid date strings (no leading zero on Chinese month, no slash)
            let parts = photo.dayKey.split(separator: "-")
            if parts.count >= 2, let y = Int(parts[0]), let m = Int(parts[1]) {
                let padded = m < 10 ? "0\(m)" : "\(m)"
                texts += ["\(y)", "\(y)-\(padded)", "\(y)年\(m)月"]
            }
            for person in photo.people {
                texts.append(person.name)
                if let rel = person.relation { texts += rel.searchWords }
            }
            texts += photo.memories + photo.comments + photo.tags
            let foldedTexts = texts.map {
                $0.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            }
            if words.allSatisfy({ w in foldedTexts.contains { $0.contains(w) } }) {
                matched.insert(photo.id)
            }
        }
        return matched
    }

    /// Builds upgraded v2 SearchIndex for the 120 synthetic photos.
    private func buildV2Index(for photos: [SyntheticPhoto]) -> SearchIndex {
        var textsByID: [String: [String]] = [:]
        var metaByID: [String: SearchPhotoMeta] = [:]
        for photo in photos {
            var texts: [String] = []
            var exactTokens: [String] = []

            let countryNames = OfflinePlaces.countryNames(for: photo.countryCode)
            let structuredPlaces = photo.placeHierarchy + photo.townTrilingual + countryNames
            texts += structuredPlaces

            var structuredPeople: [String] = []
            for person in photo.people {
                texts.append(person.name)
                structuredPeople.append(person.name)
                if let rel = person.relation {
                    texts += rel.searchWords
                    exactTokens += rel.wordBoundarySearchWords
                }
            }
            texts += photo.tags
            texts += photo.memories + photo.comments

            // Controlled Pinyin expansion on structured short terms ONLY.
            for term in structuredPlaces + structuredPeople + photo.tags {
                if let py = SearchPinyin.expand(term) {
                    texts.append(py.full)
                    if let initials = py.initials { exactTokens.append(initials) }
                }
            }

            textsByID[photo.id] = texts
            metaByID[photo.id] = SearchPhotoMeta(
                dayKey: photo.dayKey,
                exactTokens: exactTokens,
                isVideo: photo.isVideo,
                isLivePhoto: false,
                isFavorite: photo.isFavorite,
                hasWrittenMemory: !photo.memories.isEmpty
            )
        }
        return SearchIndex(textsByID: textsByID, metaByID: metaByID)
    }

    func test25QueryMultilingualABBenchmark() throws {
        let photos = buildCorpusPhotos()
        let v2Index = buildV2Index(for: photos)
        let anchor = NaturalSearchQueryParser.CalendarDay(year: 2026, month: 12, day: 11)

        let allMorocco = Set(photos.filter { $0.countryCode == "MA" }.map(\.id))
        let allChongqing = Set(photos.filter { $0.id.hasPrefix("cn-cq-") }.map(\.id))
        let allCasablanca = Set(photos.filter { $0.placeHierarchy.contains("卡萨布兰卡") }.map(\.id))
        let allMay2026 = Set(photos.filter { $0.dayKey.hasPrefix("2026-05-") }.map(\.id))
        let allNov = Set(photos.filter { $0.dayKey.contains("-11-") }.map(\.id))
        let allNov2026 = Set(photos.filter { $0.dayKey.hasPrefix("2026-11-") }.map(\.id))
        let allLastWinter = Set(photos.filter { $0.dayKey >= "2025-12-01" && $0.dayKey <= "2026-02-28" }.map(\.id))

        let benchmark: [(id: String, query: String, expected: Set<String>, negativeTrap: Bool)] = [
            ("Q01", "卡萨布兰卡日落", ["ma-casa-fall-0", "ma-casa-fall-1"], false),
            ("Q02", "重庆火锅", ["cn-cq-0", "cn-cq-1", "cn-cq-2"], false),
            ("Q03", "摩洛哥", allMorocco, false),
            ("Q04", "Morocco", allMorocco, false),
            ("Q05", "Marokko", allMorocco, false),
            ("Q06", "重庆", allChongqing, false),
            ("Q07", "重慶", allChongqing, false),
            ("Q08", "卡薩布蘭卡", allCasablanca, false),
            ("Q09", "chongqing", allChongqing, false),
            ("Q10", "cq", allChongqing, false),
            ("Q11", "linxiaoyu", allChongqing, false),
            ("Q12", "2026年05月", allMay2026, false),
            ("Q13", "2026/05", allMay2026, false),
            ("Q14", "Nov 2026", allNov2026, false),
            ("Q15", "November", allNov, false),
            ("Q16", "去年冬天", allLastWinter, false),
            ("Q17", "Me and Sarah in Morocco last fall", ["ma-casa-fall-0", "ma-casa-fall-1", "ma-casa-fall-2", "ma-casa-fall-3"], false),
            ("Q18", "我和老婆在摩洛哥 2026年11月", ["ma-nov2026-0", "ma-nov2026-1"], false),
            ("Q19", "Mom Munich Oktober", ["de-munich-0", "de-munich-1", "de-munich-2"], false),
            ("Q20", "Sarah Morocco video", ["ma-casa-fall-0", "ma-nov2026-3"], false),
            ("Q21", "摩洛哥 收藏", ["ma-casa-fall-0", "ma-casa-fall-1", "ma-nov2026-2"], false),
            ("Q22", "老码头", ["cn-pier-0", "cn-pier-1"], false),
            // Negative traps: Q23 ("in" must NOT hit Freund/in), Q24 ("her" must NOT hit mother),
            // Q25 ("朋友" must NOT hit partner="男朋友")
            ("Q23", "in", ["literal-in-prose"], true),
            ("Q24", "her", [], true),
            ("Q25", "朋友", allChongqing.union(["trap-friend-de"]), true),
        ]

        var baselineRecalls: [Double] = []
        var v2Recalls: [Double] = []
        var v2Precisions: [Double] = []
        var negativeFalsePositives = 0

        for item in benchmark {
            let baseGot = baselineMatch(item.query, in: photos)
            let v2Got = v2Index.ids(matching: item.query, referenceDay: anchor) ?? []

            if !item.negativeTrap {
                let baseTP = baseGot.intersection(item.expected).count
                let v2TP = v2Got.intersection(item.expected).count
                let baseR = item.expected.isEmpty ? 1.0 : Double(baseTP) / Double(item.expected.count)
                let v2R = item.expected.isEmpty ? 1.0 : Double(v2TP) / Double(item.expected.count)
                let v2P = v2Got.isEmpty ? (item.expected.isEmpty ? 1.0 : 0.0) : Double(v2TP) / Double(v2Got.count)
                baselineRecalls.append(baseR)
                v2Recalls.append(v2R)
                v2Precisions.append(v2P)
                XCTAssertEqual(v2Got, item.expected, "\(item.id) ('\(item.query)') mismatch: got \(v2Got.sorted()) expected \(item.expected.sorted())")
            } else {
                // Verify specific relation false-positive traps are 0.
                switch item.id {
                case "Q23":
                    if v2Got.contains("trap-friend-de") { negativeFalsePositives += 1 }
                    XCTAssertFalse(v2Got.contains("trap-friend-de"), "Q23 'in' must NEVER hit Freund/in")
                    XCTAssertTrue(v2Got.contains("literal-in-prose"))
                case "Q24":
                    for i in 0..<3 where v2Got.contains("de-munich-\(i)") { negativeFalsePositives += 1 }
                    XCTAssertFalse(v2Got.contains("de-munich-0"), "Q24 'her' must NEVER hit Mom/mother")
                case "Q25":
                    if v2Got.contains("trap-partner-boyfriend") { negativeFalsePositives += 1 }
                    XCTAssertEqual(v2Got, item.expected, "Q25 '朋友' must hit friends/bestFriend and NEVER partner='男朋友'")
                default:
                    break
                }
            }
        }

        // Also verify initials "lxy" and diacritics "betonnage" & "kenitra"
        XCTAssertEqual(v2Index.ids(matching: "lxy", referenceDay: anchor), allChongqing)
        XCTAssertEqual(v2Index.ids(matching: "betonnage", referenceDay: anchor), ["ma-kenitra-0"])
        XCTAssertEqual(v2Index.ids(matching: "kenitra", referenceDay: anchor), ["ma-kenitra-0"])

        let baseMacroRecall = baselineRecalls.reduce(0, +) / Double(baselineRecalls.count)
        let v2MacroRecall = v2Recalls.reduce(0, +) / Double(v2Recalls.count)
        let v2MacroPrecision = v2Precisions.reduce(0, +) / Double(v2Precisions.count)

        XCTAssertGreaterThanOrEqual(v2MacroRecall, 0.98)
        XCTAssertGreaterThanOrEqual(v2MacroPrecision, 0.98)
        XCTAssertEqual(negativeFalsePositives, 0)
        XCTAssertGreaterThan(v2MacroRecall, baseMacroRecall + 0.50, "v2 must dramatically outperform baseline recall")
        print("SEARCH-BENCH-V2 queries=25 baselineMacroRecall=\(String(format: "%.3f", baseMacroRecall)) v2MacroRecall=\(String(format: "%.3f", v2MacroRecall)) v2MacroPrecision=\(String(format: "%.3f", v2MacroPrecision)) trapFP=\(negativeFalsePositives)")
    }

    func testFiftyThousandPhotoNaturalSearchLatency() {
        let count = 50_000
        var texts: [String: [String]] = [:]
        var metas: [String: SearchPhotoMeta] = [:]
        texts.reserveCapacity(count)
        metas.reserveCapacity(count)
        for i in 0..<count {
            let id = "p\(i)"
            let month = (i % 12) + 1
            let day = (i % 28) + 1
            let year = 2024 + ((i / 12) % 3)
            let isMa = i % 25 == 0
            texts[id] = isMa
                ? ["Casablanca", "卡萨布兰卡", "Morocco", "摩洛哥", "日落散步 \(i)"]
                : ["Bench Place \(i % 200)", "Quiet walk \(i)"]
            metas[id] = SearchPhotoMeta(
                dayKey: String(format: "%04d-%02d-%02d", year, month, day),
                exactTokens: isMa ? ["me", "wife", "ksblk"] : [],
                isVideo: i % 50 == 0,
                isLivePhoto: false,
                isFavorite: i % 40 == 0,
                hasWrittenMemory: true
            )
        }
        let index = SearchIndex(textsByID: texts, metaByID: metas)
        let anchor = NaturalSearchQueryParser.CalendarDay(year: 2026, month: 12, day: 11)
        let queries = [
            "Me and wife in Morocco last fall",
            "摩洛哥 收藏",
            "卡萨布兰卡日落",
            "Nov 2026",
            "去年冬天"
        ]
        let clock = ContinuousClock()
        var durationsMs: [Double] = []
        for q in queries {
            var hits: Set<String>?
            let elapsed = clock.measure { hits = index.ids(matching: q, referenceDay: anchor) }
            let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
            durationsMs.append(ms)
            XCTAssertFalse((hits ?? []).isEmpty, "Query '\(q)' should find matches in 50k corpus")
        }
        durationsMs.sort()
        let p95 = durationsMs[min(durationsMs.count - 1, Int(Double(durationsMs.count) * 0.95))]
        print("SEARCH-BENCH-V2 scale=50000 p95_ms=\(String(format: "%.2f", p95)) all_ms=\(durationsMs.map { String(format: "%.2f", $0) })")
        // Note: Debug (-Onone) runs ~5-10x slower than Release (-O); allow generous Debug bound.
        #if DEBUG
        XCTAssertLessThan(p95, 250.0)
        #else
        XCTAssertLessThan(p95, 15.0)
        #endif
    }
}
