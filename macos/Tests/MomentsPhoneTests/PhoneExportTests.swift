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

    @Test func postcardRendererGeneratesTwoPagePDFAndPreviewOnIOS() throws {
        let image = Self.makeSyntheticImage()
        var content = PostcardContent()
        content.template = .border
        content.dateText = "May 14, 2026"
        content.placeText = "Lisbon"
        content.message = "Evening tram up the steep lane."
        content.stampLabel = "STAMP"

        #expect(PostcardRenderer.previewImage(.front, content, image: image, pixelWidth: 400) != nil)
        #expect(PostcardRenderer.previewImage(.back, content, image: image, pixelWidth: 400) != nil)

        let pdfData = try #require(PostcardRenderer.pdfData(content, image: image))
        let provider = try #require(CGDataProvider(data: pdfData as CFData))
        let doc = try #require(CGPDFDocument(provider))
        #expect(doc.numberOfPages == 2)

        let tempURL = try PhoneExportService.writeTemporaryFile(pdfData, fileName: "Postcard", ext: "pdf")
        #expect(tempURL.path.hasPrefix(FileManager.default.temporaryDirectory.path))
        #expect(FileManager.default.fileExists(atPath: tempURL.path))
        PhoneExportService.cleanupTemporaryFile(tempURL)
        #expect(!FileManager.default.fileExists(atPath: tempURL.path))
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
}
