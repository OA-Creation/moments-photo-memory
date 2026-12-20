#if DEBUG
#if os(macOS)
import AppKit
#endif
import MomentsCore
import SwiftUI

/// Whether this process hosts unit tests (and not UI tests, which pass
/// -MomentsUITesting or -MomentsUITestStoreDirectory).
private let runsAsUnitTestHost: Bool = {
    let process = ProcessInfo.processInfo
    return TestDataIsolationGuard.isTestProcess
        && !process.arguments.contains("-MomentsUITesting")
        && !process.arguments.contains("-MomentsUITestStoreDirectory")
}()

#if os(macOS)
/// Unit tests run inside the app as their host process. That host must stay
/// invisible: no Dock icon, no window, no focus change, so a test run never
/// interrupts whoever is using the Mac. UI tests (-MomentsUITesting or
/// -MomentsUITestStoreDirectory) are not affected; they need the real window.
final class UnitTestHostDelegate: MomentsAppDelegate {
    static let isUnitTestHost: Bool = runsAsUnitTestHost

    // @objc: the delegate conformance is declared on the superclass, so
    // without it AppKit would not see these methods.
    @objc func applicationWillFinishLaunching(_ notification: Notification) {
        guard Self.isUnitTestHost else { return }
        NSApp.setActivationPolicy(.prohibited)
    }

    @objc func applicationDidFinishLaunching(_ notification: Notification) {
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") {
            // Each UI test starts from the demo store, and its choices (trip
            // locks, covers, People answers) live in that in-memory store.
            ensureUITestWindow()
            return
        }
        guard Self.isUnitTestHost else { return }
        NSApp.windows.forEach { $0.orderOut(nil) }
    }

    /// On CI, launches with -MomentsUITesting plus the language arguments
    /// sometimes leave SwiftUI's WindowGroup without its initial window. UI
    /// tests need one, so the app opens it itself through its own File > New
    /// Window command; no keystroke ever leaves the app.
    private func ensureUITestWindow() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) else { return }
            let items = NSApp.mainMenu?.items.flatMap { $0.submenu?.items ?? [] } ?? []
            guard let newWindow = items.first(where: { $0.keyEquivalent == "n" && $0.keyEquivalentModifierMask == .command }),
                  let action = newWindow.action else { return }
            NSApp.sendAction(action, to: newWindow.target, from: newWindow)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

}

/// Placed as the only content of the unit-test host's window; hides that
/// window as soon as it exists.
struct UnitTestHostWindowHider: NSViewRepresentable {
    func makeNSView(context: Context) -> HidingView { HidingView() }
    func updateNSView(_ nsView: HidingView, context: Context) {}

    final class HidingView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.orderOut(nil)
        }
    }
}
#else
/// The same question for code shared with the iPhone app, which has no
/// app delegate to hide.
enum UnitTestHostDelegate {
    static let isUnitTestHost: Bool = runsAsUnitTestHost
}
#endif
#endif
