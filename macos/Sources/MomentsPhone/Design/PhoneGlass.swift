import SwiftUI
import UIKit

/// Glass is only for what floats over the content: buttons, the tab bar,
/// small labels, the panel over a photo (approved iPhone mock-up, 12-03).
/// The content itself stays paper. All of it is the system's Liquid Glass,
/// so pressing, merging and Reduce Transparency behave as the system does.
enum PhoneGlass {
    /// Glass over paper: ink words and icons.
    case regular
    /// The one main action of a screen ("Done"): glass tinted with the
    /// accent, white words.
    case prominent
    /// Glass straight on a photo: clearer, a little darker, white words.
    case onPhoto

    var foreground: Color {
        switch self {
        case .regular: Paper.ink
        case .prominent, .onPhoto: .white
        }
    }

    func glass(interactive: Bool) -> Glass {
        let base: Glass
        switch self {
        case .regular: base = .regular
        case .prominent: base = .regular.tint(Self.accentFill)
        case .onPhoto: base = .clear.tint(Paper.shadow.opacity(0.30))
        }
        return interactive ? base.interactive() : base
    }

    /// The accent glass under white words: the day terracotta in both
    /// appearances. The approved mock-up keeps it at night (`.night
    /// .glass.acc`) instead of the lighter night accent, which white words
    /// would not stand out on.
    static var accentFill: Color {
        Color(uiColor: UIColor(Paper.accent).resolvedColor(with: UITraitCollection(userInterfaceStyle: .light)))
    }
}

/// A glass button floating over a page or a photo: round with only an icon
/// (back, the heart), or a capsule with an icon and words ("Filter",
/// "Done"). The title is always given: it is what VoiceOver reads when only
/// the icon shows. Like `Button`, a literal title is a key of the String
/// Catalog and is translated.
struct PhoneGlassButton: View {
    let title: Text
    var symbol: String?
    var glass: PhoneGlass = .regular
    /// Shows the icon alone in a round button; the title is still read out.
    var iconOnly: Bool = false
    /// Fills available horizontal width instead of sizing tightly to the label.
    var fillsWidth: Bool = false
    /// Disabled buttons pass `false` or `.disabled(true)` so Liquid Glass
    /// stops showing press glow.
    var isInteractiveGlass: Bool = true
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    init(_ titleKey: LocalizedStringKey, symbol: String? = nil, glass: PhoneGlass = .regular, iconOnly: Bool = false, fillsWidth: Bool = false, isInteractiveGlass: Bool = true, action: @escaping () -> Void) {
        self.init(title: Text(titleKey), symbol: symbol, glass: glass, iconOnly: iconOnly, fillsWidth: fillsWidth, isInteractiveGlass: isInteractiveGlass, action: action)
    }

    @_disfavoredOverload
    init<S: StringProtocol>(_ title: S, symbol: String? = nil, glass: PhoneGlass = .regular, iconOnly: Bool = false, fillsWidth: Bool = false, isInteractiveGlass: Bool = true, action: @escaping () -> Void) {
        self.init(title: Text(title), symbol: symbol, glass: glass, iconOnly: iconOnly, fillsWidth: fillsWidth, isInteractiveGlass: isInteractiveGlass, action: action)
    }

    private init(title: Text, symbol: String?, glass: PhoneGlass, iconOnly: Bool, fillsWidth: Bool, isInteractiveGlass: Bool, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.glass = glass
        self.iconOnly = iconOnly && symbol != nil
        self.fillsWidth = fillsWidth && !self.iconOnly
        self.isInteractiveGlass = isInteractiveGlass
        self.action = action
    }

    var body: some View {
        let interactive: Bool = isEnabled && isInteractiveGlass
        let button = Button(action: action) {
            HStack(spacing: 6) {
                if let symbol {
                    if iconOnly {
                        Image(systemName: symbol)
                            .imageScale(.large)
                            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                            .accessibilityHidden(true)
                    } else {
                        Image(systemName: symbol)
                            .imageScale(.large)
                            .accessibilityHidden(true)
                    }
                }
                if !iconOnly {
                    // Two lines at the largest text sizes rather than cut off.
                    title
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.subheadline.weight(iconOnly ? .semibold : .medium))
            .foregroundStyle(glass.foreground)
            .frame(
                minWidth: iconOnly ? 28 : nil,
                maxWidth: fillsWidth ? .infinity : nil,
                minHeight: 28
            )
        }
        .buttonBorderShape(iconOnly ? .circle : .capsule)
        .accessibilityLabel(title)

        switch glass {
        case .regular:
            button
                .buttonStyle(.glass(.regular.interactive(interactive)))
        case .prominent:
            button
                .buttonStyle(.glassProminent)
                .tint(PhoneGlass.accentFill)
        case .onPhoto:
            button
                .buttonStyle(.glass(PhoneGlass.onPhoto.glass(interactive: interactive)))
        }
    }
}

/// A button that answers the page ("Open Settings", "Allow All Photos",
/// "Not the same person"): the one main answer is accent glass with white
/// words, a second answer is plain accent words beside it. Large fills the
/// width (52 points high), at the foot of a page or sheet; small sits in a
/// notice or a card (44 high). Floating controls over the page are
/// `PhoneGlassButton` instead. Like `Button`, a literal title is a key of
/// the String Catalog.
struct PhoneActionButton: View {
    enum Kind {
        /// The main answer: accent glass, white words.
        case prominent
        /// A second answer: accent words, no glass.
        case plain
    }

    enum Size {
        /// Fills the width, 52 points high.
        case large
        /// As wide as its words, 44 points high.
        case small
    }

    let title: Text
    var kind: Kind = .prominent
    var size: Size = .large
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(_ titleKey: LocalizedStringKey, kind: Kind = .prominent, size: Size = .large, action: @escaping () -> Void) {
        self.init(title: Text(titleKey), kind: kind, size: size, action: action)
    }

    @_disfavoredOverload
    init<S: StringProtocol>(_ title: S, kind: Kind = .prominent, size: Size = .large, action: @escaping () -> Void) {
        self.init(title: Text(title), kind: kind, size: size, action: action)
    }

    private init(title: Text, kind: Kind, size: Size, action: @escaping () -> Void) {
        self.title = title
        self.kind = kind
        self.size = size
        self.action = action
    }

    var body: some View {
        let large: Bool = size == .large
        if kind == .prominent {
            Button(action: action) {
                title
                    .font(large ? Font.callout.weight(.semibold) : Font.subheadline.weight(.semibold))
                    .foregroundStyle(Color.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: large ? .infinity : nil, minHeight: large ? 36 : 28)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .tint(PhoneGlass.accentFill)
        } else {
            Button(action: action) {
                title
                    .font(large ? Font.callout.weight(.semibold) : Font.subheadline.weight(.semibold))
                    .foregroundStyle(Paper.accent)
                    // Accessibility text sizes take the lines they need: "In
                    // Einstellungen erlauben" was cut off at two.
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, large ? 20 : 18)
                    .padding(.vertical, 6)
                    .frame(maxWidth: large ? .infinity : nil, minHeight: large ? 52 : PhoneMetrics.control)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .opacity(isEnabled ? 1 : 0.45)
        }
    }
}

/// A small glass label: a chapter's name on a photo, "Shared" on a card,
/// "23 not written yet". It can lead with faces (`PhoneAvatar`). Like
/// `Text`, a literal title is a key of the String Catalog.
struct PhoneGlassChip<Leading: View>: View {
    enum Size {
        /// On a photo or over the page: 32 points high.
        case regular
        /// On a card: 26 points high.
        case small
    }

    let title: Text
    var symbol: String?
    var glass: PhoneGlass = .regular
    var size: Size = .regular
    var isInteractive: Bool = false
    @ViewBuilder var leading: Leading

    init(_ titleKey: LocalizedStringKey, symbol: String? = nil, glass: PhoneGlass = .regular, size: Size = .regular, isInteractive: Bool = false, @ViewBuilder leading: () -> Leading) {
        self.init(title: Text(titleKey), symbol: symbol, glass: glass, size: size, isInteractive: isInteractive, leading: leading())
    }

    @_disfavoredOverload
    init<S: StringProtocol>(_ title: S, symbol: String? = nil, glass: PhoneGlass = .regular, size: Size = .regular, isInteractive: Bool = false, @ViewBuilder leading: () -> Leading) {
        self.init(title: Text(title), symbol: symbol, glass: glass, size: size, isInteractive: isInteractive, leading: leading())
    }

    private init(title: Text, symbol: String?, glass: PhoneGlass, size: Size, isInteractive: Bool, leading: Leading) {
        self.title = title
        self.symbol = symbol
        self.glass = glass
        self.size = size
        self.isInteractive = isInteractive
        self.leading = leading
    }

    var body: some View {
        HStack(spacing: 5) {
            leading
            if let symbol {
                Image(systemName: symbol)
                    .accessibilityHidden(true)
            }
            // A label stays on one line; at the largest text sizes it
            // shrinks a little before it is cut off.
            title
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .font(size == .regular ? Font.footnote.weight(.medium) : Font.caption2.weight(.medium))
        .foregroundStyle(glass.foreground)
        .padding(.horizontal, size == .regular ? 12 : 10)
        .frame(minHeight: size == .regular ? PhoneMetrics.chip : PhoneMetrics.smallChip)
        .glassEffect(glass.glass(interactive: isInteractive), in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

extension PhoneGlassChip where Leading == EmptyView {
    init(_ titleKey: LocalizedStringKey, symbol: String? = nil, glass: PhoneGlass = .regular, size: Size = .regular, isInteractive: Bool = false) {
        self.init(titleKey, symbol: symbol, glass: glass, size: size, isInteractive: isInteractive, leading: { EmptyView() })
    }

    @_disfavoredOverload
    init<S: StringProtocol>(_ title: S, symbol: String? = nil, glass: PhoneGlass = .regular, size: Size = .regular, isInteractive: Bool = false) {
        self.init(title, symbol: symbol, glass: glass, size: size, isInteractive: isInteractive, leading: { EmptyView() })
    }
}

extension View {
    /// The glass panel over a full-screen photo (writing a memory, reading
    /// one): rounded 34, its words on glass. `solid` frosts it more, for
    /// reading long text over a busy photo.
    func phoneGlassPanel(solid: Bool = false) -> some View {
        let glass: Glass = solid ? .regular.tint(Paper.raised.opacity(0.75)) : .regular
        return self
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(glass, in: RoundedRectangle(cornerRadius: PhoneRadius.panel, style: .continuous))
    }

    /// The app's tab bar: the system's glass bar, the selected tab in the
    /// accent, shrinking out of the way while a page scrolls down and back
    /// when it scrolls up (iOS 26's own behaviour; the mock-up's "the tab
    /// bar tucks away while you read"). With VoiceOver or Switch Control it
    /// stays open (`PhoneTabBarShrinking`).
    func phoneTabBar() -> some View {
        modifier(PhoneTabBarModifier())
    }
}

/// When the tab bar may shrink into its one small button.
///
/// On a real iPhone the accessibility tree had no button for the shrunken
/// bar, so someone who moves from element to element could lose the tabs.
/// For them the bar stays open.
enum PhoneTabBarShrinking {
    #if DEBUG
    /// XCTest cannot turn VoiceOver on, so UI tests pass this instead.
    static let voiceOverArgument = "-MomentsPhoneUITestVoiceOver"
    #endif

    static func shrinks(
        voiceOver: Bool, switchControl: Bool,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> Bool {
        #if DEBUG
        if arguments.contains(voiceOverArgument) { return false }
        #endif
        return !voiceOver && !switchControl
    }
}

private struct PhoneTabBarModifier: ViewModifier {
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver: Bool
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl: Bool

    func body(content: Content) -> some View {
        let shrinks: Bool = PhoneTabBarShrinking.shrinks(voiceOver: voiceOver, switchControl: switchControl)
        content
            .tabBarMinimizeBehavior(shrinks ? .onScrollDown : .never)
            .tint(Paper.accent)
    }
}
