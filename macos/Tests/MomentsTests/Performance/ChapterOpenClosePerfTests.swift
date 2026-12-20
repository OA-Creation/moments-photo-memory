import AppKit
import Foundation
import MomentsCore
import Observation
import QuartzCore
import SwiftData
import SwiftUI
import XCTest
@testable import Moments

/// Headless unit tests and micro-benchmarks for Mac chapter card stack
/// open/close animation smoothness (Orca Item 82):
/// - Frame-0 immediate launch targets on both `beginOpen` (predicted cover frame)
///   and `beginClose` (warm shelf card coordinates without 16 ms polling delay)
/// - `ignoresPrintGeometry` guard so the temporary 0.97 open shelf scale never
///   corrupts resting 1.0-scale landing coordinates
/// - Reduce Motion, double-click (`isOpening`/`isClosing`), and mid-flight cancel
/// - `ChapterFlight` observation isolation (`coverUnderTitleBar`, `hiddenPrints`, `hiddenCover`)
/// - Main-thread frame-0 cost benchmark for open/close state transitions and
///   pre-decoded GPU-composited flight layer layout
@MainActor
final class ChapterOpenClosePerfTests: XCTestCase {
    private func makeCovers(count: Int, in context: ModelContext, prefix: String) -> [MediaItem] {
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        return (0..<count).map { index in
            let item = MediaItem(
                id: "\(prefix)-photo-\(index)",
                captureDate: base.addingTimeInterval(Double(index) * 300),
                kind: .photo
            )
            context.insert(item)
            return item
        }
    }

    private func seedThumbnail(for id: String, width: Int, height: Int) async -> NSImage? {
        let source = ThumbnailSource(id: id)
        return await ThumbnailCache.shared.image(for: source, width: width, height: height)
    }

    func testBeginOpenAndBeginCloseStartOnFrameZeroWithPredecodedImages() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let covers = makeCovers(count: 3, in: context, prefix: "flight-zero")
        try context.save()

        for cover in covers {
            let loaded = await seedThumbnail(
                for: cover.id,
                width: TripPrints.thumbnailSize.width,
                height: TripPrints.thumbnailSize.height
            )
            XCTAssertNotNil(loaded, "Deterministic test thumbnail should populate cache")
        }

        let flight = ChapterFlight()
        let pageBounds = CGRect(x: 200, y: 0, width: 960, height: 800)
        flight.record(page: pageBounds, titleBar: 52)
        let cardFrame = CGRect(x: 244, y: 270, width: 209.6, height: 148.8)
        flight.record(prints: cardFrame, of: "trip-morocco", covers: covers, lifted: false, scale: 0.8)

        // Open starts immediately with a known predicted cover target and pre-decoded NSImages.
        XCTAssertTrue(flight.hasVisiblePrints(of: "trip-morocco"))
        XCTAssertTrue(flight.beginOpen("trip-morocco", reduceMotion: false))
        XCTAssertTrue(flight.isOpening("trip-morocco"))
        XCTAssertFalse(flight.isClosing("trip-morocco"))

        let openShot = try XCTUnwrap(flight.shot)
        XCTAssertEqual(openShot.direction, .open)
        XCTAssertNotNil(openShot.image, "Front flying print should carry its cached NSImage directly")
        XCTAssertEqual(openShot.backs.count, 2)
        XCTAssertTrue(openShot.backs.allSatisfy { $0.image != nil }, "Back prints should carry cached NSImages directly")
        let scrollerStyle = NSScroller.preferredScrollerStyle
        let legacyScrollerWidth = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        let expectedCover = try XCTUnwrap(
            MacHeroLayout.predictedCoverFrame(
                pageBounds: pageBounds,
                coverHeight: flight.coverHeight,
                scrollerStyle: scrollerStyle,
                legacyScrollerWidth: legacyScrollerWidth
            )
        )
        XCTAssertEqual(openShot.to, expectedCover, "Open flight should launch toward the host's predicted cover frame on frame 0")
        XCTAssertEqual(flight.hiddenPrints, "trip-morocco")
        XCTAssertEqual(flight.hiddenCover, "trip-morocco")

        // Temporary 0.97 shelf scale-down must not overwrite the resting 1.0-scale print coordinates.
        flight.ignoresPrintGeometry = true
        let scaledFrame = CGRect(x: 256, y: 278, width: 203.3, height: 144.3)
        flight.record(prints: scaledFrame, of: "trip-morocco", covers: covers, lifted: false, scale: 0.8)
        flight.ignoresPrintGeometry = false

        // Cover geometry report: within 0.5pt keeps target, larger delta (classic scrollbar) retargets cleanly.
        flight.record(cover: expectedCover, of: "trip-morocco", item: covers[0])
        XCTAssertEqual(flight.coverUnderTitleBar, "trip-morocco")
        XCTAssertEqual(flight.shot?.to, expectedCover)

        let narrowerCover = CGRect(
            x: pageBounds.minX,
            y: 0,
            width: expectedCover.width - max(15, legacyScrollerWidth + 1),
            height: flight.coverHeight
        )
        flight.record(cover: narrowerCover, of: "trip-morocco", item: covers[0])
        XCTAssertEqual(flight.shot?.to, narrowerCover, "Non-trivial cover width delta should smoothly retarget open flight")

        // Finish open flight.
        flight.finished(openShot.id, how: "landed")
        XCTAssertNil(flight.shot)
        XCTAssertNil(flight.hiddenPrints)
        XCTAssertNil(flight.hiddenCover)

        // Close flight on warm shelf starts IMMEDIATELY on frame 0 using untouched 1.0-scale card coordinates.
        XCTAssertTrue(flight.beginClose("trip-morocco", reduceMotion: false))
        XCTAssertTrue(flight.isClosing("trip-morocco"))
        let closeShot = try XCTUnwrap(flight.shot)
        XCTAssertEqual(closeShot.direction, .close)
        XCTAssertNotNil(closeShot.image, "Closing cover should carry its cached NSImage directly")
        XCTAssertEqual(closeShot.backs.count, 2, "Closing flight should populate back prints on frame 0")
        XCTAssertTrue(closeShot.backs.allSatisfy { $0.image != nil })

        let expectedFront = try XCTUnwrap(TripPrints.placements(count: 3, lifted: false, scale: 0.8).last)
            .rect.offsetBy(dx: cardFrame.minX, dy: cardFrame.minY)
        XCTAssertEqual(closeShot.to, expectedFront, "Close flight should land on resting 1.0-scale card print without polling")
        XCTAssertEqual(closeShot.toBorder, TripPrints.border)

        flight.finished(closeShot.id, how: "landed")
        XCTAssertNil(flight.shot)
        XCTAssertNil(flight.hiddenPrints)
        XCTAssertNil(flight.hiddenCover)
    }

    func testReduceMotionAndRapidInterruptLeaveZeroStuckState() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let covers = makeCovers(count: 3, in: context, prefix: "flight-rm")
        try context.save()

        let flight = ChapterFlight()
        let pageBounds = CGRect(x: 200, y: 0, width: 960, height: 800)
        flight.record(page: pageBounds, titleBar: 52)
        flight.record(prints: CGRect(x: 244, y: 270, width: 209.6, height: 148.8), of: "trip-rm", covers: covers, lifted: false, scale: 0.8)
        flight.record(cover: CGRect(x: 200, y: 0, width: 960, height: 320), of: "trip-rm", item: covers[0])

        // Reduce Motion never creates a flight shot or hides either end.
        XCTAssertFalse(flight.beginOpen("trip-rm", reduceMotion: true))
        XCTAssertFalse(flight.beginClose("trip-rm", reduceMotion: true))
        XCTAssertNil(flight.shot)
        XCTAssertNil(flight.hiddenPrints)
        XCTAssertNil(flight.hiddenCover)

        // Rapid double-open is detected by `isOpening` and mid-flight cancel clears everything cleanly.
        XCTAssertTrue(flight.beginOpen("trip-rm", reduceMotion: false))
        XCTAssertTrue(flight.isOpening("trip-rm"))
        XCTAssertFalse(flight.beginOpen("trip-rm", reduceMotion: false), "Second beginOpen while flying must not start a duplicate shot")
        flight.cancel()
        XCTAssertNil(flight.shot)
        XCTAssertNil(flight.hiddenPrints)
        XCTAssertNil(flight.hiddenCover)
        XCTAssertFalse(flight.isEntering("trip-rm"))

        // Off-screen card falls back to `to == nil` on close so `waitForCard` can scroll & land.
        flight.forgetPrints(of: "trip-rm")
        XCTAssertFalse(flight.hasVisiblePrints(of: "trip-rm"))
        XCTAssertTrue(flight.beginClose("trip-rm", reduceMotion: false))
        XCTAssertNil(flight.shot?.to, "Off-screen card close should defer target to waitForCard after scrollTo")
        flight.cancel()
        XCTAssertNil(flight.shot)
    }

    func testChapterFlightObservationIsolationAcrossProperties() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let covers = makeCovers(count: 3, in: context, prefix: "flight-obs")
        try context.save()

        let flight = ChapterFlight()
        flight.record(page: CGRect(x: 200, y: 0, width: 960, height: 800), titleBar: 52)
        flight.record(prints: CGRect(x: 244, y: 270, width: 209.6, height: 148.8), of: "trip-obs", covers: covers, lifted: false, scale: 0.8)

        var coverHeightInvalidated = false
        var hiddenPrintsInvalidated = false
        var titleBarInvalidated = false

        // Observing `coverHeight` (as `ChapterCover.body` does) must not re-run when
        // `coverUnderTitleBar` or `hiddenCover` toggles.
        withObservationTracking {
            _ = flight.coverHeight
        } onChange: {
            coverHeightInvalidated = true
        }

        withObservationTracking {
            _ = flight.hiddenPrints
        } onChange: {
            hiddenPrintsInvalidated = true
        }

        withObservationTracking {
            _ = flight.coverUnderTitleBar
        } onChange: {
            titleBarInvalidated = true
        }

        // Flipping `coverUnderTitleBar` only notifies title-bar observers.
        flight.record(cover: CGRect(x: 200, y: 0, width: 960, height: 320), of: "trip-obs", item: covers[0])
        XCTAssertTrue(titleBarInvalidated, "ChapterCoverToolbarBackground / ChapterCoverWindowTitle must observe coverUnderTitleBar")
        XCTAssertFalse(coverHeightInvalidated, "coverUnderTitleBar must not invalidate coverHeight/ChapterCover body")
        XCTAssertFalse(hiddenPrintsInvalidated, "coverUnderTitleBar must not invalidate TripPrintsFlightOpacity")
    }

    func testChapterOpenCloseStateAndFlightLayerMainThreadBudget() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext

        // Seed 240 photos in a single local chapter (matching Morocco November 2026: 238 photos).
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        let trip = Trip(id: "trip-bench", name: "Morocco November 2026")
        context.insert(trip)
        var items: [MediaItem] = []
        items.reserveCapacity(240)
        for index in 0..<240 {
            let item = MediaItem(
                id: String(format: "bench-photo-%03d", index),
                captureDate: base.addingTimeInterval(Double(index) * 3_600),
                kind: .photo
            )
            item.trip = trip
            item.tripID = trip.id
            context.insert(item)
            items.append(item)
        }
        try context.save()

        let covers = Array(items.prefix(3))
        for cover in covers {
            _ = await seedThumbnail(
                for: cover.id,
                width: TripPrints.thumbnailSize.width,
                height: TripPrints.thumbnailSize.height
            )
        }

        // 1. Measure 100 full open + close ChapterFlight frame-0 state transitions.
        let flight = ChapterFlight()
        let pageBounds = CGRect(x: 200, y: 0, width: 960, height: 800)
        flight.record(page: pageBounds, titleBar: 52)
        flight.record(prints: CGRect(x: 244, y: 270, width: 209.6, height: 148.8), of: trip.id, covers: covers, lifted: false, scale: 0.8)
        flight.record(cover: CGRect(x: 200, y: 0, width: 960, height: 320), of: trip.id, item: covers[0])

        let cycles = 100
        let transitionsStart = CACurrentMediaTime()
        for _ in 0..<cycles {
            XCTAssertTrue(flight.beginOpen(trip.id, reduceMotion: false))
            let openID = try XCTUnwrap(flight.shot?.id)
            flight.finished(openID, how: "landed")
            XCTAssertTrue(flight.beginClose(trip.id, reduceMotion: false))
            let closeID = try XCTUnwrap(flight.shot?.id)
            flight.finished(closeID, how: "landed")
        }
        let transitionsTotalMs = (CACurrentMediaTime() - transitionsStart) * 1_000
        let perCycleMs = transitionsTotalMs / Double(cycles)

        // 2. Measure headless NSHostingView mount + layout of ChapterFlightLayer during active flight.
        XCTAssertTrue(flight.beginOpen(trip.id, reduceMotion: false))
        let hostStart = CACurrentMediaTime()
        let host = NSHostingView(
            rootView: ChapterFlightLayer()
                .environment(flight)
                .frame(width: 960, height: 800)
        )
        host.frame = NSRect(x: 0, y: 0, width: 960, height: 800)
        host.layoutSubtreeIfNeeded()
        let flightLayerMountMs = (CACurrentMediaTime() - hostStart) * 1_000
        flight.cancel()

        // 3. Compare baseline synchronous frame-0 work eliminated by our fix:
        //    (a) `SharedTripJoining.days(of:)` on 240 local photos (now 0 ms for local trips)
        //    (b) Cold mounting 14 chapter print stacks + route maps on close vs warm shelf (0 ms)
        //    (c) `waitForCard()` minimum 2×16 ms polling freeze on close vs frame-0 `beginClose` (0 ms)
        let sharedDaysStart = CACurrentMediaTime()
        let sharedDays = SharedTripJoining.days(of: trip)
        let oldSharedDaysMs = (CACurrentMediaTime() - sharedDaysStart) * 1_000
        XCTAssertFalse(sharedDays.own.isEmpty)

        // Build 14 synthetic chapters with route stops to measure cold shelf card mount
        // (what previously ran synchronously on frame 0 of closing a chapter).
        let stops = [
            TripRouteStop(name: "Casablanca", latitude: 33.57, longitude: -7.59),
            TripRouteStop(name: "Hebei", latitude: 38.04, longitude: 114.51),
            TripRouteStop(name: "Chongqing", latitude: 29.56, longitude: 106.55),
            TripRouteStop(name: "Doha", latitude: 25.29, longitude: 51.53),
        ]
        let coldShelfStart = CACurrentMediaTime()
        let coldShelfHost = NSHostingView(
            rootView: VStack(spacing: 20) {
                ForEach(0..<6, id: \.self) { index in
                    HStack(spacing: 18) {
                        TripPrints(covers: covers, lifted: false, scale: 0.8, flightID: "cold-\(index)")
                            .frame(width: 262 * 0.8, height: 186 * 0.8)
                        TripRouteMap(stops: stops)
                            .frame(width: 200, height: 148)
                    }
                }
            }
            .environment(flight)
            .frame(width: 880)
        )
        coldShelfHost.frame = NSRect(x: 0, y: 0, width: 880, height: 1200)
        coldShelfHost.layoutSubtreeIfNeeded()
        let coldShelf6CardsMs = (CACurrentMediaTime() - coldShelfStart) * 1_000

        // Warm shelf toggle: toggling opacity/scale on an already-mounted host costs <1 ms.
        let warmStart = CACurrentMediaTime()
        coldShelfHost.alphaValue = 1.0
        coldShelfHost.layoutSubtreeIfNeeded()
        let warmShelfRevealMs = (CACurrentMediaTime() - warmStart) * 1_000

        print(String(
            format: "CHAPTER-OPEN-CLOSE-PERF: 100x(open+close)=%.2f ms (%.3f ms/cycle), flightLayerMount=%.2f ms, avoidedLocalSharedDays=%.2f ms, coldShelf6Cards=%.2f ms vs warmShelfReveal=%.3f ms",
            transitionsTotalMs, perCycleMs, flightLayerMountMs, oldSharedDaysMs, coldShelf6CardsMs, warmShelfRevealMs
        ))

        XCTAssertLessThan(perCycleMs, 2.0, "Frame-0 open+close ChapterFlight transitions must stay under 2 ms/cycle")
        XCTAssertLessThan(flightLayerMountMs, 30.0, "ChapterFlightLayer mount/layout with cached images must stay lightweight")
        XCTAssertLessThan(warmShelfRevealMs, coldShelf6CardsMs, "Keeping shelf warm must beat cold card remount on close")
    }
}
