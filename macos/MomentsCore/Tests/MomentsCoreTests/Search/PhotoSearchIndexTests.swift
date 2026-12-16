import Foundation
import XCTest
@testable import MomentsCore

final class PhotoSearchIndexTests: XCTestCase {
    private let utcCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }()

    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        utcCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
    }

    func testPhotoSearchMatchesPeopleRelationsCountriesMonthsAndCollectionMemories() {
        let now = date(2026, 12, 15)
        let docs: [PhotoSearchDocument] = [
            PhotoSearchDocument(
                id: "kyoto-oct",
                title: "IMG_1001",
                chapterName: "Kyoto Autumn",
                placeNames: ["Arashiyama", "Kyoto", "日本", "Japan"],
                peopleNames: ["林小雨", "恋人", "伴侣", "sweetheart"],
                relationExactWords: ["partner"],
                memoryTexts: ["Warm matcha by the river"],
                commentTexts: ["Wish we had stayed longer"],
                dayKey: "2025-10-18",
                date: date(2025, 10, 18),
                isFavorite: true,
                hasWrittenMemory: true
            ),
            PhotoSearchDocument(
                id: "berlin-may",
                title: "Café Bétonnage",
                chapterName: "Berlin Spring",
                placeNames: ["Berlin", "德国", "Germany"],
                peopleNames: ["Alex", "我"],
                relationExactWords: ["me", "ich"],
                memoryTexts: ["Morning espresso", "Whole chapter memory about jazz night"],
                commentTexts: [],
                dayKey: "2026-05-04",
                date: date(2026, 5, 4),
                isVideo: true,
                hasWrittenMemory: true
            ),
            PhotoSearchDocument(
                id: "home-dec",
                title: "IMG_9999",
                chapterName: "Daily life",
                placeNames: ["Home"],
                peopleNames: [],
                relationExactWords: [],
                memoryTexts: ["Cozy memory at home"],
                commentTexts: [],
                dayKey: "2026-12-01",
                date: date(2026, 12, 1),
                hasWrittenMemory: true
            ),
        ]

        let index = PhotoSearchIndex(documents: docs, calendar: utcCalendar)
        XCTAssertEqual(index.count, 3)

        // Person name & pinyin & initials (initials require exact whole-word match)
        XCTAssertEqual(index.matchingIDs(for: "林小雨", calendar: utcCalendar, now: now), ["kyoto-oct"])
        XCTAssertEqual(index.matchingIDs(for: "linxiaoyu", calendar: utcCalendar, now: now), ["kyoto-oct"])
        XCTAssertEqual(index.matchingIDs(for: "lxy", calendar: utcCalendar, now: now), ["kyoto-oct"])
        XCTAssertEqual(index.matchingIDs(for: "lx", calendar: utcCalendar, now: now), [])

        // Relation words (exact whole-word tokens + Chinese relation search words)
        XCTAssertEqual(index.matchingIDs(for: "恋人", calendar: utcCalendar, now: now), ["kyoto-oct"])
        XCTAssertEqual(index.matchingIDs(for: "berlin me", calendar: utcCalendar, now: now), ["berlin-may"])
        XCTAssertEqual(index.matchingIDs(for: "ich", calendar: utcCalendar, now: now), ["berlin-may"])
        XCTAssertEqual(index.matchingIDs(for: "partner", calendar: utcCalendar, now: now), ["kyoto-oct"])

        // Country hierarchy (Chinese + English)
        XCTAssertEqual(index.matchingIDs(for: "日本", calendar: utcCalendar, now: now), ["kyoto-oct"])
        XCTAssertEqual(index.matchingIDs(for: "Germany", calendar: utcCalendar, now: now), ["berlin-may"])

        // Natural months & relative Chinese/English months
        XCTAssertEqual(index.matchingIDs(for: "去年10月", calendar: utcCalendar, now: now), ["kyoto-oct"])
        XCTAssertEqual(index.matchingIDs(for: "去年十月", calendar: utcCalendar, now: now), ["kyoto-oct"])
        XCTAssertEqual(index.matchingIDs(for: "去年 十月", calendar: utcCalendar, now: now), ["kyoto-oct"])
        XCTAssertEqual(index.matchingIDs(for: "十月", calendar: utcCalendar, now: now), ["kyoto-oct"])
        XCTAssertEqual(index.matchingIDs(for: "Oktober", calendar: utcCalendar, now: now), ["kyoto-oct"])
        XCTAssertEqual(index.matchingIDs(for: "今年5月", calendar: utcCalendar, now: now), ["berlin-may"])
        XCTAssertEqual(index.matchingIDs(for: "May 2026", calendar: utcCalendar, now: now), ["berlin-may"])

        // Chapter-name soft season fallback ("autumn" in chapterName even when another photo in chapter wasn't in autumn)
        XCTAssertEqual(index.matchingIDs(for: "kyoto autumn", calendar: utcCalendar, now: now), ["kyoto-oct"])

        // Diacritic folding & chapter memory
        XCTAssertEqual(index.matchingIDs(for: "betonnage", calendar: utcCalendar, now: now), ["berlin-may"])
        XCTAssertEqual(index.matchingIDs(for: "jazz night", calendar: utcCalendar, now: now), ["berlin-may"])

        // Combined multi-clause query: relation + country + relative month
        XCTAssertEqual(index.matchingIDs(for: "恋人 日本 去年10月", calendar: utcCalendar, now: now), ["kyoto-oct"])
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Double {
        let duration: Duration = ContinuousClock.now - start
        let (seconds, attoseconds) = duration.components
        return Double(seconds) * 1_000.0 + Double(attoseconds) / 1e15
    }

    func testBenchmark50kPhotoSearchBeforeNaiveFoldingVsIndexedCorpus() {
        let count = 50_000
        let now = date(2026, 12, 15)
        let baseDate = date(2024, 1, 1)
        var docs: [PhotoSearchDocument] = []
        docs.reserveCapacity(count)
        for i in 0..<count {
            let dayOffset = i % 900
            let photoDate = baseDate.addingTimeInterval(Double(dayOffset) * 86_400)
            let isSpecial = (i % 500 == 0)
            docs.append(PhotoSearchDocument(
                id: "p-\(i)",
                title: "Photo \(i)",
                chapterName: isSpecial ? "Kyoto Autumn" : "Trip \(i % 40)",
                placeNames: isSpecial ? ["Arashiyama", "Kyoto", "日本"] : ["Place \(i % 80)", "City \(i % 20)"],
                peopleNames: isSpecial ? ["林小雨", "恋人"] : (i % 4 == 0 ? ["Alex"] : []),
                relationExactWords: isSpecial ? ["partner"] : [],
                memoryTexts: i % 3 == 0 ? ["Warm afternoon memory \(i) at sunset"] : [],
                commentTexts: i % 10 == 0 ? ["Loved this view \(i)"] : [],
                date: photoDate,
                isFavorite: i % 11 == 0,
                hasWrittenMemory: i % 3 == 0
            ))
        }

        let queries = ["kyoto", "sunset", "arashiyama", "2025", "loved"]

        // BEFORE: old naive per-keystroke linear folding + Calendar.component over 50k entries
        let beforeStart: ContinuousClock.Instant = .now
        var beforeHits = 0
        for q in queries {
            let token = q.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            for doc in docs {
                var matched = false
                if doc.chapterName.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current).contains(token)
                    || doc.title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current).contains(token) {
                    matched = true
                }
                if !matched {
                    for p in doc.placeNames where p.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current).contains(token) {
                        matched = true; break
                    }
                }
                if !matched {
                    for m in doc.memoryTexts where m.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current).contains(token) {
                        matched = true; break
                    }
                }
                if !matched {
                    for c in doc.commentTexts where c.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current).contains(token) {
                        matched = true; break
                    }
                }
                if !matched, let d = doc.date {
                    let y = String(utcCalendar.component(.year, from: d))
                    if y.contains(token) { matched = true }
                }
                if matched { beforeHits += 1 }
            }
        }
        let beforeAvgMs = Self.elapsedMilliseconds(since: beforeStart) / Double(queries.count)

        // AFTER: pre-folded PhotoSearchIndex (built once off-main-thread)
        let buildStart: ContinuousClock.Instant = .now
        let index = PhotoSearchIndex(documents: docs, calendar: utcCalendar)
        let buildMs = Self.elapsedMilliseconds(since: buildStart)

        let afterStart: ContinuousClock.Instant = .now
        var afterHits = 0
        for q in queries {
            afterHits += index.matchingIDs(for: q, calendar: utcCalendar, now: now)?.count ?? 0
        }
        let afterAvgMs = Self.elapsedMilliseconds(since: afterStart) / Double(queries.count)

        XCTAssertGreaterThan(beforeHits, 0)
        XCTAssertGreaterThan(afterHits, 0)
        XCTAssertLessThan(afterAvgMs, beforeAvgMs, "Pre-folded PhotoSearchIndex must beat naive per-keystroke folding")
        print(String(
            format: "WAVE1C_BENCH_SEARCH_50K: before_avg_ms=%.2f after_avg_ms=%.2f speedup=%.1fx index_build_ms=%.2f",
            beforeAvgMs, afterAvgMs, beforeAvgMs / max(afterAvgMs, 0.01), buildMs
        ))
    }
}
