import CoreGraphics
import ImageIO
import MomentsCore
import PDFKit
import SwiftData
import UniformTypeIdentifiers
import XCTest
@testable import Moments

/// Verifies Batch 5 PR R3 year memory book PDF planning, layout bounds, German localization,
/// page counts, metadata stripping, and cancellation using synthetic data in a temp folder.
final class YearRecapPDFTests: XCTestCase {
    private var folder: URL!
    private var utcCalendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return c
    }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "YearRecapPDFTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func fixedDate(_ year: Int, _ month: Int, _ day: Int, hour: Int = 10) -> Date {
        utcCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func makeData(
        year: Int = 2026,
        moments: [RecapMomentInput],
        photosByID: [String: MemoryBookPhoto],
        sources: [String: MemoryBookImages.Source],
        couple: RecapCouplePeople = RecapCouplePeople(mePersonID: "me", partnerPersonID: "partner"),
        routeStops: [TripRouteStop] = [],
        myName: String = "Robin",
        partnerName: String = "Kai"
    ) throws -> YearRecapPDFData {
        let recap = try XCTUnwrap(YearRecapBuilder.build(year: year, from: moments, couple: couple, calendar: utcCalendar))
        let collections = SmartCollectionsBuilder.buildAll(from: moments, couple: couple, year: year, calendar: utcCalendar)
        return YearRecapPDFData(
            year: year, recap: recap, moments: moments, collections: collections,
            photosByID: photosByID, sources: sources, photoTimeZoneOffsets: [:],
            routeStops: routeStops, myName: myName, partnerName: partnerName
        )
    }

    private func syntheticSource(id: String, url: URL? = nil, ratio: Double = 4.0 / 3.0) -> MemoryBookImages.Source {
        MemoryBookImages.Source(
            id: id,
            original: PeopleMediaDescriptor(id: id, bookmarkData: nil, photosLocalIdentifier: nil),
            sharedPreview: url,
            thumbnail: ThumbnailSource(id: id),
            aspectRatio: ratio
        )
    }

    func testPagePlanSkipsEmptyMonthsAndRespectsScopePartnerAndFootprintsToggles() throws {
        let feb = fixedDate(2026, 2, 14)
        let oct = fixedDate(2026, 10, 18)
        let m1 = RecapMomentInput(
            id: "feb-1", captureDate: feb, localDayKey: "2026-02-14",
            isOwnFavorite: true, isPartnerFavorite: true, hasOwnMemory: true, hasPartnerMemory: true,
            ownReplyCount: 1, featuredMemoryText: "Snow along the canal.",
            countryKey: "JP", cityName: "Sapporo", personIDs: ["me", "partner"]
        )
        let m2 = RecapMomentInput(
            id: "oct-1", captureDate: oct, localDayKey: "2026-10-18",
            hasPartnerMemory: true, featuredMemoryText: "Ginkgo leaves by the river.",
            countryKey: "JP", cityName: "Kyoto", personIDs: ["partner"]
        )
        let photos: [String: MemoryBookPhoto] = [
            "feb-1": MemoryBookPhoto(id: "feb-1", date: feb, placeName: "Sapporo", memories: [
                MemoryBookMemory(text: "Snow along the canal.", isOwn: true, comments: [
                    MemoryBookComment(text: "Warm cocoa after.", isOwn: false)
                ]),
                MemoryBookMemory(text: "Coldest mittens ever.", isOwn: false),
            ]),
            "oct-1": MemoryBookPhoto(id: "oct-1", date: oct, placeName: "Kyoto", memories: [
                MemoryBookMemory(text: "Ginkgo leaves by the river.", isOwn: false)
            ]),
        ]
        let sources = ["feb-1": syntheticSource(id: "feb-1"), "oct-1": syntheticSource(id: "oct-1")]
        let stops = [
            TripRouteStop(name: "Sapporo", latitude: 0.1, longitude: 0.1),
            TripRouteStop(name: "Kyoto", latitude: 2.2, longitude: 3.3),
        ]
        let data = try makeData(moments: [m1, m2], photosByID: photos, sources: sources, routeStops: stops)

        var onlyMonths = YearRecapPDFOptions()
        onlyMonths.scope = .monthlyOnly
        let monthPlan = MemoryBookPDF.yearRecapPlan(data: data, options: onlyMonths, locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        // Only Feb and Oct exist — the 10 empty months must produce no sections.
        XCTAssertEqual(monthPlan.document.days.map(\.id), ["month-2026-2", "month-2026-10"])
        XCTAssertTrue(monthPlan.pages.contains { page in page.pieces.contains { if case .routeMap = $0.content { return true }; return false } })
        assertPagesWithinBounds(monthPlan.pages, metrics: monthPlan.metrics)

        // Turning off footprints summary removes both chapterMemories and route map.
        var noFootprints = onlyMonths
        noFootprints.includesFootprintsSummary = false
        let noFootprintsPlan = MemoryBookPDF.yearRecapPlan(data: data, options: noFootprints, locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        XCTAssertTrue(noFootprintsPlan.document.chapterMemories.isEmpty)
        XCTAssertFalse(noFootprintsPlan.pages.contains { page in page.pieces.contains { if case .routeMap = $0.content { return true }; return false } })
        XCTAssertLessThan(noFootprintsPlan.pageCount, monthPlan.pageCount)

        // Turning off partner writing removes partner memories and partner comments.
        var ownOnly = onlyMonths
        ownOnly.includesPartnerWriting = false
        let ownPlan = MemoryBookPDF.yearRecapPlan(data: data, options: ownOnly, locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        let joinedText = ownPlan.pages.map(\.text).joined(separator: "\n")
        XCTAssertTrue(joinedText.contains("Snow along the canal."))
        XCTAssertFalse(joinedText.contains("Coldest mittens ever."))
        XCTAssertFalse(joinedText.contains("Warm cocoa after."))
        XCTAssertFalse(joinedText.contains("Ginkgo leaves by the river."))
    }

    func testPagePlanHandlesManyPhotosAcrossAllMonthsAndPageSizes() throws {
        var moments: [RecapMomentInput] = []
        var photos: [String: MemoryBookPhoto] = [:]
        var sources: [String: MemoryBookImages.Source] = [:]

        for month in 1...12 {
            for day in 1...10 {
                let id = "y26-m\(month)-d\(day)"
                let date = fixedDate(2026, month, day)
                let dayKey = String(format: "2026-%02d-%02d", month, day)
                let hasMem = day <= 6
                let isBoth = day == 1
                let story = "Month \(month) day \(day): we walked past the harbour market and stayed until dusk watching the ferries cross."
                let m = RecapMomentInput(
                    id: id, captureDate: date, localDayKey: dayKey,
                    isOwnFavorite: day <= 2, isPartnerFavorite: day == 1,
                    hasOwnMemory: hasMem, hasPartnerMemory: day == 1,
                    featuredMemoryText: hasMem ? story : nil,
                    countryKey: "DE", cityName: "City\(month)",
                    personIDs: isBoth ? ["me", "partner"] : ["me"],
                    isPortrait: day.isMultiple(of: 3)
                )
                moments.append(m)
                photos[id] = MemoryBookPhoto(
                    id: id, date: date, placeName: "City\(month)",
                    memories: hasMem ? [MemoryBookMemory(text: story, isOwn: true)] : []
                )
                sources[id] = syntheticSource(id: id, ratio: day.isMultiple(of: 3) ? 0.75 : 1.5)
            }
        }
        let data = try makeData(moments: moments, photosByID: photos, sources: sources)

        // Default monthly + collections caps each month at 4 and each collection at 6.
        let curatedA5 = MemoryBookPDF.yearRecapPlan(data: data, options: YearRecapPDFOptions(), locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        let monthSections = curatedA5.document.days.filter { $0.id.hasPrefix("month-") }
        XCTAssertEqual(monthSections.count, 12)
        XCTAssertTrue(monthSections.allSatisfy { $0.photos.count <= YearRecapPDFPolicy.default.maxPhotosPerMonth })
        XCTAssertGreaterThan(curatedA5.pageCount, 12)
        assertPagesWithinBounds(curatedA5.pages, metrics: curatedA5.metrics)

        // All photos with memories includes all 72 remembered photos across all 12 months.
        var allMem = YearRecapPDFOptions()
        allMem.scope = .allWithMemories
        let allMemA5 = MemoryBookPDF.yearRecapPlan(data: data, options: allMem, locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        XCTAssertEqual(allMemA5.document.photos.count, 72)
        XCTAssertGreaterThan(allMemA5.pageCount, curatedA5.pageCount)
        assertPagesWithinBounds(allMemA5.pages, metrics: allMemA5.metrics)

        // Larger A4 pages fit more per page than A5 for the same content.
        var allMemA4 = allMem
        allMemA4.pageSize = .a4
        let planA4 = MemoryBookPDF.yearRecapPlan(data: data, options: allMemA4, locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        XCTAssertLessThan(planA4.pageCount, allMemA5.pageCount)
        assertPagesWithinBounds(planA4.pages, metrics: planA4.metrics)
    }

    func testPagePlanWrapsLongMemoriesInGermanOnA5WithoutOverlap() throws {
        let oct = fixedDate(2026, 10, 12)
        let paragraph = String(repeating: "Wir gingen langsam am Fluss entlang und sprachen über unsere nächsten Reisen durch die Alpen. ", count: 14)
        let longMemory = [paragraph, paragraph, paragraph].joined(separator: "\n\n")
        let m = RecapMomentInput(
            id: "de-long", captureDate: oct, localDayKey: "2026-10-12",
            isOwnFavorite: true, isPartnerFavorite: true,
            hasOwnMemory: true, hasPartnerMemory: true, ownReplyCount: 1,
            featuredMemoryText: paragraph, countryKey: "DE", cityName: "Garmisch-Partenkirchen",
            personIDs: ["me", "partner"]
        )
        let photo = MemoryBookPhoto(id: "de-long", date: oct, placeName: "Garmisch-Partenkirchen", memories: [
            MemoryBookMemory(text: longMemory, isOwn: true, comments: [
                MemoryBookComment(text: "Ein unvergesslicher Herbsttag in den Bergen.", isOwn: false)
            ]),
            MemoryBookMemory(text: paragraph, isOwn: false),
        ])
        let data = try makeData(moments: [m], photosByID: ["de-long": photo], sources: ["de-long": syntheticSource(id: "de-long", ratio: 0.72)])

        let dePlan = MemoryBookPDF.yearRecapPlan(data: data, options: YearRecapPDFOptions(), locale: Locale(identifier: "de_DE"), calendar: utcCalendar)
        XCTAssertEqual(dePlan.title, "Unser 2026")
        let text = dePlan.pages.map(\.text).joined(separator: "\n")
        XCTAssertTrue(text.contains("Jahres-Spuren"), "Expected German footprints heading")
        XCTAssertTrue(text.contains("Oktober · Garmisch-Partenkirchen"), "Expected German month + city heading")
        XCTAssertTrue(text.contains("Wir zwei"), "Expected German smart collection heading")
        XCTAssertTrue(text.contains("Ein unvergesslicher Herbsttag in den Bergen."))
        XCTAssertGreaterThanOrEqual(dePlan.pageCount, 4, "Long multi-paragraph German memories should paginate cleanly across multiple A5 pages")
        assertPagesWithinBounds(dePlan.pages, metrics: dePlan.metrics)
    }

    func testExportYearRecapWritesValidPDFWithExpectedPageCountNoMetadataAndCleanCancel() async throws {
        let p1URL = try writeSyntheticPhoto(named: "IMG_SYNTH_YEAR_1.jpg", width: 1600, height: 1200)
        let p2URL = try writeSyntheticPhoto(named: "IMG_SYNTH_YEAR_2.jpg", width: 1200, height: 1600)
        let d1 = fixedDate(2026, 4, 5)
        let d2 = fixedDate(2026, 9, 20)
        let moments = [
            RecapMomentInput(id: "p1", captureDate: d1, localDayKey: "2026-04-05", hasOwnMemory: true, countryKey: "JP", cityName: "Nara"),
            RecapMomentInput(id: "p2", captureDate: d2, localDayKey: "2026-09-20", hasPartnerMemory: true, countryKey: "JP", cityName: "Osaka"),
        ]
        let photos: [String: MemoryBookPhoto] = [
            "p1": MemoryBookPhoto(id: "p1", date: d1, placeName: "Nara", memories: [MemoryBookMemory(text: "Deer by the lantern path.", isOwn: true)]),
            "p2": MemoryBookPhoto(id: "p2", date: d2, placeName: "Osaka", memories: [MemoryBookMemory(text: "Late night ramen in the rain.", isOwn: false)]),
        ]
        let sources = [
            "p1": syntheticSource(id: "p1", url: p1URL, ratio: 4.0 / 3.0),
            "p2": syntheticSource(id: "p2", url: p2URL, ratio: 3.0 / 4.0),
        ]
        let data = try makeData(moments: moments, photosByID: photos, sources: sources)

        // Verify A5 export page count, page dimensions, text, and zero metadata/EXIF.
        let a5Plan = MemoryBookPDF.yearRecapPlan(data: data, options: YearRecapPDFOptions(), locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        let a5URL = folder.appending(path: "Our 2026 A5.pdf")
        let progressLock = NSLock()
        var reportedDone: [Int] = []
        let result = try await MemoryBookPDF.exportYearRecap(a5Plan, sources: sources, to: a5URL, coverFocus: CoverFocus(x: 0.5, y: 0.5)) { p in
            progressLock.withLock { reportedDone.append(p.done) }
        }
        XCTAssertEqual(result.url, a5URL)
        XCTAssertEqual(result.thumbnailsUsed, 0)
        XCTAssertEqual(reportedDone.last, a5Plan.pageCount)

        let pdf = try XCTUnwrap(PDFDocument(url: a5URL))
        XCTAssertEqual(pdf.pageCount, a5Plan.pageCount)
        let mediaBox = try XCTUnwrap(pdf.page(at: 0)).bounds(for: .mediaBox)
        XCTAssertEqual(mediaBox.width, MemoryBookPageSize.a5.metrics.pageWidth, accuracy: 0.5)
        XCTAssertEqual(mediaBox.height, MemoryBookPageSize.a5.metrics.pageHeight, accuracy: 0.5)

        let pdfText = try XCTUnwrap(pdf.string).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(pdfText.contains("Our 2026"))
        XCTAssertTrue(pdfText.contains("Deer by the lantern path."))
        XCTAssertTrue(pdfText.contains("Late night ramen in the rain."))
        XCTAssertFalse(pdfText.contains("IMG_SYNTH_YEAR_1.jpg"))

        let rawPDF = try Data(contentsOf: a5URL)
        XCTAssertNil(rawPDF.range(of: Data("SyntheticSecretCam".utf8)))
        XCTAssertNil(rawPDF.range(of: Data("IMG_SYNTH_YEAR_1.jpg".utf8)))

        // Cancelling before completion throws CancellationError and leaves no partial file behind.
        let cancelURL = folder.appending(path: "Cancelled.pdf")
        let task = Task {
            try await MemoryBookPDF.exportYearRecap(a5Plan, sources: sources, to: cancelURL, coverFocus: CoverFocus(x: 0.5, y: 0.5)) { _ in }
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cancelURL.path))
    }

    @MainActor
    func testCollectYearDataFiltersToRequestedYear() async throws {
        let container = try ModelContainer(
            for: MediaItem.self, Memory.self, Comment.self, Favorite.self, Place.self, Trip.self, Person.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let city = Place(id: "c1", name: "Otaru", kind: .city, latitude: 0.2, longitude: 0.3)
        let item2026 = MediaItem(id: "in-2026", captureDate: fixedDate(2026, 1, 10), latitude: 0.2, longitude: 0.3, width: 1200, height: 900, place: city, localDayKey: "2026-01-10")
        let item2025 = MediaItem(id: "in-2025", captureDate: fixedDate(2025, 11, 5), width: 1200, height: 900, localDayKey: "2025-11-05")
        let mem = Memory(id: "m1", text: "Lanterns in the snow.", author: .me, createdAt: fixedDate(2026, 1, 10), mediaItem: item2026)
        context.insert(city); context.insert(item2026); context.insert(item2025); context.insert(mem)
        try context.save()

        let data = await YearRecapPDFModel.collectYearData(year: 2026, container: container, myName: "Robin", partnerName: "Kai", calendar: utcCalendar)
        let unwrapped = try XCTUnwrap(data)
        XCTAssertEqual(unwrapped.year, 2026)
        XCTAssertEqual(Set(unwrapped.photosByID.keys), ["in-2026"])
        let plan = MemoryBookPDF.yearRecapPlan(data: unwrapped, locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        XCTAssertGreaterThanOrEqual(plan.pageCount, 2)
    }

    @MainActor
    func testModelOptionsRaceDuringYearLoadNeverLeaksPartnerWritingAndAllowsReExport() async throws {
        let pURL = try writeSyntheticPhoto(named: "race-photo.jpg", width: 1200, height: 900)
        let d2026 = fixedDate(2026, 6, 15, hour: 14)
        let m2026 = RecapMomentInput(
            id: "r1", captureDate: d2026, localDayKey: "2026-06-15",
            hasOwnMemory: true, hasPartnerMemory: true, ownReplyCount: 1, partnerReplyCount: 1,
            featuredMemoryText: "Own sunrise note.", countryKey: "JP", cityName: "Kyoto"
        )
        let photo2026 = MemoryBookPhoto(id: "r1", date: d2026, placeName: "Kyoto", memories: [
            MemoryBookMemory(text: "Own sunrise note.", isOwn: true, comments: [
                MemoryBookComment(text: "Partner secret reply.", isOwn: false)
            ]),
            MemoryBookMemory(text: "Partner secret memory.", isOwn: false),
        ])
        let data2026 = try makeData(year: 2026, moments: [m2026], photosByID: ["r1": photo2026], sources: ["r1": syntheticSource(id: "r1", url: pURL)])

        let d2025 = fixedDate(2025, 3, 10, hour: 12)
        let m2025 = RecapMomentInput(id: "r25", captureDate: d2025, localDayKey: "2025-03-10", hasOwnMemory: true, cityName: "Nara")
        let photo2025 = MemoryBookPhoto(id: "r25", date: d2025, placeName: "Nara", memories: [MemoryBookMemory(text: "Old year note.", isOwn: true)])
        let data2025 = try makeData(year: 2025, moments: [m2025], photosByID: ["r25": photo2025], sources: ["r25": syntheticSource(id: "r25", url: pURL)])

        let model = YearRecapPDFModel()
        let en = Locale(identifier: "en_US")
        let initialOptions = YearRecapPDFOptions(scope: .monthlyOnly, includesPartnerWriting: true, includesFootprintsSummary: true, pageSize: .a5)

        // Pause year 2026 load mid-flight while toggling partner writing OFF.
        var resume2026: CheckedContinuation<YearRecapPDFData?, Never>?
        let load2026Task = Task { @MainActor in
            await model.load(year: 2026, options: initialOptions, locale: en) {
                await withCheckedContinuation { continuation in
                    Task { @MainActor in resume2026 = continuation }
                }
            }
        }
        while resume2026 == nil { await Task.yield() }
        XCTAssertFalse(model.canExport, "Export must be disabled while year data is loading")

        var partnerOff = initialOptions
        partnerOff.includesPartnerWriting = false
        model.updateOptions(partnerOff, locale: en)
        resume2026?.resume(returning: data2026)
        await load2026Task.value
        await model.waitForCurrentTasksForTesting()

        XCTAssertTrue(model.canExport)
        XCTAssertEqual(model.plannedOptions, partnerOff, "Loaded year must plan using latest options, not stale pre-await options")

        let outURL = folder.appending(path: "RaceSafe.pdf")
        model.export(to: outURL, revealInFinder: false)
        await model.waitForCurrentTasksForTesting()
        guard case let .saved(savedURL, _) = model.phase else {
            return XCTFail("Expected .saved phase, got \(model.phase)")
        }
        XCTAssertEqual(savedURL, outURL)
        let exportedText = try XCTUnwrap(PDFDocument(url: outURL)?.string)
        XCTAssertTrue(exportedText.contains("Own sunrise note."))
        XCTAssertFalse(exportedText.contains("Partner secret memory."), "Partner memory must never leak when toggle is OFF")
        XCTAssertFalse(exportedText.contains("Partner secret reply."), "Partner reply must never leak when toggle is OFF")

        // Changing options after .saved resets phase back to .ready so user can re-export (e.g. A5 -> A4).
        var a4Options = partnerOff
        a4Options.pageSize = .a4
        model.updateOptions(a4Options, locale: en)
        XCTAssertEqual(model.phase, .ready, "Changing options after .saved must restore ready footer for re-export")
        await model.waitForCurrentTasksForTesting()
        XCTAssertTrue(model.canExport)
        XCTAssertEqual(model.plannedOptions?.pageSize, .a4)

        // Switching year clears stale plan and disables export while new year loads.
        var resume2025: CheckedContinuation<YearRecapPDFData?, Never>?
        let load2025Task = Task { @MainActor in
            await model.load(year: 2025, options: a4Options, locale: en) {
                await withCheckedContinuation { continuation in
                    Task { @MainActor in resume2025 = continuation }
                }
            }
        }
        while resume2025 == nil { await Task.yield() }
        XCTAssertNil(model.plan, "Switching year must clear previous year's plan immediately")
        XCTAssertFalse(model.canExport, "Must not allow exporting stale 2026 plan while 2025 is loading")
        resume2025?.resume(returning: data2025)
        await load2025Task.value
        await model.waitForCurrentTasksForTesting()
        XCTAssertEqual(model.plannedYear, 2025)
        XCTAssertTrue(model.canExport)
    }

    func testYearRecapPhotoCaptionsIncludeMonthDayAndRespectLocale() throws {
        let oct = fixedDate(2026, 10, 18, hour: 10)
        let m1 = RecapMomentInput(
            id: "cap-1", captureDate: oct, localDayKey: "2026-10-18",
            isOwnFavorite: true, isPartnerFavorite: true, hasOwnMemory: true,
            featuredMemoryText: "River walk.", countryKey: "JP", cityName: "Kyoto",
            personIDs: ["me", "partner"]
        )
        let photo = MemoryBookPhoto(id: "cap-1", date: oct, placeName: "Kyoto", memories: [
            MemoryBookMemory(text: "River walk.", isOwn: true)
        ])
        let data = try makeData(moments: [m1], photosByID: ["cap-1": photo], sources: ["cap-1": syntheticSource(id: "cap-1")])

        let enPlan = MemoryBookPDF.yearRecapPlan(data: data, options: YearRecapPDFOptions(), locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        let enText = enPlan.pages.map(\.text).joined(separator: "\n")
        XCTAssertTrue(enText.contains("Oct 18"), "English caption should include month and day: \(enText)")
        XCTAssertTrue(enText.contains("Memories of Robin and Kai"), "English cover should localize names line")

        let dePlan = MemoryBookPDF.yearRecapPlan(data: data, options: YearRecapPDFOptions(), locale: Locale(identifier: "de_DE"), calendar: utcCalendar)
        let deText = dePlan.pages.map(\.text).joined(separator: "\n")
        XCTAssertTrue(deText.contains("Okt") && deText.contains("18"), "German caption should include localized month and day: \(deText)")
        XCTAssertTrue(deText.contains("Erinnerungen von Robin und Kai"), "German cover should localize names line")

        let zhPlan = MemoryBookPDF.yearRecapPlan(data: data, options: YearRecapPDFOptions(), locale: Locale(identifier: "zh-Hans"), calendar: utcCalendar)
        let zhText = zhPlan.pages.map(\.text).joined(separator: "\n")
        XCTAssertTrue(zhText.contains("10月18日"), "Chinese caption should include month and day: \(zhText)")
        XCTAssertTrue(zhText.contains("Robin和Kai的回忆"), "Chinese cover should localize names line")

        // Fallback caption when date and place are absent respects locale.
        XCTAssertEqual(MemoryBookPDF.formattedYearBookPhotoCaption(date: nil, timeZone: utcCalendar.timeZone, placeName: nil, locale: Locale(identifier: "de_DE")), "Foto")
        XCTAssertEqual(MemoryBookPDF.formattedYearBookPhotoCaption(date: nil, timeZone: utcCalendar.timeZone, placeName: nil, locale: Locale(identifier: "zh-Hans")), "照片")
    }

    func testYearFootprintsOmitsAuthorBylineAndExcludesPartnerCountsWhenPartnerOff() throws {
        let may = fixedDate(2026, 5, 8, hour: 11)
        let m1 = RecapMomentInput(
            id: "fp-1", captureDate: may, localDayKey: "2026-05-08",
            hasOwnMemory: true, hasPartnerMemory: true, ownReplyCount: 1, partnerReplyCount: 2,
            featuredMemoryText: "Harbour breeze.", countryKey: "JP", cityName: "Nara"
        )
        let photo = MemoryBookPhoto(id: "fp-1", date: may, placeName: "Nara", memories: [
            MemoryBookMemory(text: "Harbour breeze.", isOwn: true, comments: [
                MemoryBookComment(text: "My reply.", isOwn: true),
                MemoryBookComment(text: "Partner reply 1.", isOwn: false),
                MemoryBookComment(text: "Partner reply 2.", isOwn: false),
            ]),
            MemoryBookMemory(text: "Partner memory.", isOwn: false),
        ])
        let data = try makeData(moments: [m1], photosByID: ["fp-1": photo], sources: ["fp-1": syntheticSource(id: "fp-1")])

        let withPartner = MemoryBookPDF.yearRecapPlan(data: data, options: YearRecapPDFOptions(), locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        let footprintsPageWith = try XCTUnwrap(withPartner.pages.first { $0.text.contains("Year Footprints") })
        XCTAssertFalse(footprintsPageWith.text.contains(" — Robin"), "Year Footprints must never print a spurious author byline: \(footprintsPageWith.text)")
        XCTAssertTrue(footprintsPageWith.text.contains("Memories: 2 · Replies: 3"), "With partner ON, stats should include both authors: \(footprintsPageWith.text)")

        var partnerOff = YearRecapPDFOptions()
        partnerOff.includesPartnerWriting = false
        let withoutPartner = MemoryBookPDF.yearRecapPlan(data: data, options: partnerOff, locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        let footprintsPageOff = try XCTUnwrap(withoutPartner.pages.first { $0.text.contains("Year Footprints") })
        XCTAssertFalse(footprintsPageOff.text.contains(" — Robin"), "Year Footprints must never print a spurious author byline")
        XCTAssertTrue(footprintsPageOff.text.contains("Memories: 1 · Replies: 1"), "With partner OFF, stats must count own memories and replies only: \(footprintsPageOff.text)")
    }

    // MARK: Helpers

    private func assertPagesWithinBounds(_ pages: [MemoryBookPage], metrics: MemoryBookLayoutMetrics, file: StaticString = #filePath, line: UInt = #line) {
        let bounds = MemoryBookRect(x: metrics.margin, y: metrics.margin, width: metrics.contentWidth, height: metrics.contentHeight)
        for page in pages {
            for (i, piece) in page.pieces.enumerated() {
                XCTAssertTrue(bounds.contains(piece.frame), "Piece \(piece.frame) escaped page bounds \(bounds)", file: file, line: line)
                for other in page.pieces[(i + 1)...] {
                    XCTAssertFalse(piece.frame.intersects(other.frame), "Overlapping pieces \(piece.frame) and \(other.frame)", file: file, line: line)
                }
            }
        }
    }

    private func writeSyntheticPhoto(named name: String, width: Int, height: Int) throws -> URL {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.78, green: 0.62, blue: 0.48, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(ctx.makeImage())
        let url = folder.appending(path: name)
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let props: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "SyntheticSecretCam"],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 0.001, kCGImagePropertyGPSLongitude: 0.002],
        ]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }
}
