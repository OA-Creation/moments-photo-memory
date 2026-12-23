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

    @MainActor
    func testAlbumChoicesRoundTripByYearAndRestoreAutomaticSelection() async throws {
        let container = try MomentsPersistence.makeContainer(url: folder.appending(path: "choices.store"))
        let store = LibraryDecisions()
        store.configure(container: container, importingFrom: nil)
        var edits = AnnualAlbumEdits()
        edits.set("auto", selected: false, automatic: ["auto"])
        edits.chooseCover("extra", automatic: ["auto"])
        AnnualAlbumChoices.save(edits, year: 2026, store: store)
        await store.flush()
        let reopened = LibraryDecisions()
        reopened.configure(container: container, importingFrom: nil)
        XCTAssertEqual(AnnualAlbumChoices.read(year: 2026, store: reopened), edits)
        XCTAssertEqual(AnnualAlbumChoices.read(year: 2025, store: reopened), .init())
        AnnualAlbumChoices.save(.init(), year: 2026, store: reopened)
        await reopened.flush()
        XCTAssertTrue(try ModelContext(container).fetch(FetchDescriptor<LocalDecision>()).isEmpty)
    }

    func testAlbumChoicesChangeCoverAndPagesAndIgnoreMissingPhotos() throws {
        let moments = (1...8).map { RecapMomentInput(id: "p\($0)", captureDate: fixedDate(2026, 3, $0)) }
        func data(_ items: [RecapMomentInput]) throws -> YearRecapPDFData {
            try makeData(moments: items, photosByID: Dictionary(uniqueKeysWithValues: items.map {
                ($0.id, MemoryBookPhoto(id: $0.id, date: $0.captureDate))
            }), sources: Dictionary(uniqueKeysWithValues: items.map { ($0.id, syntheticSource(id: $0.id)) }))
        }
        let original = try data(moments)
        var options = YearRecapPDFOptions()
        options.scope = .monthlyOnly
        let automatic = MemoryBookPDF.yearRecapPlan(data: original, options: options, calendar: utcCalendar)
        let removed = try XCTUnwrap(automatic.pages.first?.photoIDs.first)
        let added = try XCTUnwrap(moments.first { !automatic.automaticIDs.contains($0.id) }?.id)
        options.edits.set(removed, selected: false, automatic: automatic.automaticIDs)
        options.edits.chooseCover(added, automatic: automatic.automaticIDs)
        let edited = MemoryBookPDF.yearRecapPlan(data: original, options: options, calendar: utcCalendar)
        XCTAssertEqual(edited.pages.first?.photoIDs, [added])
        XCTAssertEqual(Set(edited.pages.flatMap(\.photoIDs)), automatic.automaticIDs.subtracting([removed]).union([added]))
        let reduced = try data(moments.filter { $0.id != added && $0.id != removed })
        let current = MemoryBookPDF.yearRecapPlan(data: reduced, options: options, calendar: utcCalendar)
        XCTAssertEqual(Set(current.pages.flatMap(\.photoIDs)), current.automaticIDs)
        XCTAssertFalse(current.automaticIDs.contains(added))
        XCTAssertFalse(current.automaticIDs.contains(removed))
    }

    func testPageEditsStayInTheirMonthAndNeverShowHiddenWords() throws {
        let moments = (1...8).map { RecapMomentInput(id: "p\($0)", captureDate: fixedDate(2026, 3, $0)) }
            + [RecapMomentInput(id: "april", captureDate: fixedDate(2026, 4, 2))]
        let data = try makeData(moments: moments, photosByID: Dictionary(uniqueKeysWithValues: moments.map {
            ($0.id, MemoryBookPhoto(id: $0.id, date: $0.captureDate, memories: [
                .init(text: "own-\($0.id)", isOwn: true), .init(text: "partner-\($0.id)", isOwn: false),
            ]))
        }), sources: Dictionary(uniqueKeysWithValues: moments.map { ($0.id, syntheticSource(id: $0.id)) }))
        var options = YearRecapPDFOptions()
        options.scope = .monthlyOnly
        func plan() -> YearRecapPDFPlan { MemoryBookPDF.yearRecapPlan(data: data, options: options, calendar: utcCalendar) }
        func inside(_ plan: YearRecapPDFPlan) -> Set<String> { Set(plan.pages.dropFirst().flatMap(\.photoIDs)) }
        let automatic = plan()
        let shown = try XCTUnwrap(automatic.document.days.first?.photos.last?.id)
        let spare = try XCTUnwrap(moments.first { !inside(automatic).contains($0.id) }?.id)

        let month = try XCTUnwrap(automatic.document.days.first?.id)
        XCTAssertEqual(Set(automatic.spares[month] ?? []), Set((1...8).map { "p\($0)" }).subtracting(automatic.pages.flatMap(\.photoIDs)))
        func page(_ id: String, _ plan: YearRecapPDFPlan) throws -> AlbumPageInfo {
            try XCTUnwrap(plan.pages.compactMap(\.album).first { $0.photoIDs.contains(id) })
        }
        let shownPage = try page(shown, automatic)
        options.edits.swap(shown, for: spare, on: shownPage)
        let swapped = plan()
        XCTAssertFalse(swapped.spares[month]?.contains(spare) ?? true)
        XCTAssertFalse(swapped.spares[month]?.contains(shown) ?? true)
        XCTAssertEqual(inside(swapped), inside(automatic).subtracting([shown]).union([spare]))
        XCTAssertEqual(swapped.standIns, [spare: shown])
        XCTAssertEqual(try page(spare, swapped).originals, [spare: shown])
        let text = swapped.pages.map(\.text).joined()
        XCTAssertTrue(text.contains("own-\(spare)") && text.contains("partner-\(spare)"))
        XCTAssertFalse(text.contains("own-\(shown)") || text.contains("partner-\(shown)"))
        XCTAssertEqual(swapped.pages.count, automatic.pages.count)
        // The photo put in as the cover too: the one it replaced stays out.
        var withCover = options.edits
        withCover.chooseCover(spare, automatic: swapped.automaticIDs, standIns: swapped.standIns)
        options.edits = withCover
        let covered = plan()
        XCTAssertEqual(covered.pages.first?.photoIDs, [spare])
        XCTAssertEqual(inside(covered), inside(swapped))
        options.includesPartnerWriting = false
        XCTAssertFalse(plan().pages.map(\.text).joined().contains("partner-"))
        options.includesPartnerWriting = true

        let page = try XCTUnwrap(swapped.pages.first { $0.photoIDs.contains(spare) && $0.album != nil }?.album)
        options.edits.setWordless(true, on: page)
        let quiet = plan().pages.map(\.text).joined()
        for id in page.photoIDs { XCTAssertFalse(quiet.contains("own-\(id)") || quiet.contains("partner-\(id)")) }

        // A photo of another month, or one already in the book, never stands in.
        for other in ["april", try XCTUnwrap(automatic.document.days.first?.photos.first?.id)] {
            options.edits = AnnualAlbumEdits()
            options.edits.swap(shown, for: other, on: shownPage)
            XCTAssertEqual(plan().pages.map(\.photoIDs), automatic.pages.map(\.photoIDs))
        }
    }

    func testAutomaticCoverSkipsMonthlyReserveInEitherMonthOrder() throws {
        for reserveMonth in [1, 2] {
            let reserve = RecapMomentInput(id: "reserve", captureDate: fixedDate(2026, reserveMonth, 1), hasOwnMemory: true)
            let clean = RecapMomentInput(id: "clean", captureDate: fixedDate(2026, 3 - reserveMonth, 1))
            let moments = [reserve, clean]
            var data = try makeData(moments: moments, photosByID: [
                reserve.id: MemoryBookPhoto(id: reserve.id, date: reserve.captureDate, memories: [.init(text: "Story", isOwn: true)]),
                clean.id: MemoryBookPhoto(id: clean.id, date: clean.captureDate)
            ], sources: [reserve.id: syntheticSource(id: reserve.id), clean.id: syntheticSource(id: clean.id)])
            XCTAssertEqual(data.recap.coverPhotoID, reserve.id)
            for look in [CoverLook(isUtility: true), CoverLook(sharpness: 4)] {
                data.selection = AnnualAlbumSelection(moments, looks: [reserve.id: look, clean.id: CoverLook(sharpness: 200)],
                                                      calendar: utcCalendar)
                for scope in YearRecapPDFContentScope.allCases {
                    var options = YearRecapPDFOptions()
                    options.scope = scope
                    let plan = MemoryBookPDF.yearRecapPlan(data: data, options: options, calendar: utcCalendar)
                    if scope == .allWithMemories {
                        XCTAssertEqual(plan.pages.first?.photoIDs, [reserve.id])
                    } else {
                        XCTAssertEqual(plan.pages.first?.photoIDs, [clean.id], "Reserve month \(reserveMonth), \(scope)")
                        XCTAssertEqual(plan.document.photos.map(\.id), reserveMonth == 1 ? ["reserve", "clean"] : ["clean", "reserve"])
                    }
                }
            }
        }
    }

    func testOneReserveSuppliesAutomaticMonthAndCoverWithoutRefillingCollections() throws {
        let moments = (1...8).map { i in
            RecapMomentInput(id: String(i), captureDate: fixedDate(2026, 3, i),
                             isOwnFavorite: true, isPartnerFavorite: true, hasOwnMemory: true)
        }
        let photos = moments.map {
            MemoryBookPhoto(id: $0.id, date: $0.captureDate, memories: [.init(text: "Story", isOwn: true)])
        }
        var data = try makeData(moments: moments, photosByID: Dictionary(uniqueKeysWithValues: photos.map { ($0.id, $0) }),
                                sources: Dictionary(uniqueKeysWithValues: moments.map { ($0.id, syntheticSource(id: $0.id)) }))
        for look in [CoverLook(isUtility: true), CoverLook(sharpness: 4)] {
            let looks = Dictionary(uniqueKeysWithValues: moments.map { ($0.id, look) })
            data.selection = AnnualAlbumSelection(moments, looks: looks, calendar: utcCalendar)
            let automatic = MemoryBookPDF.yearRecapPlan(data: data, calendar: utcCalendar)
            XCTAssertEqual(automatic.pages.first?.photoIDs, ["1"])
            XCTAssertEqual(automatic.document.photos.map(\.id), ["1"])
            XCTAssertEqual(automatic.document.days.map(\.id), ["month-2026-3"])
        }
        var options = YearRecapPDFOptions()
        options.scope = .allWithMemories
        let explicit = MemoryBookPDF.yearRecapPlan(data: data, options: options, calendar: utcCalendar)
        XCTAssertEqual(explicit.document.photos.map(\.id), moments.map(\.id))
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
        let february = try XCTUnwrap(monthPlan.pages.firstIndex { $0.text.contains("February") })
        XCTAssertFalse(february.isMultiple(of: 2))
        XCTAssertEqual(monthPlan.pages[february + 1].photoIDs, ["feb-1"])
        XCTAssertTrue(monthPlan.pages[february + 2].text.contains("October"))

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
                    // Keep the long sixth story exclusive to the uncapped
                    // plan even when the picker spreads equal ranks out.
                    isChapterCover: day <= 5, isPortrait: day.isMultiple(of: 3)
                )
                moments.append(m)
                photos[id] = MemoryBookPhoto(
                    id: id, date: date, placeName: "City\(month)",
                    memories: hasMem ? [MemoryBookMemory(text: day == 6 ? String(repeating: story, count: 15) : story, isOwn: true)] : []
                )
                sources[id] = syntheticSource(id: id, ratio: day.isMultiple(of: 3) ? 0.75 : 1.5)
            }
        }
        let data = try makeData(moments: moments, photosByID: photos, sources: sources)

        // Default monthly + collections caps each month at 5 and each collection at 6.
        let curatedA5 = MemoryBookPDF.yearRecapPlan(data: data, options: YearRecapPDFOptions(), locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        let monthSections = curatedA5.document.days.filter { $0.id.hasPrefix("month-") }
        XCTAssertEqual(monthSections.count, 12)
        XCTAssertTrue(monthSections.allSatisfy { $0.photos.count == 5 })
        XCTAssertFalse(monthSections.flatMap(\.photos).contains { $0.id.hasSuffix("-d6") })
        XCTAssertGreaterThan(curatedA5.pageCount, 12)
        assertPagesWithinBounds(curatedA5.pages, metrics: curatedA5.metrics)

        // All photos with memories includes all 72 remembered photos across all 12 months.
        var allMem = YearRecapPDFOptions()
        allMem.scope = .allWithMemories
        let allMemA5 = MemoryBookPDF.yearRecapPlan(data: data, options: allMem, locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        XCTAssertEqual(allMemA5.document.photos.count, 72)
        XCTAssertGreaterThan(allMemA5.pageCount, curatedA5.pageCount)
        assertPagesWithinBounds(allMemA5.pages, metrics: allMemA5.metrics)

        // Every month opens on a left page and a page takes up to four small
        // photos on any paper, so A4 may need as many pages; it prints the
        // photos larger.
        var allMemA4 = allMem
        allMemA4.pageSize = .a4
        let planA4 = MemoryBookPDF.yearRecapPlan(data: data, options: allMemA4, locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        XCTAssertLessThanOrEqual(planA4.pageCount, allMemA5.pageCount)
        assertPagesWithinBounds(planA4.pages, metrics: planA4.metrics)
        func photoArea(_ plan: YearRecapPDFPlan) -> Double {
            plan.pages.dropFirst().flatMap(\.pieces).reduce(0) { sum, piece in
                if case .photo = piece.content { return sum + piece.frame.width * piece.frame.height }
                return sum
            }
        }
        XCTAssertGreaterThan(photoArea(planA4), photoArea(allMemA5))

        // Words are the same size on both papers, so an A4 page holds more.
        let day = fixedDate(2026, 6, 3)
        let words = String(repeating: "We walked past the harbour market and stayed until dusk watching the ferries cross. ", count: 240)
        let long = try makeData(
            moments: [RecapMomentInput(id: "long", captureDate: day, localDayKey: "2026-06-03", hasOwnMemory: true, featuredMemoryText: "Harbour.")],
            photosByID: ["long": MemoryBookPhoto(id: "long", date: day, memories: [MemoryBookMemory(text: words, isOwn: true)])],
            sources: ["long": syntheticSource(id: "long", ratio: 1.5)]
        )
        let longA5 = MemoryBookPDF.yearRecapPlan(data: long, options: YearRecapPDFOptions(), locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        var a4Options = YearRecapPDFOptions()
        a4Options.pageSize = .a4
        let longA4 = MemoryBookPDF.yearRecapPlan(data: long, options: a4Options, locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        XCTAssertLessThan(longA4.pageCount, longA5.pageCount)
        XCTAssertGreaterThan(longA4.pages.map(\.text.count).max() ?? 0, longA5.pages.map(\.text.count).max() ?? 0)
    }

    func testPagePlanWrapsLongMemoriesInGermanOnA5WithoutOverlap() throws {
        let oct = fixedDate(2026, 10, 12)
        let paragraph = String(repeating: "Wir gingen langsam am Fluss entlang und sprachen über unsere nächsten Reisen durch die Alpen. ", count: 14)
        let longMemory = [paragraph, paragraph, paragraph].joined(separator: "\n\n")
        let mLong = RecapMomentInput(
            id: "de-long", captureDate: oct, localDayKey: "2026-10-12",
            isOwnFavorite: true, isPartnerFavorite: true,
            hasOwnMemory: true, hasPartnerMemory: true, ownReplyCount: 1,
            featuredMemoryText: paragraph, countryKey: "DE", cityName: "Garmisch-Partenkirchen",
            personIDs: ["me", "partner"]
        )
        var moments: [RecapMomentInput] = [mLong]
        var photos: [String: MemoryBookPhoto] = [
            "de-long": MemoryBookPhoto(id: "de-long", date: oct, placeName: "Garmisch-Partenkirchen", memories: [
                MemoryBookMemory(text: longMemory, isOwn: true, comments: [
                    MemoryBookComment(text: "Ein unvergesslicher Herbsttag in den Bergen.", isOwn: false)
                ]),
                MemoryBookMemory(text: paragraph, isOwn: false),
            ])
        ]
        var sources: [String: MemoryBookImages.Source] = ["de-long": syntheticSource(id: "de-long", ratio: 0.72)]
        // Add 5 extra October photos (4 high-priority month highlights + 1 couple photo overflowing into "Wir zwei").
        for dayOffset in 1...5 {
            let id = "de-extra-\(dayOffset)"
            let d = fixedDate(2026, 10, 12 + dayOffset)
            let isMonthHighlight = dayOffset <= 4
            moments.append(RecapMomentInput(
                id: id, captureDate: d, localDayKey: String(format: "2026-10-%02d", 12 + dayOffset),
                isOwnFavorite: isMonthHighlight, hasOwnMemory: isMonthHighlight,
                featuredMemoryText: isMonthHighlight ? "Kurze Erinnerung Tag \(dayOffset)." : nil,
                countryKey: "DE", cityName: "Garmisch-Partenkirchen",
                personIDs: dayOffset == 5 ? ["me", "partner"] : ["me"]
            ))
            photos[id] = MemoryBookPhoto(
                id: id, date: d, placeName: "Garmisch-Partenkirchen",
                memories: isMonthHighlight ? [MemoryBookMemory(text: "Kurze Erinnerung Tag \(dayOffset).", isOwn: true)] : []
            )
            sources[id] = syntheticSource(id: id, ratio: 4.0 / 3.0)
        }
        let data = try makeData(moments: moments, photosByID: photos, sources: sources)

        let dePlan = MemoryBookPDF.yearRecapPlan(data: data, options: YearRecapPDFOptions(), locale: Locale(identifier: "de_DE"), calendar: utcCalendar)
        XCTAssertEqual(dePlan.title, "Unser 2026")
        let text = dePlan.pages.map(\.text).joined(separator: "\n")
        XCTAssertTrue(text.contains("Jahres-Spuren"), "Expected German footprints heading")
        XCTAssertTrue(text.contains("Oktober\nGarmisch-Partenkirchen"), "Expected German month + city heading")
        XCTAssertTrue(text.contains("Wir zwei"), "Expected German smart collection heading")
        XCTAssertTrue(text.contains("Ein unvergesslicher Herbsttag in den Bergen."))
        let allSectionPhotoIDs = dePlan.document.days.flatMap { $0.photos.map(\.id) }
        XCTAssertEqual(allSectionPhotoIDs.count, Set(allSectionPhotoIDs).count, "No photo may duplicate across month and collection sections")
        XCTAssertGreaterThanOrEqual(dePlan.pageCount, 4, "Long multi-paragraph German memories should paginate cleanly across multiple A5 pages")
        assertPagesWithinBounds(dePlan.pages, metrics: dePlan.metrics)
    }

    func testExportYearRecapWritesValidPDFWithExpectedPageCountNoMetadataAndCleanCancel() async throws {
        let p1URL = try writeSyntheticPhoto(named: "IMG_SYNTH_YEAR_1.jpg", width: 2000, height: 1500)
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
        var reported: [MemoryBookProgress] = []
        let result = try await MemoryBookPDF.exportYearRecap(a5Plan, sources: sources, to: a5URL, coverFocus: CoverFocus(x: 0.5, y: 0.5)) { p in
            progressLock.withLock { reported.append(p) }
        }
        XCTAssertEqual(result.url, a5URL)
        XCTAssertEqual(result.thumbnailsUsed, 0)
        // Progress counts the placed photos as they are fetched at print size.
        let placed = Set(a5Plan.pages.flatMap(\.photoIDs)).count
        XCTAssertEqual(placed, 2)
        XCTAssertTrue(reported.dropFirst().allSatisfy(\.isFetchingPhotos), "after the opening line, progress counts photos")
        XCTAssertEqual(reported.last?.done, placed)
        XCTAssertEqual(reported.last?.total, placed)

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

        // A disk that fills up half way leaves the book saved before as it was.
        do {
            _ = try await MemoryBookPDF.PDFFile.$byteLimit.withValue(rawPDF.count / 2) {
                try await MemoryBookPDF.exportYearRecap(a5Plan, sources: sources, to: a5URL, coverFocus: CoverFocus(x: 0.5, y: 0.5)) { _ in }
            }
            XCTFail("Expected a full disk")
        } catch {
            XCTAssertEqual((error as? POSIXError)?.code, .ENOSPC, "\(error)")
        }
        XCTAssertEqual(try Data(contentsOf: a5URL), rawPDF)
    }

    @MainActor
    func testAmbiguousSuzhouUsesThePhotoLocationOnlyWhenItMatches() async throws {
        let container = try ModelContainer(
            for: MediaItem.self, Memory.self, Comment.self, Favorite.self, Place.self, Trip.self, Person.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let city = Place(id: "city", name: "Suzhou", kind: .city)
        context.insert(city)
        let locations: [(Double?, Double?)] = [(31.30, 120.59), (33.64, 116.98), (nil, nil), (30.27, 120.15)]
        for (index, location) in locations.enumerated() {
            context.insert(MediaItem(id: "city-\(index)", captureDate: fixedDate(2026, 4, 21 + index),
                                     latitude: location.0, longitude: location.1, width: 1200, height: 900,
                                     place: city, localDayKey: "2026-04-\(21 + index)"))
        }
        try context.save()
        let collected = await YearRecapPDFModel.collectYearData(year: 2026, container: container, calendar: utcCalendar)
        let plan = MemoryBookPDF.yearRecapPlan(data: try XCTUnwrap(collected), locale: Locale(identifier: "zh-Hans"), calendar: utcCalendar)
        XCTAssertEqual(plan.document.photos.map(\.placeName), ["苏州", "宿州", "Suzhou", "Suzhou"])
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

    func testLightSpreadAfterFivePortraitsWithLongOpeningMemory() throws {
        for length in [400, 450, 500] {
            let story = String(repeating: "甲", count: length)
            var moments: [RecapMomentInput] = []
            var photos: [String: MemoryBookPhoto] = [:]
            var sources: [String: MemoryBookImages.Source] = [:]
            for i in 0..<7 {
                let id = "portrait-\(i)", date = fixedDate(2026, i < 5 ? 4 : i, i + 1)
                let place = ["Lake", "Hill", "Bay"][max(0, i - 4)]
                moments.append(.init(id: id, captureDate: date, hasOwnMemory: i == 0, cityName: place))
                photos[id] = .init(id: id, date: date, placeName: place,
                                   memories: i == 0 ? [.init(text: story, isOwn: true)] : [])
                sources[id] = syntheticSource(id: id, ratio: i < 5 ? 0.72 : 1.5)
            }
            let data = try makeData(moments: moments, photosByID: photos, sources: sources)
            let plan = MemoryBookPDF.yearRecapPlan(data: data, locale: Locale(identifier: "en_US"), calendar: utcCalendar)
            let may = try XCTUnwrap(plan.pages.firstIndex { $0.photoIDs == ["portrait-5"] })
            XCTAssertFalse(may.isMultiple(of: 2), "May must start on a left page for \(length) characters")
            XCTAssertEqual(plan.pages[may + 1].photoIDs, ["portrait-6"])
            XCTAssertEqual(plan.pages.dropFirst().flatMap(\.photoIDs), moments.map(\.id))
            XCTAssertEqual(plan.pages.map(\.text).joined().filter { $0 == "甲" }.count, length)
            assertPagesWithinBounds(plan.pages, metrics: plan.metrics)
        }
    }

    func testFootprintsWithOversizedEndpointNamesKeepBothCaptions() throws {
        let places = [String(repeating: "甲", count: 750), String(repeating: "乙", count: 2000)]
        let moments = places.enumerated().map { i, name in
            RecapMomentInput(id: "city-\(i)", captureDate: fixedDate(2026, 4 + i, 20), cityName: name)
        }
        let photos = moments.map { MemoryBookPhoto(id: $0.id, date: $0.captureDate, placeName: $0.cityName) }
        let data = try makeData(moments: moments, photosByID: Dictionary(uniqueKeysWithValues: photos.map { ($0.id, $0) }),
                                sources: Dictionary(uniqueKeysWithValues: photos.map { ($0.id, syntheticSource(id: $0.id, ratio: 1.5)) }))
        let plan = MemoryBookPDF.yearRecapPlan(data: data, locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        assertPagesWithinBounds(plan.pages, metrics: plan.metrics)
        XCTAssertTrue(plan.pages.map(\.text).joined().contains("2 moments across 2 cities this year."))
        let labels = plan.pages.flatMap(\.pieces).compactMap { piece -> String? in
            if case let .text(text) = piece.content, text.style == .albumCaption { return text.string }
            return nil
        }
        XCTAssertEqual(labels.joined(), "Apr 20 · " + places[0] + "May 20 · " + places[1])
    }

    func testRepeatedCoverCountsFallbackAtLargestPlacementOnce() async throws {
        let small = try writeSyntheticPhoto(named: "cover.jpg", width: 792, height: 1100)
        let large = try writeSyntheticPhoto(named: "other.jpg", width: 1800, height: 1200)
        var moments: [RecapMomentInput] = []
        var sources: [String: MemoryBookImages.Source] = [:]
        var photos: [String: MemoryBookPhoto] = [:]
        for i in 1...3 {
            let id = "frame-\(i)", date = fixedDate(2026, 4, i)
            // Marked by both, it fills a page: sharp enough on the cover, not there.
            moments.append(.init(id: id, captureDate: date, isOwnFavorite: i == 1, isPartnerFavorite: i == 1, isChapterCover: i == 1))
            sources[id] = syntheticSource(id: id, url: i == 1 ? small : large, ratio: i == 1 ? 0.72 : 1.5)
            photos[id] = MemoryBookPhoto(id: id, date: date)
        }
        let data = try makeData(moments: moments, photosByID: photos, sources: sources)
        var options = YearRecapPDFOptions()
        options.includesFootprintsSummary = false
        let plan = MemoryBookPDF.yearRecapPlan(data: data, options: options, calendar: utcCalendar)
        XCTAssertEqual(plan.pages.first?.photoIDs, ["frame-1"])
        XCTAssertEqual(plan.pages.flatMap(\.photoIDs).filter { $0 == "frame-1" }.count, 2)
        let exported = try await MemoryBookPDF.exportYearRecap(plan, sources: sources, to: folder.appending(path: "quality.pdf"),
                                                               coverFocus: CoverFocus(x: 0.5, y: 0.5)) { _ in }
        XCTAssertEqual(exported.thumbnailsUsed, 1)
    }

    func testCaptionPiecesUseCaptureDayWithoutClockOrPlace() throws {
        let date = fixedDate(2026, 4, 20, hour: 20)
        let moment = RecapMomentInput(id: "late", captureDate: date, localDayKey: "2026-04-21")
        let base = try makeData(moments: [moment], photosByID: ["late": .init(id: "late", date: date)],
                                sources: ["late": syntheticSource(id: "late")])
        let data = YearRecapPDFData(year: base.year, recap: base.recap, moments: base.moments, collections: base.collections,
                                    photosByID: base.photosByID, sources: base.sources, photoTimeZoneOffsets: ["late": 480],
                                    routeStops: [], myName: base.myName, partnerName: base.partnerName)
        for (locale, label) in [("en_US", "Apr 21"), ("de_DE", "21. Apr."), ("zh-Hans", "4 月 21 日")] {
            let plan = MemoryBookPDF.yearRecapPlan(data: data, locale: Locale(identifier: locale), calendar: utcCalendar)
            let captions = plan.pages.flatMap(\.pieces).compactMap { piece -> String? in
                if case let .text(text) = piece.content, text.style == .albumCaption { return text.string }
                return nil
            }
            XCTAssertEqual(captions, [label])
        }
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
        XCTAssertTrue(zhText.contains("10 月 18 日 · 京都"), "Chinese caption should include month and day: \(zhText)")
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
        // Without a map the summary takes the two pages after the cover.
        func footprints(_ plan: YearRecapPDFPlan) throws -> String {
            let start = try XCTUnwrap(plan.pages.firstIndex { $0.text.contains("Year Footprints") })
            let spread = plan.pages[start...].prefix(2)
            XCTAssertEqual(start, 1)
            XCTAssertEqual(spread.count, 2)
            XCTAssertTrue(spread.allSatisfy { $0.photoIDs.isEmpty && !$0.text.isEmpty })
            return spread.map(\.text).joined(separator: "\n")
        }
        let textWith = try footprints(withPartner)
        XCTAssertFalse(textWith.contains(" — Robin"), "Year Footprints must never print a spurious author byline: \(textWith)")
        XCTAssertTrue(textWith.contains("Memories: 2 · Replies: 3"), "With partner ON, stats should include both authors: \(textWith)")

        var partnerOff = YearRecapPDFOptions()
        partnerOff.includesPartnerWriting = false
        let withoutPartner = MemoryBookPDF.yearRecapPlan(data: data, options: partnerOff, locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        let textOff = try footprints(withoutPartner)
        XCTAssertFalse(textOff.contains(" — Robin"), "Year Footprints must never print a spurious author byline")
        XCTAssertTrue(textOff.contains("Memories: 1 · Replies: 1"), "With partner OFF, stats must count own memories and replies only: \(textOff)")
        XCTAssertFalse(textOff.contains("Memories: 2") || textOff.contains("Replies: 3"), textOff)
    }

    func testSmartCollectionsAreChronologicalDeduplicatedAndRespectPartnerFilter() throws {
        var moments: [RecapMomentInput] = []
        var photos: [String: MemoryBookPhoto] = [:]
        var sources: [String: MemoryBookImages.Source] = [:]

        // Put 5 high-ranked non-couple highlights in March (to fill March's 5-photo cap)
        // plus 2 couple photos (one in March, one in November) that overflow into "The Two of Us"
        // and ALSO match "Both Favorited" so we verify no cross-collection duplication,
        // plus 1 partner-only story photo overflowing into "Full of Stories".
        for idx in 1...5 {
            let id = "mar-top-\(idx)"
            let d = fixedDate(2026, 3, idx)
            moments.append(RecapMomentInput(
                id: id, captureDate: d, localDayKey: String(format: "2026-03-%02d", idx),
                isOwnFavorite: true, isPartnerFavorite: true, hasOwnMemory: true, hasPartnerMemory: true,
                ownReplyCount: 3, featuredMemoryText: "Top highlight \(idx).", cityName: "Tokyo", isChapterCover: true
            ))
            photos[id] = MemoryBookPhoto(id: id, date: d, placeName: "Tokyo", memories: [MemoryBookMemory(text: "Top highlight \(idx).", isOwn: true)])
            sources[id] = syntheticSource(id: id)
        }
        // Fill November's 5-photo cap as well so our November couple photo overflows into collections.
        for idx in 1...5 {
            let id = "nov-top-\(idx)"
            let d = fixedDate(2026, 11, idx)
            moments.append(RecapMomentInput(
                id: id, captureDate: d, localDayKey: String(format: "2026-11-%02d", idx),
                isOwnFavorite: true, isPartnerFavorite: true, hasOwnMemory: true, hasPartnerMemory: true,
                ownReplyCount: 3, featuredMemoryText: "Nov highlight \(idx).", cityName: "Kyoto", isChapterCover: true
            ))
            photos[id] = MemoryBookPhoto(id: id, date: d, placeName: "Kyoto", memories: [MemoryBookMemory(text: "Nov highlight \(idx).", isOwn: true)])
            sources[id] = syntheticSource(id: id)
        }
        // Overflow couple photos (March earlier, November later) that match BOTH bothOfUsInFrame and bothFavorited.
        let coupleMar = RecapMomentInput(
            id: "couple-mar", captureDate: fixedDate(2026, 3, 20), localDayKey: "2026-03-20",
            isOwnFavorite: true, isPartnerFavorite: true, cityName: "Tokyo", personIDs: ["me", "partner"]
        )
        let coupleNov = RecapMomentInput(
            id: "couple-nov", captureDate: fixedDate(2026, 11, 20), localDayKey: "2026-11-20",
            isOwnFavorite: true, isPartnerFavorite: true, cityName: "Kyoto", personIDs: ["me", "partner"]
        )
        // Partner-only story photo (partner memory + own reply -> qualifies for fullOfStories, but has ZERO own memory).
        let partnerStory = RecapMomentInput(
            id: "story-partner-only", captureDate: fixedDate(2026, 3, 25), localDayKey: "2026-03-25",
            hasPartnerMemory: true, ownReplyCount: 1, featuredMemoryText: "Only partner wrote.", cityName: "Tokyo"
        )
        for m in [coupleMar, coupleNov, partnerStory] {
            moments.append(m)
            sources[m.id] = syntheticSource(id: m.id)
        }
        photos["couple-mar"] = MemoryBookPhoto(id: "couple-mar", date: coupleMar.captureDate, placeName: "Tokyo")
        photos["couple-nov"] = MemoryBookPhoto(id: "couple-nov", date: coupleNov.captureDate, placeName: "Kyoto")
        photos["story-partner-only"] = MemoryBookPhoto(id: "story-partner-only", date: partnerStory.captureDate, placeName: "Tokyo", memories: [
            MemoryBookMemory(text: "Only partner wrote.", isOwn: false, comments: [MemoryBookComment(text: "My reply.", isOwn: true)])
        ])

        let data = try makeData(moments: moments, photosByID: photos, sources: sources)
        let planOn = MemoryBookPDF.yearRecapPlan(data: data, options: YearRecapPDFOptions(), locale: Locale(identifier: "en_US"), calendar: utcCalendar)

        // 1. Chronological order inside "The Two of Us" (March BEFORE November, not reversed).
        let twoOfUs = try XCTUnwrap(planOn.document.days.first { $0.id == "collection-bothOfUsInFrame" })
        XCTAssertEqual(twoOfUs.photos.map(\.id), ["couple-mar", "couple-nov"], "Collection photos must be sorted chronologically (oldest -> newest)")

        // 2. Zero cross-section duplicates (Both Favorited must not re-print couple-mar / couple-nov).
        let allIDs = planOn.document.days.flatMap { $0.photos.map(\.id) }
        XCTAssertEqual(allIDs.count, Set(allIDs).count, "No photo may appear in multiple sections")
        XCTAssertNil(planOn.document.days.first { $0.id == "collection-bothFavorited" }, "Collection with no unprinted photos should be omitted instead of duplicating")
        XCTAssertNotNil(planOn.document.days.first { $0.id == "collection-fullOfStories" })

        // 3. With includesPartnerWriting == false, fullOfStories drops partner-only story photo and omits empty section.
        var partnerOff = YearRecapPDFOptions()
        partnerOff.includesPartnerWriting = false
        let planOff = MemoryBookPDF.yearRecapPlan(data: data, options: partnerOff, locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        XCTAssertNil(planOff.document.days.first { $0.id == "collection-fullOfStories" }, "fullOfStories must omit partner-only stories when partner writing is OFF")
    }

    @MainActor
    func testCollectYearDataPreservesThreadedCommentOrderAndNormalizesOrphanReplyDepth() async throws {
        let container = try ModelContainer(
            for: MediaItem.self, Memory.self, Comment.self, Favorite.self, Place.self, Trip.self, Person.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let day = fixedDate(2026, 7, 4, hour: 10)
        let item = MediaItem(id: "thread-photo", captureDate: day, width: 1200, height: 900, localDayKey: "2026-07-04")
        let mem = Memory(id: "thread-mem", text: "Fireworks over the bay.", author: .me, createdAt: day, mediaItem: item)
        // Comment A (partner, t+1), Comment B (own, t+2), Reply-to-A (own, t+3).
        let commentA = Comment(id: "cA", memoryID: mem.id, parentCommentID: nil, text: "First comment A", authorAccountID: "partner-1", createdAt: day.addingTimeInterval(60))
        let commentB = Comment(id: "cB", memoryID: mem.id, parentCommentID: nil, text: "Second comment B", authorAccountID: MomentsAccount.localID, createdAt: day.addingTimeInterval(120))
        let replyToA = Comment(id: "cA1", memoryID: mem.id, parentCommentID: "cA", text: "Reply directly under A", authorAccountID: MomentsAccount.localID, createdAt: day.addingTimeInterval(180))
        context.insert(item); context.insert(mem); context.insert(commentA); context.insert(commentB); context.insert(replyToA)
        try context.save()

        let collected = await YearRecapPDFModel.collectYearData(year: 2026, container: container, myName: "Robin", partnerName: "Kai", calendar: utcCalendar)
        let data = try XCTUnwrap(collected)
        let collectedComments = try XCTUnwrap(data.photosByID["thread-photo"]?.memories.first?.comments)
        XCTAssertEqual(collectedComments.map(\.text), ["First comment A", "Reply directly under A", "Second comment B"],
                       "Threaded reply to A must immediately follow A, before B")
        XCTAssertEqual(collectedComments.map(\.depth), [0, 1, 0])

        // When partner writing is OFF, partner parent Comment A is stripped and surviving own Reply-to-A normalizes to depth 0.
        var partnerOff = YearRecapPDFOptions()
        partnerOff.includesPartnerWriting = false
        let planOff = MemoryBookPDF.yearRecapPlan(data: data, options: partnerOff, locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        let keptComments = try XCTUnwrap(planOff.document.photos.first?.memories.first?.comments)
        XCTAssertEqual(keptComments.map(\.text), ["Reply directly under A", "Second comment B"])
        XCTAssertEqual(keptComments.map(\.depth), [0, 0], "Orphaned reply whose parent was stripped must normalize to depth 0")
    }

    func testNonGregorianCalendarResolvesGregorianYearAndMonth() {
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let date2026 = fixedDate(2026, 8, 19, hour: 12)
        // Buddhist year for 2026 is 2569, so non-Gregorian Calendar.dateComponents would return 2569 without Gregorian conversion.
        XCTAssertEqual(buddhist.component(.year, from: date2026), 2569)

        let noDayKey = RecapMomentInput(id: "b1", captureDate: date2026, localDayKey: nil)
        XCTAssertEqual(MemoryBookPDF.resolvedYear(of: noDayKey, calendar: buddhist), 2026)
        let ym = MemoryBookPDF.resolvedYearMonth(of: noDayKey, calendar: buddhist)
        XCTAssertEqual(ym?.year, 2026)
        XCTAssertEqual(ym?.month, 8)

        // Malformed dayKey falls back cleanly to Gregorian captureDate instead of accepting invalid dates.
        let badDayKey = RecapMomentInput(id: "b2", captureDate: date2026, localDayKey: "2026-02-30")
        XCTAssertEqual(MemoryBookPDF.resolvedYearMonth(of: badDayKey, calendar: buddhist)?.month, 8)
    }

    func testLetterPageSizeLayoutAndExportedMediaBox() async throws {
        let pURL = try writeSyntheticPhoto(named: "letter-photo.jpg", width: 1600, height: 1200)
        let d = fixedDate(2026, 5, 22, hour: 15)
        let m = RecapMomentInput(id: "let-1", captureDate: d, localDayKey: "2026-05-22", hasOwnMemory: true, featuredMemoryText: "Letter test.", cityName: "Boston")
        let photo = MemoryBookPhoto(id: "let-1", date: d, placeName: "Boston", memories: [MemoryBookMemory(text: "Letter test.", isOwn: true)])
        let sources = ["let-1": syntheticSource(id: "let-1", url: pURL)]
        let data = try makeData(moments: [m], photosByID: ["let-1": photo], sources: sources)

        var letterOpts = YearRecapPDFOptions()
        letterOpts.pageSize = .letter
        let plan = MemoryBookPDF.yearRecapPlan(data: data, options: letterOpts, locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        assertPagesWithinBounds(plan.pages, metrics: plan.metrics)

        let outURL = folder.appending(path: "Our 2026 Letter.pdf")
        _ = try await MemoryBookPDF.exportYearRecap(plan, sources: sources, to: outURL, coverFocus: CoverFocus(x: 0.5, y: 0.5)) { _ in }
        let pdf = try XCTUnwrap(PDFDocument(url: outURL))
        XCTAssertEqual(pdf.pageCount, plan.pageCount)
        let box = try XCTUnwrap(pdf.page(at: 0)).bounds(for: .mediaBox)
        XCTAssertEqual(box.width, 612.0, accuracy: 0.5)
        XCTAssertEqual(box.height, 792.0, accuracy: 0.5)
    }

    func testMidExportCancellationPreservesExistingDestinationFile() async throws {
        let p1URL = try writeSyntheticPhoto(named: "mid-1.jpg", width: 1200, height: 900)
        let p2URL = try writeSyntheticPhoto(named: "mid-2.jpg", width: 1200, height: 900)
        let p3URL = try writeSyntheticPhoto(named: "mid-3.jpg", width: 1200, height: 900)
        let moments = [
            RecapMomentInput(id: "m1", captureDate: fixedDate(2026, 1, 5), localDayKey: "2026-01-05", hasOwnMemory: true, cityName: "CityA"),
            RecapMomentInput(id: "m2", captureDate: fixedDate(2026, 6, 5), localDayKey: "2026-06-05", hasOwnMemory: true, cityName: "CityB"),
            RecapMomentInput(id: "m3", captureDate: fixedDate(2026, 11, 5), localDayKey: "2026-11-05", hasOwnMemory: true, cityName: "CityC"),
        ]
        let photos: [String: MemoryBookPhoto] = [
            "m1": MemoryBookPhoto(id: "m1", date: moments[0].captureDate, placeName: "CityA", memories: [MemoryBookMemory(text: String(repeating: "Long winter memory. ", count: 10), isOwn: true)]),
            "m2": MemoryBookPhoto(id: "m2", date: moments[1].captureDate, placeName: "CityB", memories: [MemoryBookMemory(text: String(repeating: "Long summer memory. ", count: 10), isOwn: true)]),
            "m3": MemoryBookPhoto(id: "m3", date: moments[2].captureDate, placeName: "CityC", memories: [MemoryBookMemory(text: String(repeating: "Long autumn memory. ", count: 10), isOwn: true)]),
        ]
        let sources = [
            "m1": syntheticSource(id: "m1", url: p1URL),
            "m2": syntheticSource(id: "m2", url: p2URL),
            "m3": syntheticSource(id: "m3", url: p3URL),
        ]
        let data = try makeData(moments: moments, photosByID: photos, sources: sources)
        let plan = MemoryBookPDF.yearRecapPlan(data: data, options: YearRecapPDFOptions(), locale: Locale(identifier: "en_US"), calendar: utcCalendar)
        XCTAssertGreaterThanOrEqual(plan.pageCount, 4)

        // Write an existing sentinel file at destination before starting export.
        let dest = folder.appending(path: "Existing.pdf")
        let sentinel = Data("EXISTING-GOOD-PDF-SENTINEL".utf8)
        try sentinel.write(to: dest)

        let lock = NSLock()
        var taskRef: Task<MemoryBookExporter.Result, Error>?
        var maxDoneSeen = 0
        let exportTask = Task<MemoryBookExporter.Result, Error> {
            try await MemoryBookPDF.exportYearRecap(plan, sources: sources, to: dest, coverFocus: CoverFocus(x: 0.5, y: 0.5)) { p in
                lock.withLock {
                    maxDoneSeen = max(maxDoneSeen, p.done)
                    if p.done >= 1 { taskRef?.cancel() }
                }
            }
        }
        lock.withLock { taskRef = exportTask }

        do {
            _ = try await exportTask.value
            XCTFail("Expected mid-export cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "Expected CancellationError, got \(error)")
        }
        XCTAssertGreaterThanOrEqual(maxDoneSeen, 1, "Cancellation should happen mid-export after page 1 is drawn")
        XCTAssertLessThan(maxDoneSeen, plan.pageCount, "Export should stop before finishing all pages")
        XCTAssertEqual(try Data(contentsOf: dest), sentinel, "Pre-existing destination file must remain completely untouched on cancellation")
    }

    // MARK: Helpers

    private func assertPagesWithinBounds(_ pages: [MemoryBookPage], metrics: MemoryBookLayoutMetrics, file: StaticString = #filePath, line: UInt = #line) {
        let bounds = MemoryBookRect(x: metrics.horizontalMargin ?? metrics.margin, y: metrics.margin, width: metrics.contentWidth, height: metrics.contentHeight)
        for page in pages {
            for (i, piece) in page.pieces.enumerated() {
                if case .photo(_, true) = piece.content, piece.frame.x == 0 {
                    XCTAssertEqual(piece.frame, MemoryBookRect(x: 0, y: 0, width: metrics.pageWidth, height: metrics.pageHeight))
                    XCTAssertEqual(page.pieces.count, 1)
                    continue
                }
                // A large sideways photo spans the paper, above the footer.
                if case .photo(_, false) = piece.content, piece.frame.x == 0, piece.frame.width == metrics.pageWidth {
                    XCTAssertTrue(piece.frame.y >= 0 && piece.frame.maxY <= bounds.maxY, file: file, line: line)
                } else {
                    XCTAssertTrue(bounds.contains(piece.frame), "Piece \(piece.frame) escaped page bounds \(bounds)", file: file, line: line)
                }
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

    /// Planning sets each text once for all widths, and remembers each width.
    func testPlanningHeightsAreThoseOfTheFile() {
        let texts: [[MemoryBookRun]] = [
            [.plain("We walked along the river, had an extraordinarily long lunch and talked until it got dark.")],
            [.plain("傍晚的海边风很大,我们一直等到灯塔亮起来才回去。(第二天又来了一次)")],
            [.author("Robin", isOwn: true), .plain(" Donaudampfschifffahrtsgesellschaft – so ein Wort!\nZweite Zeile\n\n")],
            [.bold("A place"), .plain(" 👩‍👩‍👧 1234567890 https://example.com/a/very/long/address/without/spaces")],
            [.plain("We ate 烤鱼 🐟 by the sea 🌊 and then 冰淇淋 🍦 on the way 回家 🏠, twice 👩‍👩‍👧 that day.")],
        ]
        let planning = MemoryBookPDF.planningMeasure()
        for runs in texts {
            for style in [MemoryBookTextStyle.body, .comment, .albumCaption] {
                let text = MemoryBookText(runs, style: style)
                for width in stride(from: 480.0, through: 60, by: -1.7) {
                    let height = MemoryBookPDF.measure(text, width)
                    XCTAssertEqual(planning(text, width), height, "\(text.string) at \(width)")
                    XCTAssertEqual(planning(text, width), height, "again: \(text.string) at \(width)")
                }
            }
        }
    }
}
