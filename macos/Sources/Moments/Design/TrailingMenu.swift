import AppKit
import SwiftUI

/// An entry in a trailing-aligned AppKit popup menu.
enum TrailingMenuItem {
    case action(
        title: String,
        isSelected: Bool = false,
        isEnabled: Bool = true,
        isDestructive: Bool = false,
        systemImage: String? = nil,
        identifier: String? = nil,
        action: @MainActor () -> Void = {}
    )
    case sectionHeader(String)
    case divider
    case submenu(
        title: String,
        items: [TrailingMenuItem],
        systemImage: String? = nil,
        identifier: String? = nil
    )
}

@resultBuilder
enum TrailingMenuBuilder {
    static func buildBlock(_ components: [TrailingMenuItem]...) -> [TrailingMenuItem] {
        components.flatMap { $0 }
    }

    static func buildExpression(_ expression: TrailingMenuItem) -> [TrailingMenuItem] {
        [expression]
    }

    static func buildExpression(_ expression: [TrailingMenuItem]) -> [TrailingMenuItem] {
        expression
    }

    static func buildOptional(_ component: [TrailingMenuItem]?) -> [TrailingMenuItem] {
        component ?? []
    }

    static func buildEither(first component: [TrailingMenuItem]) -> [TrailingMenuItem] {
        component
    }

    static func buildEither(second component: [TrailingMenuItem]) -> [TrailingMenuItem] {
        component
    }

    static func buildArray(_ components: [[TrailingMenuItem]]) -> [TrailingMenuItem] {
        components.flatMap { $0 }
    }
}

/// Horizontal alignment mode for an AppKit popup menu anchored to a button.
enum TrailingMenuAlignment: Equatable {
    /// Aligns the menu's trailing edge with the trigger button's trailing edge
    /// so the menu expands inward into the window.
    case trailing
    /// Aligns the menu's leading edge with the trigger button's leading edge
    /// when space allows, shifting inward to stay within the window's bounds.
    case leadingClamped
}

/// Visual button chrome for `TrailingMenuButton`.
enum TrailingMenuStyle {
    /// Native macOS toolbar item button (no custom wrapper view so macOS 15/26
    /// toolbar pill and Liquid Glass chrome stay intact).
    case toolbar
    /// Borderless icon-only trigger button (matches `.menuStyle(.borderlessButton)`).
    case borderless
    /// Plain button (for custom chips such as `LibraryFilterBar`).
    case plain
}

/// Pure coordinate math for positioning `NSMenu.popUp(positioning: nil, at:in:)`
/// cleanly below a trigger button and inward inside the window.
enum TrailingMenuLayout {
    static let defaultGap: CGFloat = 4
    static let defaultWindowMargin: CGFloat = 12

    /// Returns the `location` point in the anchor view's local coordinate space
    /// to pass to `NSMenu.popUp(positioning: nil, at:in:)`.
    ///
    /// AppKit places the menu's top-left corner at `location` in LTR (and its
    /// top-right corner in RTL) and expands downward regardless of `isFlipped`.
    static func popUpOrigin(
        buttonBounds: CGRect,
        menuSize: CGSize,
        isFlipped: Bool,
        layoutDirection: NSUserInterfaceLayoutDirection = .leftToRight,
        alignment: TrailingMenuAlignment = .trailing,
        gap: CGFloat = defaultGap,
        windowBoundsInView: CGRect? = nil,
        windowMargin: CGFloat = defaultWindowMargin
    ) -> NSPoint {
        let y: CGFloat = isFlipped ? (buttonBounds.maxY + gap) : (buttonBounds.minY - gap)
        let x: CGFloat

        switch (layoutDirection, alignment) {
        case (.leftToRight, .trailing):
            var candidate = buttonBounds.maxX - menuSize.width
            if let container = windowBoundsInView {
                let minX = container.minX + windowMargin
                let maxX = container.maxX - menuSize.width
                if maxX >= minX {
                    candidate = max(minX, min(candidate, maxX))
                }
            }
            x = candidate

        case (.leftToRight, .leadingClamped):
            var candidate = buttonBounds.minX
            if let container = windowBoundsInView {
                let minX = container.minX + windowMargin
                let maxX = container.maxX - windowMargin - menuSize.width
                if maxX >= minX {
                    candidate = max(minX, min(candidate, maxX))
                }
            }
            x = candidate

        case (.rightToLeft, .trailing):
            // In RTL, AppKit treats `location.x` as the menu's top-right corner.
            // Aligning the menu's left (trailing) edge with `buttonBounds.minX`
            // puts its top-right corner at `buttonBounds.minX + menuSize.width`.
            var candidate = buttonBounds.minX + menuSize.width
            if let container = windowBoundsInView {
                let minRightX = container.minX + menuSize.width
                let maxRightX = container.maxX - windowMargin
                if maxRightX >= minRightX {
                    candidate = max(minRightX, min(candidate, maxRightX))
                }
            }
            x = candidate

        case (.rightToLeft, .leadingClamped):
            var candidate = buttonBounds.maxX
            if let container = windowBoundsInView {
                let minRightX = container.minX + windowMargin + menuSize.width
                let maxRightX = container.maxX - windowMargin
                if maxRightX >= minRightX {
                    candidate = max(minRightX, min(candidate, maxRightX))
                }
            }
            x = candidate

        @unknown default:
            x = buttonBounds.maxX - menuSize.width
        }

        return NSPoint(x: x, y: y)
    }
}

/// Builds and presents right-aligned AppKit `NSMenu`s from SwiftUI trigger buttons.
@MainActor
enum TrailingMenuPresenter {
    /// Holds an item's action closure strongly via `NSMenuItem.representedObject`
    /// while acting as the item's weak `target`, avoiding retain cycles and
    /// keeping the closure alive for the entire popup tracking loop.
    private final class MenuActionBox: NSObject {
        let action: @MainActor () -> Void

        init(_ action: @escaping @MainActor () -> Void) {
            self.action = action
        }

        @MainActor
        @objc func invoke(_ sender: Any?) {
            action()
        }
    }

    static func makeMenu(from items: [TrailingMenuItem]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for entry in items {
            switch entry {
            case let .action(title, isSelected, isEnabled, isDestructive, systemImage, identifier, handler):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                if isEnabled {
                    let box = MenuActionBox(handler)
                    item.target = box
                    item.action = #selector(MenuActionBox.invoke(_:))
                    item.representedObject = box
                }
                item.isEnabled = isEnabled
                item.state = isSelected ? .on : .off
                if isDestructive {
                    let color = isEnabled ? NSColor.systemRed : NSColor.systemRed.withAlphaComponent(0.45)
                    item.attributedTitle = NSAttributedString(
                        string: title,
                        attributes: [
                            .foregroundColor: color,
                            .font: NSFont.menuFont(ofSize: 0)
                        ]
                    )
                    if let systemImage,
                       let base = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil) {
                        let config = NSImage.SymbolConfiguration(paletteColors: [color])
                        item.image = base.withSymbolConfiguration(config) ?? base
                    }
                } else if let systemImage,
                          let image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil) {
                    image.isTemplate = true
                    item.image = image
                }
                if let identifier {
                    item.identifier = NSUserInterfaceItemIdentifier(identifier)
                    item.setAccessibilityIdentifier(identifier)
                }
                menu.addItem(item)

            case let .sectionHeader(title):
                menu.addItem(NSMenuItem.sectionHeader(title: title))

            case .divider:
                menu.addItem(.separator())

            case let .submenu(title, children, systemImage, identifier):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                if let systemImage,
                   let image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil) {
                    image.isTemplate = true
                    item.image = image
                }
                item.submenu = makeMenu(from: children)
                if let identifier {
                    item.identifier = NSUserInterfaceItemIdentifier(identifier)
                    item.setAccessibilityIdentifier(identifier)
                }
                menu.addItem(item)
            }
        }
        return menu
    }

    static func popUp(
        items: [TrailingMenuItem],
        anchorView: NSView?,
        identifier: String?,
        alignment: TrailingMenuAlignment = .trailing,
        gap: CGFloat = TrailingMenuLayout.defaultGap
    ) {
        guard !items.isEmpty else { return }
        let menu = makeMenu(from: items)
        menu.update()

        guard let targetView = resolveAnchorView(anchorView: anchorView, identifier: identifier) else {
            let mouse = NSEvent.mouseLocation
            let point = NSPoint(x: mouse.x - menu.size.width, y: mouse.y - gap)
            menu.popUp(positioning: nil, at: point, in: nil)
            return
        }

        let windowBoundsInView: CGRect? = targetView.window.map { window in
            let windowRect = CGRect(origin: .zero, size: window.frame.size)
            return targetView.convert(windowRect, from: nil)
        }
        let origin = TrailingMenuLayout.popUpOrigin(
            buttonBounds: targetView.bounds,
            menuSize: menu.size,
            isFlipped: targetView.isFlipped,
            layoutDirection: targetView.userInterfaceLayoutDirection,
            alignment: alignment,
            gap: gap,
            windowBoundsInView: windowBoundsInView
        )
        let target = presentationTarget(for: targetView, origin: origin)
        menu.popUp(positioning: nil, at: target.origin, in: target.view)
    }

    /// Chooses the `NSView` passed to `NSMenu.popUp(positioning:at:in:)`.
    ///
    /// SwiftUI wraps `.buttonStyle(.borderless)` in an internal `SwiftUIAppKitButton`
    /// inside `NSScrollView` and exposes a separate synthetic `AXButton`, leaving the
    /// backing `NSView` outside the accessibility tree. Popping an `NSMenu` directly in
    /// that hidden view orphans its `AXMenu` from VoiceOver and XCUITest (`app.menuItems`).
    /// Converting `origin` to `window.contentView` keeps the exact screen position,
    /// window appearance, and layout direction while attaching `AXMenu` to an accessible
    /// top-level window container.
    static func presentationTarget(for anchorView: NSView, origin: NSPoint) -> (view: NSView, origin: NSPoint) {
        if let contentView = anchorView.window?.contentView, contentView !== anchorView {
            return (contentView, anchorView.convert(origin, to: contentView))
        }
        return (anchorView, origin)
    }

    /// Resolves the live `NSView` for a trigger button, working both for
    /// in-page views (with an anchor subview) and for `ToolbarItem` buttons
    /// extracted by SwiftUI into AppKit's `NSToolbar`.
    static func resolveAnchorView(anchorView: NSView?, identifier: String?) -> NSView? {
        if let anchorView, anchorView.window != nil, !anchorView.bounds.isEmpty {
            if let enclosing = enclosingButton(of: anchorView, matchingIdentifier: identifier) {
                return enclosing
            }
            return anchorView
        }

        let windows = candidateWindows()
        if let identifier, !identifier.isEmpty {
            for window in windows {
                if let found = findView(identifier: identifier, in: window) {
                    return found
                }
            }
        }

        if let event = NSApp.currentEvent,
           let window = event.window,
           let frameView = window.contentView?.superview {
            let point = frameView.convert(event.locationInWindow, from: nil)
            if let hit = frameView.hitTest(point) {
                return enclosingButton(of: hit, matchingIdentifier: identifier) ?? hit
            }
        }
        return nil
    }

    /// Searches a window's toolbar items and frame hierarchy for a visible view
    /// matching `identifier`.
    static func findView(identifier: String, in window: NSWindow) -> NSView? {
        if let items = window.toolbar?.items {
            for item in items {
                if let view = item.view,
                   let match = findDescendant(identifier: identifier, in: view) {
                    return enclosingButton(of: match, matchingIdentifier: identifier) ?? match
                }
            }
        }
        if let frameView = window.contentView?.superview,
           let match = findDescendant(identifier: identifier, in: frameView) {
            return enclosingButton(of: match, matchingIdentifier: identifier) ?? match
        }
        return nil
    }

    private static func candidateWindows() -> [NSWindow] {
        var result: [NSWindow] = []
        func appendUnique(_ window: NSWindow?) {
            guard let window, !result.contains(where: { $0 === window }) else { return }
            result.append(window)
        }
        appendUnique(NSApp.currentEvent?.window)
        appendUnique(NSApp.keyWindow)
        appendUnique(NSApp.mainWindow)
        for window in NSApp.windows where window.isVisible {
            appendUnique(window)
        }
        return result
    }

    private static func findDescendant(identifier: String, in root: NSView) -> NSView? {
        guard !root.isHidden else { return nil }
        if matches(view: root, identifier: identifier) {
            return root
        }
        for subview in root.subviews {
            if let match = findDescendant(identifier: identifier, in: subview) {
                return match
            }
        }
        return nil
    }

    private static func matches(view: NSView, identifier: String) -> Bool {
        if view.accessibilityIdentifier() == identifier { return true }
        if view.identifier?.rawValue == identifier { return true }
        return false
    }

    private static func enclosingButton(of view: NSView, matchingIdentifier identifier: String?) -> NSView? {
        var current: NSView? = view
        var matchedButton: NSView?
        while let candidate = current {
            if candidate is NSButton {
                if let identifier, matches(view: candidate, identifier: identifier) {
                    return candidate
                }
                if matchedButton == nil {
                    matchedButton = candidate
                }
            }
            current = candidate.superview
        }
        return matchedButton
    }
}

/// Weak holder for an in-page trigger button's backing `NSView`.
final class TrailingMenuAnchorHolder {
    weak var view: NSView?
}

private struct TrailingMenuAnchorView: NSViewRepresentable {
    let holder: TrailingMenuAnchorHolder

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        holder.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        holder.view = nsView
    }
}

/// A SwiftUI trigger button that presents a native macOS `NSMenu` aligned to
/// the button's trailing edge (expanding inward) or clamped within the window.
struct TrailingMenuButton<Label: View>: View {
    let identifier: String?
    let accessibilityLabel: String?
    let help: String?
    let alignment: TrailingMenuAlignment
    let style: TrailingMenuStyle
    let items: () -> [TrailingMenuItem]
    @ViewBuilder let label: () -> Label

    @State private var anchor = TrailingMenuAnchorHolder()

    init(
        identifier: String? = nil,
        accessibilityLabel: String? = nil,
        help: String? = nil,
        alignment: TrailingMenuAlignment = .trailing,
        style: TrailingMenuStyle = .borderless,
        @TrailingMenuBuilder items: @escaping () -> [TrailingMenuItem],
        @ViewBuilder label: @escaping () -> Label
    ) {
        self.identifier = identifier
        self.accessibilityLabel = accessibilityLabel
        self.help = help
        self.alignment = alignment
        self.style = style
        self.items = items
        self.label = label
    }

    var body: some View {
        styledButton
            .modifier(OptionalHelp(help: help))
            .modifier(OptionalAccessibilityLabel(label: accessibilityLabel))
            .modifier(OptionalAccessibilityIdentifier(identifier: identifier))
    }

    @ViewBuilder
    private var styledButton: some View {
        switch style {
        case .toolbar:
            // Pure SwiftUI Button inside ToolbarItem preserves native macOS
            // Liquid Glass / toolbar pill styling; anchor is resolved from the
            // live toolbar NSButton at click time.
            Button(action: presentMenu) {
                label()
            }
        case .borderless:
            Button(action: presentMenu) {
                label()
                    .background(TrailingMenuAnchorView(holder: anchor))
            }
            .buttonStyle(.borderless)
            .fixedSize()
        case .plain:
            Button(action: presentMenu) {
                label()
                    .background(TrailingMenuAnchorView(holder: anchor))
            }
            .buttonStyle(.plain)
            .fixedSize()
        }
    }

    private func presentMenu() {
        TrailingMenuPresenter.popUp(
            items: items(),
            anchorView: anchor.view,
            identifier: identifier,
            alignment: alignment
        )
    }
}

private struct OptionalHelp: ViewModifier {
    let help: String?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let help {
            content.help(help)
        } else {
            content
        }
    }
}

private struct OptionalAccessibilityLabel: ViewModifier {
    let label: String?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let label {
            content.accessibilityLabel(label)
        } else {
            content
        }
    }
}

private struct OptionalAccessibilityIdentifier: ViewModifier {
    let identifier: String?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let identifier {
            content.accessibilityIdentifier(identifier)
        } else {
            content
        }
    }
}
