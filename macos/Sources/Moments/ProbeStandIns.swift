#if DEBUG && !os(macOS)
import QuartzCore

// The page and scroll probes (PageProbe.swift, ScrollProbe.swift) time the
// Mac app in UI tests and are built on AppKit, so they exist only on the Mac.
// Shared files (macos/ios-shared-sources.txt) call them inside `#if DEBUG`;
// on the iPhone these stand-ins take the same calls and do nothing, so a
// shared file needs no `#if os(macOS)` around each call.
//
// Only what shared files call is here, with the Mac signatures. A shared
// file that starts calling another probe member fails the iOS check
// (scripts/check_ios_shared.sh) until the member is added below.

@MainActor
enum PageProbe {
    static var isEnabled: Bool { false }
    static var phaseToken: UInt64? { nil }
    static func event(_ name: @autoclosure () -> String) {}
    static func tally(_ key: String, seconds: Double = 0) {}
    static func job(_ key: String, since start: CFTimeInterval) {}
    static func memoryStep(_ label: String) {}
    static func thumbnailReady(token: UInt64?) {}
}

@MainActor
enum ScrollProbe {
    static func count(_ name: String, by amount: Int = 1) {}
}
#endif
