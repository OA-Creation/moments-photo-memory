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
}
