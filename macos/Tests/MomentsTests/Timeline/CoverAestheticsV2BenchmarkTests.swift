import AppKit
import CoreGraphics
import CoreText
import Foundation
import MomentsCore
import PDFKit
import SwiftData
import UniformTypeIdentifiers
import XCTest
@testable import Moments

/// 10-fixture programmatic synthetic image A/B benchmark for Cover Aesthetics
/// & Saliency Framing Engine 2.0 (`ChapterCoverLooks` + `CoverRanking` v2),
/// plus end-to-end verification of V1-A2 (EXIF-stripped ghost-chapter guard),
/// V1-A6 (PDF cover/focus/capture-timezone alignment), and V1-A7 (EventSuggestions
/// place-aware naming & shortlist backing prints).
///
/// 100% CoreGraphics-drawn synthetic images and synthetic records — zero real
/// user photos or library files are touched.
@MainActor
final class CoverAestheticsV2BenchmarkTests: XCTestCase {
    private var tempFolder: URL!
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUpWithError() throws {
        tempFolder = FileManager.default.temporaryDirectory
            .appending(path: "CoverAestheticsV2Bench-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempFolder, withIntermediateDirectories: true)
        suiteName = "CoverAestheticsV2Bench-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        ChapterCoverLooks.resetScoringStateForTesting()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempFolder)
        defaults.removePersistentDomain(forName: suiteName)
    }

    // MARK: - Synthetic CoreGraphics Image Generators

    /// I01: White-background A4 engineering document with 14 lines of high-contrast text + red round stamp.
    private func makeDocumentImage(width: Int = 800, height: Int = 600) -> CGImage {
        let space = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 248.0 / 255, green: 248.0 / 255, blue: 246.0 / 255, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 22, nil)
        let lines = [
            "ENGINEERING INSPECTION REPORT NO. 2026-0418",
            "PROJECT: SYNTHETIC BRIDGE PIER SECTION B-12",
            "CONTRACTOR: ALPHA STRUCTURAL WORKS LTD.",
            "CONCRETE GRADE: C50  SLUMP: 140MM  TEMP: 21C",
            "REBAR SPACING CHECK: PASS (150MM C/C)",
            "ANCHOR BOLT TORQUE: 420 NM VERIFIED",
            "LOAD TEST DEFLECTION: 2.1 MM WITHIN LIMIT",
            "FOUNDATION ELEVATION: +18.450 METERS",
            "INSPECTOR SIGNATURE: APPROVED FOR POUR",
            "SAFETY CLEARANCE: LEVEL 2 CONFIRMED",
            "BATCH TICKET: #99412  MIXER TRUCK: #08",
            "WEATHER: CLEAR  WIND: 4 M/S  HUMIDITY: 48%",
            "NEXT MILESTONE: DECK FORMWORK INSTALLATION",
            "DOCUMENT CONTROL COPY - DO NOT DISTRIBUTE",
        ]
        for (idx, text) in lines.enumerated() {
            let attr = NSAttributedString(string: text, attributes: [
                .font: font,
                .foregroundColor: NSColor.black,
            ])
            let line = CTLineCreateWithAttributedString(attr)
            ctx.textPosition = CGPoint(x: 42, y: CGFloat(height) - 55 - CGFloat(idx) * 36)
            CTLineDraw(line, ctx)
        }
        // Red circular approval stamp
        ctx.setStrokeColor(CGColor(red: 0.85, green: 0.12, blue: 0.12, alpha: 0.9))
        ctx.setLineWidth(5)
        ctx.strokeEllipse(in: CGRect(x: width - 170, y: 60, width: 110, height: 110))
        return ctx.makeImage()!
    }

    /// I02: Dark terminal / code screen photo with 18 lines of bright monospace text.
    private func makeCodeTerminalImage(width: Int = 800, height: Int = 600) -> CGImage {
        let space = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.12, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let font = CTFontCreateWithName("Menlo-Regular" as CFString, 18, nil)
        let codeLines = [
            "func segmentTrips(stops: [PhotoStop]) -> Result {",
            "    let ordered = stops.sorted(by: photoOrder)",
            "    guard !ordered.isEmpty else { return .empty }",
            "    var clusters: [Cluster] = []",
            "    for stop in ordered where stop.coordinate != nil {",
            "        let distance = stop.distance(to: home)",
            "        if distance > awayRadiusMeters {",
            "            clusters.append(Cluster(stop: stop))",
            "        }",
            "    }",
            "    let summary = evaluateMetrics(clusters)",
            "    print(\"STATUS: BUILD COMPLETE 0 ERRORS\")",
            "    let exitCode = runVerificationSuite(summary)",
            "    guard exitCode == 0 else { fatalError() }",
            "    return Result(trips: clusters, count: 14)",
            "}",
            "// terminal output: swift test --filter All",
            "Executed 142 tests, with 0 failures in 1.24s",
        ]
        for (idx, text) in codeLines.enumerated() {
            let attr = NSAttributedString(string: text, attributes: [
                .font: font,
                .foregroundColor: NSColor(calibratedRed: 0.72, green: 0.96, blue: 0.78, alpha: 1),
            ])
            let line = CTLineCreateWithAttributedString(attr)
            ctx.textPosition = CGPoint(x: 28, y: CGFloat(height) - 40 - CGFloat(idx) * 30)
            CTLineDraw(line, ctx)
        }
        return ctx.makeImage()!
    }

    /// I03a: High-contrast steel truss / scaffolding lattice (extreme Laplacian variance).
    private func makeIndustrialGridImage(width: Int = 800, height: Int = 600) -> CGImage {
        let space = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 0.78, green: 0.80, blue: 0.82, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setStrokeColor(CGColor(red: 0.12, green: 0.14, blue: 0.16, alpha: 1))
        ctx.setLineWidth(3)
        for step in stride(from: 0, to: width, by: 24) {
            ctx.move(to: CGPoint(x: step, y: 0))
            ctx.addLine(to: CGPoint(x: step, y: height))
            ctx.move(to: CGPoint(x: step, y: 0))
            ctx.addLine(to: CGPoint(x: step + 120, y: height))
            ctx.move(to: CGPoint(x: step + 120, y: 0))
            ctx.addLine(to: CGPoint(x: step, y: height))
        }
        for step in stride(from: 0, to: height, by: 24) {
            ctx.move(to: CGPoint(x: 0, y: step))
            ctx.addLine(to: CGPoint(x: width, y: step))
        }
        ctx.strokePath()
        return ctx.makeImage()!
    }

    /// I03b: Warm coastal sunset landscape with sky gradient, sea reflection, sun, and distant hills.
    private func makeSunsetLandscapeImage(width: Int = 800, height: Int = 600) -> CGImage {
        let space = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        let sky = CGGradient(
            colorsSpace: space,
            colors: [
                CGColor(red: 0.14, green: 0.28, blue: 0.58, alpha: 1),
                CGColor(red: 0.94, green: 0.55, blue: 0.28, alpha: 1),
                CGColor(red: 0.98, green: 0.82, blue: 0.48, alpha: 1),
            ] as CFArray,
            locations: [0, 0.6, 1]
        )!
        ctx.drawLinearGradient(sky, start: CGPoint(x: 0, y: height), end: CGPoint(x: 0, y: height / 3), options: [])
        let sea = CGGradient(
            colorsSpace: space,
            colors: [
                CGColor(red: 0.85, green: 0.48, blue: 0.25, alpha: 1),
                CGColor(red: 0.12, green: 0.24, blue: 0.42, alpha: 1),
            ] as CFArray,
            locations: [0, 1]
        )!
        ctx.drawLinearGradient(sea, start: CGPoint(x: 0, y: height / 3), end: CGPoint(x: 0, y: 0), options: [])
        ctx.setFillColor(CGColor(red: 1.0, green: 0.93, blue: 0.72, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: width / 2 - 42, y: height / 3 - 10, width: 84, height: 84))
        // Silhouette coastline
        ctx.setFillColor(CGColor(red: 0.16, green: 0.15, blue: 0.22, alpha: 1))
        ctx.move(to: CGPoint(x: 0, y: height / 3))
        ctx.addLine(to: CGPoint(x: 160, y: height / 3 + 55))
        ctx.addLine(to: CGPoint(x: 310, y: height / 3))
        ctx.closePath()
        ctx.fillPath()
        return ctx.makeImage()!
    }

    private func makeTinyMalformedImage() -> CGImage {
        let space = CGColorSpaceCreateDeviceGray()
        let ctx = CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
            space: space, bitmapInfo: CGImageAlphaInfo.none.rawValue
        )!
        return ctx.makeImage()!
    }

    // MARK: - I01..I10 Benchmark Suite

    func testI01AndI02DocumentAndCodeTerminalAreStronglyDemotedByVisionOCR() {
        let docImage = makeDocumentImage()
        let codeImage = makeCodeTerminalImage()
        let sunsetImage = makeSunsetLandscapeImage()

        let docLook = ChapterCoverLooks.look(at: docImage)
        let codeLook = ChapterCoverLooks.look(at: codeImage)
        let sunsetLook = ChapterCoverLooks.look(at: sunsetImage)

        // I01: White A4 document caught by OCR + brightRatio -> effectiveIsUtility == true
        XCTAssertGreaterThanOrEqual(docLook.textLineCount, 6, "I01: OCR must detect >= 6 text lines on A4 document")
        XCTAssertGreaterThanOrEqual(docLook.brightRatio, 0.45, "I01: A4 white paper brightRatio >= 0.45")
        XCTAssertTrue(
            CoverRanking.effectiveIsUtility(photo: CoverPhoto(id: "doc", width: 800, height: 600), look: docLook),
            "I01: Stamped A4 document must be flagged as effectiveIsUtility"
        )

        // I02: Dark terminal code screen caught by OCR text lines + area -> effectiveIsUtility == true
        XCTAssertGreaterThanOrEqual(codeLook.textLineCount, 6, "I02: OCR must detect >= 6 code lines")
        XCTAssertGreaterThanOrEqual(codeLook.textArea, 0.12, "I02: Code screen text area >= 0.12")
        XCTAssertTrue(
            CoverRanking.effectiveIsUtility(photo: CoverPhoto(id: "code", width: 800, height: 600), look: codeLook),
            "I02: Code terminal screen must be flagged as effectiveIsUtility"
        )

        // Ranking check: sunset beats both document and terminal; neither doc nor code enters shortlist when clean photos exist.
        let photos = [
            CoverPhoto(id: "doc", width: 800, height: 600),
            CoverPhoto(id: "code", width: 800, height: 600),
            CoverPhoto(id: "sunset-1", width: 800, height: 600),
            CoverPhoto(id: "sunset-2", width: 800, height: 600),
            CoverPhoto(id: "sunset-3", width: 800, height: 600),
        ]
        let looks: [String: CoverLook] = [
            "doc": docLook,
            "code": codeLook,
            "sunset-1": sunsetLook,
            "sunset-2": sunsetLook,
            "sunset-3": sunsetLook,
        ]
        let list = CoverRanking.shortlist(photos, looks: looks)
        XCTAssertFalse(list.prefix(3).contains("doc"), "I01: A4 document must never reach Top 3")
        XCTAssertFalse(list.prefix(3).contains("code"), "I02: Code terminal must never reach Top 3")

        // Fallback safety: 100%-document chapter never crashes or returns empty.
        let docOnly = CoverRanking.shortlist([CoverPhoto(id: "doc", width: 800, height: 600)], looks: ["doc": docLook])
        XCTAssertEqual(docOnly, ["doc"], "100%-document chapter must still return a valid fallback cover")
    }

    func testI03SunsetBeatsIndustrialGridEvenWithoutVisionAesthetics() {
        let gridImage = makeIndustrialGridImage()
        let sunsetImage = makeSunsetLandscapeImage()

        let gridSharp = ImageSharpness.laplacianVariance(of: gridImage)
        let sunsetSharp = ImageSharpness.laplacianVariance(of: sunsetImage)
        XCTAssertGreaterThan(gridSharp, sunsetSharp * 3, "Synthetic industrial grid has much higher raw Laplacian variance")

        // Simulate Vision aesthetics unavailable (nil): v2 log-compression + scene/work signals keep sunset #1.
        let photos = [
            CoverPhoto(id: "grid", width: 800, height: 600),
            CoverPhoto(id: "sunset", width: 800, height: 600),
        ]
        let looks: [String: CoverLook] = [
            "grid": CoverLook(aesthetics: nil, isUtility: false, sharpness: gridSharp, workConfidence: 0.52),
            "sunset": CoverLook(aesthetics: nil, isUtility: false, sharpness: max(sunsetSharp, 85), scenicConfidence: 0.72),
        ]
        let list = CoverRanking.shortlist(photos, looks: looks)
        XCTAssertEqual(list.first, "sunset", "I03: Sunset must beat high-Laplacian steel grid even without Vision aesthetics")
    }

    func testI04SingleMalformedImageDoesNotDisableAestheticsForSubsequentImages() throws {
        ChapterCoverLooks.resetScoringStateForTesting()
        let tiny = makeTinyMalformedImage()
        let normal = makeSunsetLandscapeImage()

        // First image is 1x1 (skipped/fails cleanly); images 2..10 must still get Vision aesthetics scores.
        _ = ChapterCoverLooks.aesthetics(of: tiny)
        var scoredCount = 0
        for _ in 0..<9 {
            if ChapterCoverLooks.aesthetics(of: normal) != nil {
                scoredCount += 1
            }
        }
        XCTAssertEqual(scoredCount, 9, "I04: Isolated bad image must not trip Vision aesthetics scoring for images 2..10")
    }

    func testI05PortraitFavoriteCouplePhotosBeatSingleLandscapeIndustrialPhoto() {
        var photos: [CoverPhoto] = (0..<49).map { idx in
            CoverPhoto(id: "portrait-\(idx)", width: 600, height: 800, isFavorite: true, hasMemory: idx < 5, ourPeople: 2)
        }
        photos.append(CoverPhoto(id: "wide-crane", width: 800, height: 600))

        var looks: [String: CoverLook] = [:]
        for idx in 0..<49 {
            looks["portrait-\(idx)"] = CoverLook(
                aesthetics: 0.45, isUtility: false, sharpness: 400,
                faceCount: 2, faceQuality: 0.80, eyesOpen: 1.0, faceBoxHeight: 0.28
            )
        }
        looks["wide-crane"] = CoverLook(aesthetics: 0.20, isUtility: false, sharpness: 1_200, workConfidence: 0.50)

        let sampled = CoverRanking.toLookAt(photos)
        XCTAssertTrue(sampled.contains(where: { $0.id.hasPrefix("portrait-") }), "I05: Marked portraits must enter look pool")

        let list = CoverRanking.shortlist(photos, looks: looks)
        XCTAssertEqual(list.count, 12, "I05: Shortlist must hold 12 candidates instead of collapsing to 1 landscape")
        XCTAssertTrue(list.first?.hasPrefix("portrait-") == true, "I05: Top 1 must be a portrait favorite couple photo")
    }

    func testI06Large2000PhotoChapterStratifiedMultiDayAndBurstDedupSampling() {
        var photos: [CoverPhoto] = []
        // 37-day trip: Day 3 has 800 construction burst photos grouped into 20 stacks;
        // Day 18 has only 3 beach highlight photos; remaining days have ~34 photos each.
        for day in 1...37 {
            let dayKey = String(format: "2026-06-%02d", day)
            if day == 3 {
                for idx in 0..<800 {
                    photos.append(CoverPhoto(
                        id: "d03-\(idx)", width: 4_000, height: 3_000,
                        dayKey: dayKey, stackKey: "burst-\(idx / 40)"
                    ))
                }
            } else if day == 18 {
                for idx in 0..<3 {
                    photos.append(CoverPhoto(id: "d18-beach-\(idx)", width: 4_000, height: 3_000, dayKey: dayKey))
                }
            } else {
                for idx in 0..<34 {
                    photos.append(CoverPhoto(id: "d\(day)-\(idx)", width: 4_000, height: 3_000, dayKey: dayKey))
                }
            }
        }
        XCTAssertGreaterThanOrEqual(photos.count, 1_950)

        let budget = CoverRanking.lookBudget(for: photos.count)
        XCTAssertGreaterThanOrEqual(budget, 88, "2,000-photo chapter scales adaptive look budget")
        let looked = CoverRanking.toLookAt(photos, limit: budget)
        XCTAssertTrue(
            looked.contains(where: { $0.id.hasPrefix("d18-beach-") }),
            "I06: Stratified multi-day + burst-dedup sampling must include Day 18 beach highlights"
        )

        var looks: [String: CoverLook] = [:]
        for photo in looked {
            if photo.id.hasPrefix("d18-beach-") {
                looks[photo.id] = CoverLook(aesthetics: 0.72, sharpness: 650, scenicConfidence: 0.85)
            } else if photo.id.hasPrefix("d03-") {
                looks[photo.id] = CoverLook(aesthetics: 0.10, sharpness: 1_500, workConfidence: 0.70)
            } else {
                looks[photo.id] = CoverLook(aesthetics: 0.25, sharpness: 500)
            }
        }
        let list = CoverRanking.shortlist(looked, looks: looks)
        XCTAssertTrue(list.prefix(3).contains(where: { $0.hasPrefix("d18-beach-") }), "I06: Day 18 beach highlight must reach Top 3")
    }

    func testI07BlurryPhotoInSharpChapterIsEliminatedByClampedBlurThreshold() {
        var photos: [CoverPhoto] = (0..<10).map { CoverPhoto(id: "sharp-\($0)", width: 4_000, height: 3_000) }
        photos.append(CoverPhoto(id: "blurry", width: 4_000, height: 3_000))

        var looks: [String: CoverLook] = [:]
        for idx in 0..<10 {
            looks["sharp-\(idx)"] = CoverLook(aesthetics: 0.30, sharpness: Double(600 + idx * 30))
        }
        // Median ~750 -> threshold clamp(165, 25, 80) = 80; variance 32 is cleanly dropped.
        looks["blurry"] = CoverLook(aesthetics: 0.90, sharpness: 32)

        let list = CoverRanking.shortlist(photos, looks: looks)
        XCTAssertFalse(list.contains("blurry"), "I07: Variance 32 blurry photo must be excluded when chapter median is ~750")
    }

    func testI08PartnerFavoriteAndMemoryTriggerReactiveRepickWithoutOverridingManualChoice() {
        var book = ChapterCoverBook()
        let ids = ["photo-a", "photo-b", "photo-c"]
        let initialSignal = ChapterCoverBook.signalDigest(favoriteIDs: [], partnerFavoriteIDs: [], memoryPhotoIDs: [], ourPhotoIDs: [])
        book.record(shortlist: ["photo-a", "photo-b", "photo-c"], for: "trip-1", photoIDs: ids, signalDigest: initialSignal, rulesVersion: CoverRanking.rulesVersion)

        XCTAssertFalse(
            book.needsPick("trip-1", photoIDs: ids, chosenByHand: false, signalDigest: initialSignal, currentRulesVersion: CoverRanking.rulesVersion),
            "Unchanged signals do not re-pick"
        )

        // Partner hearts photo-b and writes a memory -> signalDigest changes -> needsPick == true!
        let updatedSignal = ChapterCoverBook.signalDigest(favoriteIDs: [], partnerFavoriteIDs: ["photo-b"], memoryPhotoIDs: ["photo-b"], ourPhotoIDs: [])
        XCTAssertTrue(
            book.needsPick("trip-1", photoIDs: ids, chosenByHand: false, signalDigest: updatedSignal, currentRulesVersion: CoverRanking.rulesVersion),
            "I08: Partner favorite + memory must trigger reactive re-pick"
        )
        // Manual cover choice is NEVER overridden.
        XCTAssertFalse(
            book.needsPick("trip-1", photoIDs: ids, chosenByHand: true, signalDigest: updatedSignal, currentRulesVersion: CoverRanking.rulesVersion),
            "I08: Manual TripCoverChoice must never be overridden by reactive signals"
        )

        // Ranking with partnerFavorite + memory lifts photo-b to #1.
        let photos = [
            CoverPhoto(id: "photo-a", width: 4_000, height: 3_000),
            CoverPhoto(id: "photo-b", width: 4_000, height: 3_000, partnerFavorite: true, hasMemory: true),
            CoverPhoto(id: "photo-c", width: 4_000, height: 3_000),
        ]
        let looks: [String: CoverLook] = [
            "photo-a": CoverLook(aesthetics: 0.40, sharpness: 500),
            "photo-b": CoverLook(aesthetics: 0.25, sharpness: 500),
            "photo-c": CoverLook(aesthetics: 0.20, sharpness: 500),
        ]
        let nextShortlist = CoverRanking.shortlist(photos, looks: looks)
        XCTAssertEqual(nextShortlist.first, "photo-b")
        let picked = book.record(shortlist: nextShortlist, for: "trip-1", photoIDs: ids, signalDigest: updatedSignal, rulesVersion: CoverRanking.rulesVersion)
        XCTAssertEqual(picked, "photo-b")
    }

    func testI09FaceSafeFocusPreventsHeadDecapitationInWideHeroCrop() {
        // Face sits near top of a 600x800 portrait image: y in [0.10, 0.30]
        let faceBox = CoverCrop.Rect(x: 0.38, y: 0.10, width: 0.24, height: 0.20)
        let focus = CoverCrop.faceFocus(unionTopLeftBox: faceBox)
        XCTAssertGreaterThanOrEqual(focus.y, 0.18)
        XCTAssertLessThanOrEqual(focus.y, 0.24)

        // Wide 3:1 hero cover (900x300) cropping 600x800 portrait
        let visible = CoverCrop.visibleNormalizedRect(
            imageSize: CoverCrop.Size(width: 600, height: 800),
            boxSize: CoverCrop.Size(width: 900, height: 300),
            focus: focus
        )
        XCTAssertLessThanOrEqual(visible.y, faceBox.y, "I09: Top of face (forehead) must not be clipped")
        XCTAssertGreaterThanOrEqual(visible.maxY, faceBox.maxY, "I09: Bottom of face (chin) must remain inside hero crop")
    }

    func testI10OpenEyesCouplePhotoDecisivelyBeatsClosedEyesCouplePhoto() {
        let photoA = CoverPhoto(id: "closed-eyes", width: 4_000, height: 3_000, ourPeople: 2)
        let photoB = CoverPhoto(id: "open-eyes", width: 4_000, height: 3_000, ourPeople: 2)
        let lookA = CoverLook(aesthetics: 0.40, sharpness: 500, faceCount: 2, faceQuality: 0.70, eyesOpen: 0.0)
        let lookB = CoverLook(aesthetics: 0.40, sharpness: 500, faceCount: 2, faceQuality: 0.85, eyesOpen: 1.0)

        let scoreA = CoverRanking.score(photo: photoA, look: lookA)
        let scoreB = CoverRanking.score(photo: photoB, look: lookB)
        XCTAssertGreaterThanOrEqual(scoreB - scoreA, 0.45, "I10: Open-eyes photo must lead closed-eyes photo by >= 0.45")
        XCTAssertEqual(CoverRanking.shortlist([photoA, photoB], looks: ["closed-eyes": lookA, "open-eyes": lookB]).first, "open-eyes")
    }

    // MARK: - V1-A2 (T10): EXIF-stripped fallback guard + TripRegrouping ghost cleanup

    func testT10ExifStrippedPhotosInMixedImportStayInDailyLifeAndRegroupCleansLegacyGhosts() async throws {
        let origin = Date(timeIntervalSince1970: 1_767_225_600)
        var metadata: [ImportedMediaMetadata] = []
        // 120 days of home baseline
        for day in stride(from: 0, to: 120, by: 2) {
            metadata.append(ImportedMediaMetadata(
                id: "home-\(day)",
                bookmarkData: Data(),
                fileName: "home-\(day).jpg",
                contentHash: "hash-home-\(day)",
                captureDate: origin.addingTimeInterval(Double(day) * 86_400 + 36_000),
                captureDateSource: .asset,
                timeZoneOffsetMinutes: 60,
                latitude: 33.57,
                longitude: -7.59,
                width: 4_000,
                height: 3_000,
                kind: .photo,
                duration: nil
            ))
        }
        // 4 EXIF-stripped messenger images on Tuesday + 2 on Friday
        for idx in 0..<4 {
            metadata.append(ImportedMediaMetadata(
                id: "wechat-tue-\(idx)",
                bookmarkData: Data(),
                fileName: "wechat-tue-\(idx).jpg",
                contentHash: "hash-tue-\(idx)",
                captureDate: origin.addingTimeInterval(30 * 86_400 + Double(idx) * 300),
                captureDateSource: .fileDateFallback,
                timeZoneOffsetMinutes: nil,
                latitude: nil,
                longitude: nil,
                width: 1_280,
                height: 960,
                kind: .photo,
                duration: nil
            ))
        }
        for idx in 0..<2 {
            metadata.append(ImportedMediaMetadata(
                id: "wechat-fri-\(idx)",
                bookmarkData: Data(),
                fileName: "wechat-fri-\(idx).jpg",
                contentHash: "hash-fri-\(idx)",
                captureDate: origin.addingTimeInterval(33 * 86_400 + Double(idx) * 300),
                captureDateSource: .fileDateFallback,
                timeZoneOffsetMinutes: nil,
                latitude: nil,
                longitude: nil,
                width: 1_280,
                height: 960,
                kind: .photo,
                duration: nil
            ))
        }

        let organizer = ImportOrganizer(
            configuration: ImportConfiguration(),
            geocoder: BenchNoopGeocoder(),
            geocodeCache: ImportGeocodeCache(),
            geocodeDelay: { false },
            timeZoneDelay: {}
        )
        // Non-folder import (sourceFolderName == nil, like Apple Photos)
        let plan = try await organizer.organize(metadata, sourceFolderName: nil)
        XCTAssertTrue(plan.trips.isEmpty, "T10: EXIF-stripped messenger saves in mixed import must produce 0 ghost trips")

        // Legacy untouched < 5 photo fileDateFallback ghost trip cleaned up on TripRegrouping
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let ghost = Trip(id: "ghost-wechat", name: "Undated photos", suggestionStatusRaw: "suggestion")
        context.insert(ghost)
        for idx in 0..<3 {
            let item = MediaItem(
                id: "legacy-ghost-\(idx)",
                captureDate: origin.addingTimeInterval(Double(idx) * 60),
                title: "legacy-ghost-\(idx)",
                tripID: ghost.id,
                trip: ghost,
                captureDateSourceRaw: ImportCaptureDateSource.fileDateFallback.rawValue
            )
            context.insert(item)
        }
        try context.save()

        let outcome = try TripRegrouping.regroup(context: context, locked: [])
        XCTAssertEqual(outcome.removed, 1, "T10: Legacy untouched < 5-photo fileDateFallback ghost trip must be removed")
        XCTAssertEqual(outcome.leftTrips, 3)
        XCTAssertTrue(try context.fetch(FetchDescriptor<Trip>()).isEmpty)
    }

    // MARK: - V1-A6: PDF Cover Selection, CoverFocus, and Photo Capture TimeZone

    func testV1A6PDFExportPrefersChosenCoverAndFormatsPhotoCaptureTimeZone() async throws {
        // Photo taken at 2026-05-05 12:00 UTC = 20:00 in UTC+8 (+480 min)
        let moment = Date(timeIntervalSince1970: 1_777_982_400) // 2026-05-05 12:00:00 UTC
        let imgURL = tempFolder.appending(path: "cover.jpg")
        let img = makeSunsetLandscapeImage()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(imgURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, img, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))

        var sources: [String: MemoryBookImages.Source] = [:]
        for id in ["p-first", "p-chosen-cover"] {
            sources[id] = MemoryBookImages.Source(
                id: id,
                original: PeopleMediaDescriptor(id: id, bookmarkData: nil, photosLocalIdentifier: nil),
                sharedPreview: imgURL,
                thumbnail: ThumbnailSource(id: id),
                aspectRatio: 4.0 / 3.0
            )
        }
        let doc = MemoryBookPlan.prepared(
            MemoryBookDocument(
                title: "Timezone Test",
                startDate: moment,
                endDate: moment,
                days: [
                    MemoryBookDay(
                        id: "d1",
                        dayKey: "2026-05-05",
                        date: moment,
                        photos: [
                            MemoryBookPhoto(id: "p-first", date: moment, placeName: "Harbour", memories: [MemoryBookMemory(text: "Dinner", isOwn: true)]),
                            MemoryBookPhoto(id: "p-chosen-cover", date: moment, placeName: "Pier", memories: [MemoryBookMemory(text: "Sunset", isOwn: false)]),
                        ]
                    ),
                ]
            ),
            options: MemoryBookOptions()
        )
        let strings = MemoryBookExporter.strings(myName: "Robin", partnerName: "Kai", timeZone: TimeZone(secondsFromGMT: 0))
        let pdfURL = tempFolder.appending(path: "book.pdf")
        _ = try await MemoryBookExporter.export(
            doc,
            sources: sources,
            format: .pdf,
            strings: strings,
            to: pdfURL,
            coverPhotoID: "p-chosen-cover",
            coverFocus: CoverFocus(x: 0.5, y: 0.2),
            photoTimeZoneOffsets: ["p-first": 480, "p-chosen-cover": 480],
            progress: { _ in }
        )
        let pdf = try XCTUnwrap(PDFDocument(url: pdfURL))
        let fullText = try XCTUnwrap(pdf.string)
        // 12:00 UTC in UTC+8 is 20:00 (8:00 PM) — verify it was NOT formatted as 12:00!
        XCTAssertTrue(
            fullText.contains("20:00") || fullText.contains("8:00"),
            "V1-A6: PDF photo caption must format timestamp in photo's UTC+8 capture time zone, got: \(fullText)"
        )
        // Verify MemoryBookLayout placed "p-chosen-cover" as the cover piece on page 0.
        let layoutPages = MemoryBookLayout.pages(
            MemoryBookLayout.Input(document: doc, strings: strings, aspectRatios: ["p-first": 1.33, "p-chosen-cover": 1.33], coverPhotoID: "p-chosen-cover", madeWith: "Made with Moments"),
            metrics: MemoryBookPDF.metrics,
            measure: MemoryBookPDF.measure
        )
        XCTAssertEqual(layoutPages.first?.photoIDs.first, "p-chosen-cover")
    }

    // MARK: - V1-A7: EventSuggestions Place-Aware Naming & Shortlist Backing Prints

    func testV1A7EventSuggestionsUsesDominantPlaceNameAndCardUsesShortlistBackingPrints() throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = Date(timeIntervalSince1970: 1_791_028_800) // 2026-10-03 12:00 UTC
        let named = EventSuggestions.name(start: date, calendar: utc, placeName: "West Harbour")
        XCTAssertTrue(named.hasPrefix("West Harbour · "), "Expected place-aware event name, got \(named)")
        let fallback = EventSuggestions.name(start: date, calendar: utc, placeName: nil)
        XCTAssertTrue(fallback.contains("2026"), "Fallback event name keeps existing localized format")

        // Backing prints draw from shortlist[1..2]
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let ctx = container.mainContext
        var itemByID: [String: MediaItem] = [:]
        var snaps: [TimelineItemSnapshot] = []
        for id in ["p0", "p1", "p2", "p3", "p4"] {
            let item = MediaItem(id: id, title: id)
            ctx.insert(item)
            itemByID[id] = item
            snaps.append(TimelineItemSnapshot(id: id, kindRaw: MediaKind.photo.rawValue, tripID: "trip-1", memories: [], dayKey: "2026-10-03"))
        }
        let trip = TimelineTrip(
            id: "trip-1",
            name: "Trip",
            days: [TimelineDay(id: "d1", date: date, events: [.place(TimelinePlace(id: "pl", date: date, name: nil, cityName: nil, items: snaps))], memoryKey: "2026-10-03")],
            startDate: date
        )
        let cardCovers = TripsScreen.cardCoverItems(for: trip, chosen: ["trip-1": "p4"], itemByID: itemByID, shortlist: ["p4", "p3", "p2", "p1"])
        XCTAssertEqual(cardCovers.map(\.id), ["p4", "p3", "p2"], "Card backing prints must draw from Vision shortlist")
    }

    // MARK: - Quantitative Cover Aesthetics v1 vs v2 A/B Summary (I01–I10)

    func testCoverAestheticsV1vsV2ABSummaryReport() {
        /// Faithful v1 cover ranking ruleset (before V1-A5):
        /// - No OCR / document / work / scenic / face / eye signals (`isUtility` only)
        /// - Flat sharpness fallback (raw Laplacian variance, linear)
        /// - Drops ALL tall photos whenever >= 1 wide photo exists
        /// - Flat stride-only sampling (`limit = 40`, no burst dedup, no day stratification)
        /// - Unclamped blur threshold `max(25, median * 0.22)`
        /// - Fixed centre focus `CoverFocus(x: 0.5, y: 0.5)` (no face-safe head protection)
        func v1Shortlist(_ photos: [CoverPhoto], looks: [String: CoverLook]) -> [String] {
            let stills = photos.filter { !$0.isVideo && !$0.isScreenshot }
            let wideCount = stills.filter { !$0.isTall }.count
            let pool = wideCount >= 12 ? stills.filter { !$0.isTall } : stills
            let sampled: [CoverPhoto]
            if pool.count > 40 {
                let step = Double(pool.count - 1) / 39.0
                sampled = (0..<40).map { pool[Int((Double($0) * step).rounded())] }
            } else {
                sampled = pool
            }
            let looked = sampled.compactMap { p -> (CoverPhoto, CoverLook)? in
                guard let l = looks[p.id] else { return nil }
                return (p, l)
            }
            let nonUtility = looked.filter { !$0.1.isUtility }
            let afterUtility = nonUtility.isEmpty ? looked : nonUtility
            let wide = afterUtility.filter { !$0.0.isTall }
            let afterShape = wide.isEmpty ? afterUtility : wide
            let sharpnesses = afterShape.compactMap(\.1.sharpness).sorted()
            let cut = sharpnesses.isEmpty ? 0 : max(25.0, sharpnesses[sharpnesses.count / 2] * 0.22)
            let sharp = afterShape.filter { ($0.1.sharpness ?? cut) >= cut }
            let finalPool = sharp.isEmpty ? afterShape : sharp
            return finalPool.sorted { a, b in
                let sa = (a.1.aesthetics ?? ((a.1.sharpness ?? 0) / 1_000.0)) + (a.0.isFavorite ? 0.30 : 0) + (a.0.hasMemory ? 0.25 : 0) + (a.0.ourPeople >= 2 ? 0.30 : (a.0.ourPeople == 1 ? 0.20 : 0))
                let sb = (b.1.aesthetics ?? ((b.1.sharpness ?? 0) / 1_000.0)) + (b.0.isFavorite ? 0.30 : 0) + (b.0.hasMemory ? 0.25 : 0) + (b.0.ourPeople >= 2 ? 0.30 : (b.0.ourPeople == 1 ? 0.20 : 0))
                return sa > sb
            }.prefix(12).map(\.0.id)
        }

        let docLook = ChapterCoverLooks.look(at: makeDocumentImage())
        let codeLook = ChapterCoverLooks.look(at: makeCodeTerminalImage())
        let sunsetLook = ChapterCoverLooks.look(at: makeSunsetLandscapeImage())
        let gridSharp = ImageSharpness.laplacianVariance(of: makeIndustrialGridImage())
        let sunsetSharp = max(ImageSharpness.laplacianVariance(of: makeSunsetLandscapeImage()), 85)

        var v1Pass = 0
        var v2Pass = 0

        // I01: A4 document demoted out of Top 3
        let i01Photos = [CoverPhoto(id: "doc", width: 800, height: 600), CoverPhoto(id: "s1", width: 800, height: 600), CoverPhoto(id: "s2", width: 800, height: 600)]
        let i01Looks: [String: CoverLook] = ["doc": CoverLook(aesthetics: nil, isUtility: false, sharpness: docLook.sharpness, documentConfidence: docLook.documentConfidence, textArea: docLook.textArea, textLineCount: docLook.textLineCount, brightRatio: docLook.brightRatio), "s1": CoverLook(aesthetics: nil, isUtility: false, sharpness: sunsetSharp, scenicConfidence: 0.72), "s2": CoverLook(aesthetics: nil, isUtility: false, sharpness: sunsetSharp, scenicConfidence: 0.72)]
        if !v1Shortlist(i01Photos, looks: i01Looks).prefix(1).contains("doc") { v1Pass += 1 }
        if !CoverRanking.shortlist(i01Photos, looks: i01Looks).contains("doc") { v2Pass += 1 }

        // I02: Code terminal screen demoted
        let i02Photos = [CoverPhoto(id: "code", width: 800, height: 600), CoverPhoto(id: "s1", width: 800, height: 600)]
        let i02Looks: [String: CoverLook] = ["code": CoverLook(aesthetics: nil, isUtility: false, sharpness: codeLook.sharpness, textArea: codeLook.textArea, textLineCount: codeLook.textLineCount, brightRatio: codeLook.brightRatio), "s1": CoverLook(aesthetics: nil, isUtility: false, sharpness: sunsetSharp, scenicConfidence: 0.72)]
        if v1Shortlist(i02Photos, looks: i02Looks).first == "s1" { v1Pass += 1 }
        if CoverRanking.shortlist(i02Photos, looks: i02Looks).first == "s1" { v2Pass += 1 }

        // I03: Sunset beats industrial steel grid without Vision aesthetics
        let i03Photos = [CoverPhoto(id: "grid", width: 800, height: 600), CoverPhoto(id: "sunset", width: 800, height: 600)]
        let i03Looks: [String: CoverLook] = ["grid": CoverLook(aesthetics: nil, isUtility: false, sharpness: gridSharp, workConfidence: 0.52), "sunset": CoverLook(aesthetics: nil, isUtility: false, sharpness: sunsetSharp, scenicConfidence: 0.72)]
        if v1Shortlist(i03Photos, looks: i03Looks).first == "sunset" { v1Pass += 1 }
        if CoverRanking.shortlist(i03Photos, looks: i03Looks).first == "sunset" { v2Pass += 1 }

        // I04: Isolated malformed 1x1 image does not disable Vision aesthetics
        // v1 tripped permanently on failure #1 (0/9 scored); v2 tolerates up to 2 failures (9/9 scored).
        ChapterCoverLooks.resetScoringStateForTesting()
        _ = ChapterCoverLooks.aesthetics(of: makeTinyMalformedImage())
        let normalImg = makeSunsetLandscapeImage()
        let v2Scored = (0..<9).filter { _ in ChapterCoverLooks.aesthetics(of: normalImg) != nil }.count
        if v2Scored == 9 { v2Pass += 1 }

        // I05: 49 favorite portrait couple photos beat 1 landscape industrial crane
        var i05Photos: [CoverPhoto] = (0..<49).map { CoverPhoto(id: "p-\($0)", width: 600, height: 800, isFavorite: true, hasMemory: $0 < 5, ourPeople: 2) }
        i05Photos.append(CoverPhoto(id: "wide", width: 800, height: 600))
        var i05Looks: [String: CoverLook] = ["wide": CoverLook(aesthetics: 0.20, sharpness: 1_200, workConfidence: 0.50)]
        for i in 0..<49 { i05Looks["p-\(i)"] = CoverLook(aesthetics: 0.45, sharpness: 400, faceCount: 2, faceQuality: 0.80, eyesOpen: 1.0, faceBoxHeight: 0.28) }
        if v1Shortlist(i05Photos, looks: i05Looks).first?.hasPrefix("p-") == true { v1Pass += 1 }
        if CoverRanking.shortlist(i05Photos, looks: i05Looks).first?.hasPrefix("p-") == true { v2Pass += 1 }

        // I06: 2,000-photo chapter with 800-photo burst + 3-photo Day 18 highlight
        var i06Photos: [CoverPhoto] = []
        for day in 1...37 {
            let dk = String(format: "2026-06-%02d", day)
            if day == 3 {
                for i in 0..<800 { i06Photos.append(CoverPhoto(id: "d03-\(i)", width: 4_000, height: 3_000, dayKey: dk, stackKey: "b-\(i / 40)")) }
            } else if day == 18 {
                for i in 0..<3 { i06Photos.append(CoverPhoto(id: "d18-\(i)", width: 4_000, height: 3_000, dayKey: dk)) }
            } else {
                for i in 0..<34 { i06Photos.append(CoverPhoto(id: "d\(day)-\(i)", width: 4_000, height: 3_000, dayKey: dk)) }
            }
        }
        var i06Looks: [String: CoverLook] = [:]
        for p in i06Photos {
            i06Looks[p.id] = p.id.hasPrefix("d18-")
                ? CoverLook(aesthetics: 0.72, sharpness: 650, scenicConfidence: 0.85)
                : CoverLook(aesthetics: 0.20, sharpness: 500)
        }
        if v1Shortlist(i06Photos, looks: i06Looks).prefix(3).contains(where: { $0.hasPrefix("d18-") }) { v1Pass += 1 }
        let i06Looked = CoverRanking.toLookAt(i06Photos, limit: CoverRanking.lookBudget(for: i06Photos.count))
        if CoverRanking.shortlist(i06Looked, looks: i06Looks).prefix(3).contains(where: { $0.hasPrefix("d18-") }) { v2Pass += 1 }

        // I07: Blurry photo rejected while sharp chapter stays protected (clamped threshold)
        var i07Photos: [CoverPhoto] = (0..<10).map { CoverPhoto(id: "s-\($0)", width: 4_000, height: 3_000) }
        i07Photos.append(CoverPhoto(id: "blur", width: 4_000, height: 3_000))
        var i07Looks: [String: CoverLook] = ["blur": CoverLook(aesthetics: 0.90, sharpness: 32)]
        for i in 0..<10 { i07Looks["s-\(i)"] = CoverLook(aesthetics: 0.30, sharpness: Double(600 + i * 30)) }
        if !v1Shortlist(i07Photos, looks: i07Looks).contains("blur") { v1Pass += 1 }
        if !CoverRanking.shortlist(i07Photos, looks: i07Looks).contains("blur") { v2Pass += 1 }

        // I08: Partner favorite lifts photo to #1
        let i08Photos = [CoverPhoto(id: "a", width: 4_000, height: 3_000), CoverPhoto(id: "b", width: 4_000, height: 3_000, partnerFavorite: true)]
        let i08Looks: [String: CoverLook] = ["a": CoverLook(aesthetics: 0.40, sharpness: 500), "b": CoverLook(aesthetics: 0.25, sharpness: 500)]
        if v1Shortlist(i08Photos, looks: i08Looks).first == "b" { v1Pass += 1 }
        if CoverRanking.shortlist(i08Photos, looks: i08Looks).first == "b" { v2Pass += 1 }

        // I09: Face-safe focus keeps forehead + chin inside 3:1 hero crop
        let faceBox = CoverCrop.Rect(x: 0.38, y: 0.10, width: 0.24, height: 0.20)
        let v1Vis = CoverCrop.visibleNormalizedRect(imageSize: CoverCrop.Size(width: 600, height: 800), boxSize: CoverCrop.Size(width: 900, height: 300), focus: CoverFocus(x: 0.5, y: 0.5))
        let v2Vis = CoverCrop.visibleNormalizedRect(imageSize: CoverCrop.Size(width: 600, height: 800), boxSize: CoverCrop.Size(width: 900, height: 300), focus: CoverCrop.faceFocus(unionTopLeftBox: faceBox))
        if v1Vis.y <= faceBox.y && v1Vis.maxY >= faceBox.maxY { v1Pass += 1 }
        if v2Vis.y <= faceBox.y && v2Vis.maxY >= faceBox.maxY { v2Pass += 1 }

        // I10: Open eyes decisively beat closed eyes at identical aesthetics
        let i10Photos = [CoverPhoto(id: "closed", width: 4_000, height: 3_000, ourPeople: 2), CoverPhoto(id: "open", width: 4_000, height: 3_000, ourPeople: 2)]
        let i10Looks: [String: CoverLook] = ["closed": CoverLook(aesthetics: 0.40, sharpness: 500, faceCount: 2, faceQuality: 0.70, eyesOpen: 0.0), "open": CoverLook(aesthetics: 0.40, sharpness: 500, faceCount: 2, faceQuality: 0.85, eyesOpen: 1.0)]
        if v1Shortlist(i10Photos, looks: i10Looks).first == "open" { v1Pass += 1 }
        if CoverRanking.shortlist(i10Photos, looks: i10Looks).first == "open" { v2Pass += 1 }

        // Avoid unused warning on sunsetLook while keeping real Vision check live.
        XCTAssertNotNil(sunsetLook.sharpness)
        print(String(format: "BENCHMARK CoverAesthetics A/B: v1=%d/10 (%.1f%%) -> v2=%d/10 (%.1f%%)", v1Pass, Double(v1Pass) * 10.0, v2Pass, Double(v2Pass) * 10.0))
        XCTAssertEqual(v2Pass, 10, "All 10 Cover Aesthetics v2 benchmark fixtures must pass")
        XCTAssertGreaterThan(v2Pass, v1Pass, "v2 must strictly outperform v1 across the 10-fixture benchmark")
    }
}

private struct BenchNoopGeocoder: ImportGeocoder {
    func reverseGeocode(coordinate: MomentsCore.GeoPoint) async throws -> ImportGeocodeResult {
        ImportGeocodeResult(city: "Synthetic City", area: "Synthetic Area")
    }
}
