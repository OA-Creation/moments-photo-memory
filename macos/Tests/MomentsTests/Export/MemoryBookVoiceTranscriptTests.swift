import CoreGraphics
import Foundation
import MomentsCore
import PDFKit
import SwiftData
import XCTest
@testable import Moments

/// Falsifiable unit tests for V14-6b voice transcripts in Memory Book PDF / Markdown
/// and "Save Memories as Text" (`MemoryBookCollector.book`, `.archive`, `.collectYearRecapData`).
/// Synthetic in-memory stores and temp directories only.
@MainActor
final class MemoryBookVoiceTranscriptTests: XCTestCase {
    private var folder: URL!
    private var previousVoiceOverride: Any?
    private let baseDate = Date(timeIntervalSince1970: 1_781_517_600) // 2026-06-15 12:00 UTC

    private var utcCalendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        return c
    }

    override func setUpWithError() throws {
        previousVoiceOverride = UserDefaults.standard.object(forKey: VoiceMemoriesFlag.defaultsKey)
        folder = FileManager.default.temporaryDirectory
            .appending(path: "MemoryBookVoiceTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let previousVoiceOverride {
            UserDefaults.standard.set(previousVoiceOverride, forKey: VoiceMemoriesFlag.defaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: VoiceMemoriesFlag.defaultsKey)
        }
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    private func syntheticImage() -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil, width: 120, height: 90, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 0.72, green: 0.56, blue: 0.44, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 90))
        return ctx.makeImage()!
    }

    private func makeVoice(id: String, mediaID: String, isOwn: Bool, transcript: String?, offset: TimeInterval = 0) -> VoiceMemory {
        VoiceMemory(
            id: id,
            mediaID: mediaID,
            authorAccountID: isOwn ? MomentsAccount.localID : "partner-account",
            durationSeconds: 18.0,
            byteCount: 64_000,
            audioSHA256: String(repeating: "b", count: 64),
            transcript: transcript,
            transcriptStatusRaw: transcript == nil ? VoiceTranscriptState.ambient.rawValue : VoiceTranscriptState.ready.rawValue,
            createdAt: baseDate.addingTimeInterval(offset),
            updatedAt: baseDate.addingTimeInterval(offset)
        )
    }

    private func seedChapter(includeVoices: Bool) throws -> (container: ModelContainer, trip: TimelineTrip, sealedPhotoID: String) {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext

        let trip = Trip(id: "trip-voice", name: "Harbor Days", startDate: baseDate, endDate: baseDate)
        context.insert(trip)

        let pOwn = MediaItem(id: "vb-own", captureDate: baseDate, width: 1600, height: 1200, title: "Pier", tripID: trip.id, trip: trip)
        pOwn.localDayKey = "2026-06-15"
        let pPartnerVoiceOnly = MediaItem(id: "vb-partner-only", captureDate: baseDate.addingTimeInterval(60), width: 1600, height: 1200, title: "Ferry", tripID: trip.id, trip: trip)
        pPartnerVoiceOnly.localDayKey = "2026-06-15"
        let pSealed = MediaItem(id: "vb-sealed", captureDate: baseDate.addingTimeInterval(120), width: 1600, height: 1200, title: "Cliff", tripID: trip.id, trip: trip)
        pSealed.localDayKey = "2026-06-15"
        let pAmbient = MediaItem(id: "vb-ambient", captureDate: baseDate.addingTimeInterval(180), width: 1600, height: 1200, title: "Waves", tripID: trip.id, trip: trip)
        pAmbient.localDayKey = "2026-06-15"
        for item in [pOwn, pPartnerVoiceOnly, pSealed, pAmbient] { context.insert(item) }

        context.insert(Memory(id: "m-own", text: "Typed pier memory.", author: .me, authorAccountID: MomentsAccount.localID, createdAt: baseDate, mediaItem: pOwn))
        context.insert(Memory(id: "m-sealed", text: "SealedWrittenSecret", author: .partner, authorAccountID: "partner-account", createdAt: baseDate.addingTimeInterval(120), mediaItem: pSealed, sealedUntilBothWritten: true))

        if includeVoices {
            context.insert(makeVoice(id: "v-own-1", mediaID: pOwn.id, isOwn: true, transcript: "Own spoken pier memory.", offset: 5))
            context.insert(makeVoice(id: "v-partner-open", mediaID: pPartnerVoiceOnly.id, isOwn: false, transcript: "Unmasked partner ferry voice.", offset: 65))
            context.insert(makeVoice(id: "v-partner-sealed", mediaID: pSealed.id, isOwn: false, transcript: "SealedPartnerVoiceSecret", offset: 125))
            context.insert(makeVoice(id: "v-own-on-sealed", mediaID: pSealed.id, isOwn: true, transcript: "Own voice beside sealed box.", offset: 130))
            context.insert(makeVoice(id: "v-ambient", mediaID: pAmbient.id, isOwn: true, transcript: nil, offset: 185))
            context.insert(makeVoice(id: "v-blank", mediaID: pAmbient.id, isOwn: false, transcript: "   \n  ", offset: 186))
        }
        try context.save()

        let snapshots = [pOwn, pPartnerVoiceOnly, pSealed, pAmbient].map { TimelineItemSnapshot(item: $0) }
        let source = TimelineSourceTrip(id: trip.id, name: trip.effectiveName, itemIDs: snapshots.map(\.id))
        let built = try XCTUnwrap(TimelineBuilder(calendar: utcCalendar).build(items: snapshots, trips: [source]).trips.first)
        return (container, built, pSealed.id)
    }

    func testChapterBookPDFAndMarkdownIncludeVoiceTranscriptsRespectFlagsPartnerToggleAndBlindBox() async throws {
        let baseline = try seedChapter(includeVoices: false)
        let withVoices = try seedChapter(includeVoices: true)
        let strings = MemoryBookExporter.strings(myName: "Robin", partnerName: "Kai", timeZone: TimeZone(secondsFromGMT: 0))
        let image = syntheticImage()

        // 1. Flag off: collector output and rendered PDF pages/text match a library with zero voice rows.
        let baselineBook = try MemoryBookCollector.book(
            baseline.trip, title: "Harbor Days", startDate: baseDate, endDate: baseDate,
            container: baseline.container, collapseBursts: false, ritualsEnabled: true, voiceMemoriesEnabled: false
        )
        let flagOffBook = try MemoryBookCollector.book(
            withVoices.trip, title: "Harbor Days", startDate: baseDate, endDate: baseDate,
            container: withVoices.container, collapseBursts: false, ritualsEnabled: true, voiceMemoriesEnabled: false
        )
        XCTAssertEqual(flagOffBook.document, baselineBook.document)

        let baselinePrepared = MemoryBookPlan.prepared(baselineBook.document, options: MemoryBookOptions(), calendar: utcCalendar)
        let flagOffPrepared = MemoryBookPlan.prepared(flagOffBook.document, options: MemoryBookOptions(), calendar: utcCalendar)
        let baselinePages = MemoryBookLayout.pages(
            MemoryBookLayout.Input(document: baselinePrepared, strings: strings, madeWith: "Made with Moments"),
            metrics: MemoryBookPDF.metrics, measure: MemoryBookPDF.measure
        )
        let flagOffPages = MemoryBookLayout.pages(
            MemoryBookLayout.Input(document: flagOffPrepared, strings: strings, madeWith: "Made with Moments"),
            metrics: MemoryBookPDF.metrics, measure: MemoryBookPDF.measure
        )
        XCTAssertEqual(flagOffPages, baselinePages, "Flag off must produce identical PDF layout pages")
        XCTAssertEqual(
            MemoryBookMarkdown.book(flagOffPrepared, strings: strings).text,
            MemoryBookMarkdown.book(baselinePrepared, strings: strings).text,
            "Flag off must produce byte-identical chapter Markdown"
        )

        // 2. Flag on + partner writing on: includes own + unmasked partner transcripts with voiceQuote style, excludes sealed & ambient.
        let flagOnBook = try MemoryBookCollector.book(
            withVoices.trip, title: "Harbor Days", startDate: baseDate, endDate: baseDate,
            container: withVoices.container, collapseBursts: false, ritualsEnabled: true, voiceMemoriesEnabled: true
        )
        let preparedWithPartner = MemoryBookPlan.prepared(flagOnBook.document, options: MemoryBookOptions(includesPartnerWriting: true), calendar: utcCalendar)
        let pdfURL = folder.appending(path: "HarborDays-with-partner.pdf")
        _ = try await MemoryBookExporter.export(
            preparedWithPartner, sources: flagOnBook.sources, format: .pdf, strings: strings, to: pdfURL,
            imageLoader: { _, _ in (image, .original) }, progress: { _ in }
        )
        let pdfText = try XCTUnwrap(PDFDocument(url: pdfURL)?.string)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")

        XCTAssertTrue(pdfText.contains("Typed pier memory."))
        XCTAssertTrue(pdfText.contains("“Own spoken pier memory.”"))
        XCTAssertTrue(pdfText.contains("“Unmasked partner ferry voice.”"))
        XCTAssertTrue(pdfText.contains("“Own voice beside sealed box.”"))
        XCTAssertFalse(pdfText.contains("SealedPartnerVoiceSecret"), "Sealed partner voice transcript must never appear in PDF")
        XCTAssertFalse(pdfText.contains("SealedWrittenSecret"))

        // Verify ambient-only photo was not treated as having a memory under `.withMemories`.
        XCTAssertFalse(preparedWithPartner.photos.contains { $0.id == "vb-ambient" })
        // Verify voice-only partner photo WAS included under `.withMemories`.
        XCTAssertTrue(preparedWithPartner.photos.contains { $0.id == "vb-partner-only" })

        // 3. Flag on + includesPartnerWriting OFF: keeps own voice transcripts, excludes partner voice transcript.
        let preparedOwnOnly = MemoryBookPlan.prepared(flagOnBook.document, options: MemoryBookOptions(includesPartnerWriting: false), calendar: utcCalendar)
        let ownOnlyPDFURL = folder.appending(path: "HarborDays-own-only.pdf")
        _ = try await MemoryBookExporter.export(
            preparedOwnOnly, sources: flagOnBook.sources, format: .pdf, strings: strings, to: ownOnlyPDFURL,
            imageLoader: { _, _ in (image, .original) }, progress: { _ in }
        )
        let ownOnlyPDFText = try XCTUnwrap(PDFDocument(url: ownOnlyPDFURL)?.string)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")

        XCTAssertTrue(ownOnlyPDFText.contains("“Own spoken pier memory.”"))
        XCTAssertTrue(ownOnlyPDFText.contains("“Own voice beside sealed box.”"))
        XCTAssertFalse(ownOnlyPDFText.contains("Unmasked partner ferry voice."))
        XCTAssertFalse(ownOnlyPDFText.contains("SealedPartnerVoiceSecret"))
        XCTAssertFalse(preparedOwnOnly.photos.contains { $0.id == "vb-partner-only" })

        // 4. FilmPackager must never include voice transcripts in chapter-film packages
        //    EVEN when VoiceMemoriesFlag.isEnabled is true (fails on reverting FilmPackager.swift:65).
        VoiceMemoriesFlag.setEnabled(true)
        let film = try FilmPackager.prepare(
            withVoices.trip, title: "Harbor Days", kind: "trip", isRelayOwner: true,
            character: nil, container: withVoices.container, ritualsEnabled: true
        )
        let filmTexts = film.input.memories.map(\.text)
        XCTAssertTrue(filmTexts.contains("Typed pier memory."))
        XCTAssertFalse(filmTexts.contains("Own spoken pier memory."))
        XCTAssertFalse(filmTexts.contains("Unmasked partner ferry voice."))
        XCTAssertFalse(filmTexts.contains("SealedPartnerVoiceSecret"))

        withExtendedLifetime(baseline.container) {}
        withExtendedLifetime(withVoices.container) {}
    }

    func testDefaultArgumentVoiceFlagWiringOnMemoryBookCollector() async throws {
        let withVoices = try seedChapter(includeVoices: true)

        // Flag OFF via UserDefaults (no explicit voiceMemoriesEnabled argument).
        VoiceMemoriesFlag.setEnabled(false)
        let bookOff = try MemoryBookCollector.book(
            withVoices.trip, title: "Harbor Days", startDate: baseDate, endDate: baseDate,
            container: withVoices.container, collapseBursts: false, ritualsEnabled: true
        )
        let bookOffMemories: [MemoryBookMemory] = bookOff.document.photos.flatMap(\.memories)
        XCTAssertFalse(bookOffMemories.contains { $0.isVoiceTranscript })
        let archiveOff = try MemoryBookCollector.archive(container: withVoices.container, ritualsEnabled: true)
        let archiveOffMemories: [MemoryBookMemory] = archiveOff.photos.flatMap { $0.photo.memories }
        XCTAssertFalse(archiveOffMemories.contains { $0.isVoiceTranscript })
        let yearOffLoaded = await MemoryBookCollector.collectYearRecapData(
            year: 2026, container: withVoices.container, calendar: utcCalendar, ritualsEnabled: true
        )
        let yearOff = try XCTUnwrap(yearOffLoaded)
        let yearOffMemories: [MemoryBookMemory] = yearOff.photosByID.values.flatMap(\.memories)
        XCTAssertFalse(yearOffMemories.contains { $0.isVoiceTranscript })

        // Flag ON via UserDefaults (no explicit voiceMemoriesEnabled argument).
        VoiceMemoriesFlag.setEnabled(true)
        let bookOn = try MemoryBookCollector.book(
            withVoices.trip, title: "Harbor Days", startDate: baseDate, endDate: baseDate,
            container: withVoices.container, collapseBursts: false, ritualsEnabled: true
        )
        let bookOnMemories: [MemoryBookMemory] = bookOn.document.photos.flatMap(\.memories)
        let bookOnTexts = bookOnMemories.map(\.text)
        XCTAssertTrue(bookOnTexts.contains("Own spoken pier memory."))
        XCTAssertTrue(bookOnTexts.contains("Unmasked partner ferry voice."))
        XCTAssertFalse(bookOnTexts.contains("SealedPartnerVoiceSecret"))

        let archiveOn = try MemoryBookCollector.archive(container: withVoices.container, ritualsEnabled: true)
        let archiveOnMemories: [MemoryBookMemory] = archiveOn.photos.flatMap { $0.photo.memories }
        let archiveOnTexts = archiveOnMemories.map(\.text)
        XCTAssertTrue(archiveOnTexts.contains("Own spoken pier memory."))
        XCTAssertFalse(archiveOnTexts.contains("SealedPartnerVoiceSecret"))

        let yearOnLoaded = await MemoryBookCollector.collectYearRecapData(
            year: 2026, container: withVoices.container, calendar: utcCalendar, ritualsEnabled: true
        )
        let yearOn = try XCTUnwrap(yearOnLoaded)
        let yearOnMemories: [MemoryBookMemory] = yearOn.photosByID.values.flatMap(\.memories)
        let yearOnTexts = yearOnMemories.map(\.text)
        XCTAssertTrue(yearOnTexts.contains("Own spoken pier memory."))
        XCTAssertFalse(yearOnTexts.contains("SealedPartnerVoiceSecret"))

        withExtendedLifetime(withVoices.container) {}
    }

    func testBurstCollapsingPreservesUnmaskedVoiceTranscriptFrameAndDropsSealedPartnerVoiceOnlyFrame() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let trip = Trip(id: "trip-burst", name: "Burst Pier", startDate: baseDate, endDate: baseDate)
        context.insert(trip)

        let burstHash = "00000000000000ff"
        let b0 = MediaItem(id: "vb-burst-0", captureDate: baseDate, width: 1600, height: 1200, tripID: trip.id, trip: trip)
        let b1 = MediaItem(id: "vb-burst-1", captureDate: baseDate.addingTimeInterval(1), width: 1600, height: 1200, tripID: trip.id, trip: trip)
        let b2 = MediaItem(id: "vb-burst-2", captureDate: baseDate.addingTimeInterval(2), width: 1600, height: 1200, tripID: trip.id, trip: trip)
        for item in [b0, b1, b2] { item.perceptualHash = burstHash; item.localDayKey = "2026-06-15"; context.insert(item) }

        // b1 has ONLY an unmasked own voice transcript; b2 has ONLY a sealed partner memory + sealed partner voice.
        context.insert(makeVoice(id: "v-burst-own", mediaID: b1.id, isOwn: true, transcript: "Keep this burst frame."))
        context.insert(Memory(id: "m-burst-sealed", text: "SealedBurstSecret", author: .partner, authorAccountID: "partner-account", createdAt: baseDate, mediaItem: b2, sealedUntilBothWritten: true))
        context.insert(makeVoice(id: "v-burst-sealed", mediaID: b2.id, isOwn: false, transcript: "SealedBurstVoiceSecret"))
        try context.save()

        let snapshots = [b0, b1, b2].map { TimelineItemSnapshot(item: $0) }
        let source = TimelineSourceTrip(id: trip.id, name: trip.effectiveName, itemIDs: snapshots.map(\.id))
        let built = try XCTUnwrap(TimelineBuilder(calendar: utcCalendar).build(items: snapshots, trips: [source]).trips.first)

        // Flag off: burst collapses to a single cover frame (b1 not preserved without voice support).
        let offBook = try MemoryBookCollector.book(
            built, title: trip.effectiveName, startDate: baseDate, endDate: baseDate,
            container: container, collapseBursts: true, ritualsEnabled: true, voiceMemoriesEnabled: false
        )
        XCTAssertEqual(offBook.document.photos.count, 1)

        // Flag on: b1 is preserved because of its unmasked voice transcript, while b2 (sealed partner only) is NOT preserved.
        let onBook = try MemoryBookCollector.book(
            built, title: trip.effectiveName, startDate: baseDate, endDate: baseDate,
            container: container, collapseBursts: true, ritualsEnabled: true, voiceMemoriesEnabled: true
        )
        let keptIDs = Set(onBook.document.photos.map(\.id))
        XCTAssertTrue(keptIDs.contains("vb-burst-1"), "Unmasked voice-transcript frame must survive burst collapsing")
        XCTAssertFalse(keptIDs.contains("vb-burst-2"), "Sealed partner-only frame must not be preserved by burst collapsing")
        XCTAssertFalse(onBook.document.photos.flatMap(\.memories).map(\.text).contains("SealedBurstVoiceSecret"))

        withExtendedLifetime(container) {}
    }

    func testSaveMemoriesAsTextArchiveIncludesVoiceTranscriptsAndRespectsFlagPartnerToggleAndBlindBox() throws {
        let baseline = try seedChapter(includeVoices: false)
        let withVoices = try seedChapter(includeVoices: true)
        let bookStrings = MemoryBookExporter.strings(myName: "Robin", partnerName: "Kai", timeZone: TimeZone(secondsFromGMT: 0))
        let archiveStrings = MemoryArchive.Strings(
            book: bookStrings,
            title: "Our memories",
            subtitle: "Robin and Kai",
            notInAChapter: "Memories not in a chapter",
            placeNotes: "Place descriptions"
        )

        // Flag off: byte-identical Markdown archive.
        let baselineInput = try MemoryBookCollector.archive(container: baseline.container, ritualsEnabled: true, voiceMemoriesEnabled: false)
        let flagOffInput = try MemoryBookCollector.archive(container: withVoices.container, ritualsEnabled: true, voiceMemoriesEnabled: false)
        let baselineMD = MemoryArchive.markdown(baselineInput, order: .byChapter, options: MemoryBookOptions(), strings: archiveStrings)
        let flagOffMD = MemoryArchive.markdown(flagOffInput, order: .byChapter, options: MemoryBookOptions(), strings: archiveStrings)
        XCTAssertEqual(flagOffMD, baselineMD, "Flag off must produce byte-identical text archive")

        // Flag on + includesPartnerWriting ON.
        let flagOnInput = try MemoryBookCollector.archive(container: withVoices.container, ritualsEnabled: true, voiceMemoriesEnabled: true)
        let mdWithPartner = MemoryArchive.markdown(flagOnInput, order: .byChapter, options: MemoryBookOptions(includesPartnerWriting: true), strings: archiveStrings)
        XCTAssertTrue(mdWithPartner.contains("- Robin: Typed pier memory."))
        XCTAssertTrue(mdWithPartner.contains("- Robin: “Own spoken pier memory.”"))
        XCTAssertTrue(mdWithPartner.contains("- Kai: “Unmasked partner ferry voice.”"))
        XCTAssertTrue(mdWithPartner.contains("- Robin: “Own voice beside sealed box.”"))
        XCTAssertFalse(mdWithPartner.contains("SealedPartnerVoiceSecret"))
        XCTAssertFalse(mdWithPartner.contains("SealedWrittenSecret"))

        // Flag on + includesPartnerWriting OFF.
        let mdOwnOnly = MemoryArchive.markdown(flagOnInput, order: .byChapter, options: MemoryBookOptions(includesPartnerWriting: false), strings: archiveStrings)
        XCTAssertTrue(mdOwnOnly.contains("- Robin: “Own spoken pier memory.”"))
        XCTAssertTrue(mdOwnOnly.contains("- Robin: “Own voice beside sealed box.”"))
        XCTAssertFalse(mdOwnOnly.contains("Unmasked partner ferry voice."))
        XCTAssertFalse(mdOwnOnly.contains("SealedPartnerVoiceSecret"))

        withExtendedLifetime(baseline.container) {}
        withExtendedLifetime(withVoices.container) {}
    }

    func testYearRecapCollectorRespectsVoiceFlagAndBlindBox() async throws {
        let withVoices = try seedChapter(includeVoices: true)
        let offLoaded = await MemoryBookCollector.collectYearRecapData(
            year: 2026, container: withVoices.container, calendar: utcCalendar,
            ritualsEnabled: true, voiceMemoriesEnabled: false
        )
        let offData = try XCTUnwrap(offLoaded)
        let offTexts = offData.photosByID.values.flatMap(\.memories).map(\.text)
        XCTAssertFalse(offTexts.contains("Own spoken pier memory."))
        XCTAssertFalse(offTexts.contains("Unmasked partner ferry voice."))

        let onLoaded = await MemoryBookCollector.collectYearRecapData(
            year: 2026, container: withVoices.container, calendar: utcCalendar,
            ritualsEnabled: true, voiceMemoriesEnabled: true
        )
        let onData = try XCTUnwrap(onLoaded)
        let onMemories = onData.photosByID.values.flatMap(\.memories)
        XCTAssertTrue(onMemories.contains { $0.text == "Own spoken pier memory." && $0.isVoiceTranscript && $0.isOwn })
        XCTAssertTrue(onMemories.contains { $0.text == "Unmasked partner ferry voice." && $0.isVoiceTranscript && !$0.isOwn })
        XCTAssertTrue(onMemories.contains { $0.text == "Own voice beside sealed box." && $0.isVoiceTranscript && $0.isOwn })
        XCTAssertFalse(onMemories.contains { $0.text == "SealedPartnerVoiceSecret" })

        withExtendedLifetime(withVoices.container) {}
    }
}
