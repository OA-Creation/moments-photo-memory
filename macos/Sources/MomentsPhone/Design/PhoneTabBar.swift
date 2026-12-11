import MomentsCore
import Observation
import SwiftUI
import UIKit

/// Isolated 120Hz scroll-progress & directional bottom-bar collapse store for
/// the 3-page root horizontal pager (`Recent ↔ Chapters ↔ Moments`, Item 111
/// Approved `4A` + Scheme 1).
///
/// Observed ONLY by `PhoneGlassTabBar` so continuous horizontal dragging and
/// vertical scrolling update the bottom Liquid-Glass chrome at locked 120Hz
/// with ZERO body rebuilds of `PhoneRootView`, `RecentPage`, `ChaptersPage`,
/// or `MomentsPage`.
@MainActor
@Observable
final class PhoneTabPagerProgress {
    private(set) var progress: Double
    private(set) var isCollapsed: Bool = false
    @ObservationIgnored private var scrollState = PhoneTabBarScrollState()

    init(initialTab: PhoneTab = .recent) {
        self.progress = PhoneTabPagerMath.progress(
            forTabIndex: initialTab.index,
            pageCount: PhoneTab.allCases.count
        )
    }

    func update(_ candidate: Double) {
        let clamped: Double = min(
            max(candidate, 0),
            Double(max(PhoneTab.allCases.count - 1, 0))
        )
        guard PhoneTabPagerMath.shouldCommitProgressUpdate(current: progress, candidate: clamped) else {
            return
        }
        progress = clamped
    }

    func snap(to tab: PhoneTab) {
        let target: Double = PhoneTabPagerMath.progress(
            forTabIndex: tab.index,
            pageCount: PhoneTab.allCases.count
        )
        if progress != target {
            progress = target
        }
    }

    /// Feeds vertical scroll offset (`0` at top, positive while reading down)
    /// from the currently active root page into the directional hysteresis
    /// state machine.
    func handleVerticalScroll(offsetY: Double) {
        if scrollState.update(scrollOffsetY: offsetY) {
            isCollapsed = scrollState.isCollapsed
        }
    }

    /// Immediately expands the bottom bar (e.g. orb tap or active horizontal
    /// tab swipe) without requiring scrolling back to the top.
    func expandTabBar() {
        if scrollState.expand() || isCollapsed {
            isCollapsed = false
        }
    }

    /// Resets directional scroll hysteresis when landing on a new root tab
    /// while ensuring the full 3-tab capsule bar is visible on arrival.
    func resetScrollForTabSwitch(initialOffsetY: Double? = nil) {
        scrollState.resetForTabSwitch(initialOffsetY: initialOffsetY)
        if isCollapsed {
            isCollapsed = false
        }
    }
}

/// Floating iOS 26 Liquid-Glass bottom tab bar driven directly by the 120Hz
/// continuous horizontal pager progress (`0.0 → 1.0 → 2.0`), with unified
/// iOS 26 directional collapse into a bottom-left Liquid-Glass circle orb
/// while scrolling down and instant re-expansion on scrolling back up mid-list,
/// tapping the orb, or swiping horizontally between tabs (Item 111 Scheme 1).
///
/// Keeps a fixed container height (`barHeight + 12pt`) so morphing between the
/// 3-tab capsule and the bottom-left orb never alters safe-area insets or
/// causes vertical scroll jumps, while leaving the rest of the bottom edge
/// 100% transparent for edge-to-edge scrolling photos and cards.
struct PhoneGlassTabBar: View {
    let progressStore: PhoneTabPagerProgress
    let selectedTab: PhoneTab
    var badgedTabs: Set<PhoneTab> = []
    let onSelect: (PhoneTab) -> Void
    var onExpand: () -> Void = {}

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var tabBarGlassNamespace

    private let tabs: [PhoneTab] = PhoneTab.allCases
    private let innerPadding: CGFloat = 4
    private let slotHeight: CGFloat = 52
    private let orbSide: CGFloat = 54

    private var barHeight: CGFloat {
        slotHeight + innerPadding * 2
    }

    var body: some View {
        let isCollapsed: Bool = progressStore.isCollapsed
        let currentProgress: Double = progressStore.progress
        let isRTL: Bool = layoutDirection == .rightToLeft
        let pillFillOpacity: Double = colorScheme == .dark ? 0.26 : 0.16
        let glassTintOpacity: Double = colorScheme == .dark ? 0.24 : 0.34
        let shadowOpacity: Double = colorScheme == .dark ? 0.28 : 0.12

        GlassEffectContainer(spacing: 12) {
            ZStack(alignment: .leading) {
                if isCollapsed {
                    collapsedOrb(
                        glassTintOpacity: glassTintOpacity,
                        shadowOpacity: shadowOpacity
                    )
                    .glassEffectID("phone.tabbar.glass", in: tabBarGlassNamespace)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.85, anchor: .leading).combined(with: .opacity))
                } else {
                    expandedCapsule(
                        currentProgress: currentProgress,
                        isRTL: isRTL,
                        pillFillOpacity: pillFillOpacity,
                        glassTintOpacity: glassTintOpacity,
                        shadowOpacity: shadowOpacity
                    )
                    .glassEffectID("phone.tabbar.glass", in: tabBarGlassNamespace)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.92, anchor: .leading).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, minHeight: barHeight, maxHeight: barHeight, alignment: .leading)
        }
        .animation(reduceMotion ? Motion.fadeIn : Animation.tempo(.glass), value: isCollapsed)
        .padding(.horizontal, PhoneMetrics.textInset)
        .padding(.top, 6)
        .padding(.bottom, 6)
    }

    private func collapsedOrb(
        glassTintOpacity: Double,
        shadowOpacity: Double
    ) -> some View {
        Button {
            onExpand()
        } label: {
            Image(systemName: selectedTab.symbol)
                .symbolVariant(.fill)
                .font(.title3.weight(.semibold))
                .foregroundStyle(Paper.accent)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .frame(width: orbSide, height: orbSide)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(
            .regular.tint(Paper.raised.opacity(glassTintOpacity)).interactive(),
            in: Circle()
        )
        .shadow(color: Paper.shadow.opacity(shadowOpacity), radius: 12, y: 4)
        .accessibilityLabel(selectedTab.title)
        .accessibilityIdentifier("phone.tabBar.orb")
    }

    private func expandedCapsule(
        currentProgress: Double,
        isRTL: Bool,
        pillFillOpacity: Double,
        glassTintOpacity: Double,
        shadowOpacity: Double
    ) -> some View {
        ZStack(alignment: .leading) {
            GeometryReader { (proxy: GeometryProxy) in
                let slotWidth: CGFloat = tabs.isEmpty ? 0 : proxy.size.width / CGFloat(tabs.count)
                let offsetX: CGFloat = CGFloat(
                    PhoneTabPagerMath.pillOffsetX(
                        progress: currentProgress,
                        slotWidth: Double(slotWidth),
                        pageCount: tabs.count,
                        isRightToLeft: isRTL
                    )
                )
                Capsule()
                    .fill(Paper.accent.opacity(pillFillOpacity))
                    .frame(width: max(slotWidth, 0), height: slotHeight)
                    .offset(x: offsetX)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .frame(height: slotHeight)

            HStack(spacing: 0) {
                ForEach(Array(tabs.enumerated()), id: \.element.id) { (index: Int, tab: PhoneTab) in
                    let weight: Double = PhoneTabPagerMath.activeWeight(
                        forTabIndex: index,
                        progress: currentProgress
                    )
                    let isSelected: Bool = tab == selectedTab
                    tabButton(
                        tab: tab,
                        activeWeight: weight,
                        isSelected: isSelected,
                        showsUnreadDot: badgedTabs.contains(tab)
                    )
                }
            }
            .frame(height: slotHeight)
        }
        .padding(innerPadding)
        .glassEffect(
            .regular.tint(Paper.raised.opacity(glassTintOpacity)).interactive(),
            in: Capsule()
        )
        .shadow(color: Paper.shadow.opacity(shadowOpacity), radius: 12, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isTabBar)
        .accessibilityIdentifier("phone.tabBar")
    }

    private func tabButton(
        tab: PhoneTab,
        activeWeight: Double,
        isSelected: Bool,
        showsUnreadDot: Bool
    ) -> some View {
        let inactiveOpacity: Double = max(0, 1.0 - activeWeight * 0.85)
        let activeOpacity: Double = activeWeight

        return Button {
            onSelect(tab)
        } label: {
            VStack(spacing: 3) {
                ZStack(alignment: .topTrailing) {
                    ZStack {
                        Image(systemName: tab.symbol)
                            .symbolVariant(activeWeight > 0.5 ? .fill : .none)
                            .foregroundStyle(Paper.muted)
                            .opacity(inactiveOpacity)
                        Image(systemName: tab.symbol)
                            .symbolVariant(activeWeight > 0.5 ? .fill : .none)
                            .foregroundStyle(Paper.accent)
                            .opacity(activeOpacity)
                    }
                    .font(.body.weight(activeWeight > 0.5 ? .semibold : .regular))
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    .accessibilityHidden(true)

                    if showsUnreadDot {
                        Circle()
                            .fill(Paper.accent)
                            .frame(width: 6, height: 6)
                            .offset(x: 6, y: -2)
                            .accessibilityHidden(true)
                    }
                }

                ZStack {
                    Text(tab.title)
                        .foregroundStyle(Paper.muted)
                        .opacity(inactiveOpacity)
                    Text(tab.title)
                        .foregroundStyle(Paper.accent)
                        .opacity(activeOpacity)
                }
                .font(.caption2.weight(activeWeight > 0.5 ? .semibold : .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: slotHeight)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tab.title)
        .accessibilityIdentifier(tab.identifier)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityRemoveTraits(isSelected ? [] : [.isSelected])
    }
}

/// Narrow transparent leading-edge bezel guard (`width: PhoneMetrics.screenInset`,
/// strictly inside the 16pt left margin) layered as a sibling above the root
/// horizontal pager so an accidental screen-edge back-swipe at root depth
/// (e.g. `x = 8pt` on `Chapters`) never hijacks the page or freezes navigation,
/// while body swipes (`x > 16pt`) drive the 120Hz pager seamlessly.
struct PhoneRootLeadingEdgeGuard: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = true
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// Non-invasive KVO observer for a root page's vertical `UIScrollView`
/// (`Recent`, `Chapters`, `Moments`), allowing unified iOS 26 directional
/// tab-bar collapse/expand across all 3 pages without touching `UIScrollView`
/// delegates or editing `MomentsPage.swift`.
struct PhoneVerticalScrollObserver: UIViewRepresentable {
    let isActive: Bool
    let onScrollOffsetY: @MainActor (Double) -> Void

    func makeUIView(context: Context) -> VerticalScrollObserverHostView {
        let view = VerticalScrollObserverHostView()
        view.isActive = isActive
        view.onScrollOffsetY = onScrollOffsetY
        return view
    }

    func updateUIView(_ uiView: VerticalScrollObserverHostView, context: Context) {
        let becameActive: Bool = !uiView.isActive && isActive
        uiView.isActive = isActive
        uiView.onScrollOffsetY = onScrollOffsetY
        uiView.attachIfNeeded()
        if becameActive, let offset = uiView.currentNormalizedOffsetY() {
            onScrollOffsetY(offset)
        }
    }
}

final class VerticalScrollObserverHostView: UIView {
    var isActive = false
    var onScrollOffsetY: (@MainActor (Double) -> Void)?

    private weak var observedScrollView: UIScrollView?
    private var offsetObservation: NSKeyValueObservation?
    private var rescanScheduled = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            attachIfNeeded()
        } else {
            detach()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        attachIfNeeded()
    }

    func currentNormalizedOffsetY() -> Double? {
        guard let scrollView = observedScrollView else { return nil }
        return normalizedOffsetY(of: scrollView)
    }

    func attachIfNeeded() {
        guard window != nil else { return }
        if let existing = observedScrollView, existing.window != nil {
            return
        }
        detach()
        if let found = locateVerticalScrollView() {
            observe(found)
        } else if !rescanScheduled {
            rescanScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                guard let self else { return }
                self.rescanScheduled = false
                self.attachIfNeeded()
            }
        }
    }

    private func detach() {
        offsetObservation?.invalidate()
        offsetObservation = nil
        observedScrollView = nil
    }

    private func observe(_ scrollView: UIScrollView) {
        observedScrollView = scrollView
        offsetObservation = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] sv, _ in
            MainActor.assumeIsolated {
                guard let self, self.isActive else { return }
                let normalized: Double = self.normalizedOffsetY(of: sv)
                let nearTop: Bool = normalized <= PhoneTabBarScrollState.topExpandedThreshold
                guard nearTop || sv.isTracking || sv.isDragging || sv.isDecelerating else {
                    return
                }
                self.onScrollOffsetY?(normalized)
            }
        }
    }

    private func normalizedOffsetY(of scrollView: UIScrollView) -> Double {
        let topInset: CGFloat = scrollView.adjustedContentInset.top
        let bottomInset: CGFloat = scrollView.adjustedContentInset.bottom
        let rawOffset: CGFloat = scrollView.contentOffset.y + topInset
        let maxOffset: CGFloat = max(0, scrollView.contentSize.height + topInset + bottomInset - scrollView.bounds.height)
        guard maxOffset > 4 else { return 0 }
        return Double(min(max(rawOffset, 0), maxOffset))
    }

    private func locateVerticalScrollView() -> UIScrollView? {
        // Walk up to the enclosing outer horizontal paging UIScrollView.
        var outerPager: UIScrollView?
        var ancestorScrollViews = Set<ObjectIdentifier>()
        var cursor: UIView? = superview
        while let current = cursor {
            if let sv = current as? UIScrollView {
                ancestorScrollViews.insert(ObjectIdentifier(sv))
                if outerPager == nil {
                    outerPager = sv
                }
            }
            cursor = current.superview
        }
        guard let pager = outerPager, pager.bounds.width > 1 else { return nil }
        let hostFrameInPager: CGRect = convert(bounds, to: pager)
        let horizontalTolerance: CGFloat = max(48, pager.bounds.width * 0.35)
        let minHeight: CGFloat = max(240, pager.bounds.height * 0.55)

        // Breadth-first search inside the outer pager for the vertical UIScrollView
        // aligned with this page slot's horizontal midX.
        var queue: [UIView] = pager.subviews
        var head = 0
        while head < queue.count {
            let candidate = queue[head]
            head += 1
            if let sv = candidate as? UIScrollView,
               !ancestorScrollViews.contains(ObjectIdentifier(sv)),
               sv.bounds.height >= minHeight {
                let svFrameInPager: CGRect = sv.convert(sv.bounds, to: pager)
                let samePageColumn: Bool = abs(svFrameInPager.midX - hostFrameInPager.midX) <= horizontalTolerance
                let clearlyHorizontalOnly: Bool = sv.contentSize.width > sv.bounds.width + 2
                    && sv.contentSize.height <= sv.bounds.height + 2
                if samePageColumn && !clearlyHorizontalOnly {
                    return sv
                }
            }
            queue.append(contentsOf: candidate.subviews)
        }
        return nil
    }
}

/// Non-invasive visibility gate for `MomentsPage`'s own toolbar filter button
/// (`moments.filter.open`) while `MomentsPage` stays warm inside the single
/// outer `NavigationStack`'s horizontal pager, keeping `MomentsPage.swift`
/// completely untouched and preventing `moments.filter.open` from appearing on
/// `Recent` or `Chapters`.
struct PhoneToolbarItemVisibilityBridge: UIViewControllerRepresentable {
    let activeTab: PhoneTab

    func makeUIViewController(context: Context) -> ToolbarItemVisibilityController {
        ToolbarItemVisibilityController(activeTab: activeTab)
    }

    func updateUIViewController(_ uiViewController: ToolbarItemVisibilityController, context: Context) {
        uiViewController.activeTab = activeTab
        uiViewController.applyVisibility()
    }
}

final class ToolbarItemVisibilityController: UIViewController {
    var activeTab: PhoneTab
    private weak var observedNavItem: UINavigationItem?
    private var rightItemsObservation: NSKeyValueObservation?
    private var trailingGroupsObservation: NSKeyValueObservation?

    init(activeTab: PhoneTab) {
        self.activeTab = activeTab
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let container = UIView(frame: .zero)
        container.isUserInteractionEnabled = false
        container.isHidden = true
        view = container
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        applyVisibility()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        applyVisibility()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        applyVisibility()
    }

    func applyVisibility() {
        guard let nav = enclosingNavigationController(),
              nav.viewControllers.count == 1,
              let rootNavItem = nav.viewControllers.first?.navigationItem else {
            return
        }
        if observedNavItem !== rootNavItem {
            observedNavItem = rootNavItem
            rightItemsObservation?.invalidate()
            trailingGroupsObservation?.invalidate()
            rightItemsObservation = rootNavItem.observe(\.rightBarButtonItems, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.syncItems(on: rootNavItem)
                }
            }
            trailingGroupsObservation = rootNavItem.observe(\.trailingItemGroups, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.syncItems(on: rootNavItem)
                }
            }
        }
        syncItems(on: rootNavItem)
        // SwiftUI reconciles toolbar items on the next runloop turn after state mutations.
        DispatchQueue.main.async { [weak self, weak rootNavItem] in
            guard let self, let rootNavItem else { return }
            self.syncItems(on: rootNavItem)
        }
    }

    private func syncItems(on navItem: UINavigationItem) {
        let shouldShowMomentsFilter: Bool = activeTab == .moments
        let allItems: [UIBarButtonItem] = (navItem.rightBarButtonItems ?? [])
            + navItem.trailingItemGroups.flatMap(\.barButtonItems)
        for item in allItems where Self.isMomentsFilterItem(item) {
            if item.isHidden == shouldShowMomentsFilter {
                item.isHidden = !shouldShowMomentsFilter
            }
        }
    }

    private static func isMomentsFilterItem(_ item: UIBarButtonItem) -> Bool {
        if item.accessibilityIdentifier == "moments.filter.open" {
            return true
        }
        guard let customView = item.customView else { return false }
        return containsIdentifier("moments.filter.open", in: customView)
    }

    private static func containsIdentifier(_ target: String, in view: UIView) -> Bool {
        if view.accessibilityIdentifier == target {
            return true
        }
        if let elements = view.accessibilityElements {
            for element in elements {
                if let identified = element as? UIAccessibilityIdentification,
                   identified.accessibilityIdentifier == target {
                    return true
                }
            }
        }
        for subview in view.subviews {
            if containsIdentifier(target, in: subview) {
                return true
            }
        }
        return false
    }

    private func enclosingNavigationController() -> UINavigationController? {
        if let nav = navigationController {
            return nav
        }
        var ancestor: UIViewController? = parent
        while let current = ancestor {
            if let nav = current as? UINavigationController {
                return nav
            }
            if let nav = current.navigationController {
                return nav
            }
            ancestor = current.parent
        }
        return nil
    }
}
