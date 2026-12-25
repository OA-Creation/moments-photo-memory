import AppKit
import SwiftUI
import XCTest
@testable import Moments

/// The map's summary card shares its row with buttons that drop their words
/// when the card grows. A waiting line that already took its room while it
/// was still unseen made them lose the words for a moment at every quick
/// country lookup.
@MainActor
final class WaitingLineRoomTests: XCTestCase {
    @Observable
    final class Harness {
        var isWaiting = false
        var widths: [CGFloat] = []
    }

    private struct Card: View {
        let harness: Harness
        @State private var isDue = false

        var body: some View {
            HStack(spacing: 10) {
                Color.clear.frame(width: 100, height: 20)
                if harness.isWaiting, isDue {
                    WaitingLine(text: "Demo wait", delay: 0)
                }
            }
            .fixedSize()
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { harness.widths.append($0) }
            .waitDue(harness.isWaiting, isDue: $isDue)
        }
    }

    private func show(_ harness: Harness) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: 400, height: 100),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.alphaValue = 0
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Card(harness: harness))
        window.layoutIfNeeded()
        run(0.1)
        return window
    }

    private func run(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testAQuickWaitMovesNothing() {
        let harness = Harness()
        let window = show(harness)
        defer { window.close() }
        for _ in 0..<3 {
            harness.isWaiting = true
            run(0.1)
            harness.isWaiting = false
            run(0.1)
        }
        run(0.5)
        XCTAssertEqual(harness.widths, [100], "A wait nobody was told about still took room")
    }

    func testALongWaitIsSaidAndGivesItsRoomBack() throws {
        let harness = Harness()
        let window = show(harness)
        defer { window.close() }
        harness.isWaiting = true
        run(1.2)
        XCTAssertGreaterThan(try XCTUnwrap(harness.widths.last), 110, "A long wait was never said")
        harness.isWaiting = false
        run(0.2)
        XCTAssertEqual(harness.widths.last, 100)
    }
}
