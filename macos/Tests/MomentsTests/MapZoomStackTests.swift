import AppKit
import QuartzCore
import SwiftUI
import XCTest
@testable import Moments

/// Opening the large map from a small one: the warm-paper sheet grows once,
/// the map swaps in under it on the landing frame, and the sheet fades away.
///
/// maple 12-12 ("进入地图时，会闪一下"): the sheet was an overlay on a `Group`
/// whose branches were the page and the map, so it belonged to the page; on
/// the landing frame the map's branch mounted a sheet of its own, which grew
/// out of the small map a second time over the map. These tests watch the
/// sheet frame by frame in an off-screen window that never takes focus.
@MainActor
final class MapZoomStackTests: XCTestCase {
    override func tearDown() async throws {
        TransitionFreezeGate.shared.endAll()
    }

    @Observable
    final class Harness {
        var showsMap = false
        var smallMap: CGRect = .zero
        var column: CGRect = .zero
    }

    /// Shaped like `ContentView`: the stack is the detail column of a split
    /// view, its page runs under a see-through title bar, and the toolbar
    /// changes when the map comes in. Where a `Group` sits there, SwiftUI
    /// hands the modifiers on it to each branch.
    private struct HarnessView: View {
        let harness: Harness
        let zoom: MapZoom

        var body: some View {
            NavigationSplitView {
                List {
                    Text(verbatim: "Moments")
                    Text(verbatim: "Chapters")
                }
            } detail: {
                MapZoomStack(showsMap: harness.showsMap, reduceMotion: false) {
                    Color.black
                } page: {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Color.blue.frame(height: 200)
                            Color.purple
                                .frame(width: 200, height: 140)
                                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                                    harness.smallMap = $0
                                }
                                .padding(36)
                            Color.clear.frame(height: 1200)
                        }
                    }
                    .ignoresSafeArea(.container, edges: .top)
                }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                    harness.column = $0
                }
                .toolbar {
                    if !harness.showsMap {
                        ToolbarItem(placement: .primaryAction) {
                            Button(action: {}) { Text(verbatim: "+") }
                        }
                    }
                }
                .toolbarBackground(harness.showsMap ? .visible : .hidden, for: .windowToolbar)
            }
            .environment(zoom)
        }
    }

    private func compositors(in view: NSView) -> [MacHeroCompositorView] {
        var found: [MacHeroCompositorView] = []
        if let compositor = view as? MacHeroCompositorView { found.append(compositor) }
        for subview in view.subviews { found.append(contentsOf: compositors(in: subview)) }
        return found
    }

    private struct Sample {
        let compositor: ObjectIdentifier
        let mapShown: Bool
        let frame: CGRect
    }

    func testTheSheetGrowsOnceAndIsNeverRebuiltWhenTheMapSwapsIn() throws {
        let harness = Harness()
        let zoom = MapZoom()
        let size = NSSize(width: 1100, height: 720)
        let window = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: size.width, height: size.height),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.alphaValue = 0
        window.titlebarAppearsTransparent = true
        window.toolbar = NSToolbar(identifier: "map-zoom-stack")
        let host = NSHostingView(rootView: HarnessView(harness: harness, zoom: zoom))
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        defer { window.contentView = nil }

        let smallMap = harness.smallMap
        let column = harness.column
        XCTAssertGreaterThan(smallMap.width, 100)
        XCTAssertGreaterThan(column.width, smallMap.width * 3)

        var revealed = 0
        zoom.open(from: smallMap, reduceMotion: false) {
            revealed += 1
            harness.showsMap = true
        }

        // Every frame (about 120 a second) until the sheet has faded away.
        var samples: [Sample] = []
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 120))
            window.layoutIfNeeded()
            for compositor in compositors(in: window.contentView?.superview ?? host) {
                samples.append(Sample(
                    compositor: ObjectIdentifier(compositor),
                    mapShown: harness.showsMap,
                    frame: compositor.currentHeroPresentationFrame
                ))
            }
            if harness.showsMap, zoom.shot == nil { break }
        }

        XCTAssertEqual(revealed, 1, "the map is shown once")
        XCTAssertTrue(harness.showsMap)
        XCTAssertFalse(samples.isEmpty, "the sheet was seen growing")
        XCTAssertTrue(samples.contains { !$0.mapShown }, "the sheet was seen before the map swapped in")

        // One sheet for the whole open: swapping the map in never rebuilds it.
        XCTAssertEqual(Set(samples.map(\.compositor)).count, 1, "the sheet was rebuilt when the map swapped in")

        // Once the map is in, the sheet covers the column until it has faded:
        // it never drops back to the small map (the flash maple saw).
        for (index, sample) in samples.enumerated() where sample.mapShown {
            XCTAssertGreaterThan(
                sample.frame.width, column.width * 0.95,
                "frame \(index): the sheet shrank to \(sample.frame) over the map (column \(column))"
            )
            XCTAssertGreaterThan(
                sample.frame.height, column.height * 0.95,
                "frame \(index): the sheet shrank to \(sample.frame) over the map (column \(column))"
            )
        }
    }
}
