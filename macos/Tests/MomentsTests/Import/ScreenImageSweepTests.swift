import AppKit
import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import Vision
import XCTest
@testable import Moments

/// Order pages, forwarded screenshots and receipts that Apple Photos did not
/// mark as screenshots are hidden like screenshots; everything else stays.
/// Synthetic data only; the store is in memory and the checks file temporary.
@MainActor
final class ScreenImageSweepTests: XCTestCase {
    private var container: ModelContainer?
    private var checksURL: URL?
    /// An empty decision store of the test's own, never the library's.
    private let decisions = LibraryDecisions()

    override func tearDown() {
        if let checksURL { try? FileManager.default.removeItem(at: checksURL) }
        container = nil
        super.tearDown()
    }

    private func makeChecks() -> ScreenImageChecks {
        let url = FileManager.default.temporaryDirectory.appending(path: "screen-images-\(UUID().uuidString).json")
        checksURL = url
        return ScreenImageChecks(fileURL: url, rules: "test-rules")
    }

    /// A tiny image whose width tells the fake classifier what it shows.
    nonisolated private static func image(width: Int) -> CGImage? {
        let context = CGContext(data: nil, width: width, height: 1, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        return context?.makeImage()
    }

    nonisolated private static let screenWidth = 2
    nonisolated private static let unsureWidth = 3

    nonisolated private static func fakeLoad(_ photo: PhotoStackAnalyzer.PendingPhoto) async -> CGImage? {
        if photo.id.contains("no-image") { return nil }
        if photo.id.contains("unsure") { return image(width: unsureWidth) }
        return image(width: screenWidth)
    }

    nonisolated private static func fakeClassify(_ image: CGImage) -> ScreenImageSweep.Observations {
        if image.width == screenWidth {
            return [(identifier: "screenshot", confidence: 0.95), (identifier: "document", confidence: 0.5)]
        }
        return [(identifier: "screenshot", confidence: 0.6)]
    }

    private func makeLibrary() throws -> ModelContext {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        func add(_ id: String, latitude: Double? = nil, longitude: Double? = nil, kind: MediaKind = .photo, owner: String? = nil) -> MediaItem {
            let item = MediaItem(id: id, latitude: latitude, longitude: longitude, kind: kind, photosLocalIdentifier: "synthetic/\(id)")
            item.ownerAccountID = owner
            context.insert(item)
            return item
        }
        _ = add("synthetic-order-page")
        _ = add("synthetic-zero-location-page", latitude: 0, longitude: 0)
        _ = add("synthetic-unsure")
        _ = add("synthetic-no-image")
        _ = add("synthetic-photo-with-gps", latitude: 33.5, longitude: -7.6)
        _ = add("synthetic-video", kind: .video)
        _ = add("synthetic-partner-page", owner: "partner-account")
        let written = add("synthetic-page-with-memory")
        context.insert(Memory(text: "Bought it for the trip", mediaItem: written))
        let starred = add("synthetic-starred-page")
        context.insert(Favorite(isFavorite: true, mediaItem: starred))
        _ = add("synthetic-page-in-trip-by-hand")
        TripAssignmentLocks.lock("synthetic-page-in-trip-by-hand", defaults: decisions)
        _ = add("synthetic-trip-cover-page")
        decisions.set(TripCoverChoice.encode(["synthetic-trip": "synthetic-trip-cover-page"]), forKey: TripCoverChoice.defaultsKey)
        _ = add("synthetic-page-in-chapter")
        context.insert(UserGroupItem(groupID: "synthetic-chapter", mediaID: "synthetic-page-in-chapter", addedBy: MomentsAccount.localID))
        let redated = add("synthetic-redated-page")
        redated.userCorrectedCaptureDateUTC = Date(timeIntervalSince1970: 1_700_000_000)
        try context.save()
        return context
    }

    /// Read through a fresh context, so nothing cached by the test's own context is read.
    private func screenshotFlags() throws -> [String: Bool] {
        let items: [MediaItem] = try ModelContext(try XCTUnwrap(container)).fetch(FetchDescriptor<MediaItem>())
        return Dictionary(uniqueKeysWithValues: items.map { (item: MediaItem) -> (String, Bool) in (item.id, item.isScreenshot) })
    }

    func testOnlyPlacelessUntouchedScreenImagesAreHidden() async throws {
        _ = try makeLibrary()
        let checks = makeChecks()
        let container = try XCTUnwrap(self.container)

        let outcome: ScreenImageSweep.Outcome = await ScreenImageSweep.run(
            container: container,
            checks: checks,
            decisions: decisions,
            batchSize: 2,
            load: { (photo: PhotoStackAnalyzer.PendingPhoto) -> CGImage? in await Self.fakeLoad(photo) },
            classify: { (image: CGImage) -> ScreenImageSweep.Observations in Self.fakeClassify(image) }
        )

        let expectedHidden: Set<String> = ["synthetic-order-page", "synthetic-zero-location-page"]
        XCTAssertEqual(Set(outcome.hidden), expectedHidden)
        XCTAssertEqual(outcome.checked, 3, "the unsure photo is checked too; the one with no image is not")

        let flags: [String: Bool] = try screenshotFlags()
        for (id, isScreenshot) in flags {
            XCTAssertEqual(isScreenshot, expectedHidden.contains(id), id)
        }
        XCTAssertTrue(checks.hasChecked("synthetic-unsure"))
        XCTAssertFalse(checks.hasChecked("synthetic-no-image"), "tried again once its picture is on this Mac")
        XCTAssertFalse(checks.hasChecked("synthetic-photo-with-gps"), "a photo with a location is never looked at")
        XCTAssertEqual(checks.hiddenIDs, expectedHidden)
    }

    func testASecondPassLooksAtNothingAlreadyChecked() async throws {
        _ = try makeLibrary()
        let checks = makeChecks()
        let container = try XCTUnwrap(self.container)
        _ = await ScreenImageSweep.run(
            container: container,
            checks: checks,
            decisions: decisions,
            load: { (photo: PhotoStackAnalyzer.PendingPhoto) -> CGImage? in await Self.fakeLoad(photo) },
            classify: { (image: CGImage) -> ScreenImageSweep.Observations in Self.fakeClassify(image) }
        )

        // Read back from the file, as after a relaunch.
        let reread = ScreenImageChecks(fileURL: try XCTUnwrap(checksURL), rules: "test-rules")
        let pending: [ScreenImageSweep.PendingPhoto] = ScreenImageSweep.pending(container: container, checks: reread, decisions: decisions)
        XCTAssertEqual(pending.map(\.id), ["synthetic-no-image"])
        XCTAssertEqual(reread.hiddenIDs, ["synthetic-order-page", "synthetic-zero-location-page"])

        // New rules or a new classifier: everything is looked at again, and
        // the photos hidden before stay listed.
        let newRules = ScreenImageChecks(fileURL: try XCTUnwrap(checksURL), rules: "newer-rules")
        XCTAssertFalse(newRules.hasChecked("synthetic-unsure"))
        XCTAssertEqual(newRules.hiddenIDs, ["synthetic-order-page", "synthetic-zero-location-page"])
    }

    /// Vision returning an error is not "no labels": the photo is looked at
    /// again on the next pass, and its third try (`ScanRetry`) records it as
    /// checked and leaves it shown. The tries so far survive a relaunch.
    func testAPhotoVisionFailsOnIsTriedAgainThenKept() async throws {
        _ = try makeLibrary()
        let container = try XCTUnwrap(self.container)
        let url = FileManager.default.temporaryDirectory.appending(path: "screen-images-\(UUID().uuidString).json")
        checksURL = url
        // Vision fails on every screen-like picture; the unsure one reads.
        let classify: @Sendable (CGImage) -> ScreenImageSweep.Observations? = { (image: CGImage) -> ScreenImageSweep.Observations? in
            image.width == Self.screenWidth ? nil : Self.fakeClassify(image)
        }
        let failing: [String] = ["synthetic-order-page", "synthetic-zero-location-page"]
        for pass in 1...3 {
            // Read from the file each pass, as after a relaunch.
            let checks = ScreenImageChecks(fileURL: url, rules: "test-rules")
            for id in failing { XCTAssertEqual(checks.failedTries(of: id), pass - 1, "\(id) before pass \(pass)") }
            let outcome: ScreenImageSweep.Outcome = await ScreenImageSweep.run(
                container: container,
                checks: checks,
                decisions: decisions,
                load: { (photo: PhotoStackAnalyzer.PendingPhoto) -> CGImage? in await Self.fakeLoad(photo) },
                classify: classify
            )
            XCTAssertEqual(outcome.hidden, [], "pass \(pass)")
            XCTAssertEqual(outcome.checked, [1, 0, 2][pass - 1], "pass \(pass)")
            for id in failing { XCTAssertEqual(checks.hasChecked(id), pass == 3, "\(id) after pass \(pass)") }
        }
        let reread = ScreenImageChecks(fileURL: url, rules: "test-rules")
        for id in failing {
            XCTAssertTrue(reread.hasChecked(id), id)
            XCTAssertEqual(reread.failedTries(of: id), 0, id)
        }
        let flags: [String: Bool] = try screenshotFlags()
        XCTAssertFalse(flags.values.contains(true), "nothing Vision could not read is hidden")
    }

    func testAPageWrittenOnWhileItWasClassifiedStaysVisible() throws {
        let context = try makeLibrary()
        let container = try XCTUnwrap(self.container)
        let page = try XCTUnwrap(try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == "synthetic-order-page" })).first)
        context.insert(Memory(text: "Written just now", mediaItem: page))
        try context.save()

        let checks = makeChecks()
        let hidden: [String]? = ScreenImageSweep.apply(["synthetic-order-page": true, "synthetic-unsure": false], container: container, checks: checks, decisions: decisions)
        XCTAssertEqual(hidden, [])
        XCTAssertEqual(try screenshotFlags()["synthetic-order-page"], false)
        XCTAssertTrue(checks.hasChecked("synthetic-order-page"))
    }

    func testAHiddenPageLeavesTheLibrarysRegularPhotos() async throws {
        let context = try makeLibrary()
        let store = LibraryStore()
        store.start(context: context)
        XCTAssertTrue(store.regularItems.contains { $0.id == "synthetic-order-page" })

        let container = try XCTUnwrap(self.container)
        _ = await ScreenImageSweep.run(
            container: container,
            checks: makeChecks(),
            decisions: decisions,
            load: { (photo: PhotoStackAnalyzer.PendingPhoto) -> CGImage? in await Self.fakeLoad(photo) },
            classify: { (image: CGImage) -> ScreenImageSweep.Observations in Self.fakeClassify(image) }
        )
        // The sweep saved from its own context; let the store read the change.
        let deadline = Date().addingTimeInterval(5)
        while store.regularItems.contains(where: { $0.id == "synthetic-order-page" }), Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertFalse(store.regularItems.contains { $0.id == "synthetic-order-page" })
        XCTAssertTrue(store.regularItems.contains { $0.id == "synthetic-unsure" })
    }

    // MARK: - The real classifier

    func testEveryLabelTheJudgeReadsIsOneVisionReturns() throws {
        let supported: Set<String> = Set(try VNClassifyImageRequest().supportedIdentifiers())
        let read: Set<String> = ScreenImageJudge.screenIdentifiers.union(ScreenImageJudge.sceneIdentifiers)
        XCTAssertEqual(read.subtracting(supported), [], "labels Vision never returns")
    }

    /// A synthetic shopping order page, drawn like a phone app: white, rows
    /// of text, a few coloured buttons. Vision should call it a screen image.
    func testASyntheticOrderPageIsAScreenImage() throws {
        let page: CGImage = try XCTUnwrap(Self.syntheticOrderPage())
        let observations: ScreenImageSweep.Observations = try XCTUnwrap(ScreenImageSweep.observations(for: page))
        let top: [String] = observations
            .sorted { (a: (identifier: String, confidence: Float), b: (identifier: String, confidence: Float)) -> Bool in a.confidence > b.confidence }
            .prefix(8)
            .map { (o: (identifier: String, confidence: Float)) -> String in "\(o.identifier)=\(String(format: "%.2f", o.confidence))" }
        print("SCREEN-IMAGE-PROBE order page: \(top.joined(separator: ", "))")
        XCTAssertTrue(ScreenImageJudge.isScreenImage(observations, pixelWidth: page.width, pixelHeight: page.height), top.joined(separator: ", "))
    }

    /// A synthetic outdoor picture: sky over grass with a little noise.
    func testASyntheticOutdoorPictureIsKept() throws {
        let picture: CGImage = try XCTUnwrap(Self.syntheticOutdoorPicture())
        let observations: ScreenImageSweep.Observations = try XCTUnwrap(ScreenImageSweep.observations(for: picture))
        let top: [String] = observations
            .sorted { (a: (identifier: String, confidence: Float), b: (identifier: String, confidence: Float)) -> Bool in a.confidence > b.confidence }
            .prefix(8)
            .map { (o: (identifier: String, confidence: Float)) -> String in "\(o.identifier)=\(String(format: "%.2f", o.confidence))" }
        print("SCREEN-IMAGE-PROBE outdoor: \(top.joined(separator: ", "))")
        XCTAssertFalse(ScreenImageJudge.isScreenImage(observations, pixelWidth: picture.width, pixelHeight: picture.height), top.joined(separator: ", "))
    }

    private static func syntheticOrderPage() -> CGImage? {
        let width = 1_170
        let height = 2_532
        let image = NSImage(size: NSSize(width: width, height: height))
        image.lockFocus()
        NSColor(white: 0.96, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        func text(_ string: String, x: CGFloat, y: CGFloat, size: CGFloat, color: NSColor = .black, bold: Bool = false) {
            let font: NSFont = bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            (string as NSString).draw(at: NSPoint(x: x, y: CGFloat(height) - y), withAttributes: attributes)
        }
        func box(_ rect: NSRect, _ color: NSColor) {
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 18, yRadius: 18).fill()
        }
        // Status bar and title.
        text("9:41", x: 60, y: 70, size: 40, bold: true)
        text("订单详情", x: 470, y: 190, size: 52, bold: true)
        var y: CGFloat = 300
        for card in 0..<4 {
            box(NSRect(x: 40, y: CGFloat(height) - y - 520, width: 1_090, height: 500), .white)
            box(NSRect(x: 80, y: CGFloat(height) - y - 240, width: 200, height: 200), NSColor(white: 0.85, alpha: 1))
            text("Synthetic laptop 16 inch \(card + 1), 24GB, 1TB SSD", x: 310, y: y + 70, size: 38, bold: true)
            text("颜色分类：灰色  数量 x1", x: 310, y: y + 130, size: 32, color: .gray)
            box(NSRect(x: 310, y: CGFloat(height) - y - 220, width: 220, height: 50), NSColor.systemGreen.withAlphaComponent(0.25))
            text("七天无理由退货", x: 322, y: y + 210, size: 28, color: .systemGreen)
            text("实付：¥1,234.00", x: 700, y: y + 300, size: 40, color: .systemRed, bold: true)
            for (index, label) in ["分享商品", "联系商家", "申请退款"].enumerated() {
                let x = CGFloat(420 + index * 240)
                box(NSRect(x: x, y: CGFloat(height) - y - 460, width: 210, height: 70), NSColor(white: 0.92, alpha: 1))
                text(label, x: x + 40, y: y + 440, size: 32)
            }
            y += 560
        }
        image.unlockFocus()
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    private static func syntheticOutdoorPicture() -> CGImage? {
        let width = 1_024
        let height = 768
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let sky = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [CGColor(red: 0.35, green: 0.6, blue: 0.95, alpha: 1), CGColor(red: 0.75, green: 0.87, blue: 1, alpha: 1)] as CFArray, locations: [0, 1])
        if let sky {
            context.drawLinearGradient(sky, start: CGPoint(x: 0, y: CGFloat(height)), end: CGPoint(x: 0, y: CGFloat(height) * 0.4), options: [])
        }
        context.setFillColor(CGColor(red: 0.25, green: 0.55, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: Int(Double(height) * 0.4)))
        var seed: UInt64 = 42
        for _ in 0..<6_000 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let x = Int(seed >> 33) % width
            let y = Int((seed >> 13) & 0xFFFFF) % Int(Double(height) * 0.4)
            context.setFillColor(CGColor(red: 0.15 + Double(seed & 0xFF) / 1_000, green: 0.45, blue: 0.12, alpha: 1))
            context.fill(CGRect(x: x, y: y, width: 3, height: 6))
        }
        return context.makeImage()
    }
}
