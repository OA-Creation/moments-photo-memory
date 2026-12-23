import MomentsCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// The B1 warm-paper palette, shared by every screen and sheet.
///
/// Layers are told apart by tone, not by lines: each surface differs from the
/// one it sits on by only 1-3% lightness. Nothing you see is pure black
/// (only the night shadow is, as in the mock-up); separators are ink at a
/// few percent, used only where a tone change can't do the job.
///
/// Every colour comes in a pair: its light value, and its value for the
/// iPhone app's dark appearance ("paper at night", from the approved iPhone
/// mock-up). The Mac app is locked to light and always gets the light value,
/// whatever its environment says; the iPhone follows the system appearance.
enum Paper {
    /// Window content, the base layer.
    static let canvas = pair(light: Color(red: 0.984, green: 0.945, blue: 0.918), dark: Color(red: 0.122, green: 0.102, blue: 0.090))
    static let content = canvas
    /// The sidebar: one step darker than the canvas. (Mac only: the iPhone
    /// has no sidebar, so its dark value is simply the canvas.)
    static let sidebar = pair(light: Color(red: 0.969, green: 0.906, blue: 0.863), dark: Color(red: 0.122, green: 0.102, blue: 0.090))
    /// Cards, panels and focused fields: ~1.5% lighter than the canvas.
    static let raised = pair(light: Color(red: 0.993, green: 0.973, blue: 0.957), dark: Color(red: 0.165, green: 0.137, blue: 0.125))
    /// Resting fields, chips and grouped rows: ~2.5% darker than the canvas.
    static let well = pair(light: Color(red: 0.961, green: 0.918, blue: 0.886), dark: Color(red: 0.204, green: 0.173, blue: 0.157))
    /// A well under the pointer or pressed. (Not in the iPhone mock-up: its
    /// dark value keeps the light pair's step away from the canvas.)
    static let wellHover = pair(light: Color(red: 0.945, green: 0.898, blue: 0.863), dark: Color(red: 0.220, green: 0.192, blue: 0.180))

    static let ink = pair(light: Color(red: 0.227, green: 0.165, blue: 0.141), dark: Color(red: 0.941, green: 0.898, blue: 0.855))
    static let muted = pair(light: Color(red: 0.478, green: 0.365, blue: 0.314), dark: Color(red: 0.690, green: 0.604, blue: 0.549))
    static let accent = pair(light: Color(red: 0.690, green: 0.290, blue: 0.184), dark: Color(red: 0.886, green: 0.502, blue: 0.373))
    /// Hairline separator for the rare place a tone change is not enough.
    static let line = pair(light: Color(red: 0.937, green: 0.855, blue: 0.796), dark: Color(red: 0.239, green: 0.200, blue: 0.176))
    /// The ruled note line under a photo.
    static let rule = pair(light: Color(red: 0.902, green: 0.804, blue: 0.741), dark: Color(red: 0.294, green: 0.247, blue: 0.220))
    /// Shadow colour: warm ink, never black, in the light. At night the
    /// mock-up's shadows are black, at a higher opacity (see the iPhone's
    /// `phoneCard`).
    static let shadow = pair(light: Color(red: 0.227, green: 0.165, blue: 0.141), dark: Color(red: 0.000, green: 0.000, blue: 0.000))

    /// Done, joined, up to date: sage. The one colour for success.
    static let positive = pair(light: Color(red: 0.365, green: 0.478, blue: 0.310), dark: Color(red: 0.639, green: 0.745, blue: 0.573))
    /// The partner's colour on avatars: a muted plum beside the terracotta.
    static let partner = pair(light: Color(red: 0.541, green: 0.353, blue: 0.549), dark: Color(red: 0.780, green: 0.608, blue: 0.788))
    /// The white border of a printed photo, the only near-white surface.
    static let printPaper = pair(light: Color(red: 0.998, green: 0.996, blue: 0.992), dark: Color(red: 0.902, green: 0.859, blue: 0.812))

    /// Warm-night values ("paper at night", from `docs/design/ui.md`),
    /// exposed explicitly for Mac surfaces with a lights-off toggle while the
    /// rest of the Mac app stays on light warm paper.
    enum Night {
        static let canvas = Color(red: 0.122, green: 0.102, blue: 0.090)
        static let raised = Color(red: 0.165, green: 0.137, blue: 0.125)
        static let well = Color(red: 0.204, green: 0.173, blue: 0.157)
        static let ink = Color(red: 0.941, green: 0.898, blue: 0.855)
        static let muted = Color(red: 0.690, green: 0.604, blue: 0.549)
        static let accent = Color(red: 0.886, green: 0.502, blue: 0.373)
        static let shadow = Color(red: 0.000, green: 0.000, blue: 0.000)
        static let positive = Color(red: 0.639, green: 0.745, blue: 0.573)
        static let partner = Color(red: 0.780, green: 0.608, blue: 0.788)
        static let printPaper = Color(red: 0.902, green: 0.859, blue: 0.812)
    }

    /// One of the colours above for drawing with Core Graphics (a PDF, a
    /// postcard), so drawn pages use the same tones as the screen. Drawn
    /// pages are paper: always the light value.
    static func cgColor(_ color: Color, opacity: Double = 1) -> CGColor {
        var environment = EnvironmentValues()
        environment.colorScheme = .light
        return color.opacity(opacity).resolve(in: environment).cgColor
    }

    /// A colour of the palette in both appearances. On the Mac it is the
    /// light value itself, so nothing there can turn dark (not a dark
    /// environment such as the chapter cover's glass badge, nor a dark Mac).
    private static func pair(light: Color, dark: Color) -> Color {
        #if os(iOS)
        Color(uiColor: UIColor { (traits: UITraitCollection) -> UIColor in
            UIColor(traits.userInterfaceStyle == .dark ? dark : light)
        })
        #else
        light
        #endif
    }
}

// MARK: - Type

/// The serif titles. Everything else is the system's text styles, which
/// follow the system text size: `.body` (controls, body text), `.callout`
/// (explanations), `.caption` (dates, counts, small print; numbers with
/// `.monospacedDigit()`) and `.headline` (a small sans heading in a panel or
/// popover). Serif is for titles and for what people wrote.
///
/// Each tier names its Mac size and its iPhone text style. On the iPhone
/// every tier is a text style, so it grows and shrinks with the system text
/// size (Settings › Display & Brightness › Text Size); its sizes and weights
/// are the approved iPhone mock-up's at the default size.
enum PaperType {
    /// Once on a page: the welcome, a first-launch greeting. On the iPhone
    /// also a page's large title and a chapter's name on its cover.
    static let hero = platform(mac: Font.system(size: 30, weight: .medium, design: .serif), phone: Font.system(.largeTitle, design: .serif, weight: .semibold))
    /// Card, sheet, section and day titles; a name or place heading the Library.
    static let title = platform(mac: Font.system(size: 21, weight: .medium, design: .serif), phone: Font.system(.title3, design: .serif, weight: .semibold))
    /// A small heading inside a page or panel ("Around this trip").
    static let heading = platform(mac: Font.system(size: 17, weight: .medium, design: .serif), phone: Font.system(.headline, design: .serif))
    /// The day, large, on an anniversary card. Nothing else.
    static let numeral = platform(mac: Font.system(size: 44, weight: .medium, design: .serif), phone: Font.system(.largeTitle, design: .serif, weight: .medium))
    /// What someone wrote under a photo.
    static let memory = platform(mac: Font.system(.body, design: .serif), phone: Font.system(.body, design: .serif))
    /// Comments, and a memory quoted small on a card.
    static let comment = platform(mac: Font.system(.callout, design: .serif), phone: Font.system(.subheadline, design: .serif))

    /// The tier on this platform. The Mac's sizes are fixed points; the
    /// iPhone's are text styles.
    private static func platform(mac: Font, phone: Font) -> Font {
        #if os(iOS)
        phone
        #else
        mac
        #endif
    }
}

// MARK: - Corners

/// The six corner radii, always drawn as continuous curves
/// (`RoundedRectangle(cornerRadius:style: .continuous)`); round things use
/// `Capsule` or `Circle`.
enum PaperRadius {
    /// Small marks: a badge, a colour dot's frame, a tiny preview.
    static let mark: CGFloat = 4
    /// Photos and thumbnails in a grid or row.
    static let photo: CGFloat = 6
    /// Fields, buttons and other controls; small tiles.
    static let control: CGFloat = 8
    /// A group of rows set into the surface; a heading bar.
    static let group: CGFloat = 10
    /// Cards and banners.
    static let card: CGFloat = 12
    /// Panels floating over the map.
    static let panel: CGFloat = 14
}

typealias LibraryPalette = Paper

// MARK: - Motion

/// Motion uses the app's eight tempos (`MotionStep` in MomentsCore, shared
/// with the iPhone app), at their Mac durations. Photos, text and cards settle
/// without overshoot; only something thrown, the success checkmark and glass
/// bounce. Pass animations through `Motion.animation(_:reduceMotion:)` so
/// Reduce Motion turns them off.
enum Motion {
    /// Field focus, button tint.
    static let press = Animation.tempo(.press)
    /// Toggles, ticks, notices sliding in and out, small label changes.
    static let quick = Animation.tempo(.quick)
    /// Panels, closing a gap, expand and collapse, paging.
    static let move = Animation.tempo(.move)
    /// A photo zooming open, a chapter opening.
    static let open = Animation.tempo(.open)
    /// Closing what `open` opened.
    static let close = Animation.tempo(.close)
    /// What a drag lets go of.
    static let toss = Animation.tempo(.toss)
    /// Success feedback such as a checkmark: the one visible bounce.
    static let pop = Animation.tempo(.pop)
    /// Focus, hover and tone changes, and changes to many things at once.
    static let settle = Animation.easeOut(duration: MotionTiming.settle)
    static let fadeIn = Animation.easeOut(duration: MotionTiming.fadeIn)
    static let fadeOut = Animation.easeOut(duration: MotionTiming.fadeOut)
    /// Quiet waiting breath (unloaded tile, AI organizing sparkle).
    static let breath = Animation.easeOut(duration: MotionTiming.breath)
    /// How long a transient confirmation stays before it hides itself.
    static let confirmationLifetime: Duration = .seconds(MotionTiming.confirmationLifetime)

    static func animation(_ animation: Animation, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : animation
    }
}

extension Animation {
    /// One of the shared tempos at this platform's duration; the system's own
    /// spring where the platform uses the system's (glass on the Mac).
    static func tempo(_ step: MotionStep) -> Animation {
        guard let tempo = step.tempo(on: MotionPlatform.current) else { return .default }
        return .spring(duration: tempo.duration, bounce: tempo.bounce)
    }
}

// MARK: - Entrances and waiting

extension View {
    /// Comes in after the lead of a transition: the follower at `index`
    /// fades in and rises a few points, `MotionTiming.staggerStep` after the
    /// one before, starting `after` seconds in. Inactive, it is simply there.
    func entrance(_ index: Int, after base: Double = 0.08, active: Bool = true) -> some View {
        modifier(StaggeredEntrance(delay: base + MotionTiming.staggerDelay(index), active: active))
    }
}

private struct StaggeredEntrance: ViewModifier {
    let delay: Double
    let active: Bool
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let hidden: Bool = active && !shown
        content
            .opacity(hidden ? 0 : 1)
            .offset(y: hidden && !reduceMotion ? MotionTiming.entryOffset : 0)
            .onAppear {
                guard active, !shown else { return }
                let animation: Animation = reduceMotion ? Motion.fadeIn : Motion.fadeIn.delay(delay)
                withAnimation(animation) { shown = true }
            }
    }
}

extension View {
    /// A count that rolls smoothly to its new digits without shifting width.
    /// Under Reduce Motion, digits stay monospaced and switch in place.
    func rollingDigits<V: BinaryInteger>(_ value: V) -> some View {
        modifier(RollingDigitsModifier(value: value))
    }
}

struct RollingDigitsModifier<V: BinaryInteger>: ViewModifier {
    let value: V
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func usesNumericTransition(reduceMotion: Bool) -> Bool {
        !reduceMotion
    }

    func body(content: Content) -> some View {
        content
            .monospacedDigit()
            .contentTransition(Self.usesNumericTransition(reduceMotion: reduceMotion) ? .numericText(value: Double(value)) : .identity)
            .animation(Motion.animation(Motion.quick, reduceMotion: reduceMotion), value: value)
    }
}

/// Something is being waited for. Nothing shows for the first 0.4 seconds;
/// then a small round base with the spinner exactly in its middle; after two
/// seconds the base widens into a line saying what is awaited, when there is
/// one to say.
struct WaitingIndicator: View {
    var explanation: String? = nil
    @State private var stage = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let explains: Bool = stage >= 2 && explanation != nil
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            if explains, let explanation {
                Text(explanation)
                    .font(.callout)
                    .foregroundStyle(Paper.ink)
                    .lineLimit(1)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, explains ? 14 : 0)
        .frame(minWidth: 34, minHeight: 34)
        .modifier(WaitingBase())
        .opacity(stage >= 1 ? 1 : 0)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(explanation ?? String(localized: "Loading"))
        .accessibilityIdentifier("waiting")
        .task {
            try? await Task.sleep(for: .seconds(MotionTiming.waitIndicatorDelay))
            guard !Task.isCancelled else { return }
            withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) { stage = 1 }
            try? await Task.sleep(for: .seconds(MotionTiming.waitExplanationDelay - MotionTiming.waitIndicatorDelay))
            guard !Task.isCancelled else { return }
            withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) { stage = 2 }
        }
    }
}

/// The small round base under the spinner: frosted with a soft shadow on
/// the Mac, the system's glass on the iPhone (the approved motion design:
/// "a small round glass base, the spinner exactly in its middle").
private struct WaitingBase: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        content.glassEffect(.regular, in: Capsule())
        #else
        content
            .background(.regularMaterial, in: Capsule())
            .shadow(color: Paper.shadow.opacity(0.10), radius: 6, y: 2)
        #endif
    }
}

// MARK: - Fields and focus

extension View {
    /// The soft focus treatment: instead of a bright outline the edge and a
    /// faint halo around the field both deepen, like the field settling in.
    /// When `invalid` is true, the edge turns to the accent colour instead
    /// of shaking the field.
    func paperFocusRing(_ focused: Bool, invalid: Bool = false, cornerRadius: CGFloat = PaperRadius.control) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let borderColor: Color = invalid
            ? Paper.accent.opacity(focused ? 0.85 : 0.65)
            : Paper.ink.opacity(focused ? 0.20 : 0.06)
        return self
            .overlay(shape.strokeBorder(borderColor, lineWidth: invalid ? 1.5 : 1))
            .background(
                shape
                    .stroke(Paper.accent.opacity(focused ? 0.13 : (invalid ? 0.08 : 0)), lineWidth: 6)
                    .blur(radius: 1)
            )
            .shadow(color: Paper.shadow.opacity(focused ? 0.10 : 0.03), radius: focused ? 3 : 1, y: 1)
    }
}

/// Text field on a well, lifting to the raised tone with the soft focus ring
/// when it has focus. Pass `invalid: true` when the input has an error so
/// the border turns to the accent colour. The system's blue focus outline is
/// turned off.
struct PaperFieldStyle: TextFieldStyle {
    var invalid = false
    /// The least height of the whole field; nil leaves it to the text.
    var minHeight: CGFloat?

    func _body(configuration: TextField<_Label>) -> some View {
        PaperField(content: configuration, invalid: invalid, minHeight: minHeight)
    }
}

private struct PaperField<Content: View>: View {
    let content: Content
    let invalid: Bool
    let minHeight: CGFloat?
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        content
            .textFieldStyle(.plain)
            .focused($focused)
            .foregroundStyle(Paper.ink)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .frame(minHeight: minHeight)
            .background(
                RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous)
                    .fill(focused ? Paper.raised : Paper.well)
            )
            .paperFocusRing(focused, invalid: invalid)
            .focusEffectDisabled()
            .animation(Motion.animation(Motion.settle, reduceMotion: reduceMotion), value: focused)
            .animation(Motion.settle, value: invalid)
    }
}

extension TextFieldStyle where Self == PaperFieldStyle {
    static var paper: PaperFieldStyle { PaperFieldStyle() }
    static func paper(invalid: Bool) -> PaperFieldStyle { PaperFieldStyle(invalid: invalid) }
    static func paper(minHeight: CGFloat?) -> PaperFieldStyle { PaperFieldStyle(minHeight: minHeight) }
}

// MARK: - Surfaces

extension View {
    /// A chip or pill resting on a well; no outline.
    func paperChip(selected: Bool = false) -> some View {
        self
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(selected ? Paper.accent.opacity(0.10) : Paper.well, in: Capsule())
    }

    /// A card one step lighter than what it sits on, lifted by a soft warm
    /// shadow instead of a border.
    func paperCard(cornerRadius: CGFloat = PaperRadius.card, padding: CGFloat = 14, selected: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return self
            .padding(padding)
            .background(selected ? Paper.accent.opacity(0.07) : Paper.raised, in: shape)
            .overlay(shape.strokeBorder(Paper.accent.opacity(selected ? 0.28 : 0), lineWidth: 1))
            .shadow(color: Paper.shadow.opacity(0.05), radius: 1, y: 1)
            .shadow(color: Paper.shadow.opacity(0.04), radius: 8, y: 3)
    }

    /// A floating panel over a map: raised and opaque, with a two-layer
    /// warm shadow.
    func paperFloatingPanel(cornerRadius: CGFloat = PaperRadius.panel) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return self
            .background(Paper.raised, in: shape)
            .shadow(color: Paper.shadow.opacity(0.10), radius: 1.5, y: 1)
            .shadow(color: Paper.shadow.opacity(0.14), radius: 14, y: 6)
    }

    /// A group of rows set into the surface, a little darker than around it.
    func paperWell(cornerRadius: CGFloat = PaperRadius.group, padding: CGFloat = 10) -> some View {
        self
            .padding(padding)
            .background(Paper.well.opacity(0.75), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

// MARK: - Metrics

enum PaperMetrics {
    /// Leading and trailing inset of every list screen.
    static let screenInset: CGFloat = 34
    /// Space between the title bar and a screen's first row.
    static let screenTopInset: CGFloat = 16
    /// Sheets: the same inset on every side and between header, body and footer.
    static let sheetInset: CGFloat = 24
    /// Spacing and padding above 8 points take one of these steps; at 8 and
    /// below any whole or half point is fine for fitting small things.
    static let steps: [CGFloat] = [10, 12, 14, 16, 20, 24, 32, 40, 48]
}

// MARK: - Sheets

/// The shell for every sheet: a serif title with an optional line under it,
/// the body, and a footer of buttons set on a slightly darker band. Keeps
/// every sheet's edges, title and buttons in the same places.
struct PaperSheet<Content: View, Footer: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder var content: Content
    @ViewBuilder var footer: Footer

    init(_ title: String, subtitle: String? = nil, @ViewBuilder content: () -> Content, @ViewBuilder footer: () -> Footer) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
        self.footer = footer()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(PaperType.title)
                    .foregroundStyle(Paper.ink)
                if let subtitle {
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(Paper.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, PaperMetrics.sheetInset)
            .padding(.top, PaperMetrics.sheetInset)
            .padding(.bottom, 16)

            content
                .padding(.horizontal, PaperMetrics.sheetInset)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            HStack(spacing: 10) {
                Spacer(minLength: 0)
                footer
            }
            .controlSize(.large)
            .padding(.horizontal, PaperMetrics.sheetInset)
            .padding(.vertical, 14)
            .background(Paper.well.opacity(0.6))
        }
        .background(Paper.canvas)
        .foregroundStyle(Paper.ink)
        .tint(Paper.accent)
    }
}

/// A label in a sheet's form column. Labels sit right-aligned against the
/// controls, on the controls' first text baseline (use inside a `Grid`).
struct PaperFormLabel: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .foregroundStyle(Paper.muted)
            .lineLimit(1)
            .fixedSize()
            .gridColumnAlignment(.trailing)
    }
}

// MARK: - Inline icons

extension View {
    /// An SF Symbol beside text in a centre-aligned row: its centre is nudged
    /// down an eighth of the text height so it lines up with the letters
    /// instead of floating above them. (In first-baseline rows symbols already
    /// sit on the baseline and need no nudge.)
    func inlineIcon() -> some View {
        modifier(InlineIconOffset())
    }
}

private struct InlineIconOffset: ViewModifier {
    @ScaledMetric(relativeTo: .body) private var textHeight: CGFloat = 13

    func body(content: Content) -> some View {
        content.alignmentGuide(VerticalAlignment.center) { dimensions in
            dimensions[VerticalAlignment.center] - textHeight / 8
        }
    }
}

// MARK: - Transient confirmation

/// Posts a VoiceOver announcement for a transient confirmation or notice.
enum PaperAnnouncement {
    /// Overridable in unit tests so announcements can be verified without VoiceOver running.
    @MainActor
    static var sink: ((String) -> Void)?

    @MainActor
    static func post(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let sink {
            sink(trimmed)
        }
        AccessibilityNotification.Announcement(trimmed).post()
    }
}

/// A small sage-green checkmark that pops in with a slight bounce, announces
/// itself to VoiceOver, and hides itself after 2.5 seconds. Increment `trigger`
/// to show it.
struct TransientCheckmark: View {
    static let color: Color = Paper.positive

    static func announcementText(for label: String?) -> String {
        label ?? String(localized: "Saved")
    }

    let trigger: Int
    var label: String? = nil
    @State private var visible = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "checkmark.circle.fill")
            if let label { Text(label) }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(Self.color)
        .scaleEffect(visible || reduceMotion ? 1 : 0.6)
        .opacity(visible ? 1 : 0)
        .accessibilityHidden(!visible)
        .task(id: trigger) {
            guard trigger > 0 else { return }
            PaperAnnouncement.post(Self.announcementText(for: label))
            withAnimation(Motion.animation(Motion.pop, reduceMotion: reduceMotion)) { visible = true }
            try? await Task.sleep(for: Motion.confirmationLifetime)
            guard !Task.isCancelled else { return }
            withAnimation(Motion.animation(Motion.settle, reduceMotion: reduceMotion)) { visible = false }
        }
    }
}

// MARK: - Ink reveal

/// AI-written text arrives like ink on paper: each word starts blurred and
/// transparent and comes into focus, neighbours a few dozen milliseconds
/// apart, so the line resolves as a soft wave. Plays once per `id`.
struct InkRevealText: View {
    let text: String
    /// Plays only if `InkReveal.arm` was called for this key, and only once:
    /// scrolled away and back, the words simply stand there. Without a key
    /// it plays every time it appears.
    let once: String?
    @State private var progress: Double
    /// With Reduce Motion the words only fade in.
    @State private var fade: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(text: String, once: String? = nil) {
        self.text = text
        self.once = once
        // Words that will not play stand there from the first frame.
        let plays: Bool = once.map { InkReveal.isArmed($0) } ?? true
        _progress = State(initialValue: plays ? 0 : 1)
        _fade = State(initialValue: plays ? 0 : 1)
    }

    var body: some View {
        Group {
            if #available(macOS 15.0, *) {
                Text(text)
                    .textRenderer(InkRevealRenderer(progress: progress))
            } else {
                Text(text)
                    .blur(radius: (1 - progress) * 4)
                    .opacity(progress)
            }
        }
        .opacity(fade)
        .onAppear { play() }
    }

    private func play() {
        let fresh: Bool = once.map { InkReveal.consume($0) } ?? true
        guard fresh else {
            progress = 1
            fade = 1
            return
        }
        if InkReveal.isBusy() {
            progress = 1
            fade = 1
            return
        }
        if reduceMotion {
            progress = 1
            withAnimation(.easeOut(duration: 0.15)) { fade = 1 }
            return
        }
        fade = 1
        let duration = MotionTiming.inkRevealDuration(characters: text.count)
        withAnimation(.easeOut(duration: duration)) { progress = 1 }
    }
}

/// Words that have just been written for someone and have not been seen
/// yet: each plays its ink reveal once, if seen within `freshness`; later
/// they simply stand there. Observable, so a line already on screen when
/// its words are armed can still play.
@MainActor
enum InkReveal {
    /// Ink is for words arriving while you look; after this they are old.
    static let freshness: TimeInterval = 600

    @MainActor
    @Observable
    final class Store {
        var armed: [String: Date] = [:]
    }

    private static let store = Store()

    /// Whether an import holds the main thread; then the words simply
    /// appear (design 9.7). The app sets it.
    static var isBusy: @MainActor () -> Bool = { false }

    static func arm(_ key: String, at now: Date = Date()) {
        store.armed[key] = now
    }

    /// The key for a memory the other person just wrote.
    nonisolated static func memoryKey(_ memoryID: String) -> String {
        "memory.\(memoryID)"
    }

    static func isArmed(_ key: String, now: Date = Date()) -> Bool {
        guard let armedAt = store.armed[key] else { return false }
        return now.timeIntervalSince(armedAt) < freshness
    }

    /// Whether `key` was armed and still fresh; disarms it.
    static func consume(_ key: String, now: Date = Date()) -> Bool {
        guard let armedAt = store.armed.removeValue(forKey: key) else { return false }
        return now.timeIntervalSince(armedAt) < freshness
    }
}

@available(macOS 15.0, *)
private struct InkRevealRenderer: TextRenderer, Animatable {
    var progress: Double

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    /// Fraction of the whole reveal each glyph run takes to come into focus.
    private let window = 0.35

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        let slices = layout.flatMap { line in line.flatMap { run in run.map { $0 } } }
        let count = max(slices.count, 1)
        for (index, slice) in slices.enumerated() {
            let start = Double(index) / Double(count) * (1 - window)
            let local = min(max((progress - start) / window, 0), 1)
            var copy = context
            copy.opacity = local
            if local < 1 {
                copy.addFilter(.blur(radius: (1 - local) * 5))
            }
            copy.draw(slice)
        }
    }
}

// MARK: - Status lines

/// A short line saying something went wrong or went right. A problem is
/// told by the accent's warning triangle beside ink text, never by a red;
/// done is sage with a tick; waiting (something went wrong that comes right
/// by itself, and Moments tries again) is a muted clock beside ink text. A
/// note that is neither (nothing went wrong, but nothing was done either, as
/// for a folder of only screenshots) has a muted ⓘ beside ink text.
struct PaperStatus: View {
    enum Kind {
        /// The person has to change something.
        case problem
        case done
        /// Nothing to do: Moments tries again by itself.
        case waiting
        /// Nothing went wrong and nothing was done: a note.
        case info
    }

    let kind: Kind
    let text: String

    init(_ kind: Kind, _ text: String) {
        self.kind = kind
        self.text = text
    }

    var body: some View {
        Label {
            Text(text)
                .foregroundStyle(kind == .done ? Paper.positive : Paper.ink)
        } icon: {
            Image(systemName: symbol)
                .foregroundStyle(iconColor)
        }
    }

    private var symbol: String {
        switch kind {
        case .problem: return "exclamationmark.triangle.fill"
        case .done: return "checkmark.circle.fill"
        case .waiting: return "clock"
        case .info: return "info.circle"
        }
    }

    private var iconColor: Color {
        switch kind {
        case .problem: return Paper.accent
        case .done: return Paper.positive
        case .waiting, .info: return Paper.muted
        }
    }
}

// MARK: - Banners

/// A notice across the top of a page that asks one thing: an icon, a line
/// and its explanation, the answers, and a close button. Raised like a card,
/// with a soft shadow and no outline.
struct PaperBanner<Actions: View>: View {
    let symbol: String
    let title: String
    var detail: String?
    @ViewBuilder var actions: Actions
    private var closeLabel: String = ""
    private var onClose: (() -> Void)?

    init(symbol: String, title: String, detail: String? = nil, @ViewBuilder actions: () -> Actions) {
        self.symbol = symbol
        self.title = title
        self.detail = detail
        self.actions = actions()
    }

    /// Adds the small close button at the end, named `label` for help and
    /// VoiceOver ("Not now", "Ask me later"…).
    func closable(_ label: String, action: @escaping () -> Void) -> PaperBanner {
        var copy = self
        copy.closeLabel = label
        copy.onClose = action
        return copy
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous)
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .foregroundStyle(Paper.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .foregroundStyle(Paper.ink)
                if let detail {
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(Paper.muted)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            actions
            if let onClose {
                PaperBannerCloseButton(label: closeLabel, action: onClose)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Paper.raised, in: shape)
        .shadow(color: Paper.shadow.opacity(0.05), radius: 1, y: 1)
        .shadow(color: Paper.shadow.opacity(0.06), radius: 8, y: 3)
        .accessibilityElement(children: .contain)
    }
}

private struct PaperBannerCloseButton: View {
    let label: String
    let action: () -> Void
    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Paper.muted)
                .frame(minWidth: 24, minHeight: 24)
                .background(isHovering ? Paper.wellHover : Color.clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(Motion.animation(Motion.settle, reduceMotion: reduceMotion)) {
                isHovering = hovering
            }
        }
        .help(label)
        .accessibilityLabel(label)
    }
}

extension PaperBanner where Actions == EmptyView {
    init(symbol: String, title: String, detail: String? = nil) {
        self.init(symbol: symbol, title: title, detail: detail, actions: { EmptyView() })
    }
}

// MARK: - Empty pages

/// What a page shows when it has nothing to show: a light symbol, a serif
/// title, a line saying what to do, and any buttons that do it. Used instead
/// of the system's `ContentUnavailableView`, whose bold sans title and grey
/// symbol do not belong on paper.
struct PaperEmptyState<Actions: View>: View {
    let symbol: String
    let title: String
    var message: String?
    @ViewBuilder var actions: Actions

    init(symbol: String, title: String, message: String? = nil, @ViewBuilder actions: () -> Actions) {
        self.symbol = symbol
        self.title = title
        self.message = message
        self.actions = actions()
    }

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(Self.symbolFont)
                .foregroundStyle(Paper.muted.opacity(0.75))
                .padding(.bottom, 4)
                .accessibilityHidden(true)
            Text(title)
                .font(PaperType.title)
                .foregroundStyle(Paper.ink)
                .multilineTextAlignment(.center)
            if let message {
                // Never narrower than 240: asked for its smallest size, a
                // split view offers no width at all, and a line fixed to its
                // full height then stood one letter per row, some 900 points
                // high, pushing the sidebar's rows up under the toolbar.
                Text(message)
                    .font(.callout)
                    .foregroundStyle(Paper.muted)
                    .multilineTextAlignment(.center)
                    .frame(minWidth: 240, maxWidth: 320)
                    .fixedSize(horizontal: false, vertical: true)
            }
            actions
                .padding(.top, 6)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }
}

extension PaperEmptyState {
    /// 34 points, light; on the iPhone the large title style, which is 34 at
    /// the default text size and follows the person's setting.
    fileprivate static var symbolFont: Font {
        #if os(iOS)
        Font.largeTitle.weight(.light)
        #else
        Font.system(size: 34, weight: .light)
        #endif
    }
}

extension PaperEmptyState where Actions == EmptyView {
    init(symbol: String, title: String, message: String? = nil) {
        self.init(symbol: symbol, title: title, message: message, actions: { EmptyView() })
    }
}
