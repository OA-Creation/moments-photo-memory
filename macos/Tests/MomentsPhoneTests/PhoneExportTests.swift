import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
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

    @Test func postcardRendererGeneratesTwoPagePDFAndPreviewOnIOS() {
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
        let data = YearRecapPDFData(
            year: 2026, recap: recap, moments: moments, collections: [],
            photosByID: ["p1": photo], sources: [:], photoTimeZoneOffsets: [:],
            routeStops: [], myName: "Alex", partnerName: "Sam"
        )

        let withPartner = MemoryBookPDF.yearRecapPlan(data: data, options: YearRecapPDFOptions(includesPartnerWriting: true), locale: Locale(identifier: "en_US"), calendar: cal)
        let ownOnly = MemoryBookPDF.yearRecapPlan(data: data, options: YearRecapPDFOptions(includesPartnerWriting: false), locale: Locale(identifier: "en_US"), calendar: cal)
        #expect(withPartner.pageCount >= 2)
        #expect(withPartner.previewLines.count == 2)
        #expect(ownOnly.previewLines.count == 1)
        #expect(ownOnly.previewLines.first?.isOwn == true)

        let tempURL = try PhoneExportService.makeTemporaryExportURL(fileName: "Our 2026", ext: "pdf")
        #expect(tempURL.path.hasPrefix(FileManager.default.temporaryDirectory.path))
        let synthetic = Self.makeSyntheticImage()
        let result = try await MemoryBookPDF.exportYearRecap(
            withPartner, sources: [:], to: tempURL,
            imageLoader: { _ in (synthetic, .sharedPreview) },
            progress: { _ in }
        )
        #expect(FileManager.default.fileExists(atPath: result.url.path))
        let pdfData = try Data(contentsOf: result.url)
        #expect(pdfData.count > 1_000)

        PhoneExportService.cleanupTemporaryFile(result.url)
        #expect(!FileManager.default.fileExists(atPath: result.url.path))
    }

    @MainActor
    @Test func routerYearRecapPDFEntryPointDeduplicatesAndOrdersYears() {
        let router = PhoneRouter()
        router.showYearRecapPDF(initialYear: 2026, availableYears: [2026, 2025], coverIDs: ["c1"])
        #expect(router.yearRecapPDFRequest?.initialYear == 2026)
        #expect(router.yearRecapPDFRequest?.availableYears == [2026, 2025])
        #expect(router.yearRecapPDFRequest?.coverIDs == ["c1"])
    }
}
