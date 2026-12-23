import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import PDFKit
import SwiftData
import Testing
@testable import MomentsPhone

struct PhoneExportTests {
    private static func makeSyntheticImage(width: Int = 800, height: Int = 600) -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        ctx.setFillColor(CGColor(srgbRed: 0.72, green: 0.48, blue: 0.36, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    private static func currentExportTempEntries() -> Set<String> {
        let items = (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []
        return Set(items.filter { $0.hasPrefix("MomentsExport-") })
    }

    @Test func postcardRendererGeneratesTwoPagePDFAndPreviewOnIOS() throws {
        let image = Self.makeSyntheticImage()
        var content = PostcardContent()
        content.template = .border
        content.dateText = "May 14, 2026"
        content.placeText = "Lisbon"
        content.message = "Evening tram up the steep lane."
        content.stampLabel = "STAMP"

        let front = PostcardRenderer.previewImage(.front, content, image: image, pixelWidth: 400)
        let back = PostcardRenderer.previewImage(.back, content, image: image, pixelWidth: 400)
        #expect(front != nil)
        #expect(back != nil)

        let pdfData = PostcardRenderer.pdfData(content, image: image)
        #expect(pdfData != nil)
        if let pdfData, let provider = CGDataProvider(data: pdfData as CFData), let doc = CGPDFDocument(provider) {
            #expect(doc.numberOfPages == 2)
        } else {
            Issue.record("Expected valid 2-page PDF from PostcardRenderer.pdfData")
        }
    }

    @Test func postcardSpecLineMatchesActualTrimDimensionsForBothOrientations() {
        let en = Locale(identifier: "en_US")
        let zh = Locale(identifier: "zh_CN")
        let de = Locale(identifier: "de_DE")

        let enLandscape = PhonePostcardSheet.specLine(for: .landscape, locale: en)
        let enPortrait = PhonePostcardSheet.specLine(for: .portrait, locale: en)
        #expect(enLandscape.contains("148 × 100 mm"))
        #expect(!enLandscape.contains("148 × 105 mm"))
        #expect(enPortrait.contains("100 × 148 mm"))

        #expect(PhonePostcardSheet.specLine(for: .landscape, locale: zh).contains("148 × 100 mm"))
        #expect(PhonePostcardSheet.specLine(for: .landscape, locale: de).contains("148 × 100 mm"))
    }

    @Test func downscaledPreviewReducesLargeImageAndKeepsSmallImage() {
        let large = Self.makeSyntheticImage(width: 2_000, height: 1_500)
        let scaled = PhoneExportService.downscaledPreview(large, maxPixelSize: 640)
        #expect(scaled.width == 640)
        #expect(scaled.height == 480)

        let small = Self.makeSyntheticImage(width: 400, height: 300)
        let kept = PhoneExportService.downscaledPreview(small, maxPixelSize: 640)
        #expect(kept.width == 400)
        #expect(kept.height == 300)
    }

    @Test func storyCardRendererProducesExpectedDimensionsAndStripsEXIFAndGPS() {
        let cover = Self.makeSyntheticImage(width: 1_200, height: 900)
        let input = StoryCardInput(
            title: "Kyoto Autumn",
            dateRangeText: "Nov 18 – 22",
            statsText: "5 days · 42 photos",
            placeName: "Kyoto",
            myName: "Alex",
            partnerName: "Sam",
            quotes: [StoryCardQuoteCandidate(text: "Maple leaves along the river.", isOwn: true, isChapterMemory: true)]
        )
        for aspect in StoryCardAspect.allCases {
            let model = StoryCardPlan.build(input: input, options: StoryCardOptions(aspect: aspect))
            let jpeg = StoryCardRenderer.renderJPEG(model, coverImage: cover)
            #expect(jpeg != nil)
            if let jpeg, let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
               let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
                #expect((props[kCGImagePropertyPixelWidth] as? Int) == aspect.pixelWidth)
                #expect((props[kCGImagePropertyPixelHeight] as? Int) == aspect.pixelHeight)
                #expect(props[kCGImagePropertyExifDictionary] == nil)
                #expect(props[kCGImagePropertyGPSDictionary] == nil)
            } else {
                Issue.record("Expected decodable metadata-free JPEG for \(aspect)")
            }
        }
    }

    @Test func yearRecapPDFPlanAndExportWorkOnIOSAndCleanUpTempFiles() async throws {
        let cal = Calendar(identifier: .gregorian)
        let date = cal.date(from: DateComponents(year: 2026, month: 5, day: 14, hour: 18))!
        let moments = [
            RecapMomentInput(
                id: "p1", captureDate: date, localDayKey: "2026-05-14",
                isOwnFavorite: true, hasOwnMemory: true, hasPartnerMemory: true,
                countryKey: "PT", cityName: "Lisbon"
            ),
        ]
        let recap = try #require(YearRecapBuilder.build(year: 2026, from: moments, couple: RecapCouplePeople(), calendar: cal))
        let photo = MemoryBookPhoto(
            id: "p1", date: date, placeName: "Lisbon",
            memories: [
                MemoryBookMemory(text: "My sunny memory", isOwn: true),
                MemoryBookMemory(text: "Partner note", isOwn: false),
            ]
        )
        let source = MemoryBookImages.Source(
            id: "p1",
            original: PeopleMediaDescriptor(id: "p1", bookmarkData: nil, photosLocalIdentifier: nil),
            sharedPreview: nil,
            thumbnail: ThumbnailSource(id: "p1"),
            aspectRatio: 4.0 / 3.0
        )
        let data = YearRecapPDFData(
            year: 2026, recap: recap, moments: moments, collections: [],
            photosByID: ["p1": photo], sources: ["p1": source], photoTimeZoneOffsets: [:],
            routeStops: [], myName: "Alex", partnerName: "Sam"
        )

        var partnerOptions = YearRecapPDFOptions(includesPartnerWriting: true)
        partnerOptions.pageSize = .a4
        let withPartner = MemoryBookPDF.yearRecapPlan(data: data, options: partnerOptions, locale: Locale(identifier: "en_US"), calendar: cal)
        let ownOnly = MemoryBookPDF.yearRecapPlan(data: data, options: YearRecapPDFOptions(includesPartnerWriting: false), locale: Locale(identifier: "en_US"), calendar: cal)
        #expect(withPartner.pageCount >= 2)
        #expect(withPartner.previewLines.count == 2)
        #expect(ownOnly.previewLines.count == 1)
        #expect(ownOnly.previewLines.first?.isOwn == true)

        let tempURL = try PhoneExportService.makeTemporaryExportURL(fileName: "Our 2026", ext: "pdf")
        #expect(tempURL.path.hasPrefix(FileManager.default.temporaryDirectory.path))
        let synthetic = Self.makeSyntheticImage()
        let requests = PDFPrintPixelRequests()
        let result = try await MemoryBookPDF.exportYearRecap(
            withPartner, sources: data.sources, to: tempURL,
            imageLoader: { _, pixels in
                if let pixels { requests.record(pixels) }
                return (synthetic, .sharedPreview)
            },
            progress: { _ in }
        )
        defer { PhoneExportService.cleanupTemporaryFile(result.url) }
        #expect(FileManager.default.fileExists(atPath: result.url.path))
        let pdfData = try Data(contentsOf: result.url)
        #expect(pdfData.count > 1_000)

        let firstPhoto = try #require(withPartner.pages.lazy.flatMap(\.pieces).first { piece in
            if case .photo(id: "p1", fills: _) = piece.content { return true }
            return false
        })
        guard case let .photo(id, fills) = firstPhoto.content, let source = data.sources[id] else {
            Issue.record("Expected the A4 plan to place p1 on a photo frame")
            return
        }
        let expected = MemoryBookPrintSize.targetPixels(
            frameWidth: firstPhoto.frame.width,
            frameHeight: firstPhoto.frame.height,
            aspectRatio: source.aspectRatio,
            fills: fills
        )
        #expect(requests.values.contains(PDFPrintPixelSize(width: expected.width, height: expected.height)))
        let capped = MemoryBookPrintSize.targetPixels(frameWidth: 2_000, frameHeight: 2_000, aspectRatio: 2, fills: true)
        #expect(max(capped.width, capped.height) == MemoryBookPrintSize.maxLongEdge)

        PhoneExportService.cleanupTemporaryFile(result.url)
        #expect(!FileManager.default.fileExists(atPath: result.url.path))
    }

    @MainActor
    @Test func routerYearRecapPDFEntryPointDeduplicatesOrdersAndDismissesOnNavigation() throws {
        let router = PhoneRouter()
        router.showSettings()
        #expect(router.isShowingSettings == true)

        router.showYearRecapPDF(initialYear: 2025, availableYears: [2024, 2026, 2025, 2026], coverIDs: ["c1"])
        let first = try #require(router.yearRecapPDFRequest)
        #expect(router.isShowingSettings == false)
        #expect(first.initialYear == 2025)
        #expect(first.availableYears == [2026, 2025, 2024])
        #expect(first.coverIDs == ["c1"])

        router.showYearRecapPDF(initialYear: 2025, availableYears: [2025], coverIDs: ["c2"])
        let second = try #require(router.yearRecapPDFRequest)
        #expect(second.id != first.id)

        router.showSettings()
        #expect(router.yearRecapPDFRequest == nil)
        #expect(router.isShowingSettings == true)

        router.showYearRecapPDF(initialYear: 2026, availableYears: [2026])
        router.showChaptersForJoining()
        #expect(router.yearRecapPDFRequest == nil)

        router.showYearRecapPDF(initialYear: 2026, availableYears: [2026])
        router.showMomentsPeopleFilter()
        #expect(router.yearRecapPDFRequest == nil)

        let store = LibraryStore()
        let shelf = ChapterShelf(store: store)
        router.showYearRecapPDF(initialYear: 2026, availableYears: [2026])
        #expect(router.open(.daily(nil), in: shelf, dailyCirclesEnabled: true) == true)
        #expect(router.yearRecapPDFRequest == nil)
    }

    @Test func runTempFileExportPropagatesCancellationAndLeavesNoTempFiles() async {
        let before = Self.currentExportTempEntries()
        let (enteredStream, enteredContinuation) = AsyncStream<Void>.makeStream()
        final class Flag: @unchecked Sendable { var sawCancel = false }
        let flag = Flag()

        let task = Task {
            await PhoneExportService.runTempFileExport(fileName: "Cancelled", ext: "pdf") {
                enteredContinuation.yield()
                enteredContinuation.finish()
                for _ in 0..<200 {
                    if Task.isCancelled {
                        flag.sawCancel = true
                        throw CancellationError()
                    }
                    Thread.sleep(forTimeInterval: 0.01)
                }
                return Data("late-data".utf8)
            }
        }

        for await _ in enteredStream { break }
        task.cancel()
        let outcome = await task.value

        #expect(flag.sawCancel == true)
        if case let .failure(error) = outcome {
            #expect(error is CancellationError)
        } else {
            Issue.record("Expected CancellationError when export task is cancelled")
        }
        #expect(Self.currentExportTempEntries().subtracting(before).isEmpty)
    }

    @Test func runTempFileExportErrorLeavesNoTempFiles() async {
        let before = Self.currentExportTempEntries()
        let outcome = await PhoneExportService.runTempFileExport(fileName: "Broken", ext: "jpg") {
            throw CocoaError(.fileWriteNoPermission)
        }
        if case .success = outcome {
            Issue.record("Expected failure when render throws")
        }
        #expect(Self.currentExportTempEntries().subtracting(before).isEmpty)
    }

    @MainActor
    @Test func tempExportRunnerStopNeverPresentsShareSheetAndCleansUpTempFiles() async throws {
        let before = Self.currentExportTempEntries()
        let runner = PhoneTempExportRunner()
        let (enteredStream, enteredContinuation) = AsyncStream<Void>.makeStream()

        runner.start(fileName: "StoppedCard", ext: "jpg") {
            enteredContinuation.yield()
            enteredContinuation.finish()
            Thread.sleep(forTimeInterval: 0.15)
            return Data("rendered-bytes".utf8)
        }
        for await _ in enteredStream { break }
        runner.stop()

        #expect(runner.isExporting == false)
        #expect(runner.sharePayload == nil)
        #expect(runner.isError == false)
        #expect(runner.statusText != nil)

        try await Task.sleep(for: .milliseconds(260))
        #expect(runner.sharePayload == nil)
        #expect(Self.currentExportTempEntries().subtracting(before).isEmpty)

        // Happy path + dismiss cleanup removes the temporary file and folder.
        runner.start(fileName: "CompletedCard", ext: "jpg") { Data("ok".utf8) }
        for _ in 0..<50 where runner.sharePayload == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let payload = try #require(runner.sharePayload)
        #expect(FileManager.default.fileExists(atPath: payload.url.path))
        runner.cleanupShare()
        #expect(runner.sharePayload == nil)
        #expect(!FileManager.default.fileExists(atPath: payload.url.path))
        #expect(Self.currentExportTempEntries().subtracting(before).isEmpty)
    }

    @MainActor
    @Test func yearRecapPDFModelInvalidatesPlanAndNeverExportsPartnerWritingWhenToggledOff() async throws {
        let before = Self.currentExportTempEntries()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = cal.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 14))!
        let moment = RecapMomentInput(
            id: "r1", captureDate: date, localDayKey: "2026-06-15",
            hasOwnMemory: true, hasPartnerMemory: true, ownReplyCount: 1, partnerReplyCount: 1,
            featuredMemoryText: "Own sunrise note.", countryKey: "JP", cityName: "Kyoto"
        )
        let photo = MemoryBookPhoto(id: "r1", date: date, placeName: "Kyoto", memories: [
            MemoryBookMemory(text: "Own sunrise note.", isOwn: true, comments: [
                MemoryBookComment(text: "Partner secret reply.", isOwn: false),
            ]),
            MemoryBookMemory(text: "Partner secret memory.", isOwn: false),
        ])
        let recap = try #require(YearRecapBuilder.build(year: 2026, from: [moment], couple: RecapCouplePeople(), calendar: cal))
        let data = YearRecapPDFData(
            year: 2026, recap: recap, moments: [moment], collections: [],
            photosByID: ["r1": photo], sources: [:], photoTimeZoneOffsets: [:],
            routeStops: [], myName: "Alex", partnerName: "Sam"
        )
        let synthetic = Self.makeSyntheticImage()
        let en = Locale(identifier: "en_US")
        let model = PhoneYearRecapPDFModel()

        // 1. Load with partner ON, wait for ready plan.
        let partnerOn = YearRecapPDFOptions(scope: .monthlyOnly, includesPartnerWriting: true)
        await model.load(year: 2026, options: partnerOn, locale: en) { data }
        await model.waitForCurrentTasksForTesting()
        #expect(model.canExport == true)
        #expect(model.plannedOptions == partnerOn)
        #expect(model.plan?.previewLines.count == 2)

        // 2. Toggle partner OFF: plan must invalidate immediately so stale plan cannot be exported,
        // and even starting export before replan settles must snapshot partnerOff and exclude partner text.
        var partnerOff = partnerOn
        partnerOff.includesPartnerWriting = false
        model.updateOptions(partnerOff, locale: en)
        #expect(model.plan == nil)
        #expect(model.plannedOptions == nil)
        // The pages with the partner's words leave the screen at once.
        #expect(model.shownPlan == nil)
        #expect(model.canExport == false)

        model.startExport { _, _ in (synthetic, .sharedPreview) }
        await model.waitForCurrentTasksForTesting()
        #expect(model.shownPlan?.pages.contains { $0.text.contains("Partner secret") } == false)

        let payload = try #require(model.sharePayload)
        let exportedText = try #require(PDFDocument(url: payload.url)?.string)
        #expect(exportedText.contains("Own sunrise note."))
        #expect(!exportedText.contains("Partner secret memory."))
        #expect(!exportedText.contains("Partner secret reply."))

        model.runner.cleanupShare()
        #expect(Self.currentExportTempEntries().subtracting(before).isEmpty)

        // 3. Toggling partner OFF while a year load is in flight must plan with latest options, not pre-await options.
        let model2 = PhoneYearRecapPDFModel()
        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let (resumeStream, resumeCont) = AsyncStream<Void>.makeStream()
        let loadTask = Task { @MainActor in
            await model2.load(year: 2026, options: partnerOn, locale: en) {
                startedCont.yield(); startedCont.finish()
                for await _ in resumeStream { break }
                return data
            }
        }
        for await _ in startedStream { break }
        #expect(model2.canExport == false)
        model2.updateOptions(partnerOff, locale: en)
        resumeCont.yield(); resumeCont.finish()
        await loadTask.value
        await model2.waitForCurrentTasksForTesting()

        #expect(model2.canExport == true)
        #expect(model2.plannedOptions == partnerOff)
        #expect(model2.plan?.previewLines.count == 1)
        #expect(model2.plan?.previewLines.first?.isOwn == true)

        // 4. A page set to print without its words is exported without them,
        // and another year never shows this one's pages.
        var wordless = partnerOff
        let page = try #require(model2.plan?.pages.compactMap(\.album).first { $0.photoIDs.contains("r1") })
        wordless.edits.setWordless(true, on: page)
        model2.updateOptions(wordless, locale: en)
        // Any other change keeps the pages on screen until the new ones are there.
        #expect(model2.plan == nil)
        #expect(model2.shownPlan != nil)
        await model2.waitForCurrentTasksForTesting()
        model2.startExport { _, _ in (synthetic, .sharedPreview) }
        await model2.waitForCurrentTasksForTesting()
        let wordlessFile = try #require(model2.sharePayload)
        let wordlessText = try #require(PDFDocument(url: wordlessFile.url)?.string)
        #expect(!wordlessText.contains("Own sunrise note."))
        model2.runner.cleanupShare()
        await model2.load(year: 2025, options: partnerOff, locale: en) { nil }
        #expect(model2.shownPlan == nil)
    }

    @MainActor
    @Test func collectYearRecapDataPopulatesPersonIDsAndPartnerFavoriteForAllThreeSmartCollections() async throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let container = try ModelContainer(
            for: MediaItem.self, Memory.self, Comment.self, Favorite.self, Place.self, Trip.self, Person.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let date = cal.date(from: DateComponents(year: 2026, month: 5, day: 14, hour: 18))!
        let city = Place(id: "city-lisbon", name: "Lisbon", kind: .city, latitude: 38.72, longitude: -9.14)
        let item = MediaItem(
            id: "photo-both", captureDate: date, latitude: 38.72, longitude: -9.14,
            width: 1200, height: 900, place: city, localDayKey: "2026-05-14"
        )
        let ownMem = Memory(id: "mem-own", text: "Golden hour tram.", author: .me, createdAt: date, mediaItem: item)
        let partnerMem = Memory(id: "mem-partner", text: "Warm pastel de nata.", author: .partner, createdAt: date.addingTimeInterval(60), mediaItem: item)
        let partnerFav = Favorite(mediaID: item.id, accountID: "partner-account-1", isFavorite: true, mediaItem: item)
        context.insert(city); context.insert(item); context.insert(ownMem); context.insert(partnerMem); context.insert(partnerFav)
        item.setFavorite(true, context: context)
        try context.save()

        let couple = RecapCouplePeople(mePersonID: "person-me", partnerPersonID: "person-partner")
        let data = try #require(await MemoryBookCollector.collectYearRecapData(
            year: 2026, container: container, couple: couple,
            myPhotoIDs: [item.id], partnerPhotoIDs: [item.id],
            myName: "Alex", partnerName: "Sam", calendar: cal
        ))

        let moment = try #require(data.moments.first { $0.id == item.id })
        #expect(moment.personIDs == Set(["person-me", "person-partner"]))
        #expect(moment.isOwnFavorite == true)
        #expect(moment.isPartnerFavorite == true)

        let byKind = Dictionary(uniqueKeysWithValues: data.collections.map { ($0.kind, $0) })
        #expect(byKind[.bothOfUsInFrame]?.photoIDs == [item.id])
        #expect(byKind[.bothFavorited]?.photoIDs == [item.id])
        #expect(byKind[.fullOfStories]?.photoIDs == [item.id])
    }

    @MainActor
    @Test func tempExportRunnerPDFProgressRaceNeverWedgesFooterAndCleansUpTempDirs() async throws {
        let before = Self.currentExportTempEntries()
        let runner = PhoneTempExportRunner()
        final class ProgressBox: @unchecked Sendable { var report: (@Sendable (MemoryBookProgress) -> Void)? }

        // 1. Late progress callback arriving after Stop must never re-populate progress or wedge footer,
        // and the created temp export directory must be deleted.
        let stopBox = ProgressBox()
        let (enteredStop, enteredStopCont) = AsyncStream<Void>.makeStream()
        let (releaseStop, releaseStopCont) = AsyncStream<Void>.makeStream()
        runner.startPDF(
            fileName: "StoppedBook",
            initialProgress: MemoryBookProgress(done: 0, total: 5, dayLabel: "Day 1")
        ) { destination, report in
            stopBox.report = report
            try Data("partial".utf8).write(to: destination)
            enteredStopCont.yield(); enteredStopCont.finish()
            for await _ in releaseStop { break }
            try Task.checkCancellation()
            return destination
        }
        for await _ in enteredStop { break }
        runner.stop()
        #expect(runner.isExporting == false)
        #expect(runner.progress == nil)
        #expect(runner.sharePayload == nil)

        stopBox.report?(MemoryBookProgress(done: 4, total: 5, dayLabel: "Late after stop"))
        releaseStopCont.yield(); releaseStopCont.finish()
        try await Task.sleep(for: .milliseconds(80))
        #expect(runner.isExporting == false)
        #expect(runner.progress == nil)
        #expect(runner.sharePayload == nil)
        #expect(Self.currentExportTempEntries().subtracting(before).isEmpty)

        // 2. Late progress callback arriving after normal completion must never re-wedge footer.
        let doneBox = ProgressBox()
        runner.startPDF(
            fileName: "FinishedBook",
            initialProgress: MemoryBookProgress(done: 0, total: 2, dayLabel: "Cover")
        ) { destination, report in
            doneBox.report = report
            report(MemoryBookProgress(done: 2, total: 2, dayLabel: "Cover"))
            try Data("pdf-bytes".utf8).write(to: destination)
            return destination
        }
        await runner.waitForExportForTesting()
        #expect(runner.isExporting == false)
        #expect(runner.progress == nil)
        let payload = try #require(runner.sharePayload)
        doneBox.report?(MemoryBookProgress(done: 2, total: 2, dayLabel: "Late after done"))
        try await Task.sleep(for: .milliseconds(60))
        #expect(runner.isExporting == false)
        #expect(runner.progress == nil)
        runner.cleanupShare()
        #expect(!FileManager.default.fileExists(atPath: payload.url.path))
        #expect(Self.currentExportTempEntries().subtracting(before).isEmpty)

        // 3. Export throwing an error must clean up its MomentsExport-* temp directory.
        runner.startPDF(
            fileName: "BrokenBook",
            initialProgress: MemoryBookProgress(done: 0, total: 1, dayLabel: "Cover")
        ) { destination, _ in
            try Data("partial".utf8).write(to: destination)
            throw CocoaError(.fileWriteNoPermission)
        }
        await runner.waitForExportForTesting()
        #expect(runner.isExporting == false)
        #expect(runner.progress == nil)
        #expect(runner.isError == true)
        #expect(runner.sharePayload == nil)
        #expect(Self.currentExportTempEntries().subtracting(before).isEmpty)
    }

    @Test func chapterBookSnapshotCapsLargeChaptersAndUpdatesPartnerCountsOffMain() {
        let photos: [MemoryBookPhoto] = (0..<135).map { idx in
            var memories: [MemoryBookMemory] = []
            if idx == 133 { memories.append(MemoryBookMemory(text: "Own sunset note.", isOwn: true)) }
            if idx == 134 { memories.append(MemoryBookMemory(text: "Partner sunset note.", isOwn: false)) }
            return MemoryBookPhoto(id: "c-\(idx)", memories: memories)
        }
        let doc = MemoryBookDocument(title: "Long Road Trip", days: [MemoryBookDay(id: "d1", photos: photos)])
        let book = MemoryBookCollector.Book(document: doc, sources: [:], previewOnlyIDs: [])
        let words = MemoryBookExporter.strings(myName: "Alex", partnerName: "Sam")

        let allWithPartner = PhoneChapterBookSnapshot.build(
            book: book, choices: .init(options: MemoryBookOptions(photos: .all, includesPartnerWriting: true)),
            words: words, offsets: [:], preferredCover: nil
        )
        #expect(allWithPartner.prepared.photos.count == MemoryBookPlan.iOSMaxPhotos)
        #expect(allWithPartner.omittedPhotos == 15)
        #expect(allWithPartner.withMemoriesCount == 2)
        #expect(allWithPartner.allPhotosCount == 135)
        #expect(Set(allWithPartner.prepared.photos.map(\.id)).contains("c-133"))
        #expect(Set(allWithPartner.prepared.photos.map(\.id)).contains("c-134"))

        let ownOnly = PhoneChapterBookSnapshot.build(
            book: book, choices: .init(options: MemoryBookOptions(photos: .all, includesPartnerWriting: false)),
            words: words, offsets: [:], preferredCover: nil
        )
        #expect(ownOnly.withMemoriesCount == 1)
        #expect(ownOnly.prepared.photos.count == MemoryBookPlan.iOSMaxPhotos)
        #expect(ownOnly.omittedPhotos == 15)
        let capNote = PhoneExportStatus.iOSPhotoCapNote(omitted: ownOnly.omittedPhotos)
        #expect(capNote.contains("\(MemoryBookPlan.iOSMaxPhotos)"))
        #expect(capNote.contains("15"))
    }

    /// Six photos of one day, three of them with words, so three can stand in.
    private static func chapterBook() -> MemoryBookCollector.Book {
        let photos: [MemoryBookPhoto] = (0..<6).map { index in
            MemoryBookPhoto(id: "p\(index)", memories: index < 3 ? [MemoryBookMemory(text: "words-\(index)", isOwn: true)] : [])
        }
        let document = MemoryBookDocument(title: "Coast", days: [MemoryBookDay(id: "d1", photos: photos)])
        return MemoryBookCollector.Book(document: document, sources: [:], previewOnlyIDs: [])
    }

    private static func chapterSnapshot(_ choices: PhoneChapterBookSnapshot.Choices) -> PhoneChapterBookSnapshot {
        PhoneChapterBookSnapshot.build(
            book: chapterBook(), choices: choices, words: MemoryBookExporter.strings(myName: "Alex", partnerName: "Sam"),
            offsets: [:], preferredCover: nil
        )
    }

    @Test func chapterBookStartsAsA5AndFollowsThePaperChosen() {
        var choices = PhoneChapterBookSnapshot.Choices()
        #expect(choices.pageSize == .a5)
        for size in MemoryBookPageSize.allCases {
            choices.pageSize = size
            #expect(Self.chapterSnapshot(choices).plan.metrics == size.albumMetrics)
        }
    }

    @Test func chapterBookPageChangesReachThePlanAndTheSavedFile() async throws {
        var choices = PhoneChapterBookSnapshot.Choices()
        let automatic = Self.chapterSnapshot(choices)
        let page = try #require(automatic.plan.pages.compactMap(\.album).first { $0.photoIDs.contains("p1") })
        #expect(automatic.plan.spares[page.sectionID] == ["p3", "p4", "p5"])
        #expect(page.choices(for: "p1", spares: ["p3", "p4"]) == ["p3", "p4"])
        choices.edits.swap("p1", for: "p4", on: page)

        let swapped = Self.chapterSnapshot(choices)
        #expect(Set(swapped.plan.document.photos.map(\.id)) == ["p0", "p4", "p2"])
        let changed = try #require(swapped.plan.pages.compactMap(\.album).first { $0.photoIDs.contains("p4") })
        #expect(choices.edits.changes(changed))
        // The photo that was there first can come back.
        #expect(changed.choices(for: "p4", spares: ["p3", "p5"]) == ["p1", "p3", "p5"])

        let url = FileManager.default.temporaryDirectory.appending(path: "PhoneAlbum-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let image = Self.makeSyntheticImage()
        _ = try await MemoryBookExporter.export(
            swapped.prepared, sources: [:], format: .pdf, strings: MemoryBookExporter.strings(myName: "Alex", partnerName: "Sam"), to: url,
            pageSize: choices.pageSize, edits: choices.edits, everything: swapped.everything,
            imageLoader: { _, _ in (image, .sharedPreview) }, progress: { _ in }
        )
        let file = try #require(PDFDocument(url: url))
        let text = try #require(file.string)
        #expect(file.pageCount == swapped.plan.pages.count)
        #expect(text.contains("words-0") && !text.contains("words-1"))
        let box = try #require(file.page(at: 0)).bounds(for: .mediaBox)
        #expect(abs(Double(box.width) - MemoryBookPageSize.a5.metrics.pageWidth) < 1)
    }

    @Test func aBookWithThePartnersWordsLeavesTheScreenWhenTheyAreSwitchedOff() {
        let withPartner = PhoneChapterBookSnapshot.Choices()
        var without = withPartner, onA4 = withPartner
        without.options.includesPartnerWriting = false
        onA4.pageSize = .a4
        #expect(!Self.chapterSnapshot(withPartner).canStay(for: without))
        #expect(Self.chapterSnapshot(withPartner).canStay(for: onA4))
        #expect(Self.chapterSnapshot(without).canStay(for: withPartner))
    }

    @Test func theOpenPageStaysInViewUntilItIsGone() throws {
        let pages = Self.chapterSnapshot(.init()).plan.pages
        let index = try #require(pages.firstIndex { $0.album != nil })
        let page = try #require(pages[index].album)
        var browsing = PhoneAlbumBrowsing()
        browsing.follow(in: pages)
        #expect(browsing.spread == 0)
        browsing.open(page)
        browsing.follow(in: pages)
        #expect(browsing.path == [.page])
        #expect(browsing.spread == (index + 1) / 2)
        browsing.path.append(.swap(photoID: "p0"))
        browsing.follow(in: [pages[0]])
        #expect(browsing.path.isEmpty)
    }

    @Test func yearRecapPDFPolicyIOSCapsAllWithMemoriesAndReportsOmittedCount() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        var moments: [RecapMomentInput] = []
        var photosByID: [String: MemoryBookPhoto] = [:]
        for idx in 0..<130 {
            let month = (idx % 12) + 1
            let day = (idx / 12) + 1
            let date = cal.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12))!
            let id = String(format: "y-%03d", idx)
            let dayKey = String(format: "2026-%02d-%02d", month, day)
            moments.append(RecapMomentInput(id: id, captureDate: date, localDayKey: dayKey, hasOwnMemory: true, cityName: "Kyoto"))
            photosByID[id] = MemoryBookPhoto(id: id, date: date, placeName: "Kyoto", memories: [MemoryBookMemory(text: "Memory \(idx)", isOwn: true)])
        }
        let recap = try #require(YearRecapBuilder.build(year: 2026, from: moments, couple: RecapCouplePeople(), calendar: cal))
        let data = YearRecapPDFData(
            year: 2026, recap: recap, moments: moments, collections: [],
            photosByID: photosByID, sources: [:], photoTimeZoneOffsets: [:],
            routeStops: [], myName: "Alex", partnerName: "Sam"
        )
        let en = Locale(identifier: "en_US")
        let opts = YearRecapPDFOptions(scope: .allWithMemories)

        let iosPlan = MemoryBookPDF.yearRecapPlan(data: data, options: opts, locale: en, calendar: cal, policy: .iOSDefault)
        #expect(iosPlan.uniquePhotoCount == MemoryBookPlan.iOSMaxPhotos)
        #expect(iosPlan.omittedPhotoCount == 10)

        let macPlan = MemoryBookPDF.yearRecapPlan(data: data, options: opts, locale: en, calendar: cal, policy: .default)
        #expect(macPlan.uniquePhotoCount == 130)
        #expect(macPlan.omittedPhotoCount == 0)
    }

    @Test func chapterMemoryBookExporterEndToEndOnIOSExcludesPartnerWhenOffAndCleansUpOnCancel() async throws {
        let before = Self.currentExportTempEntries()
        let synthetic = Self.makeSyntheticImage()
        let doc = MemoryBookDocument(
            title: "Lisbon Walk",
            chapterMemories: [
                MemoryBookNote(text: "Own chapter intro.", isOwn: true),
                MemoryBookNote(text: "Partner secret chapter intro.", isOwn: false),
            ],
            days: [
                MemoryBookDay(
                    id: "d1",
                    placeNotes: [MemoryBookPlaceNote(placeName: "Alfama", text: "Partner secret place tip.", isOwn: false)],
                    photos: [
                        MemoryBookPhoto(
                            id: "p1",
                            placeName: "Alfama",
                            memories: [
                                MemoryBookMemory(
                                    text: "Own sunny tram memory.", isOwn: true,
                                    comments: [MemoryBookComment(text: "Partner secret reply.", isOwn: false)]
                                ),
                                MemoryBookMemory(text: "Partner secret memory.", isOwn: false),
                            ]
                        ),
                    ]
                ),
            ]
        )
        let prepared = MemoryBookPlan.prepared(doc, options: MemoryBookOptions(photos: .all, includesPartnerWriting: false))
        let words = MemoryBookExporter.strings(myName: "Alex", partnerName: "", hasPartnerWriting: false)

        let outcome = await PhoneExportService.runTempPDFExport(fileName: "Lisbon Walk") { destination in
            try await MemoryBookExporter.export(
                prepared, sources: [:], format: .pdf, strings: words, to: destination,
                imageLoader: { _, _ in (synthetic, .sharedPreview) }, progress: { _ in }
            ).url
        }
        guard case let .success(url) = outcome else {
            Issue.record("Expected chapter PDF export to succeed")
            return
        }
        defer { PhoneExportService.cleanupTemporaryFile(url) }
        let pdfText = try #require(PDFDocument(url: url)?.string)
        #expect(pdfText.contains("Own chapter intro."))
        #expect(pdfText.contains("Own sunny tram memory."))
        #expect(!pdfText.contains("Partner secret chapter intro."))
        #expect(!pdfText.contains("Partner secret memory."))
        #expect(!pdfText.contains("Partner secret reply."))
        #expect(!pdfText.contains("Partner secret place tip."))

        PhoneExportService.cleanupTemporaryFile(url)
        #expect(Self.currentExportTempEntries().subtracting(before).isEmpty)

        // Cancellation mid-export must throw CancellationError and leave zero temp directories.
        let (entered, enteredCont) = AsyncStream<Void>.makeStream()
        let (release, releaseCont) = AsyncStream<Void>.makeStream()
        let cancelTask = Task {
            await PhoneExportService.runTempPDFExport(fileName: "Cancelled Book") { destination in
                try await MemoryBookExporter.export(
                    prepared, sources: [:], format: .pdf, strings: words, to: destination,
                    imageLoader: { _, _ in
                        enteredCont.yield(); enteredCont.finish()
                        for await _ in release { break }
                        return (synthetic, .sharedPreview)
                    },
                    progress: { _ in }
                ).url
            }
        }
        for await _ in entered { break }
        cancelTask.cancel()
        releaseCont.yield(); releaseCont.finish()
        let cancelled = await cancelTask.value
        if case let .failure(err) = cancelled {
            #expect(err is CancellationError)
        } else {
            Issue.record("Expected CancellationError when chapter PDF export is cancelled")
        }
        #expect(Self.currentExportTempEntries().subtracting(before).isEmpty)
    }
}

private struct PDFPrintPixelSize: Equatable {
    let width: Int
    let height: Int
}

private final class PDFPrintPixelRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [PDFPrintPixelSize] = []

    func record(_ pixels: (width: Int, height: Int)) {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(PDFPrintPixelSize(width: pixels.width, height: pixels.height))
    }

    var values: [PDFPrintPixelSize] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}
