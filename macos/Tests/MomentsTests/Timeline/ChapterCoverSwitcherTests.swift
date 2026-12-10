import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Headless unit tests for Mac chapter cover switching and inline framing
/// reposition (Item 83 Option 3):
/// - `TripCoverFocusChoice` persistence, clamping, per-(chapter, photo) isolation,
///   chapter reset, and `LibraryDecisions` `.libraryDecisionChanged` delivery
/// - Combined reset of `TripCoverChoice` + `TripCoverFocusChoice` back to
///   automatic cover & Vision saliency focus
/// - `ChapterCoverStore.shortlist` and `ChapterCoverStore.recordFocus`
/// - `FocusedFill` aspect-fill overflow detection and 1:1 zero-dead-zone
///   clamped drag math (portrait, landscape, ultra-wide panorama, exact fit)
/// - `ChapterFlight.updateCoverItem(_:of:)` so closing immediately after
///   switching covers flies the new cover back onto the warm shelf card
@MainActor
final class ChapterCoverSwitcherTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUp() async throws {
        suiteName = "ChapterCoverSwitcherTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    // MARK: - TripCoverFocusChoice storage

    func testCoverFocusPersistsPerChapterAndPhotoWithClampingAndCleanReset() {
        XCTAssertFalse(TripCoverFocusChoice.hasOverride(for: "trip-1", in: defaults.string(forKey: TripCoverFocusChoice.defaultsKey)))
        XCTAssertNil(TripCoverFocusChoice.focus(for: "trip-1", itemID: "p1", defaults: defaults))

        // Out-of-range coordinates clamp to 0...1.
        TripCoverFocusChoice.set(CoverFocus(x: -0.4, y: 1.8), for: "trip-1", itemID: "p1", defaults: defaults)
        XCTAssertEqual(TripCoverFocusChoice.focus(for: "trip-1", itemID: "p1", defaults: defaults), CoverFocus(x: 0, y: 1))

        // A second photo in the same chapter and another chapter stay independent.
        TripCoverFocusChoice.set(CoverFocus(x: 0.5, y: 0.28), for: "trip-1", itemID: "p2", defaults: defaults)
        TripCoverFocusChoice.set(CoverFocus(x: 0.65, y: 0.42), for: "trip-2", itemID: "p1", defaults: defaults)

        XCTAssertEqual(TripCoverFocusChoice.focus(for: "trip-1", itemID: "p2", defaults: defaults), CoverFocus(x: 0.5, y: 0.28))
        XCTAssertEqual(TripCoverFocusChoice.focus(for: "trip-2", itemID: "p1", defaults: defaults), CoverFocus(x: 0.65, y: 0.42))
        XCTAssertTrue(TripCoverFocusChoice.hasOverride(for: "trip-1", in: defaults.string(forKey: TripCoverFocusChoice.defaultsKey)))

        // Removing one photo leaves the sibling photo's framing intact.
        TripCoverFocusChoice.set(nil, for: "trip-1", itemID: "p1", defaults: defaults)
        XCTAssertNil(TripCoverFocusChoice.focus(for: "trip-1", itemID: "p1", defaults: defaults))
        XCTAssertEqual(TripCoverFocusChoice.focus(for: "trip-1", itemID: "p2", defaults: defaults), CoverFocus(x: 0.5, y: 0.28))

        // Clearing trip-1 removes all overrides for trip-1 without touching trip-2.
        TripCoverFocusChoice.clearChapter("trip-1", defaults: defaults)
        XCTAssertNil(TripCoverFocusChoice.focus(for: "trip-1", itemID: "p2", defaults: defaults))
        XCTAssertFalse(TripCoverFocusChoice.hasOverride(for: "trip-1", in: defaults.string(forKey: TripCoverFocusChoice.defaultsKey)))
        XCTAssertEqual(TripCoverFocusChoice.focus(for: "trip-2", itemID: "p1", defaults: defaults), CoverFocus(x: 0.65, y: 0.42))
    }

    func testCoverFocusInvalidJSONDecodesEmpty() {
        XCTAssertTrue(TripCoverFocusChoice.decode("not-valid-json").isEmpty)
        XCTAssertTrue(TripCoverFocusChoice.decode(nil).isEmpty)
    }

    func testCoverFocusSavesToLocalDecisionAndPostsNotification() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let decisions = LibraryDecisions()
        decisions.configure(container: container, importingFrom: nil)

        var notifiedKeys: [String] = []
        let observer = NotificationCenter.default.addObserver(
            forName: .libraryDecisionChanged,
            object: nil,
            queue: .main
        ) { note in
            if let key = note.object as? String {
                notifiedKeys.append(key)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        TripCoverFocusChoice.set(CoverFocus(x: 0.5, y: 0.34), for: "trip-morocco", itemID: "portrait-1", defaults: decisions)
        await decisions.flush()

        XCTAssertEqual(
            TripCoverFocusChoice.focus(for: "trip-morocco", itemID: "portrait-1", defaults: decisions),
            CoverFocus(x: 0.5, y: 0.34)
        )
        XCTAssertTrue(notifiedKeys.contains(TripCoverFocusChoice.defaultsKey))

        // Verify persisted row in SwiftData LocalDecision table (backed up automatically).
        let rows = try container.mainContext.fetch(FetchDescriptor<LocalDecision>())
        XCTAssertTrue(rows.contains { $0.key == TripCoverFocusChoice.defaultsKey })
    }

    // MARK: - Shortlist & recordFocus & reset to automatic

    func testShortlistAndRecordFocusAndResetToAutomaticCover() {
        var book = ChapterCoverBook()
        book.record(shortlist: ["p3", "p1", "p2"], for: "trip-a", photoIDs: ["p1", "p2", "p3", "p4"])
        book.focus["p3"] = CoverFocus(x: 0.5, y: 0.4)
        ChapterCoverStore.save(book, defaults: defaults)

        XCTAssertEqual(ChapterCoverStore.shortlist(for: "trip-a", defaults: defaults), ["p3", "p1", "p2"])
        XCTAssertEqual(ChapterCoverStore.shortlist(for: "missing", defaults: defaults), [])

        ChapterCoverStore.recordFocus(CoverFocus(x: 0.45, y: 0.22), for: "p4", defaults: defaults)
        XCTAssertEqual(ChapterCoverStore.book(defaults: defaults).focus["p4"], CoverFocus(x: 0.45, y: 0.22))

        // Manual cover + custom focus override automatic cover.
        let place = TimelinePlace(
            id: "place-1",
            date: nil,
            name: nil,
            cityName: nil,
            items: ["p1", "p2", "p3", "p4"].map {
                TimelineItemSnapshot(id: $0, kindRaw: MediaKind.photo.rawValue, tripID: "trip-a", memories: [], dayKey: "2026-11-04")
            }
        )
        let trip = TimelineTrip(
            id: "trip-a",
            name: "Trip A",
            days: [TimelineDay(id: "day-1", date: nil, events: [.place(place)], memoryKey: "2026-11-04")],
            startDate: nil
        )
        let picked = ChapterCoverStore.picked(defaults: defaults)
        let manualStored = TripCoverChoice.encode(["trip-a": "p4"])
        defaults.set(manualStored, forKey: TripCoverChoice.defaultsKey)
        TripCoverFocusChoice.set(CoverFocus(x: 0.5, y: 0.15), for: "trip-a", itemID: "p4", defaults: defaults)

        XCTAssertEqual(
            ChapterCoverStore.covers(chosen: TripCoverChoice.decode(manualStored), picked: picked, chapters: [trip])["trip-a"],
            "p4"
        )

        // Resetting clears both manual cover choice and custom focus, restoring automatic pick ("p3").
        var choices = TripCoverChoice.decode(defaults.string(forKey: TripCoverChoice.defaultsKey) ?? "")
        choices.removeValue(forKey: "trip-a")
        defaults.set(TripCoverChoice.encode(choices), forKey: TripCoverChoice.defaultsKey)
        TripCoverFocusChoice.clearChapter("trip-a", defaults: defaults)

        XCTAssertEqual(
            ChapterCoverStore.covers(chosen: choices, picked: picked, chapters: [trip])["trip-a"],
            "p3"
        )
        XCTAssertNil(TripCoverFocusChoice.focus(for: "trip-a", itemID: "p4", defaults: defaults))
    }

    // MARK: - FocusedFill drag & clamp math

    func testFocusedFillOverflowAndPortraitVerticalDragWithoutDeadZone() {
        // Wide cover frame (900x300, 3:1) with a portrait photo (300x400 -> drawn 900x1200).
        let box = CGSize(width: 900, height: 300)
        let portrait = CGSize(width: 300, height: 400)

        XCTAssertEqual(FocusedFill.drawnSize(imageSize: portrait, in: box), CGSize(width: 900, height: 1200))
        XCTAssertTrue(FocusedFill.hasOverflow(imageSize: portrait, in: box))

        // Exact aspect match (900x300 inside 900x300) has zero overflow.
        XCTAssertFalse(FocusedFill.hasOverflow(imageSize: CGSize(width: 900, height: 300), in: box))

        // Starting from centered focus (0.5, 0.5): startOffsetY = 150 - 600 = -450.
        // Dragging DOWN by +120 pt moves offset to -330 (revealing more of the top), focusY = (150 + 330) / 1200 = 0.4.
        let draggedDown = FocusedFill.draggedFocus(
            from: CoverFocus(x: 0.5, y: 0.5),
            translation: CGSize(width: 0, height: 120),
            imageSize: portrait,
            in: box
        )
        XCTAssertEqual(draggedDown.x, 0.5, accuracy: 1e-6)
        XCTAssertEqual(draggedDown.y, 0.4, accuracy: 1e-6)
        XCTAssertEqual(FocusedFill.offset(box: box.height, drawn: 1200, focus: CGFloat(draggedDown.y)), -330, accuracy: 1e-4)

        // Over-dragging far past the top edge clamps offset at 0 (zero blank canvas above).
        let clampedTop = FocusedFill.draggedFocus(
            from: CoverFocus(x: 0.5, y: 0.5),
            translation: CGSize(width: 0, height: 5000),
            imageSize: portrait,
            in: box
        )
        XCTAssertEqual(FocusedFill.offset(box: box.height, drawn: 1200, focus: CGFloat(clampedTop.y)), 0, accuracy: 1e-4)
        XCTAssertEqual(clampedTop.y, 150.0 / 1200.0, accuracy: 1e-6)

        // Starting from an extreme edge focus (y = 0.0, already visually clamped at offset 0),
        // dragging UP by -60 pt immediately moves the image to offset -60 (zero dead zone!).
        let immediateFromEdge = FocusedFill.draggedFocus(
            from: CoverFocus(x: 0.5, y: 0.0),
            translation: CGSize(width: 0, height: -60),
            imageSize: portrait,
            in: box
        )
        XCTAssertEqual(FocusedFill.offset(box: box.height, drawn: 1200, focus: CGFloat(immediateFromEdge.y)), -60, accuracy: 1e-4)

        // Over-dragging far past the bottom edge clamps offset at box.height - drawn.height = -900.
        let clampedBottom = FocusedFill.draggedFocus(
            from: CoverFocus(x: 0.5, y: 0.5),
            translation: CGSize(width: 0, height: -5000),
            imageSize: portrait,
            in: box
        )
        XCTAssertEqual(FocusedFill.offset(box: box.height, drawn: 1200, focus: CGFloat(clampedBottom.y)), -900, accuracy: 1e-4)
    }

    func testFocusedFillSupportsHorizontalDragOnUltraWidePanorama() {
        // Cover frame 900x300 (3:1), panorama 1800x300 (6:1 -> drawn 1800x300).
        let box = CGSize(width: 900, height: 300)
        let panorama = CGSize(width: 1800, height: 300)

        XCTAssertTrue(FocusedFill.hasOverflow(imageSize: panorama, in: box))
        // Start centered (0.5, 0.5): startOffsetX = 450 - 900 = -450.
        // Drag right by +180 pt -> offset = -270 -> focusX = (450 + 270) / 1800 = 0.4.
        let panned = FocusedFill.draggedFocus(
            from: CoverFocus(x: 0.5, y: 0.5),
            translation: CGSize(width: 180, height: 90),
            imageSize: panorama,
            in: box
        )
        XCTAssertEqual(panned.x, 0.4, accuracy: 1e-6)
        XCTAssertEqual(panned.y, 0.5, accuracy: 1e-6, "Axis with no overflow stays unchanged")
    }

    // MARK: - ChapterFlight cover item update for return flight

    func testSwitchingCoverUpdatesFlightRecordForImmediateClose() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let photoA = MediaItem(id: "cover-switch-a", kind: .photo)
        let photoB = MediaItem(id: "cover-switch-b", kind: .photo)
        let photoC = MediaItem(id: "cover-switch-c", kind: .photo)
        context.insert(photoA)
        context.insert(photoB)
        context.insert(photoC)
        try context.save()

        let flight = ChapterFlight()
        let pageBounds = CGRect(x: 200, y: 0, width: 960, height: 800)
        flight.record(page: pageBounds, titleBar: 52)
        flight.record(prints: CGRect(x: 244, y: 270, width: 209.6, height: 148.8), of: "trip-switch", covers: [photoA, photoB, photoC], lifted: false, scale: 0.8)
        flight.record(cover: CGRect(x: 200, y: 0, width: 960, height: 320), of: "trip-switch", item: photoA)

        // User switches cover in TripDetailView from photoA to photoB without resizing the cover frame.
        flight.updateCoverItem(photoB, of: "trip-switch")
        flight.updateCovers([photoB, photoA, photoC], of: "trip-switch")

        // Clicking back immediately flies the NEW cover (photoB) onto the shelf card.
        XCTAssertTrue(flight.beginClose("trip-switch", reduceMotion: false))
        let closeShot = try XCTUnwrap(flight.shot)
        XCTAssertEqual(closeShot.item.id, "cover-switch-b")
        XCTAssertEqual(closeShot.backs.map(\.item.id), ["cover-switch-a", "cover-switch-c"])
        flight.cancel()
    }
}
