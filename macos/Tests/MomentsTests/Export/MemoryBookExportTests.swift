import AppKit
import CoreGraphics
import ImageIO
import MomentsCore
import PDFKit
import SwiftData
import UniformTypeIdentifiers
import XCTest
@testable import Moments

/// A memory book leaves the Mac as a file people print or keep, so it must
/// carry both people's words with their names, and nothing of the original
/// photos but their pixels: no location, camera, dates or file names.
/// Everything here is synthetic: generated pictures, coordinates near 0,0
/// and made-up names, in a temporary folder.
final class MemoryBookExportTests: XCTestCase {
    private var folder: URL!
    private let marker = "SyntheticSecretMarker"
    private let camera = "SyntheticCam"
    private let originalName = "IMG_SYNTH_0001.jpg"

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "MemoryBookExportTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: PDF

    func testAChapterExportsToAPDFWithBothAuthorsAndADayPerPage() async throws {
        let (book, sources, strings) = try syntheticChapter()
        let destination = folder.appending(path: "Out/Synthetic coast.pdf")
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)

        let result = try await MemoryBookExporter.export(book, sources: sources, format: .pdf, strings: strings, to: destination, progress: { _ in })
        XCTAssertEqual(result.url, destination)
        XCTAssertEqual(result.thumbnailsUsed, 0, "every synthetic photo has a readable picture")

        let pdf = try XCTUnwrap(PDFDocument(url: destination))
        let expected = ChapterBookPlan(
            book, sources: sources, facts: ChapterBookFacts(), strings: strings, coverPhotoID: book.photos.first?.id,
            photoTimeZoneOffsets: [:], includesRouteMap: false, pageSize: .a4
        ).pages
        // The cover, then the two days on pages of their own.
        XCTAssertGreaterThanOrEqual(expected.count, 3)
        XCTAssertEqual(pdf.pageCount, expected.count)
        let page = try XCTUnwrap(pdf.page(at: 0)).bounds(for: .mediaBox)
        XCTAssertEqual(page.width, MemoryBookLayoutMetrics.a4.pageWidth, accuracy: 0.5)
        XCTAssertEqual(page.height, MemoryBookLayoutMetrics.a4.pageHeight, accuracy: 0.5)

        // Lines the layout broke are joined again before looking for words.
        let text = try XCTUnwrap(pdf.string).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for words in ["Robin", "Kai", "Bright cold morning on the pier", "The gulls stole the bread", "Before we go home", "Agreed, worth it"] {
            XCTAssertTrue(text.contains(words), "the PDF should contain “\(words)”")
        }
        XCTAssertFalse(text.contains(originalName))

        let data = try Data(contentsOf: destination)
        try assertNothingOfTheOriginal(in: data)
        // Each photo in the PDF is a JPEG with no metadata.
        let pictures = jpegStreams(in: data)
        for picture in pictures {
            try assertNoMetadata(picture)
        }
    }

    @MainActor
    func testAFavouriteOfBothIsTheLargestAndTheWholeChapterIsPrinted() throws {
        let (book, sources, strings) = try syntheticChapter()
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        for id in sources.keys { context.insert(MediaItem(id: id, captureDate: Date(timeIntervalSince1970: 0))) }
        try context.save()
        let items = try context.fetch(FetchDescriptor<MediaItem>())
        let favourite = try XCTUnwrap(items.first { $0.id == "photo-b" })
        context.insert(Favorite(accountID: MomentsAccount.localID, isFavorite: true, mediaItem: favourite))
        context.insert(Favorite(accountID: "synthetic-partner", isFavorite: true, mediaItem: favourite))
        try context.save()

        let facts = MemoryBookCollector.facts(on: sources, container: container)
        XCTAssertEqual(facts.ownFavorites, ["photo-b"])
        XCTAssertEqual(facts.partnerFavorites, ["photo-b"])
        for size in MemoryBookPageSize.allCases {
            let plan = ChapterBookPlan(
                book, sources: sources, facts: facts, strings: strings, coverPhotoID: "photo-a",
                photoTimeZoneOffsets: [:], includesRouteMap: false, pageSize: size
            )
            XCTAssertEqual(plan.metrics.pageWidth, size.metrics.pageWidth)
            var areas: [String: Double] = [:]
            for piece in plan.pages.dropFirst().flatMap(\.pieces) {
                if case let .photo(id, _) = piece.content { areas[id] = piece.frame.width * piece.frame.height }
            }
            XCTAssertEqual(Set(areas.keys), ["photo-a", "photo-b", "photo-c"])
            XCTAssertGreaterThan(areas["photo-b"] ?? 0, areas["photo-a"] ?? 0)
            let text = plan.pages.map(\.text).joined(separator: " ")
            for words in ["Before we go home", "A long walk along the water", "Fish stall by the steps", "Bright cold morning", "The gulls stole", "The long way back", "Agreed, worth it"] {
                XCTAssertTrue(text.contains(words), "\(size) \(words)")
            }
        }
    }

    // MARK: Markdown

    func testAChapterExportsToAMarkdownFolderWithSmallerPicturesWithoutMetadata() async throws {
        let (book, sources, strings) = try syntheticChapter()
        let destination = folder.appending(path: "Out/Synthetic coast Memory Book", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)

        _ = try await MemoryBookExporter.export(book, sources: sources, format: .markdown, strings: strings, to: destination, progress: { _ in })

        let text = try String(contentsOf: destination.appending(path: "Synthetic coast.md"), encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("# Synthetic coast\n"))
        for words in ["Robin", "Kai", "Bright cold morning on the pier", "The gulls stole the bread", "Agreed, worth it"] {
            XCTAssertTrue(text.contains(words), "the Markdown should contain “\(words)”")
        }
        XCTAssertFalse(text.contains(originalName))
        XCTAssertFalse(text.contains(folder.path))

        let expectedFolder = switch Bundle.main.preferredLocalizations.first {
        case "de": "Bilder"
        case "zh-Hans": "图片"
        default: "Pictures"
        }
        XCTAssertEqual(strings.picturesFolder, expectedFolder)
        let directory = destination.appending(path: strings.picturesFolder, directoryHint: .isDirectory)
        let pictures = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertEqual(pictures.map(\.lastPathComponent), ["001.jpg", "002.jpg", "003.jpg"])
        for picture in pictures {
            XCTAssertTrue(text.contains("](\(strings.picturesFolder)/\(picture.lastPathComponent))"))
            let data = try Data(contentsOf: picture)
            try assertNothingOfTheOriginal(in: data)
            try assertNoMetadata(data)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(max(image.width, image.height), MemoryBookImages.markdownPixelSize)
        }
    }

    // MARK: Stopping

    func testStoppingLeavesNoFileBehind() async throws {
        let (book, sources, strings) = try syntheticChapter()
        let destination = folder.appending(path: "Stopped.pdf")
        let export = Task {
            try await MemoryBookExporter.export(book, sources: sources, format: .pdf, strings: strings, to: destination, progress: { _ in })
        }
        export.cancel()
        do {
            _ = try await export.value
            XCTFail("a stopped export should not finish")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testAFullDiskKeepsTheOlderPDF() async throws {
        let (book, sources, strings) = try syntheticChapter()
        let destination = folder.appending(path: "Kept.pdf")
        let older = Data("the older book".utf8)
        try older.write(to: destination)
        @Sendable func export() async throws {
            _ = try await MemoryBookExporter.export(book, sources: sources, format: .pdf, strings: strings, to: destination, progress: { _ in })
        }
        // Full from the start, in the middle, and at the very last bytes.
        try await export()
        let whole = try Data(contentsOf: destination).count
        for limit in [0, whole / 2, whole - 64] {
            try older.write(to: destination)
            do {
                try await MemoryBookPDF.PDFFile.$byteLimit.withValue(limit) { try await export() }
                XCTFail("a book that is not whole should not be saved, limit \(limit)")
            } catch {
                XCTAssertEqual((error as? POSIXError)?.code, .ENOSPC, "\(error)")
            }
            XCTAssertEqual(try Data(contentsOf: destination), older)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".pdf") }, ["Kept.pdf"])
        // With room again the new book takes its place.
        try await export()
        XCTAssertNotNil(PDFDocument(url: destination))
    }

    // MARK: Pictures

    func testARePackedPhotoKeepsNoLocationCameraOrDate() throws {
        let original = try writeSyntheticPhoto(named: originalName, width: 3000, height: 2000)
        let originalData = try Data(contentsOf: original)
        // The fixture does carry what must be taken out.
        let originalProperties = try properties(originalData)
        XCTAssertNotNil(originalProperties[kCGImagePropertyGPSDictionary as String])

        let image = try XCTUnwrap(MemoryBookImages.decoded(url: original, maxPixelSize: 2_000))
        let packed = try XCTUnwrap(MemoryBookImages.jpeg(image, maxPixelSize: 1_600))
        try assertNoMetadata(packed)
        try assertNothingOfTheOriginal(in: packed)
        let forPDF = try XCTUnwrap(MemoryBookImages.forPDF(image, frame: MemoryBookRect(x: 0, y: 0, width: 240, height: 160)))
        // 240 points at 300 dpi, never more.
        XCTAssertGreaterThanOrEqual(forPDF.width, 999)
        XCTAssertLessThanOrEqual(forPDF.width, 1_001)
    }

    // MARK: Gathering

    @MainActor
    func testExportAllMemoriesGathersBothPeoplesWordsFromTheLibrary() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let day = Date(timeIntervalSince1970: 86_400 * 3 + 43_200)
        let photo = MediaItem(id: "synthetic-photo", captureDate: day, latitude: 0.001, longitude: 0.001, width: 1200, height: 800, localDayKey: "1970-01-04")
        context.insert(photo)
        let own = Memory(text: "Bright cold morning on the pier", author: .me, authorAccountID: MomentsAccount.localID, createdAt: day, mediaItem: photo)
        let theirs = Memory(text: "The gulls stole the bread", author: .partner, authorAccountID: "synthetic-partner", createdAt: day.addingTimeInterval(60), mediaItem: photo)
        context.insert(own)
        context.insert(theirs)
        context.insert(Comment(memoryID: theirs.id, text: "Agreed, worth it", authorAccountID: MomentsAccount.localID, createdAt: day.addingTimeInterval(120)))
        context.insert(CollectionMemory(scope: .day, scopeKey: "1970-01-04", text: "A long walk along the water", authorAccountID: "synthetic-partner", createdAt: day))
        context.insert(PlaceNote(placeName: "Synthetic Harbour", text: "Fish stall by the steps", authorAccountID: MomentsAccount.localID))
        let blank = MediaItem(id: "synthetic-blank", captureDate: day)
        context.insert(blank)
        context.insert(Memory(text: "   ", mediaItem: blank))
        try context.save()

        let input = try MemoryBookCollector.archive(container: container)
        let counts = MemoryArchive.counts(input)
        XCTAssertEqual(counts.photoMemories, 2)
        XCTAssertEqual(counts.chapterAndDayMemories, 1)
        XCTAssertEqual(counts.placeNotes, 1)
        XCTAssertEqual(counts.comments, 1)
        XCTAssertEqual(input.photos.map(\.photo.id), ["synthetic-photo"])
        XCTAssertEqual(input.photos.first?.photo.memories.map(\.isOwn), [true, false])

        let strings = MemoryArchive.Strings(
            book: MemoryBookExporter.strings(myName: "Robin", partnerName: "Kai"),
            title: "Our memories",
            subtitle: "Robin and Kai",
            notInAChapter: "Memories not in a chapter",
            placeNotes: "Place descriptions"
        )
        let text = MemoryArchive.markdown(input, order: .byDate, strings: strings)
        for words in ["Robin", "Kai", "Bright cold morning on the pier", "The gulls stole the bread", "Agreed, worth it", "A long walk along the water", "Fish stall by the steps"] {
            XCTAssertTrue(text.contains(words), "the archive should contain “\(words)”")
        }
        // No coordinates, ids or file names go into the words.
        XCTAssertFalse(text.contains("0.001"))
        XCTAssertFalse(text.contains("synthetic-photo"))

        let destination = folder.appending(path: "Our memories.md")
        try MemoryBookExporter.exportArchive(text, to: destination)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), text)
    }

    /// Own words whose photo or chapter is gone are in the file, each once;
    /// the other person's are not, and neither is what the person deleted.
    @MainActor
    func testArchiveHasOwnWordsWhosePhotoIsGone() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let me: String = MomentsAccount.localID
        let partner = "synthetic-partner"
        let day = Date(timeIntervalSince1970: 86_400 * 3 + 43_200)
        let photo = MediaItem(id: "p-here", captureDate: day, width: 1, height: 1)
        let deleted = MediaItem(id: "p-deleted", captureDate: day, width: 1, height: 1)
        deleted.deletedAt = day
        let rows: [any PersistentModel] = [
            photo, deleted,
            Memory(id: "m-here", text: "Own seen words", authorAccountID: me, createdAt: day, mediaItem: photo),
            Memory(id: "m-gone", text: "Own early words", authorAccountID: me, createdAt: day, mediaID: "p-gone"),
            Comment(id: "c-gone", memoryID: "m-gone", text: "Own early reply", authorAccountID: me),
            Comment(id: "c-gone-theirs", memoryID: "m-gone", text: "SECRET reply", authorAccountID: partner),
            Comment(id: "c-left", memoryID: "m-left", text: "Own reply to what left", authorAccountID: me),
            Memory(id: "m-theirs", text: "SECRET words", author: .partner, authorAccountID: partner, createdAt: day, mediaID: "p-gone-2"),
            Comment(id: "c-theirs", memoryID: "m-theirs", text: "Own reply to words without a photo", authorAccountID: me),
            PhotoNote(id: "n-gone", mediaID: "p-gone-3", authorAccountID: me, text: "Own early note", status: .waiting),
            PhotoNote(id: "n-done", mediaID: "p-gone-4", authorAccountID: me, text: "SECRET words deleted by hand", status: .done),
            CollectionMemory(id: "cm-gone", scope: .trip, scopeKey: "t-gone", text: "Own early chapter line", authorAccountID: me),
            CollectionMemory(id: "cm-theirs", scope: .trip, scopeKey: "t-gone", text: "SECRET line", authorAccountID: partner),
            VoiceMemory(id: "v-gone", mediaID: "p-gone", authorAccountID: me, durationSeconds: 1, byteCount: 1, audioSHA256: "x", transcript: "Own early spoken words"),
            VoiceMemory(id: "v-theirs", mediaID: "p-gone", authorAccountID: partner, durationSeconds: 1, byteCount: 1, audioSHA256: "x", transcript: "SECRET spoken words"),
            // The same words again: on a second photo that is gone, as a note
            // beside their memory, and on a photo that is here.
            Memory(id: "m-gone-twin", text: "Own early words ", authorAccountID: me, createdAt: day, mediaID: "p-gone-5"),
            PhotoNote(id: "n-twin", mediaID: "p-gone", authorAccountID: me, text: "early words", status: .waiting),
            Memory(id: "m-here-twin", text: "Own seen words", authorAccountID: me, createdAt: day, mediaID: "p-gone-6"),
            Trip(id: "t-here", name: "Synthetic coast", startDate: day, endDate: day),
            CollectionMemory(id: "cm-here", scope: .trip, scopeKey: "t-here", text: "Own seen line", authorAccountID: me),
            CollectionMemory(id: "cm-twin", scope: .trip, scopeKey: "t-gone", text: "Own seen line", authorAccountID: me),
            CollectionMemory(id: "cm-day", scope: .day, scopeKey: "1970-01-04", text: "Own seen day", authorAccountID: me),
            Memory(id: "m-day-twin", text: "Own seen day", authorAccountID: me, createdAt: day, mediaID: "p-gone-7"),
            // In Recently Deleted: its words come back with it, or go with it.
            Memory(id: "m-deleted", text: "SECRET deleted words", authorAccountID: me, createdAt: day, mediaItem: deleted),
            Comment(id: "c-deleted", memoryID: "m-deleted", text: "SECRET deleted reply", authorAccountID: me),
            PhotoNote(id: "n-deleted", mediaID: "p-deleted", authorAccountID: me, text: "SECRET deleted note", status: .waiting),
            VoiceMemory(id: "v-deleted", mediaID: "p-deleted", authorAccountID: me, durationSeconds: 1, byteCount: 1, audioSHA256: "x", transcript: "SECRET deleted spoken words")
        ]
        rows.forEach { context.insert($0) }
        try context.save()

        let input = try MemoryBookCollector.archive(container: container, voiceMemoriesEnabled: true)
        let strings = MemoryArchive.Strings(
            book: MemoryBookExporter.strings(myName: "Robin", partnerName: "Kai"),
            title: "Our memories",
            subtitle: "Robin and Kai",
            notInAChapter: "Memories not in a chapter",
            placeNotes: "Place descriptions"
        )
        for order in MemoryArchive.Order.allCases {
            let text: String = MemoryArchive.markdown(input, order: order, strings: strings)
            for words in ["seen words", "seen line", "seen day", "early words", "early reply", "reply to what left", "reply to words without a photo", "early note", "early chapter line", "early spoken words"] {
                XCTAssertEqual(text.components(separatedBy: "Own " + words).count, 2, "\(words) is not there once in:\n\(text)")
            }
            XCTAssertFalse(text.contains("SECRET"), text)
            if order == .byChapter {
                XCTAssertEqual(text.components(separatedBy: "## Memories not in a chapter").count, 2, text)
            }
        }
        XCTAssertFalse(context.hasChanges, "reading the words changes nothing")

        let silent = try MemoryBookCollector.archive(container: container, voiceMemoriesEnabled: false)
        XCTAssertFalse(MemoryArchive.markdown(silent, order: .byChapter, strings: strings).contains("spoken words"))
    }

    @MainActor
    func testArchiveOfAnEmptyLibraryIsEmpty() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let input = try MemoryBookCollector.archive(container: container)
        XCTAssertEqual(input, MemoryArchive.Input())
    }

    // MARK: Helpers

    /// Two days: two photos and a day memory on the first, one photo with
    /// a comment on the second, a chapter memory and a place note.
    private func syntheticChapter() throws -> (MemoryBookDocument, [String: MemoryBookImages.Source], MemoryBookStrings) {
        let first = Date(timeIntervalSince1970: 86_400 * 3 + 36_000)
        let second = first.addingTimeInterval(86_400)
        var sources: [String: MemoryBookImages.Source] = [:]
        for (index, id) in ["photo-a", "photo-b", "photo-c"].enumerated() {
            let url = try writeSyntheticPhoto(named: index == 0 ? originalName : "IMG_SYNTH_000\(index + 1).jpg", width: 2400, height: 1600)
            sources[id] = MemoryBookImages.Source(
                id: id,
                original: PeopleMediaDescriptor(id: id, bookmarkData: nil, photosLocalIdentifier: nil),
                sharedPreview: url,
                thumbnail: ThumbnailSource(id: id),
                aspectRatio: 1.5
            )
        }
        let document = MemoryBookDocument(
            title: "Synthetic coast",
            startDate: first,
            endDate: second,
            placeNames: ["Synthetic Harbour"],
            chapterMemories: [MemoryBookNote(text: "Before we go home, write it all down.", isOwn: false)],
            days: [
                MemoryBookDay(
                    id: "day-1",
                    dayKey: "1970-01-04",
                    date: first,
                    memories: [MemoryBookNote(text: "A long walk along the water.", isOwn: true)],
                    placeNotes: [MemoryBookPlaceNote(placeName: "Synthetic Harbour", text: "Fish stall by the steps.", isOwn: true)],
                    photos: [
                        MemoryBookPhoto(id: "photo-a", date: first, placeName: "Synthetic Harbour", memories: [MemoryBookMemory(text: "Bright cold morning on the pier.", isOwn: true)]),
                        MemoryBookPhoto(id: "photo-b", date: first.addingTimeInterval(600), placeName: "Synthetic Harbour", memories: [MemoryBookMemory(text: "The gulls stole the bread.", isOwn: false)]),
                    ]
                ),
                MemoryBookDay(
                    id: "day-2",
                    dayKey: "1970-01-05",
                    date: second,
                    photos: [
                        MemoryBookPhoto(id: "photo-c", date: second, memories: [
                            MemoryBookMemory(text: "The long way back over the hill, slower than planned.", isOwn: false, comments: [MemoryBookComment(text: "Agreed, worth it.", isOwn: true)]),
                        ]),
                    ]
                ),
            ]
        )
        let book = MemoryBookPlan.prepared(document, options: MemoryBookOptions())
        return (book, sources, MemoryBookExporter.strings(myName: "Robin", partnerName: "Kai"))
    }

    /// A gradient saved as a JPEG that carries everything a camera would:
    /// a location (near 0,0), camera make and model, dates and a note.
    private func writeSyntheticPhoto(named name: String, width: Int, height: Int) throws -> URL {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let gradient = try XCTUnwrap(CGGradient(
            colorsSpace: space,
            colors: [CGColor(srgbRed: 0.95, green: 0.72, blue: 0.56, alpha: 1), CGColor(srgbRed: 0.25, green: 0.44, blue: 0.51, alpha: 1)] as CFArray,
            locations: [0, 1]
        ))
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
        let image = try XCTUnwrap(context.makeImage())
        let url = folder.appending(path: name)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let metadata: [String: Any] = [
            kCGImagePropertyGPSDictionary as String: [
                kCGImagePropertyGPSLatitude as String: 0.001,
                kCGImagePropertyGPSLatitudeRef as String: "N",
                kCGImagePropertyGPSLongitude as String: 0.002,
                kCGImagePropertyGPSLongitudeRef as String: "E",
            ],
            kCGImagePropertyTIFFDictionary as String: [
                kCGImagePropertyTIFFMake as String: camera,
                kCGImagePropertyTIFFModel as String: camera + " One",
                kCGImagePropertyTIFFImageDescription as String: marker,
            ],
            kCGImagePropertyExifDictionary as String: [
                kCGImagePropertyExifDateTimeOriginal as String: "1970:01:04 10:00:00",
                kCGImagePropertyExifUserComment as String: marker,
            ],
        ]
        CGImageDestinationAddImage(destination, image, metadata as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func properties(_ data: Data) throws -> [String: Any] {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
    }

    private func assertNoMetadata(_ data: Data, file: StaticString = #filePath, line: UInt = #line) throws {
        let found = try properties(data)
        XCTAssertNil(found[kCGImagePropertyGPSDictionary as String], "no location", file: file, line: line)
        let tiff = found[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        XCTAssertNil(tiff[kCGImagePropertyTIFFMake as String], "no camera", file: file, line: line)
        XCTAssertNil(tiff[kCGImagePropertyTIFFModel as String], "no camera", file: file, line: line)
        XCTAssertNil(tiff[kCGImagePropertyTIFFImageDescription as String], file: file, line: line)
        let exif = found[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        XCTAssertNil(exif[kCGImagePropertyExifDateTimeOriginal as String], "no capture date", file: file, line: line)
        XCTAssertNil(exif[kCGImagePropertyExifUserComment as String], file: file, line: line)
    }

    /// The camera's words, the note and the original file name never make
    /// it into the exported bytes, compressed or not.
    private func assertNothingOfTheOriginal(in data: Data, file: StaticString = #filePath, line: UInt = #line) throws {
        for words in [marker, camera, originalName, folder.path] {
            XCTAssertNil(data.range(of: Data(words.utf8)), "found “\(words)”", file: file, line: line)
        }
    }

    /// The JPEG streams a PDF holds its photos in.
    private func jpegStreams(in data: Data) -> [Data] {
        let start = Data([0xFF, 0xD8, 0xFF])
        let end = Data("endstream".utf8)
        var found: [Data] = []
        var cursor = data.startIndex
        let keyword = Data("stream".utf8)
        while let open = data.range(of: start, in: cursor..<data.endIndex) {
            cursor = open.upperBound
            // Only where a stream starts, not three bytes that happen to
            // match inside compressed data.
            let before = data[max(data.startIndex, open.lowerBound - 8)..<open.lowerBound]
            guard before.range(of: keyword) != nil,
                  let close = data.range(of: end, in: open.lowerBound..<data.endIndex) else { continue }
            found.append(data.subdata(in: open.lowerBound..<close.lowerBound))
            cursor = close.upperBound
        }
        return found
    }
}
