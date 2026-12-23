import AppKit
import SwiftUI
import XCTest
@testable import Moments

/// Which toolbar items count as empty bar for a double click on it.
@MainActor
final class TitleBarDoubleClickTests: XCTestCase {
    func testOnlyAnItemWithoutAControlIsASpace() {
        XCTAssertTrue(TitleBarDoubleClick.isSpace(NSView()), "A space's view holds nothing")

        let decorated = NSView()
        decorated.addSubview(NSVisualEffectView())
        XCTAssertTrue(TitleBarDoubleClick.isSpace(decorated), "A plain background is no control")

        let button = NSView(), platter = NSView()
        platter.addSubview(NSButton())
        button.addSubview(platter)
        XCTAssertFalse(TitleBarDoubleClick.isSpace(button), "A nested AppKit button keeps its clicks")

        let hosted = NSView()
        hosted.addSubview(NSHostingView(rootView: Text(verbatim: "Demo")))
        XCTAssertFalse(TitleBarDoubleClick.isSpace(hosted), "A SwiftUI item keeps its clicks")
    }
}
