import SwiftUI
import XCTest
@testable import Moments

/// The Mac app is locked to light: every `Paper` colour is its day value,
/// whatever appearance a view's environment asks for (the iPhone's night
/// values must never reach the Mac).
final class PaperColourTests: XCTestCase {
    private var palette: [(name: String, colour: Color)] {
        [
            ("canvas", Paper.canvas), ("content", Paper.content), ("sidebar", Paper.sidebar),
            ("raised", Paper.raised), ("well", Paper.well), ("wellHover", Paper.wellHover),
            ("ink", Paper.ink), ("muted", Paper.muted), ("accent", Paper.accent),
            ("line", Paper.line), ("rule", Paper.rule), ("shadow", Paper.shadow),
            ("positive", Paper.positive), ("partner", Paper.partner), ("printPaper", Paper.printPaper),
        ]
    }

    func testTheMacKeepsTheDayColoursInADarkEnvironment() {
        var light = EnvironmentValues()
        light.colorScheme = .light
        var dark = EnvironmentValues()
        dark.colorScheme = .dark
        for entry in palette {
            let day: Color.Resolved = entry.colour.resolve(in: light)
            let night: Color.Resolved = entry.colour.resolve(in: dark)
            XCTAssertEqual(night, day, "Paper.\(entry.name) changed in a dark environment on the Mac")
        }
    }

    /// Spot checks against the table in docs/design/ui.md (canvas #FBF1EA,
    /// ink #3A2A24, accent #B04A2F).
    func testTheDayValuesAreTheSpecs() {
        var dark = EnvironmentValues()
        dark.colorScheme = .dark
        let expected: [(name: String, colour: Color, hex: Int)] = [
            ("canvas", Paper.canvas, 0xFBF1EA), ("ink", Paper.ink, 0x3A2A24), ("accent", Paper.accent, 0xB04A2F),
        ]
        for entry in expected {
            let resolved: Color.Resolved = entry.colour.resolve(in: dark)
            let channels: [Float] = [resolved.red, resolved.green, resolved.blue]
            let written: [Int] = [(entry.hex >> 16) & 0xFF, (entry.hex >> 8) & 0xFF, entry.hex & 0xFF]
            for (value, hex) in zip(channels, written) {
                XCTAssertEqual(Double(value) * 255, Double(hex), accuracy: 0.6, "Paper.\(entry.name)")
            }
        }
    }
}
