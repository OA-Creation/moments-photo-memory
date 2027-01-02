import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// What a stub service and a stub wait did.
@MainActor
private final class SendTally {
    private(set) var count = 0
    private(set) var isDeleted = false
    func add() { count += 1 }
    func deletePhoto() { isDeleted = true }
}

/// Picking chapter covers: Vision on this Mac (aesthetics, sharpness,
/// saliency), the thumbnails sent to the AI, and the runner's rules (a
/// cover chosen by hand wins, the AI is asked once, new photos pick again).
/// All pictures are drawn here; nothing is read from disk.
@MainActor
final class ChapterCoverTests: XCTestCase {
    // MARK: Pictures

    /// A made-up landscape: sky, ground, and a bright disc where the eye goes.
    private func landscape(width: Int = 640, height: Int = 480, disc: CGPoint = CGPoint(x: 0.25, y: 0.3)) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        let colors = [CGColor(red: 0.35, green: 0.55, blue: 0.85, alpha: 1), CGColor(red: 0.85, green: 0.9, blue: 0.95, alpha: 1)] as CFArray
        let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
        context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: height), end: CGPoint(x: 0, y: height / 3), options: [])
        context.setFillColor(CGColor(red: 0.25, green: 0.4, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height / 3))
        // `disc` is from the top left; CoreGraphics draws from the bottom left.
        let radius = Double(min(width, height)) * 0.12
        let centre = CGPoint(x: disc.x * Double(width), y: (1 - disc.y) * Double(height))
        context.setFillColor(CGColor(red: 0.95, green: 0.3, blue: 0.1, alpha: 1))
        context.fillEllipse(in: CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2))
        return context.makeImage()!
    }

    /// Fine black and white squares, sharp or smeared.
    private func checks(blurred: Bool) -> CGImage {
        let small = 64
        let context = CGContext(
            data: nil, width: small, height: small, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        )!
        for y in 0..<small {
            for x in 0..<small where (x + y) % 2 == 0 {
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        let tile = context.makeImage()!
        let size = 512
        let big = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        )!
        big.interpolationQuality = blurred ? .high : .none
        if blurred {
            // Down to a few pixels and back up: only a soft wash is left.
            let tiny = CGContext(
                data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            )!
            tiny.interpolationQuality = .high
            tiny.draw(tile, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            big.draw(tiny.makeImage()!, in: CGRect(x: 0, y: 0, width: size, height: size))
        } else {
            big.draw(tile, in: CGRect(x: 0, y: 0, width: size, height: size))
        }
        return big.makeImage()!
    }

    // MARK: Vision on this Mac

    /// The owner's Mac has no Apple Intelligence; this runs on it whenever
    /// `macos.yml` runs there, and on GitHub's Macs otherwise.
    func testAestheticsScoringWorksOnThisMac() throws {
        let scores = ChapterCoverLooks.aesthetics(of: landscape())
        let version: String = ProcessInfo.processInfo.operatingSystemVersionString
        let unwrapped = try XCTUnwrap(scores, "Vision gave no aesthetics score on macOS \(version)")
        XCTAssertTrue((-1.0...1.0).contains(unwrapped.overall))
        XCTContext.runActivity(named: "aesthetics \(unwrapped.overall), utility \(unwrapped.isUtility), macOS \(version)") { _ in }
    }

    /// Vision runs on its lane (`VisionLane`): twice as many looks and scene
    /// readings at once as the Mac has cores all come back. Each run on a
    /// task's own thread instead, they could all wait on Vision for good, as
    /// on a three-core cloud Mac on 12-07 (the chapter judge's scenes and two
    /// cover passes held every task thread, and the Chapters page's work never
    /// finished).
    func testMoreVisionRequestsAtOnceThanCoresAllComeBack() async {
        let image: CGImage = landscape()
        let callers: Int = ProcessInfo.processInfo.activeProcessorCount * 2
        let done = expectation(description: "every look and scene reading came back")
        done.expectedFulfillmentCount = callers
        for _ in 0..<callers {
            Task.detached(priority: .utility) {
                _ = await VisionLane.run { () -> CoverLook in ChapterCoverLooks.look(at: image) }
                _ = await VisionLane.run { () -> [String] in ChapterEvidenceBuilder.sceneWords(in: image) }
                done.fulfill()
            }
        }
        await fulfillment(of: [done], timeout: 180)
    }

    func testSharpnessTellsBlurredFromSharp() {
        let sharp: Double = ImageSharpness.laplacianVariance(of: checks(blurred: false))
        let soft: Double = ImageSharpness.laplacianVariance(of: checks(blurred: true))
        XCTAssertGreaterThan(sharp, soft * 10)
        XCTAssertEqual(ImageSharpness.laplacianVariance(of: checks(blurred: false)), PhotoStackAnalyzer.sharpness(of: checks(blurred: false)))
    }

    func testFocusFollowsWhatStandsOut() throws {
        let left = try XCTUnwrap(ChapterCoverLooks.focus(of: landscape(disc: CGPoint(x: 0.2, y: 0.3))))
        let right = try XCTUnwrap(ChapterCoverLooks.focus(of: landscape(disc: CGPoint(x: 0.8, y: 0.3))))
        XCTAssertLessThan(left.x, right.x)
        XCTAssertLessThan(left.x, 0.5)
        XCTAssertGreaterThan(right.x, 0.5)
    }

    func testTheThumbnailSentIsSmallAndCarriesNoMetadata() throws {
        let data = try XCTUnwrap(ChapterCoverLooks.jpeg(landscape(width: 1_600, height: 1_200)))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, 512)
        XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, 384)
        XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        XCTAssertNil(exif[kCGImagePropertyExifDateTimeOriginal])
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        XCTAssertNil(tiff[kCGImagePropertyTIFFMake])
        XCTAssertNil(tiff[kCGImagePropertyTIFFModel])
        // A thumbnail already small enough keeps its size.
        let small = try XCTUnwrap(ChapterCoverLooks.jpeg(landscape(width: 400, height: 300)))
        let smallSource = try XCTUnwrap(CGImageSourceCreateWithData(small as CFData, nil))
        let smallProperties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(smallSource, 0, nil) as? [CFString: Any])
        XCTAssertEqual(smallProperties[kCGImagePropertyPixelWidth] as? Int, 400)
    }

    // MARK: The runner

    /// Kept for the length of a test, so its context stays valid.
    private var container: ModelContainer?
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUp() async throws {
        suiteName = "ChapterCoverTests-\(UUID().uuidString)"
        defaults = temporaryDefaults(suiteName)
    }

    override func tearDown() async throws {
        container = nil
    }

    /// What the stub AI saw.
    private final class AIRecord {
        var prompts: [CoverPrompt] = []
        var imageCounts: [Int] = []
        var answer = "{\"photo\": 2}"
        var failure: ChapterCoverAI.Failure?
        /// How long the stub takes to answer.
        var delay: Duration = .zero
    }

    /// The photo's number in its id ("p7" is 7): the stub thumbnails carry
    /// it as their width, so the stub look can tell them apart.
    private static func number(_ id: String) -> Int {
        Int(id.drop { !$0.isNumber }) ?? 0
    }

    /// The day the stub runner thinks it is.
    private var today = 100

    /// `readable` says which photos' thumbnails can be read.
    private func runner(ai: AIRecord?, readable: @escaping (String) -> Bool = { (_: String) -> Bool in true }) -> ChapterCoverRunner {
        var tools = ChapterCoverRunner.Tools { (item: MediaItem) async -> CGImage? in
            guard readable(item.id) else { return nil }
            let width: Int = 100 + ChapterCoverTests.number(item.id)
            let context = CGContext(
                data: nil, width: width, height: 75, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            )!
            return context.makeImage()
        }
        tools.decisions = defaults
        // Later photos look better: p14 best.
        tools.look = { (image: CGImage) -> CoverLook in
            CoverLook(aesthetics: Double(image.width - 100) / 20, isUtility: false, sharpness: 500)
        }
        tools.focus = { (_: CGImage) -> CoverFocus? in CoverFocus(x: 0.25, y: 0.75) }
        tools.today = { [unowned self] () -> Int in self.today }
        tools.asker = {
            guard let ai else { return nil }
            return ChapterCoverAI.Asker(setup: "stub") { (prompt: CoverPrompt, jpegs: [Data]) async throws -> String in
                ai.prompts.append(prompt)
                ai.imageCounts.append(jpegs.count)
                if ai.delay > .zero { try? await Task.sleep(for: ai.delay) }
                if let failure = ai.failure { throw failure }
                return ai.answer
            }
        }
        return ChapterCoverRunner(tools: tools)
    }

    /// One chapter of `wide` wide photos (p0…), a tall one and a video.
    /// p1 has a memory written on it.
    private func chapter(id: String = "trip-a", wide: Int = 15) throws -> (trip: TimelineTrip, items: [String: MediaItem]) {
        let container: ModelContainer = try self.container ?? MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context: ModelContext = container.mainContext
        var snapshots: [TimelineItemSnapshot] = []
        var items: [String: MediaItem] = [:]
        func add(_ id: String, width: Int, height: Int, kind: MediaKind = .photo, memory: String? = nil) {
            let item = MediaItem(id: id, kind: kind, width: width, height: height)
            context.insert(item)
            items[id] = item
            let memories: [TimelineMemorySnippet] = memory.map { [TimelineMemorySnippet(id: "m-\(id)", text: $0, authorRaw: "local-me")] } ?? []
            snapshots.append(TimelineItemSnapshot(id: id, kindRaw: kind.rawValue, tripID: id, memories: memories, dayKey: "2001-02-03"))
        }
        // Photos of another chapter get ids of their own ("trip-b-p0").
        let prefix: String = id == "trip-a" ? "" : "\(id)-"
        for index in 0..<wide {
            add("\(prefix)p\(index)", width: 4_000, height: 3_000, memory: index == 1 ? "We swam here at dawn" : nil)
        }
        add("\(prefix)t40", width: 3_000, height: 4_000)
        add("\(prefix)v41", width: 1_920, height: 1_080, kind: .video)
        let place = TimelinePlace(id: "\(id)-place", date: nil, name: nil, cityName: nil, items: snapshots)
        let day = TimelineDay(id: "\(id)-day", date: nil, events: [.place(place)], memoryKey: "2001-02-03")
        return (TimelineTrip(id: id, name: "", days: [day], startDate: nil), items)
    }

    private func book() -> ChapterCoverBook {
        ChapterCoverStore.book(defaults: defaults)
    }

    func testTheDeviceShortListsAndTheAIChoosesOnce() async throws {
        let (trip, items) = try chapter()
        let words = CollectionMemory(scope: .trip, scopeKey: trip.id, text: "Best weekend of the year")
        let ai = AIRecord()
        let runner = runner(ai: ai)
        await runner.run(chapters: [trip], chosen: [:], itemByID: items, memories: [words], context: nil, askAI: true)

        let pick = try XCTUnwrap(book().picks[trip.id])
        XCTAssertEqual(pick.shortlist.count, 12)
        XCTAssertEqual(pick.shortlist.first, "p14")
        XCTAssertFalse(pick.shortlist.contains("t40"), "tall photos stay out while there are enough wide ones")
        XCTAssertFalse(pick.shortlist.contains("v41"), "videos are never covers")
        XCTAssertEqual(ai.imageCounts, [12])
        XCTAssertEqual(pick.itemID, pick.shortlist[1], "the AI's answer, photo 2")
        XCTAssertTrue(pick.byAI)
        XCTAssertTrue(pick.askedAI)
        let question: String = try XCTUnwrap(ai.prompts.first?.question)
        XCTAssertTrue(question.contains("Best weekend of the year"))
        XCTAssertTrue(question.contains("We swam here at dawn"))
        XCTAssertEqual(book().focus[pick.itemID], CoverFocus(x: 0.25, y: 0.75))

        // The same photos again: nothing to do, and the AI is not asked again.
        await runner.run(chapters: [trip], chosen: [:], itemByID: items, memories: [words], context: nil, askAI: true)
        XCTAssertEqual(ai.imageCounts, [12])
        XCTAssertEqual(book().picks[trip.id], pick)
    }

    func testACoverChosenByHandIsNeverPickedOrSent() async throws {
        let (trip, items) = try chapter()
        let ai = AIRecord()
        await runner(ai: ai).run(chapters: [trip], chosen: [trip.id: "p0"], itemByID: items, memories: [], context: nil, askAI: true)
        XCTAssertNil(book().picks[trip.id])
        XCTAssertTrue(ai.prompts.isEmpty)
        XCTAssertNotNil(book().focus["p0"], "the hand-chosen cover is still cropped around what stands out")
        XCTAssertEqual(
            ChapterCoverStore.covers(chosen: [trip.id: "p0"], picked: [trip.id: "p9", "other": "x"], chapters: [trip]),
            [trip.id: "p0", "other": "x"]
        )
    }

    func testAHandChosenCoverThatLeftItsChapterGivesWayToThePick() async throws {
        let (trip, items) = try chapter()
        let ai = AIRecord()
        await runner(ai: ai).run(chapters: [trip], chosen: [trip.id: "elsewhere"], itemByID: items, memories: [], context: nil, askAI: true)
        let picked: String = try XCTUnwrap(book().picks[trip.id]?.itemID)
        XCTAssertEqual(ai.prompts.count, 1)
        // The card and the opened chapter show the pick, not the first photo.
        XCTAssertEqual(
            ChapterCoverStore.covers(chosen: [trip.id: "elsewhere"], picked: book().picks.mapValues(\.itemID), chapters: [trip]),
            [trip.id: picked]
        )
    }

    func testWhileImportingOnlyTheDevicePicks() async throws {
        let (trip, items) = try chapter()
        let ai = AIRecord()
        await runner(ai: ai).run(chapters: [trip], chosen: [:], itemByID: items, memories: [], context: nil, askAI: false)
        XCTAssertEqual(book().picks[trip.id]?.itemID, "p14")
        XCTAssertEqual(book().picks[trip.id]?.askedAI, false)
        XCTAssertTrue(ai.prompts.isEmpty)
        // Once the import is done, it is asked.
        await runner(ai: ai).run(chapters: [trip], chosen: [:], itemByID: items, memories: [], context: nil, askAI: true)
        XCTAssertEqual(ai.prompts.count, 1)
    }

    func testARefusingSetupIsNotAskedAgain() async throws {
        let (trip, items) = try chapter()
        let ai = AIRecord()
        ai.failure = .refused
        let runner = runner(ai: ai)
        await runner.run(chapters: [trip], chosen: [:], itemByID: items, memories: [], context: nil, askAI: true)
        XCTAssertEqual(book().refusedSetup, "stub")
        XCTAssertEqual(book().picks[trip.id]?.itemID, "p14", "the device's first choice stands")
        XCTAssertEqual(book().picks[trip.id]?.askedAI, false)
        await runner.run(chapters: [trip], chosen: [:], itemByID: items, memories: [], context: nil, askAI: true)
        XCTAssertEqual(ai.prompts.count, 1)
    }

    func testAnUnreachableAIIsAskedOnALaterPass() async throws {
        let (trip, items) = try chapter()
        let ai = AIRecord()
        ai.failure = .later
        let runner = runner(ai: ai)
        await runner.run(chapters: [trip], chosen: [:], itemByID: items, memories: [], context: nil, askAI: true)
        XCTAssertNil(book().refusedSetup)
        XCTAssertEqual(book().picks[trip.id]?.askedAI, false)
        ai.failure = nil
        await runner.run(chapters: [trip], chosen: [:], itemByID: items, memories: [], context: nil, askAI: true)
        XCTAssertEqual(ai.prompts.count, 2)
        XCTAssertEqual(book().picks[trip.id]?.askedAI, true)
    }

    func testNewPhotosPickAgainWithoutAskingAgain() async throws {
        let (trip, items) = try chapter(wide: 15)
        let ai = AIRecord()
        ai.answer = "{\"photo\": 1}"
        let runner = runner(ai: ai)
        await runner.run(chapters: [trip], chosen: [:], itemByID: items, memories: [], context: nil, askAI: true)
        XCTAssertEqual(book().picks[trip.id]?.itemID, "p14")
        // Five better photos come in: the device looks again; the AI's
        // choice is still on the short list, so it stays.
        let (grown, grownItems) = try chapter(wide: 20)
        await runner.run(chapters: [grown], chosen: [:], itemByID: grownItems, memories: [], context: nil, askAI: true)
        XCTAssertEqual(book().picks[trip.id]?.shortlist.first, "p19")
        XCTAssertEqual(book().picks[trip.id]?.itemID, "p14")
        XCTAssertEqual(ai.prompts.count, 1)
    }

    func testAShelfStillBeingBuiltForgetsNothingAndGoneChaptersGoAfterAMonth() async throws {
        let (trip, items) = try chapter()
        let (other, otherItems) = try chapter(id: "trip-b", wide: 3)
        let ai = AIRecord()
        let runner = runner(ai: ai)
        await runner.run(chapters: [trip], chosen: [:], itemByID: items, memories: [], context: nil, askAI: true)
        let pick = try XCTUnwrap(book().picks[trip.id])
        XCTAssertTrue(pick.askedAI)
        // At launch, before the chapters are built, or with only some of them.
        await runner.run(chapters: [], chosen: [:], itemByID: items, memories: [], context: nil, askAI: true, shelfIsComplete: true)
        await runner.run(chapters: [other], chosen: [:], itemByID: otherItems, memories: [], context: nil, askAI: false, shelfIsComplete: true)
        XCTAssertEqual(book().picks[trip.id], pick)
        XCTAssertNotNil(book().focus[pick.itemID])
        await runner.run(chapters: [trip], chosen: [:], itemByID: items, memories: [], context: nil, askAI: true)
        XCTAssertEqual(ai.prompts.count, 1, "never asked twice about the same chapter")
        // A month away, then a first pass over a shelf still being built:
        // nothing is forgotten.
        today += ChapterCoverBook.keepDays + 5
        await runner.run(chapters: [other], chosen: [:], itemByID: otherItems, memories: [], context: nil, askAI: false)
        XCTAssertEqual(book().picks[trip.id]?.askedAI, true)
        // Gone from the whole shelf for a month: forgotten.
        await runner.run(chapters: [other], chosen: [:], itemByID: otherItems, memories: [], context: nil, askAI: false, shelfIsComplete: true)
        XCTAssertNil(book().picks[trip.id])
        XCTAssertNil(book().focus[pick.itemID])
        XCTAssertNotNil(book().picks[other.id])
    }

    func testAQuestionCutShortIsKeptAndNotSentAgain() async throws {
        let (trip, items) = try chapter()
        let ai = AIRecord()
        ai.delay = .milliseconds(300)
        let runner = runner(ai: ai)
        let first = Task { () -> Void in
            await runner.run(chapters: [trip], chosen: [:], itemByID: items, memories: [], context: nil, askAI: true)
        }
        var tries = 0
        while ai.prompts.isEmpty {
            tries += 1
            guard tries < 300 else { return XCTFail("the AI was never asked") }
            try await Task.sleep(for: .milliseconds(10))
        }
        // The chapters changed while the AI was thinking: the pass restarts.
        first.cancel()
        await runner.run(chapters: [trip], chosen: [:], itemByID: items, memories: [], context: nil, askAI: true)
        await first.value
        XCTAssertEqual(ai.prompts.count, 1)
        XCTAssertEqual(book().picks[trip.id]?.askedAI, true)
        XCTAssertEqual(book().picks[trip.id]?.byAI, true)
    }

    func testAnUnreachableAIIsNotAskedAboutTheNextChapterInTheSamePass() async throws {
        let (trip, items) = try chapter()
        let (other, otherItems) = try chapter(id: "trip-b", wide: 3)
        let ai = AIRecord()
        ai.failure = .later
        await runner(ai: ai).run(chapters: [trip, other], chosen: [:], itemByID: items.merging(otherItems) { $1 }, memories: [], context: nil, askAI: true)
        XCTAssertEqual(ai.prompts.count, 1)
        XCTAssertNotNil(book().picks[other.id], "the device still picks")
    }

    func testThumbnailsThatCannotBeReadSendNothingAndMarkNothing() async throws {
        let (trip, items) = try chapter()
        let ai = AIRecord()
        await runner(ai: ai).run(chapters: [trip], chosen: [:], itemByID: items, memories: [], context: nil, askAI: false)
        await runner(ai: ai, readable: { (_: String) -> Bool in false }).run(chapters: [trip], chosen: [:], itemByID: items, memories: [], context: nil, askAI: true)
        XCTAssertTrue(ai.prompts.isEmpty)
        XCTAssertEqual(book().picks[trip.id]?.askedAI, false)
        // One short-listed photo that cannot be read here: the whole list or nothing.
        await runner(ai: ai, readable: { (id: String) -> Bool in id != "p13" }).run(chapters: [trip], chosen: [:], itemByID: items, memories: [], context: nil, askAI: true)
        XCTAssertTrue(ai.prompts.isEmpty)
        XCTAssertEqual(book().picks[trip.id]?.askedAI, false)
    }

    /// The pass holds the chapter as it was when it began: a photo deleted
    /// since, with a picture or words in the question, holds it back.
    func testAPhotoDeletedSinceThePassBeganIsNotSent() async throws {
        let (trip, items) = try chapter()
        for id in ["p13", "p1"] {
            let ai = AIRecord()
            let photo = try XCTUnwrap(items[id])
            photo.deletedAt = Date()
            await runner(ai: ai).run(chapters: [trip], chosen: [:], itemByID: items, memories: [], context: nil, askAI: true)
            XCTAssertTrue(ai.prompts.isEmpty, id)
            XCTAssertEqual(book().picks[trip.id]?.askedAI, false, id)
            photo.deletedAt = nil
        }
        let ai = AIRecord()
        await runner(ai: ai).run(chapters: [trip], chosen: [:], itemByID: items, memories: [], context: nil, askAI: true)
        XCTAssertEqual(ai.imageCounts, [12], "All there again: it goes")
    }

    /// p1 is not on the short list, but its words are in the question.
    func testWordsOfAPhotoGoneForGoodSinceThePassBeganAreNotSent() async throws {
        let (trip, items) = try chapter()
        let context = try XCTUnwrap(container?.mainContext)
        try context.save()
        context.delete(try XCTUnwrap(items["p1"]))
        try context.save()
        let ai = AIRecord()
        // The pass still holds the chapter with p1, as after a deletion half way.
        await runner(ai: ai).run(chapters: [trip], chosen: [:], itemByID: items.filter { $0.key != "p1" }, memories: [], context: nil, askAI: true)
        XCTAssertTrue(ai.prompts.isEmpty)
    }

    /// Recently Deleted while the question waits for the service.
    func testPicturesInLineAreNotSentOnceTheLeaveIsGone() async throws {
        let sends = SendTally()
        let endpoint = AIEndpoint(style: .openAICompatible, url: try XCTUnwrap(URL(string: "https://example.com/v1/chat/completions")), apiKey: "k", model: "some-model")
        let throttle = AIThrottle(sleep: { (_: TimeInterval) in await sends.deletePhoto() })
        let leave: AILeave.Check = { !sends.isDeleted }
        do {
            _ = try await AILeave.$current.withValue(leave) {
                try await ChapterCoverAI.send(CoverPrompt.make(photoCount: 1, memories: []), jpegs: [Data([1])], to: endpoint, throttle: throttle) { (request: URLRequest) in
                    await sends.add()
                    return (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!)
                }
            }
            XCTFail("It must not get an answer")
        } catch is CancellationError {}
        XCTAssertEqual(sends.count, 1)
        XCTAssertTrue(sends.isDeleted, "The wait happened")
    }

    func testNewPhotosThatCannotBeReadKeepThePickAndTheAsking() async throws {
        let (trip, items) = try chapter(wide: 15)
        let ai = AIRecord()
        await runner(ai: ai).run(chapters: [trip], chosen: [:], itemByID: items, memories: [], context: nil, askAI: true)
        let pick = try XCTUnwrap(book().picks[trip.id])
        XCTAssertTrue(pick.askedAI)
        // Photos come in while no thumbnail can be read (a drive is away).
        let (grown, grownItems) = try chapter(wide: 20)
        await runner(ai: ai, readable: { (_: String) -> Bool in false }).run(chapters: [grown], chosen: [:], itemByID: grownItems, memories: [], context: nil, askAI: true)
        XCTAssertEqual(book().picks[trip.id]?.itemID, pick.itemID)
        XCTAssertEqual(book().picks[trip.id]?.askedAI, true)
        // Readable again on a later launch: picked again, not asked again.
        await runner(ai: ai).run(chapters: [grown], chosen: [:], itemByID: grownItems, memories: [], context: nil, askAI: true)
        XCTAssertEqual(ai.prompts.count, 1)
        XCTAssertEqual(book().picks[trip.id]?.askedAI, true)
    }

    func testTheRequestCarriesTheThumbnailsAndNoKeyInTheBody() throws {
        let prompt = CoverPrompt.make(photoCount: 2, memories: [])
        let jpegs: [Data] = [Data([1, 2, 3]), Data([4, 5, 6])]
        let anthropic = AIEndpoint.anthropic(apiKey: "secret-key", model: ClaudeModel.haiku.rawValue)
        let request = try ChapterCoverAI.request(prompt, jpegs: jpegs, endpoint: anthropic)
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "secret-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21")
        XCTAssertNil(request.value(forHTTPHeaderField: "anthropic-beta"))
        XCTAssertEqual(request.timeoutInterval, 90)
        let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        XCTAssertFalse(body.contains("secret-key"))
        XCTAssertTrue(body.contains(jpegs[1].base64EncodedString()))
        let opus = try ChapterCoverAI.request(prompt, jpegs: jpegs, endpoint: AIEndpoint.anthropic(apiKey: "secret-key", model: ClaudeModel.opus.rawValue))
        XCTAssertEqual(opus.value(forHTTPHeaderField: "anthropic-beta"), "server-side-fallback-2026-07-01")
        let other = AIEndpoint(style: .openAICompatible, url: URL(string: "https://example.invalid/v1/chat/completions")!, apiKey: "k", model: "vision-model")
        let openAI = try ChapterCoverAI.request(prompt, jpegs: jpegs, endpoint: other)
        XCTAssertEqual(openAI.value(forHTTPHeaderField: "Authorization"), "Bearer k")
        // A new key is a new setup; the key itself is never in it.
        let renewed = AIEndpoint.anthropic(apiKey: "new-key", model: ClaudeModel.haiku.rawValue)
        XCTAssertNotEqual(ChapterCoverAI.setup(of: anthropic), ChapterCoverAI.setup(of: renewed))
        XCTAssertFalse(ChapterCoverAI.setup(of: anthropic).contains("secret"))
    }

    func testWhatEachFailureMeansForTheCover() {
        func failure(_ status: Int, _ body: String = "") -> ChapterCoverAI.Failure? {
            ChapterCoverAI.failure(AIFailure.http(status: status, body: Data(body.utf8)))
        }
        // The same setup gets the same no: not asked again until it changes.
        XCTAssertEqual(failure(400, #"{"error":{"message":"This model does not support image input."}}"#), .refused)
        XCTAssertEqual(failure(401), .refused)
        XCTAssertEqual(failure(403), .refused)
        XCTAssertEqual(failure(404, #"{"error":{"message":"The model `vision` does not exist","code":"model_not_found"}}"#), .refused)
        XCTAssertEqual(failure(413), .refused)
        XCTAssertEqual(failure(415), .refused)
        XCTAssertEqual(failure(422), .refused)
        XCTAssertEqual(ChapterCoverAI.failure(AIFailure.network(code: -1022)), .refused)
        // Comes right by itself, or after a top-up: a later pass.
        XCTAssertEqual(failure(402), .later)
        XCTAssertEqual(failure(400, #"{"type":"error","error":{"type":"invalid_request_error","message":"Your credit balance is too low to access the Anthropic API. Please go to Plans & Billing to upgrade or purchase credits."}}"#), .later)
        XCTAssertEqual(failure(403, #"{"error":{"message":"用户额度不足","type":"new_api_error","code":"insufficient_user_quota"}}"#), .later)
        XCTAssertEqual(failure(503, #"{"error":{"message":"当前分组 default 下对于模型 vision 无可用渠道","type":"new_api_error","code":"model_not_found"}}"#), .later)
        XCTAssertEqual(ChapterCoverAI.failure(AIFailure(.overloaded, status: 200, detail: "The answer was empty")), .later)
        XCTAssertEqual(failure(429, #"{"error":{"message":"You exceeded your current quota","code":"insufficient_quota"}}"#), .later)
        XCTAssertEqual(failure(429), .later)
        XCTAssertEqual(failure(500), .later)
        XCTAssertEqual(failure(529), .later)
        XCTAssertEqual(ChapterCoverAI.failure(AIFailure.network(code: -1009)), .later)
        XCTAssertEqual(ChapterCoverAI.failure(AIFailure.network(code: -1001, waited: 90)), .later)
        XCTAssertEqual(ChapterCoverAI.failure(AIFailure.network(code: -1004)), .later)
        XCTAssertEqual(ChapterCoverAI.failure(AIFailure.network(code: -1017)), .later)
        // The model answered without a choice: the device's pick stays.
        XCTAssertNil(ChapterCoverAI.failure(AIFailure(.refused, status: 200)))
        XCTAssertNil(ChapterCoverAI.failure(AIFailure.badAnswer("No text in the answer", answer: "{}", status: 200)))
    }

    func testOnlyACloudModelIsAsked() {
        var settings = AISettings()
        settings.enabled = true
        settings.engine = .onDevice
        settings.provider = .openAICompatible
        settings.model = "m"
        settings.baseURL = "https://example.invalid/v1"
        XCTAssertNil(ChapterCoverAI.asker(settings: settings, apiKey: { _ in "k" }))
        settings.engine = .cloud
        XCTAssertNotNil(ChapterCoverAI.asker(settings: settings, apiKey: { _ in "k" }))
        settings.enabled = false
        XCTAssertNil(ChapterCoverAI.asker(settings: settings, apiKey: { _ in "k" }))
    }
}
