import SwiftUI

/// The native shell for every sheet on the iPhone (`NavigationStack` inside
/// `.sheet`): inline system title, system close/back/confirm toolbar chrome,
/// and iOS 26+ scroll-edge Liquid Glass feathering. Lay out the root and every
/// pushed page with `PhoneSheetPage` (it scrolls, keeps `PhoneMetrics.screenInset`
/// margins and warm raised paper over the system's glass, 0.75 of `Paper.raised`,
/// or solid paper with `.phoneSheetFillsScreen()`); the root puts its close and
/// answer buttons in its own `.toolbar`, and every page names itself with
/// `.navigationTitle`. Switches inside are green (`.phoneSwitch`).
struct PhoneNavigationSheet<Route: Hashable, Root: View, Destination: View>: View {
    private let path: Binding<[Route]>?
    let root: Root
    let destination: (Route) -> Destination

    init(
        path: Binding<[Route]>,
        @ViewBuilder root: () -> Root,
        @ViewBuilder destination: @escaping (Route) -> Destination
    ) {
        self.path = path
        self.root = root()
        self.destination = destination
    }

    private init(root: Root, destination: @escaping (Route) -> Destination) {
        self.path = nil
        self.root = root
        self.destination = destination
    }

    var body: some View {
        Group {
            if let path {
                NavigationStack(path: path) {
                    root
                        .navigationDestination(for: Route.self) { (route: Route) in
                            destination(route)
                        }
                }
            } else {
                NavigationStack {
                    root
                }
            }
        }
        .foregroundStyle(Paper.ink)
        .tint(Paper.accent)
        .toggleStyle(.phoneSwitch)
        .presentationDragIndicator(.visible)
    }
}

extension PhoneNavigationSheet where Route == Never, Destination == EmptyView {
    /// Convenience initializer for a single-page sheet that does not push
    /// subpages, still using the native `NavigationStack` chrome and scroll
    /// edge glass.
    init(@ViewBuilder root: () -> Root) {
        self.init(root: root(), destination: { _ in EmptyView() })
    }
}

/// One page of a `PhoneNavigationSheet`: the content scrolls with
/// `PhoneMetrics.screenInset` margins on the sheet's warm paper, under an
/// inline title.
struct PhoneSheetPage<Content: View>: View {
    let content: Content
    @Environment(\.phoneSheetFillsScreen) private var fillsScreen

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ScrollView {
            content
                .padding(.horizontal, PhoneMetrics.screenInset)
                .padding(.top, 8)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollDismissesKeyboard(.interactively)
        .background { Paper.raised.opacity(fillsScreen ? 1 : 0.75).ignoresSafeArea() }
        .navigationBarTitleDisplayMode(.inline)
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

    /// Marks a `PhoneNavigationSheet` (or a page laid out like one) that fills
    /// the screen: solid raised paper behind it, and its groups in the well tone.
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
