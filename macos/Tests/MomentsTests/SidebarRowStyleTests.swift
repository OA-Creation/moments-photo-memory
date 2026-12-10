import AppKit
import SwiftUI
import XCTest
@testable import Moments

/// Verifies that Mac sidebar row icons and counts maintain contrast across
/// unselected, selected-active, and selected-inactive window states in both
/// Light and Dark appearances without falling back to system blue or becoming
/// invisible terracotta-on-terracotta on the selected accent pill.
final class SidebarRowStyleTests: XCTestCase {
    private static let activeStates: [ControlActiveState] = [.key, .active]
    private static let allStates: [ControlActiveState] = [.key, .active, .inactive]
    private static let colorSchemes: [ColorScheme] = [.light, .dark]

    func testUnselectedRowIconsUsePaperAccentInEveryWindowStateAndAppearance() {
        for scheme in Self.colorSchemes {
            let env = environment(for: scheme)
            let expected: Color.Resolved = Paper.accent.resolve(in: env)
            for state in Self.allStates {
                let actual: Color.Resolved = SidebarRowStyle.iconColor(
                    isSelected: false,
                    controlActiveState: state
                ).resolve(in: env)
                XCTAssertEqual(
                    actual,
                    expected,
                    "Unselected sidebar icon must stay Paper.accent in \(state) / \(scheme)"
                )
            }
        }
    }

    func testSelectedRowIconsUseAlternateSelectedTextColorInActiveAndKeyWindows() {
        for scheme in Self.colorSchemes {
            let env = environment(for: scheme)
            let expected: Color.Resolved = Color(nsColor: .alternateSelectedControlTextColor).resolve(in: env)
            let accent: Color.Resolved = Paper.accent.resolve(in: env)
            for state in Self.activeStates {
                let actual: Color.Resolved = SidebarRowStyle.iconColor(
                    isSelected: true,
                    controlActiveState: state
                ).resolve(in: env)
                XCTAssertEqual(
                    actual,
                    expected,
                    "Selected sidebar icon must use alternateSelectedControlTextColor in \(state) / \(scheme)"
                )
                XCTAssertNotEqual(
                    actual,
                    accent,
                    "Selected sidebar icon must never match Paper.accent pill in \(state) / \(scheme)"
                )
                XCTAssertGreaterThan(
                    contrastRatio(actual, accent),
                    4.5,
                    "Selected sidebar icon must have strong contrast on Paper.accent pill in \(state) / \(scheme)"
                )
            }
        }
    }

    func testSelectedRowIconsUsePaperAccentInInactiveWindow() {
        for scheme in Self.colorSchemes {
            let env = environment(for: scheme)
            let expected: Color.Resolved = Paper.accent.resolve(in: env)
            let white: Color.Resolved = Color.white.resolve(in: env)
            let actual: Color.Resolved = SidebarRowStyle.iconColor(
                isSelected: true,
                controlActiveState: .inactive
            ).resolve(in: env)
            XCTAssertEqual(
                actual,
                expected,
                "Selected sidebar icon in an unfocused window must fall back to Paper.accent in \(scheme)"
            )
            XCTAssertNotEqual(
                actual,
                white,
                "Selected sidebar icon in an unfocused window must not stay white on the neutral unfocused pill"
            )
        }
    }

    func testTrailingCountColorAdaptsForSelectedActiveStateAndRestoresMutedOtherwise() {
        for scheme in Self.colorSchemes {
            let env = environment(for: scheme)
            let muted: Color.Resolved = Paper.muted.resolve(in: env)
            let accent: Color.Resolved = Paper.accent.resolve(in: env)
            let selectedExpected: Color.Resolved = Color(nsColor: .alternateSelectedControlTextColor)
                .opacity(0.85)
                .resolve(in: env)

            for state in Self.allStates {
                XCTAssertEqual(
                    SidebarRowStyle.countColor(isSelected: false, controlActiveState: state).resolve(in: env),
                    muted,
                    "Unselected count must stay Paper.muted in \(state) / \(scheme)"
                )
            }

            XCTAssertEqual(
                SidebarRowStyle.countColor(isSelected: true, controlActiveState: .inactive).resolve(in: env),
                muted,
                "Inactive selected count must stay Paper.muted in \(scheme)"
            )

            for state in Self.activeStates {
                let actual: Color.Resolved = SidebarRowStyle.countColor(
                    isSelected: true,
                    controlActiveState: state
                ).resolve(in: env)
                XCTAssertEqual(
                    actual,
                    selectedExpected,
                    "Active selected count must switch to light text over the accent pill in \(state) / \(scheme)"
                )
                XCTAssertNotEqual(actual, muted)
                XCTAssertNotEqual(actual, accent)
            }
        }
    }

    func testMapOpenClearsActiveSidebarSelectionSoNoRowRendersSelectedStyle() {
        XCTAssertEqual(
            SidebarRowStyle.activeSelection(selection: .library, isMapOpen: false),
            .library
        )
        XCTAssertEqual(
            SidebarRowStyle.activeSelection(selection: .recentlyDeleted, isMapOpen: false),
            .recentlyDeleted
        )
        XCTAssertNil(
            SidebarRowStyle.activeSelection(selection: .library, isMapOpen: true),
            "No sidebar row should be highlighted while the large map covers the detail view"
        )
        XCTAssertNil(
            SidebarRowStyle.activeSelection(selection: .trips, isMapOpen: true)
        )
    }

    private func environment(for scheme: ColorScheme) -> EnvironmentValues {
        var env = EnvironmentValues()
        env.colorScheme = scheme
        return env
    }

    private func contrastRatio(_ a: Color.Resolved, _ b: Color.Resolved) -> Double {
        let l1 = relativeLuminance(a)
        let l2 = relativeLuminance(b)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    private func relativeLuminance(_ c: Color.Resolved) -> Double {
        func linear(_ channel: Float) -> Double {
            let v = max(0.0, min(1.0, Double(channel)))
            return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(c.red) + 0.7152 * linear(c.green) + 0.0722 * linear(c.blue)
    }
}
