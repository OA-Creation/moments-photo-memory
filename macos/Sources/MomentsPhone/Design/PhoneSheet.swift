import SwiftUI

/// The shell for a sheet that rises from the bottom on the iPhone (the
/// approved mock-up's sheets): a serif title in the middle of a 52-point
/// header, round glass buttons at its ends (cancel or back on the left, the
/// answer on the right; use `PhoneGlassButton(…, iconOnly: true)`), then the
/// content, which scrolls. The sheet's own glass, grabber and detents are
/// the system's: present it with `.sheet` and pick its detents there. The
/// system glass is warmed with the raised paper (the mock-up's sheets are
/// warm frosted glass, not grey); a sheet that only ever fills the screen
/// (the mock-up's settings) adds `.phoneSheetFillsScreen()` for solid paper
/// and well-toned groups. Switches inside are green (`.phoneSwitch`). Like
/// `Text`, a literal title is a key of the String Catalog.
struct PhoneSheet<Content: View, Leading: View, Trailing: View>: View {
    let title: Text
    @ViewBuilder var content: Content
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing
    @Environment(\.phoneSheetFillsScreen) private var fillsScreen
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var leadingWidth: CGFloat = 0
    @State private var trailingWidth: CGFloat = 0

    init(
        _ titleKey: LocalizedStringKey,
        @ViewBuilder content: () -> Content,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.init(title: Text(titleKey), content: content(), leading: leading(), trailing: trailing())
    }

    @_disfavoredOverload
    init<S: StringProtocol>(
        _ title: S,
        @ViewBuilder content: () -> Content,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.init(title: Text(title), content: content(), leading: leading(), trailing: trailing())
    }

    private init(title: Text, content: Content, leading: Leading, trailing: Trailing) {
        self.title = title
        self.content = content
        self.leading = leading
        self.trailing = trailing
    }

    var body: some View {
        let balancedSideWidth: CGFloat = dynamicTypeSize.isAccessibilitySize
            ? 0
            : min(max(leadingWidth, trailingWidth), 76)
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                ZStack(alignment: .leading) {
                    if balancedSideWidth > 0 {
                        Color.clear.frame(width: balancedSideWidth, height: 1)
                    }
                    leading
                        .fixedSize()
                        .onGeometryChange(for: CGFloat.self) { (proxy: GeometryProxy) -> CGFloat in
                            proxy.size.width
                        } action: { (width: CGFloat) in
                            leadingWidth = width
                        }
                }
                .fixedSize(horizontal: true, vertical: false)

                title
                    .font(PaperType.title)
                    .foregroundStyle(Paper.ink)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 2)
                    .minimumScaleFactor(0.82)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .accessibilityAddTraits(.isHeader)

                ZStack(alignment: .trailing) {
                    if balancedSideWidth > 0 {
                        Color.clear.frame(width: balancedSideWidth, height: 1)
                    }
                    trailing
                        .fixedSize()
                        .onGeometryChange(for: CGFloat.self) { (proxy: GeometryProxy) -> CGFloat in
                            proxy.size.width
                        } action: { (width: CGFloat) in
                            trailingWidth = width
                        }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .frame(minHeight: 52)
            .padding(.horizontal, 18)
            .padding(.top, 10)
            ScrollView {
                content
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .foregroundStyle(Paper.ink)
        .tint(Paper.accent)
        .toggleStyle(.phoneSwitch)
        // Over the system's glass, not in place of it (`presentationBackground`
        // would take the glass away): the mock-up's 0.72–0.80 of paper, or
        // solid paper for a sheet that fills the screen.
        .background { Paper.raised.opacity(fillsScreen ? 1 : 0.75).ignoresSafeArea() }
        .presentationDragIndicator(.visible)
    }
}

/// A `PhoneSheet` whose rows open subpages (maple 2026-12-12: the filter
/// sheets' People, Date and Place pages push in, system style, and swipe
/// back). It is a system `NavigationStack` inside the sheet, so the header is
/// the system's inline title and back button. Lay out the root and every
/// pushed page with `PhoneSheetPage` (it scrolls, keeps `PhoneSheet`'s
/// margins and the same warm paper over the system's glass, 0.75 of
/// `Paper.raised`); the root puts its close and answer buttons in its own
/// `.toolbar`, and every page names itself with `.navigationTitle`.
/// Switches inside are green (`.phoneSwitch`).
struct PhoneNavigationSheet<Route: Hashable, Root: View, Destination: View>: View {
    @Binding var path: [Route]
    let root: Root
    let destination: (Route) -> Destination

    init(
        path: Binding<[Route]>,
        @ViewBuilder root: () -> Root,
        @ViewBuilder destination: @escaping (Route) -> Destination
    ) {
        self._path = path
        self.root = root()
        self.destination = destination
    }

    var body: some View {
        NavigationStack(path: $path) {
            root
                .navigationDestination(for: Route.self) { (route: Route) in
                    destination(route)
                }
        }
        .foregroundStyle(Paper.ink)
        .tint(Paper.accent)
        .toggleStyle(.phoneSwitch)
        .presentationDragIndicator(.visible)
    }
}

/// One page of a `PhoneNavigationSheet`: the content scrolls with
/// `PhoneSheet`'s margins on the sheet's warm paper, under an inline title.
struct PhoneSheetPage<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ScrollView {
            content
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollDismissesKeyboard(.interactively)
        .background { Paper.raised.opacity(0.75).ignoresSafeArea() }
        .navigationBarTitleDisplayMode(.inline)
    }
}

extension PhoneSheet where Leading == EmptyView {
    init(_ titleKey: LocalizedStringKey, @ViewBuilder content: () -> Content, @ViewBuilder trailing: () -> Trailing) {
        self.init(titleKey, content: content, leading: { EmptyView() }, trailing: trailing)
    }

    @_disfavoredOverload
    init<S: StringProtocol>(_ title: S, @ViewBuilder content: () -> Content, @ViewBuilder trailing: () -> Trailing) {
        self.init(title, content: content, leading: { EmptyView() }, trailing: trailing)
    }
}

extension View {
    /// A group of rows (the mock-up's settings and choices), rounded 24: a
    /// lighter, see-through layer with a hairline, as in the mock-up's
    /// floating glass sheets; in a sheet marked `phoneSheetFillsScreen()` it
    /// is the well tone, as in the mock-up's full-screen settings.
    func phoneGroup() -> some View {
        modifier(PhoneGroup())
    }

    /// Marks a `PhoneSheet` (or a page laid out like one) that fills the
    /// screen: solid raised paper behind it, and its groups in the well tone.
    func phoneSheetFillsScreen(_ fills: Bool = true) -> some View {
        environment(\.phoneSheetFillsScreen, fills)
    }
}

extension EnvironmentValues {
    @Entry var phoneSheetFillsScreen: Bool = false
}

private struct PhoneGroup: ViewModifier {
    @Environment(\.phoneSheetFillsScreen) private var solid
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: PhoneRadius.group, style: .continuous)
        let night: Bool = colorScheme == .dark
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(fill(night: night), in: shape)
            .overlay(shape.strokeBorder(Paper.ink.opacity(solid ? 0 : (night ? 0.07 : 0.08)), lineWidth: 0.5))
    }

    private func fill(night: Bool) -> Color {
        if solid { return Paper.well }
        // The mock-up: white at 0.55 by day, the night's ink at 0.05.
        return night ? Paper.ink.opacity(0.05) : Paper.printPaper.opacity(0.55)
    }
}

/// A switch that is green when on, as in the mock-up, not the accent that
/// tints the rest of a sheet: the palette's green (`positive`), the nearest
/// to the mock-up's (#4F9A5E), so the palette gets no colour of its own for
/// it.
struct PhoneSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration)
            .toggleStyle(.switch)
            .tint(Paper.positive)
    }
}

extension ToggleStyle where Self == PhoneSwitchStyle {
    static var phoneSwitch: PhoneSwitchStyle { PhoneSwitchStyle() }
}
