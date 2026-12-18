import Foundation
import XCTest
@testable import MomentsCore

final class VoiceTranscriptMemoryBookTests: XCTestCase {
    private static let base = Date(timeIntervalSince1970: 1_778_000_000)

    private static let strings = MemoryBookStrings(
        author: { $0 ? "Ada" : "Bo" },
        memoriesOf: "Memories of Ada and Bo",
        beforeWeBegin: "Before we begin",
        dayHeading: { number, _ in "Day \(number)" },
        dayDate: { _ in "5 May 2026" },
        undatedDay: "Without a date",
        dateRange: { _, _ in "5 May 2026" },
        photoCaption: { _, place in place ?? "Photo" },
        comment: { "Reply · \($0)" },
        picturesFolder: "Pictures"
    )

    private static let measure: MemoryBookLayout.Measure = { text, width in
        let charsPerLine = max(12.0, width / 6.0)
        let lines = ceil(Double(max(1, text.string.count)) / charsPerLine)
        return lines * 14.0
    }

    func testVoiceQuoteTextWrapsPlainTextAndPreservesExistingQuotes() {
        XCTAssertEqual(MemoryBookLayout.voiceQuoteText("Waves at dusk."), "“Waves at dusk.”")
        XCTAssertEqual(MemoryBookLayout.voiceQuoteText("  Waves at dusk.  "), "“Waves at dusk.”")
        XCTAssertEqual(MemoryBookLayout.voiceQuoteText("“Already quoted.”"), "“Already quoted.”")
        XCTAssertEqual(MemoryBookLayout.voiceQuoteText("「海风很轻」"), "「海风很轻」")
        XCTAssertEqual(MemoryBookLayout.voiceQuoteText("   "), "")
    }

    func testVoiceTranscriptUsesVoiceQuoteStyleInSingleEditorialPairAndMarkdown() {
        let document = MemoryBookDocument(
            title: "Harbor Walk",
            startDate: Self.base,
            endDate: Self.base,
            days: [
                MemoryBookDay(
                    id: "d1",
                    dayKey: "2026-05-05",
                    date: Self.base,
                    photos: [
                        // Portrait photo (editorial spread) with typed + voice transcript
                        MemoryBookPhoto(id: "p-portrait", date: Self.base, placeName: "Pier", memories: [
                            MemoryBookMemory(text: "Typed note on the pier.", isOwn: true),
                            MemoryBookMemory(text: "You can hear the gulls here.", isOwn: false, isVoiceTranscript: true),
                        ]),
                        // Two short landscape photos (pair row), one with voice transcript
                        MemoryBookPhoto(id: "p-pair-1", date: Self.base, placeName: "Bench", memories: [
                            MemoryBookMemory(text: "Warm tea.", isOwn: true, isVoiceTranscript: true),
                        ]),
                        MemoryBookPhoto(id: "p-pair-2", date: Self.base, placeName: "Bench", memories: [
                            MemoryBookMemory(text: "Quiet afternoon.", isOwn: false),
                        ]),
                        // Landscape single photo with long voice transcript
                        MemoryBookPhoto(id: "p-single", date: Self.base, placeName: "Jetty", memories: [
                            MemoryBookMemory(
                                text: "First spoken paragraph by the lighthouse.\n\nSecond spoken paragraph as the ferry left.",
                                isOwn: true,
                                isVoiceTranscript: true
                            ),
                        ]),
                    ]
                )
            ]
        )

        let prepared = MemoryBookPlan.prepared(document, options: MemoryBookOptions())
        let pages = MemoryBookLayout.pages(
            MemoryBookLayout.Input(
                document: prepared,
                strings: Self.strings,
                aspectRatios: ["p-portrait": 0.75, "p-pair-1": 1.33, "p-pair-2": 1.33, "p-single": 1.5],
                coverPhotoID: "p-portrait",
                madeWith: "Made with Moments"
            ),
            measure: Self.measure
        )

        let textPieces = pages.flatMap(\.pieces).compactMap { piece -> MemoryBookText? in
            if case let .text(text) = piece.content { return text }
            return nil
        }
        let voiceQuotes = textPieces.filter { $0.style == .voiceQuote }
        let bodyTexts = textPieces.filter { $0.style == .body }

        XCTAssertTrue(voiceQuotes.contains { $0.string == "“You can hear the gulls here.” — Bo" })
        XCTAssertTrue(voiceQuotes.contains { $0.string == "“Warm tea.” — Ada" })
        XCTAssertTrue(voiceQuotes.contains { $0.string == "“First spoken paragraph by the lighthouse." })
        XCTAssertTrue(voiceQuotes.contains { $0.string == "Second spoken paragraph as the ferry left.” — Ada" })
        XCTAssertTrue(bodyTexts.contains { $0.string == "Typed note on the pier. — Ada" })
        XCTAssertTrue(bodyTexts.contains { $0.string == "Quiet afternoon. — Bo" })

        // Markdown formats voice transcripts with typographic quotes and leaves typed memories unquoted.
        let markdown = MemoryBookMarkdown.book(prepared, strings: Self.strings).text
        XCTAssertTrue(markdown.contains("- Ada: Typed note on the pier."))
        XCTAssertTrue(markdown.contains("- Bo: “You can hear the gulls here.”"))
        XCTAssertTrue(markdown.contains("- Ada: “Warm tea.”"))
        XCTAssertTrue(markdown.contains("- Bo: Quiet afternoon."))
    }

    func testMemoryArchiveRespectsIncludesPartnerWritingForTypedAndVoiceMemories() {
        let input = MemoryArchive.Input(
            chapters: [
                MemoryArchive.Chapter(
                    id: "c1",
                    title: "Coast",
                    startDate: Self.base,
                    endDate: Self.base,
                    memories: [
                        MemoryBookNote(text: "Own chapter note.", isOwn: true),
                        MemoryBookNote(text: "Partner chapter note.", isOwn: false),
                    ],
                    dayKeys: ["2026-05-05"]
                )
            ],
            photos: [
                MemoryArchive.Photo(
                    chapterID: "c1",
                    dayKey: "2026-05-05",
                    photo: MemoryBookPhoto(id: "p1", date: Self.base, placeName: "Pier", memories: [
                        MemoryBookMemory(text: "Own spoken line.", isOwn: true, isVoiceTranscript: true),
                        MemoryBookMemory(text: "Partner spoken line.", isOwn: false, isVoiceTranscript: true),
                    ])
                ),
                MemoryArchive.Photo(
                    chapterID: "c1",
                    dayKey: "2026-05-05",
                    photo: MemoryBookPhoto(id: "p2", date: Self.base.addingTimeInterval(60), placeName: "Hill", memories: [
                        MemoryBookMemory(text: "Partner only spoken line.", isOwn: false, isVoiceTranscript: true),
                    ])
                ),
            ],
            dayMemories: [
                MemoryArchive.DayMemories(dayKey: "2026-05-05", date: Self.base, memories: [
                    MemoryBookNote(text: "Own day note.", isOwn: true),
                    MemoryBookNote(text: "Partner day note.", isOwn: false),
                ])
            ],
            placeNotes: [
                MemoryBookPlaceNote(placeName: "Pier", text: "Own place note.", isOwn: true),
                MemoryBookPlaceNote(placeName: "Hill", text: "Partner place note.", isOwn: false),
            ]
        )
        let archiveStrings = MemoryArchive.Strings(
            book: Self.strings,
            title: "Our memories",
            subtitle: "Ada and Bo",
            notInAChapter: "Memories not in a chapter",
            placeNotes: "Place descriptions"
        )

        let withPartner = MemoryArchive.markdown(input, order: .byChapter, options: MemoryBookOptions(includesPartnerWriting: true), strings: archiveStrings)
        XCTAssertTrue(withPartner.contains("- Ada: “Own spoken line.”"))
        XCTAssertTrue(withPartner.contains("- Bo: “Partner spoken line.”"))
        XCTAssertTrue(withPartner.contains("- Bo: “Partner only spoken line.”"))
        XCTAssertTrue(withPartner.contains("Partner chapter note."))
        XCTAssertTrue(withPartner.contains("Partner place note."))

        let ownOnly = MemoryArchive.markdown(input, order: .byChapter, options: MemoryBookOptions(includesPartnerWriting: false), strings: archiveStrings)
        XCTAssertTrue(ownOnly.contains("- Ada: “Own spoken line.”"))
        XCTAssertTrue(ownOnly.contains("Own chapter note."))
        XCTAssertTrue(ownOnly.contains("Own day note."))
        XCTAssertTrue(ownOnly.contains("Own place note."))
        XCTAssertFalse(ownOnly.contains("Partner spoken line."))
        XCTAssertFalse(ownOnly.contains("Partner only spoken line."))
        XCTAssertFalse(ownOnly.contains("Partner chapter note."))
        XCTAssertFalse(ownOnly.contains("Partner day note."))
        XCTAssertFalse(ownOnly.contains("Partner place note."))

        let ownOnlyByDate = MemoryArchive.markdown(input, order: .byDate, options: MemoryBookOptions(includesPartnerWriting: false), strings: archiveStrings)
        XCTAssertTrue(ownOnlyByDate.contains("- Ada: “Own spoken line.”"))
        XCTAssertTrue(ownOnlyByDate.contains("Own chapter note."))
        XCTAssertTrue(ownOnlyByDate.contains("Own day note."))
        XCTAssertTrue(ownOnlyByDate.contains("Own place note."))
        XCTAssertFalse(ownOnlyByDate.contains("Partner spoken line."))
        XCTAssertFalse(ownOnlyByDate.contains("Partner only spoken line."))
        XCTAssertFalse(ownOnlyByDate.contains("Partner chapter note."))
        XCTAssertFalse(ownOnlyByDate.contains("Partner day note."))
        XCTAssertFalse(ownOnlyByDate.contains("Partner place note."))
    }
}
