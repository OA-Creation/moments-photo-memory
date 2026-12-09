import SwiftUI
import XCTest
@testable import MomentsPhone

/// The iPhone follows the system appearance: each `Paper` colour has its
/// day value in light and the approved mock-up's "paper at night" value in
/// dark (docs/design/ui.md, the colour table).
final class PaperNightTests: XCTestCase {
    private func environment(_ scheme: ColorScheme) -> EnvironmentValues {
        var values = EnvironmentValues()
        values.colorScheme = scheme
        return values
    }

    private func assertColour(_ colour: Color, in scheme: ColorScheme, is hex: Int, _ name: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        let resolved: Color.Resolved = colour.resolve(in: environment(scheme))
        let channels: [Float] = [resolved.red, resolved.green, resolved.blue]
        let written: [Int] = [(hex >> 16) & 0xFF, (hex >> 8) & 0xFF, hex & 0xFF]
        for (value, expected) in zip(channels, written) {
            XCTAssertEqual(Double(value) * 255, Double(expected), accuracy: 0.6, "\(name) in \(scheme)", file: file, line: line)
        }
    }

    func testEachColourHasTheMockupsNightValue() {
        let night: [(name: String, colour: Color, hex: Int)] = [
            ("canvas", Paper.canvas, 0x1F1A17), ("raised", Paper.raised, 0x2A2320), ("well", Paper.well, 0x342C28),
            ("ink", Paper.ink, 0xF0E5DA), ("muted", Paper.muted, 0xB09A8C), ("accent", Paper.accent, 0xE2805F),
            ("partner", Paper.partner, 0xC79BC9), ("positive", Paper.positive, 0xA3BE92), ("line", Paper.line, 0x3D332D),
            ("rule", Paper.rule, 0x4B3F38), ("printPaper", Paper.printPaper, 0xE6DBCF), ("shadow", Paper.shadow, 0x000000),
        ]
        for entry in night {
            assertColour(entry.colour, in: .dark, is: entry.hex, "Paper.\(entry.name)")
        }
    }

    func testTheDayValuesStayInLight() {
        assertColour(Paper.canvas, in: .light, is: 0xFBF1EA, "Paper.canvas")
        assertColour(Paper.ink, in: .light, is: 0x3A2A24, "Paper.ink")
        assertColour(Paper.accent, in: .light, is: 0xB04A2F, "Paper.accent")
    }

    /// White words on the accent glass need the day terracotta at night too,
    /// as in the mock-up (the night accent is too light for them).
    func testTheAccentGlassKeepsTheDayTerracottaAtNight() {
        assertColour(PhoneGlass.accentFill, in: .dark, is: 0xB04A2F, "PhoneGlass.accentFill")
        assertColour(PhoneGlass.accentFill, in: .light, is: 0xB04A2F, "PhoneGlass.accentFill")
    }
}
