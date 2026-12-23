import AppKit
import CoreGraphics
import ImageIO
import MomentsCore
import PDFKit
import SwiftData
import UniformTypeIdentifiers
import XCTest
@testable import Moments

/// Targeted verification for Item 85 Wave 1 Package P1:
/// - A-04: Editorial PDF layout (equal-height pairs, portrait two-column, smart
///   pagination with light-day dividers, vector route-map frontispiece, mirror gutter)
/// - A-03: Burst-stack collapsing in `MemoryBookCollector` preserving written memories & favorites
/// - A-17: Single-author cover/strings, `PersonRelation` prefill, archive `PhotoNote` parity, >400-day range
/// - C-27: Unreadable local real photos return `nil` while demo fixtures still render
final class MemoryBookEditorialP1Tests: XCTestCase {
    private var folder: URL!

    private static let base = Date(timeIntervalSince1970: 1_778_000_000)

    private static func day(_ offset: Int, hour: Int = 9) -> Date {
        base.addingTimeInterval(Double(offset) * 86_400 + Double(hour) * 3_600)
    }

    private static let measure: MemoryBookLayout.Measure = { text, width in
        let perLine = max(1, Int(width / 7))
        let lines = text.string.split(separator: "\n", omittingEmptySubsequences: false)
            .reduce(0) { $0 + max(1, ($1.count + perLine - 1) / perLine) }
        return Double(lines) * 14
    }

    private static let testStrings = MemoryBookStrings(
        author: { $0 ? "Robin" : "Kai" },
        memoriesOf: "Memories of Robin and Kai",
        beforeWeBegin: "Before we begin",
        dayHeading: { number, _ in "Day \(number)" },
        dayDate: { date in "Date \(Int(date.timeIntervalSince(base) / 86_400))" },
        undatedDay: "Without a date",
        dateRange: { _, _ in "May 2026" },
        photoCaption: { _, place in place ?? "Photo" },
        comment: { "Reply · \($0)" },
        picturesFolder: "Pictures"
    )

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "MemoryBookEditorialP1Tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: - A-04 Editorial PDF Layout

    func testMixedAspectRatioPairSharesEqualHeightAndProportionalWidth() throws {
        let doc = MemoryBookPlan.prepared(
            MemoryBookDocument(
                title: "Mixed Pair",
                startDate: Self.day(0),
                endDate: Self.day(0),
                days: [
                    MemoryBookDay(
                        id: "d0",
                        dayKey: "2026-05-05",
                        date: Self.day(0),
                        photos: [
                            MemoryBookPhoto(id: "wide", date: Self.day(0, hour: 9), placeName: "Pier", memories: [MemoryBookMemory(text: "Wide view.", isOwn: true)]),
                            MemoryBookPhoto(id: "tall", date: Self.day(0, hour: 10), placeName: "Pier", memories: [MemoryBookMemory(text: "Tall portrait.", isOwn: false)]),
                        ]
                    )
                ]
            ),
            options: MemoryBookOptions()
        )
        let input = MemoryBookLayout.Input(
            document: doc,
            strings: Self.testStrings,
            aspectRatios: ["wide": 1.5, "tall": 0.75],
            madeWith: "Made with Moments"
        )
        let pages = MemoryBookLayout.pages(input, measure: Self.measure)
        let dayPage = try XCTUnwrap(pages.last)
        let photoPieces = dayPage.pieces.filter {
            if case .photo = $0.content { return true }
            return false
        }
        XCTAssertEqual(photoPieces.count, 2)
        let wideFrame = photoPieces[0].frame
        let tallFrame = photoPieces[1].frame
        XCTAssertEqual(wideFrame.y, tallFrame.y, accuracy: 0.01, "Mixed-ratio pair should align at the top")
        XCTAssertEqual(wideFrame.height, tallFrame.height, accuracy: 0.01, "Mixed-ratio pair should share equal height")
        XCTAssertEqual(wideFrame.maxY, tallFrame.maxY, accuracy: 0.01, "Mixed-ratio pair should align at the bottom")
        XCTAssertEqual(wideFrame.width / tallFrame.width, 2.0, accuracy: 0.05, "Width should distribute in proportion to w1/h1 : w2/h2")
        XCTAssertLessThan(wideFrame.maxX, tallFrame.x, "Columns must not overlap")
    }

    func testSinglePortraitPhotoWithMemoryUsesTwoColumnEditorialSpread() throws {
        let doc = MemoryBookPlan.prepared(
            MemoryBookDocument(
                title: "Portrait Editorial",
                startDate: Self.day(0),
                endDate: Self.day(0),
                days: [
                    MemoryBookDay(
                        id: "d0",
                        dayKey: "2026-05-05",
                        date: Self.day(0),
                        photos: [
                            MemoryBookPhoto(
                                id: "portrait-1",
                                date: Self.day(0, hour: 15),
                                placeName: "Old Bridge",
                                memories: [
                                    MemoryBookMemory(
                                        text: "Late afternoon sun turned the stone warm gold while the ferry bell rang across the water.",
                                        isOwn: true,
                                        comments: [MemoryBookComment(text: "Still my favorite light of the week.", isOwn: false)]
                                    )
                                ]
                            )
                        ]
                    )
                ]
            ),
            options: MemoryBookOptions()
        )
        let input = MemoryBookLayout.Input(
            document: doc,
            strings: Self.testStrings,
            aspectRatios: ["portrait-1": 0.72],
            madeWith: "Made with Moments"
        )
        let pages = MemoryBookLayout.pages(input, measure: Self.measure)
        let dayPage = try XCTUnwrap(pages.last)
        let photo = try XCTUnwrap(dayPage.pieces.first {
            if case .photo("portrait-1", _) = $0.content { return true }
            return false
        })
        let memoryPiece = try XCTUnwrap(dayPage.pieces.first {
            if case let .text(text) = $0.content { return text.string.contains("Late afternoon sun") }
            return false
        })
        XCTAssertGreaterThan(memoryPiece.frame.x, photo.frame.maxX, "Editorial serif memory should sit in the right column beside the portrait photo")
        XCTAssertEqual(memoryPiece.frame.y, photo.frame.y, accuracy: 1.0, "Right-column text should start aligned with the portrait photo top")
        XCTAssertFalse(photo.frame.intersects(memoryPiece.frame))
    }

    func testLightDaysSharePageWithDividerAndRespectBounds() throws {
        let doc = MemoryBookPlan.prepared(
            MemoryBookDocument(
                title: "Light Days",
                startDate: Self.day(0),
                endDate: Self.day(2),
                days: [
                    MemoryBookDay(id: "d0", dayKey: "2026-05-05", date: Self.day(0), photos: [
                        MemoryBookPhoto(id: "p1", date: Self.day(0, hour: 9), memories: [MemoryBookMemory(text: "Morning coffee.", isOwn: true)]),
                        MemoryBookPhoto(id: "p2", date: Self.day(0, hour: 10), memories: [MemoryBookMemory(text: "Calm harbour.", isOwn: false)]),
                    ]),
                    MemoryBookDay(id: "d1", dayKey: "2026-05-06", date: Self.day(1), photos: [
                        MemoryBookPhoto(id: "p3", date: Self.day(1, hour: 11), memories: [MemoryBookMemory(text: "Blue shutters.", isOwn: true)]),
                        MemoryBookPhoto(id: "p4", date: Self.day(1, hour: 12), memories: [MemoryBookMemory(text: "Warm bread.", isOwn: false)]),
                    ]),
                ]
            ),
            options: MemoryBookOptions()
        )
        let input = MemoryBookLayout.Input(
            document: doc,
            strings: Self.testStrings,
            aspectRatios: ["p1": 1.5, "p2": 1.5, "p3": 1.5, "p4": 1.5],
            madeWith: "Made with Moments"
        )
        let metrics = MemoryBookLayoutMetrics.a4
        let pages = MemoryBookLayout.pages(input, metrics: metrics, measure: Self.measure)
        // Cover + 1 shared page for the two light days = 2 pages instead of 3.
        XCTAssertEqual(pages.count, 2, "Two light days should share a page instead of forcing a blank break")
        let sharedPage = pages[1]
        XCTAssertTrue(sharedPage.text.contains("Day 1"))
        XCTAssertTrue(sharedPage.text.contains("Day 2"))
        let dividerIndex = try XCTUnwrap(sharedPage.pieces.firstIndex {
            if case .divider = $0.content { return true }
            return false
        })
        XCTAssertGreaterThan(dividerIndex, 0, "Divider must only separate shared days, never appear at the top of a page")

        let content = MemoryBookRect(x: metrics.margin, y: metrics.margin, width: metrics.contentWidth, height: metrics.contentHeight)
        for page in pages {
            for (i, piece) in page.pieces.enumerated() {
                XCTAssertTrue(content.contains(piece.frame))
                for other in page.pieces[(i + 1)...] {
                    XCTAssertFalse(piece.frame.intersects(other.frame))
                }
            }
        }
    }

    func testMultiStopRouteMapFrontispieceMirrorGutterAndVectorPDF() async throws {
        let singleStop = [TripRouteStop(name: "Harbour", latitude: 10.0, longitude: 20.0)]
        XCTAssertFalse(MemoryBookCollector.hasDistinctRoute(singleStop))
        let sameCoordStops = [
            TripRouteStop(name: "Harbour", latitude: 10.0, longitude: 20.0),
            TripRouteStop(name: "Harbour Pier", latitude: 10.0001, longitude: 20.0001),
        ]
        XCTAssertFalse(MemoryBookCollector.hasDistinctRoute(sameCoordStops))
        let multiStops = [
            TripRouteStop(name: "Harbour Bay", latitude: 0.001, longitude: 0.001),
            TripRouteStop(name: "Pine Ridge", latitude: 2.5, longitude: 3.2),
        ]
        XCTAssertTrue(MemoryBookCollector.hasDistinctRoute(multiStops))

        let photoURL = try writeSyntheticPhoto(named: "route-photo.jpg", width: 1200, height: 800)
        let source = MemoryBookImages.Source(
            id: "route-p1",
            original: PeopleMediaDescriptor(id: "route-p1", bookmarkData: nil, photosLocalIdentifier: nil),
            sharedPreview: photoURL,
            thumbnail: ThumbnailSource(id: "route-p1"),
            aspectRatio: 1.5
        )
        let doc = MemoryBookPlan.prepared(
            MemoryBookDocument(
                title: "Two Stops",
                startDate: Self.day(0),
                endDate: Self.day(0),
                placeNames: ["Harbour Bay", "Pine Ridge"],
                chapterMemories: [MemoryBookNote(text: "Packing light for the ridge.", isOwn: true)],
                days: [
                    MemoryBookDay(id: "d0", dayKey: "2026-05-05", date: Self.day(0), photos: [
                        MemoryBookPhoto(id: "route-p1", date: Self.day(0, hour: 10), placeName: "Harbour Bay", memories: [
                            MemoryBookMemory(text: "First morning by the bay.", isOwn: true)
                        ])
                    ])
                ]
            ),
            options: MemoryBookOptions()
        )
        let plan = ChapterBookPlan(
            doc, sources: ["route-p1": source], facts: ChapterBookFacts(), strings: Self.testStrings, coverPhotoID: "route-p1",
            photoTimeZoneOffsets: [:], includesRouteMap: true, pageSize: .a4
        )
        let layoutPages = plan.pages
        // The cover; the map and the chapter's memory together; then Day 1: its words on the left, its photo on the right.
        XCTAssertEqual(layoutPages.count, 5)
        XCTAssertTrue(layoutPages[2].text.contains("Packing light for the ridge."))
        XCTAssertTrue(layoutPages[3].text.contains("Day 1") && layoutPages[3].text.contains("First morning by the bay."))
        XCTAssertTrue(layoutPages[1].pieces.contains {
            if case .routeMap = $0.content { return true }
            return false
        })
        XCTAssertGreaterThan(layoutPages[0].contentX, layoutPages[1].contentX, "Odd/even pages should mirror inner binding gutter")
        XCTAssertEqual(layoutPages[0].contentX, layoutPages[2].contentX, accuracy: 0.01)

        let destination = folder.appending(path: "TwoStops.pdf")
        _ = try await MemoryBookExporter.export(
            doc,
            sources: ["route-p1": source],
            format: .pdf,
            strings: Self.testStrings,
            to: destination,
            coverPhotoID: "route-p1",
            routeStops: multiStops,
            progress: { _ in }
        )
        let pdf = try XCTUnwrap(PDFDocument(url: destination))
        XCTAssertEqual(pdf.pageCount, 5)
        let text = try XCTUnwrap(pdf.string)
        XCTAssertTrue(text.contains("Harbour Bay"))
        XCTAssertTrue(text.contains("Pine Ridge"))
        XCTAssertFalse(text.contains("0.001"), "Vector route map must never emit raw coordinates as PDF text")
        XCTAssertFalse(text.contains("3.2"), "Vector route map must never emit raw coordinates as PDF text")
    }

    // MARK: - A-03 Burst Collapsing in MemoryBookCollector

    @MainActor
    func testBurstStacksCollapseToBestShotWhilePreservingMemoriesAndFavorites() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let t0 = Self.day(0, hour: 10)
        let burstAHash = "0000000000000001"
        let burstBHash = "ffffffffffffffff"
        let burstCHash = "0f0f0f0f0f0f0f0f"

        let a1 = MediaItem(id: "a1", captureDate: t0, width: 1200, height: 800, localDayKey: "2026-05-05")
        let a2 = MediaItem(id: "a2", captureDate: t0.addingTimeInterval(1), width: 1200, height: 800, localDayKey: "2026-05-05")
        let a3 = MediaItem(id: "a3", captureDate: t0.addingTimeInterval(2), width: 1200, height: 800, localDayKey: "2026-05-05")
        a1.perceptualHash = burstAHash; a2.perceptualHash = burstAHash; a3.perceptualHash = burstAHash

        let t1 = t0.addingTimeInterval(600)
        let b1 = MediaItem(id: "b1", captureDate: t1, width: 1200, height: 800, localDayKey: "2026-05-05")
        let b2 = MediaItem(id: "b2", captureDate: t1.addingTimeInterval(1), width: 1200, height: 800, localDayKey: "2026-05-05")
        let b3 = MediaItem(id: "b3", captureDate: t1.addingTimeInterval(2), width: 1200, height: 800, localDayKey: "2026-05-05")
        b1.perceptualHash = burstBHash; b2.perceptualHash = burstBHash; b3.perceptualHash = burstBHash

        let t2 = t0.addingTimeInterval(1200)
        let c1 = MediaItem(id: "c1", captureDate: t2, width: 1200, height: 800, localDayKey: "2026-05-05")
        let c2 = MediaItem(id: "c2", captureDate: t2.addingTimeInterval(1), width: 1200, height: 800, localDayKey: "2026-05-05")
        let c3 = MediaItem(id: "c3", captureDate: t2.addingTimeInterval(2), width: 1200, height: 800, localDayKey: "2026-05-05")
        c1.perceptualHash = burstCHash; c2.perceptualHash = burstCHash; c3.perceptualHash = burstCHash

        for item in [a1, a2, a3, b1, b2, b3, c1, c2, c3] { context.insert(item) }
        context.insert(Memory(text: "Keep this exact frame.", author: .me, authorAccountID: MomentsAccount.localID, createdAt: t1, mediaItem: b3))
        context.insert(Favorite(accountID: "synthetic-partner", isFavorite: true, mediaItem: c2))
        try context.save()

        let snapshots = [a1, a2, a3, b1, b2, b3, c1, c2, c3].map { TimelineItemSnapshot(item: $0) }
        let trip = TimelineTrip(
            id: "trip-burst",
            name: "Burst Walk",
            days: [
                TimelineDay(
                    id: "day-1",
                    date: t0,
                    events: [
                        .place(TimelinePlace(id: "p1", date: t0, name: "Promenade", cityName: nil, items: snapshots))
                    ],
                    memoryKey: "2026-05-05"
                )
            ],
            startDate: t0,
            plannedEndDate: t2
        )
        let analysis: [String: PhotoStackAnalysis] = [
            "a1": PhotoStackAnalysis(featurePrint: nil, quality: StackQuality(sharpness: 100)),
            "a2": PhotoStackAnalysis(featurePrint: nil, quality: StackQuality(sharpness: 500)),
            "a3": PhotoStackAnalysis(featurePrint: nil, quality: StackQuality(sharpness: 120)),
            "b1": PhotoStackAnalysis(featurePrint: nil, quality: StackQuality(sharpness: 500)),
            "b2": PhotoStackAnalysis(featurePrint: nil, quality: StackQuality(sharpness: 100)),
            "b3": PhotoStackAnalysis(featurePrint: nil, quality: StackQuality(sharpness: 80)),
        ]
        let collected = try MemoryBookCollector.book(
            trip,
            title: "Burst Walk",
            startDate: t0,
            endDate: t2,
            container: container,
            collapseBursts: true,
            stackAnalysis: analysis
        )
        XCTAssertEqual(
            collected.document.photos.map(\.id),
            ["a2", "b3", "c2"],
            "Burst A picks sharpest representative a2; Burst B preserves written memory frame b3; Burst C preserves partner favorite c2"
        )
        XCTAssertEqual(collected.sources.count, 9, "Sources remain populated for cover resolution")
    }

    // MARK: - A-17 Single-Author Export, PersonRelation Prefill & Archive Parity

    @MainActor
    func testSingleAuthorStringsPrefillAndArchivePhotoNoteAndLongSpanParity() throws {
        let soloStrings = MemoryBookExporter.strings(myName: "Robin", partnerName: "", hasPartnerWriting: false)
        XCTAssertEqual(soloStrings.memoriesOf, "Robin")
        let pairStrings = MemoryBookExporter.strings(myName: "Robin", partnerName: "Kai", hasPartnerWriting: false)
        XCTAssertTrue(pairStrings.memoriesOf.contains("Robin"))
        XCTAssertTrue(pairStrings.memoriesOf.contains("Kai"))

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext

        let mePerson = Person(id: "person-me", name: "Maple")
        let partnerPerson = Person(id: "person-partner", name: "Lina")
        context.insert(mePerson)
        context.insert(partnerPerson)

        let start = Self.day(0)
        let end = Self.day(600)
        let longTrip = Trip(id: "long-stay", name: "Two Years", startDate: start, endDate: end)
        context.insert(longTrip)

        let rawOnlyPhoto = MediaItem(id: "raw-note-photo", captureDate: Self.day(500), tripID: longTrip.id, localDayKey: "2027-09-17")
        let mixedPhoto = MediaItem(id: "mixed-note-photo", captureDate: Self.day(501), tripID: longTrip.id, localDayKey: "2027-09-18")
        context.insert(rawOnlyPhoto)
        context.insert(mixedPhoto)

        context.insert(PhotoNote(mediaID: rawOnlyPhoto.id, authorAccountID: MomentsAccount.localID, text: "Unorganized raw note from day 500", createdAt: Self.day(500), status: .waiting))
        context.insert(Memory(text: "Polished memory text", author: .me, authorAccountID: MomentsAccount.localID, createdAt: Self.day(501), mediaItem: mixedPhoto))
        context.insert(PhotoNote(mediaID: mixedPhoto.id, authorAccountID: MomentsAccount.localID, text: "Polished memory text", createdAt: Self.day(501), status: .done))
        context.insert(PhotoNote(mediaID: mixedPhoto.id, authorAccountID: MomentsAccount.localID, text: "Extra failed draft detail", createdAt: Self.day(501, hour: 12), status: .failed))
        try context.save()

        let relations = PersonRelations(stored: [
            mePerson.id: PersonRelation.kind(.me).storedValue,
            partnerPerson.id: PersonRelation.kind(.partner).storedValue,
        ])
        let resolvedBoth = MemoryBookCollector.resolvedAuthorNames(myName: "", partnerName: "", container: container, relations: relations)
        XCTAssertEqual(resolvedBoth.myName, "Maple")
        XCTAssertEqual(resolvedBoth.partnerName, "Lina")

        let keptTyped = MemoryBookCollector.resolvedAuthorNames(myName: "Custom", partnerName: "", container: container, relations: relations)
        XCTAssertEqual(keptTyped.myName, "Custom")
        XCTAssertEqual(keptTyped.partnerName, "Lina")

        let keys = MemoryBookCollector.dayKeys(from: start, to: end)
        XCTAssertEqual(keys.count, 601, "400-day cap must be removed for long chapters")

        let archive = try MemoryBookCollector.archive(container: container)
        let byID = Dictionary(uniqueKeysWithValues: archive.photos.map { ($0.photo.id, $0.photo) })
        XCTAssertEqual(byID["raw-note-photo"]?.memories.map(\.text), ["Unorganized raw note from day 500"])
        XCTAssertEqual(
            byID["mixed-note-photo"]?.memories.map(\.text),
            ["Polished memory text", "Extra failed draft detail"],
            "Duplicate PhotoNote already in Memory should not double-export, while distinct raw PhotoNote is preserved"
        )
        let longChapter = try XCTUnwrap(archive.chapters.first { $0.id == longTrip.id })
        XCTAssertEqual(longChapter.dayKeys.count, 601)
    }

    // MARK: - C-27 Unreadable Local Photo Stand-in Guard

    @MainActor
    func testUnreadableLocalBookmarkReturnsNilWhileDemoFixtureStillRenders() async throws {
        let cacheFolder = folder.appending(path: "thumbs", directoryHint: .isDirectory)
        let cache = ThumbnailCache(directory: cacheFolder, photos: nil)

        let unreadableFolderPhoto = ThumbnailSource(id: "missing-bookmark-1", bookmark: Data([0x01, 0x02, 0x03]))
        let localResult = await cache.image(for: unreadableFolderPhoto, width: 120, height: 90)
        XCTAssertNil(localResult, "Unreadable local real photos must return nil instead of a synthetic pastel stand-in")
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: cacheFolder.path)) ?? [], [])

        let demoPhoto = ThumbnailSource(id: "synthetic-demo-1")
        let demoResult = await cache.image(for: demoPhoto, width: 120, height: 90)
        XCTAssertNotNil(demoResult, "Synthetic demo fixtures with hasOriginal == false should still render")
    }

    // MARK: - Helpers

    private func writeSyntheticPhoto(named name: String, width: Int, height: Int) throws -> URL {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(srgbRed: 0.72, green: 0.56, blue: 0.44, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let url = folder.appending(path: name)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }
}
