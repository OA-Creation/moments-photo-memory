import MomentsCore
import SwiftUI
import UIKit

/// The system zoom container inside `WritingPage`'s full-screen photo: a
/// `UIScrollView` that pinches and double-taps the photo larger around the
/// fingers, pans a zoomed photo with the system's inertia and edge bounce, and
/// springs back past its smallest and largest scale (maple 2026-12-12: the
/// inner zoom becomes the system's own; the open/close hero transition and
/// the pull-down-to-close drag around it stay as they were).
///
/// A continuous pinch or pan runs entirely inside UIKit and never asks SwiftUI
/// for a new body. SwiftUI hears only when the photo crosses between fitted and
/// zoomed (`onZoomStateChange`), when a zoom is about to start
/// (`onWillZoomIn`) and when the photo is tapped once (`onSingleTap`).
///
/// At the fitted scale the scroll view's pan never begins, so the outer pager
/// pages sideways, the page's drag closes the photo downwards, and the
/// navigation stack's leading-edge swipe goes back, each without competing
/// with the zoom container.
///
/// `overlay` (a playing video or Live Photo) is hosted inside the zoomed layer,
/// above the still image, so it zooms and pans with it and taps on it still
/// reach this container.
/// Namespace hosting the UIKit zoom delegate (`Coordinator`) used inside
/// every page cell of `PhonePhotoPagerView`.
enum PhoneNativeZoomScrollView {
    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var scrollView: PhoneZoomingScrollView?
        var onZoomStateChange: (Bool) -> Void
        var onZoomGestureBegan: () -> Void
        var onWillZoomIn: () -> Void
        var onPinchBelowFitRelease: () -> Void
        var onSingleTap: () -> Void
        var reduceMotion: Bool = false
        var lastResetToken: Int = 0

        private var currentPhotoID: String?
        private var lastViewportSize: CGSize = .zero
        private var lastFittedSize: CGSize = .zero
        private var lastReportedZoomed: Bool = false
        private var lowestZoomScaleDuringPinch: CGFloat = PhoneMediaViewerGesturePolicy.minimumZoomScale
        private var didNotifyZoomInDuringPinch: Bool = false
        private var didNotifyRestoreDuringPinch: Bool = false
        private var overlayHost: UIHostingController<AnyView>?

        init(
            onZoomStateChange: @escaping (Bool) -> Void,
            onZoomGestureBegan: @escaping () -> Void = {},
            onWillZoomIn: @escaping () -> Void,
            onPinchBelowFitRelease: @escaping () -> Void = {},
            onSingleTap: @escaping () -> Void
        ) {
            self.onZoomStateChange = onZoomStateChange
            self.onZoomGestureBegan = onZoomGestureBegan
            self.onWillZoomIn = onWillZoomIn
            self.onPinchBelowFitRelease = onPinchBelowFitRelease
            self.onSingleTap = onSingleTap
        }

        /// Shows this page's images and keeps the zoomed layer fitted to the
        /// viewport. A new photo or viewport starts again at the fitted scale;
        /// a new image of the same photo with another aspect (the thumbnail's
        /// crop, then the sharp original) moves the fitted frame with
        /// `animation`, unless the photo is zoomed.
        func configure(
            photoID: String,
            ramImage: UIImage?,
            sharpImage: UIImage?,
            sharpVisible: Bool,
            viewportSize: CGSize,
            animation: Animation?,
            preferredAspectRatio: Double? = nil
        ) {
            guard let scrollView else { return }
            let photoChanged: Bool = currentPhotoID != photoID
            let viewportChanged: Bool = !Self.isSame(viewportSize, lastViewportSize)
            let targetSharpAlpha: CGFloat = (sharpImage != nil && sharpVisible) ? 1 : 0

            if photoChanged {
                currentPhotoID = photoID
                scrollView.setZoomScale(PhoneMediaViewerGesturePolicy.minimumZoomScale, animated: false)
                scrollView.contentOffset = .zero
                reportZoomStateIfChanged(false)
                scrollView.ramImageView.image = ramImage
                scrollView.sharpImageView.image = sharpImage
                scrollView.sharpImageView.alpha = targetSharpAlpha
            } else {
                if scrollView.ramImageView.image !== ramImage {
                    scrollView.ramImageView.image = ramImage
                }
                if scrollView.sharpImageView.image !== sharpImage {
                    scrollView.sharpImageView.image = sharpImage
                }
                if abs(scrollView.sharpImageView.alpha - targetSharpAlpha) > 0.01 {
                    Self.perform(targetSharpAlpha > 0.5 ? animation : nil, in: scrollView) {
                        scrollView.sharpImageView.alpha = targetSharpAlpha
                    }
                }
            }

            let referenceSize: CGSize
            if let ratio = preferredAspectRatio, ratio.isFinite, ratio > 0 {
                referenceSize = CGSize(width: ratio, height: 1.0)
            } else {
                referenceSize = (sharpImage ?? ramImage)?.size ?? .zero
            }
            let fitted: CGSize = PhoneMediaViewerGesturePolicy.aspectFitSize(imageSize: referenceSize, in: viewportSize)
            let fittedChanged: Bool = !Self.isSame(fitted, lastFittedSize)
            let isZoomed: Bool = PhoneMediaViewerGesturePolicy.isZoomed(scrollView.zoomScale)
            guard photoChanged || viewportChanged || (fittedChanged && !isZoomed) else { return }

            lastViewportSize = viewportSize
            lastFittedSize = fitted
            if isZoomed {
                scrollView.setZoomScale(PhoneMediaViewerGesturePolicy.minimumZoomScale, animated: false)
                reportZoomStateIfChanged(false)
            }
            let applyLayout = {
                scrollView.layOutFitted(fitted)
            }
            // The grid thumbnail and the sharp image can differ in aspect (a
            // landscape cell crop of a portrait original): move to the new fit
            // in step with the sharp cross-fade so the picture does not jump.
            let canAnimate: Bool = !photoChanged && !viewportChanged
                && scrollView.window != nil && scrollView.zoomContainerView.bounds.width > 0
            Self.perform(canAnimate ? animation : nil, in: scrollView, applyLayout)
        }

        func resetZoom(animated: Bool) {
            guard let scrollView,
                  abs(scrollView.zoomScale - PhoneMediaViewerGesturePolicy.minimumZoomScale) > 0.001 else { return }
            scrollView.setZoomScale(PhoneMediaViewerGesturePolicy.minimumZoomScale, animated: animated)
            if !animated {
                scrollView.centerZoomContainer()
                reportZoomStateIfChanged(false)
            }
        }

        /// A double tap: zooms a fitted photo in to `doubleTapZoomScale`
        /// around `point` (in the zoomed layer's own coordinates), or a zoomed
        /// one back to fit.
        func toggleZoom(at point: CGPoint, animated: Bool) {
            guard let scrollView, scrollView.isZoomInteractionEnabled else { return }
            if PhoneMediaViewerGesturePolicy.isZoomed(scrollView.zoomScale) {
                didNotifyZoomInDuringPinch = false
                scrollView.setZoomScale(PhoneMediaViewerGesturePolicy.minimumZoomScale, animated: animated)
                if !animated {
                    reportZoomStateIfChanged(false)
                }
                return
            }
            didNotifyZoomInDuringPinch = true
            onWillZoomIn()
            let rect: CGRect = PhoneMediaViewerGesturePolicy.doubleTapZoomRect(
                around: point,
                contentSize: scrollView.zoomContainerView.bounds.size,
                viewportSize: scrollView.bounds.size,
                scale: PhoneMediaViewerGesturePolicy.doubleTapZoomScale
            )
            scrollView.zoom(to: rect, animated: animated)
            if !animated {
                reportZoomStateIfChanged(PhoneMediaViewerGesturePolicy.isZoomed(scrollView.zoomScale))
            }
        }

        func setOverlay(_ overlay: AnyView?) {
            guard let scrollView else { return }
            guard let overlay else {
                overlayHost?.view.removeFromSuperview()
                overlayHost = nil
                return
            }
            if let overlayHost {
                overlayHost.rootView = overlay
                return
            }
            let host = UIHostingController(rootView: overlay)
            host.sizingOptions = []
            host.safeAreaRegions = []
            host.view.backgroundColor = .clear
            host.view.frame = scrollView.zoomContainerView.bounds
            host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            scrollView.zoomContainerView.addSubview(host.view)
            overlayHost = host
        }

        // MARK: UIScrollViewDelegate

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            (scrollView as? PhoneZoomingScrollView)?.zoomContainerView
        }

        func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
            guard let zooming = scrollView as? PhoneZoomingScrollView,
                  zooming.isZoomInteractionEnabled else { return }
            lowestZoomScaleDuringPinch = scrollView.zoomScale
            didNotifyZoomInDuringPinch = PhoneMediaViewerGesturePolicy.isZoomed(scrollView.zoomScale)
            didNotifyRestoreDuringPinch = false
            onZoomGestureBegan()
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            (scrollView as? PhoneZoomingScrollView)?.centerZoomContainer()
            let scale: CGFloat = scrollView.zoomScale
            lowestZoomScaleDuringPinch = min(lowestZoomScaleDuringPinch, scale)
            let zoomed: Bool = PhoneMediaViewerGesturePolicy.isZoomed(scale)
            // Hide chrome and enter black immersive backdrop ONLY when truly
            // zooming larger than fit (never when pinching below 1.0x).
            if zoomed && !didNotifyZoomInDuringPinch {
                didNotifyZoomInDuringPinch = true
                let notify = onWillZoomIn
                DispatchQueue.main.async {
                    notify()
                }
            }
            // Match Apple Photos: when pinching below fit and releasing,
            // restore chrome & canvas the instant the downward rubber-band
            // bounce begins (never on upper >4x bounce).
            if scrollView.isZoomBouncing,
               scale < PhoneMediaViewerGesturePolicy.minimumZoomScale,
               !didNotifyRestoreDuringPinch,
               lowestZoomScaleDuringPinch < PhoneMediaViewerGesturePolicy.pinchBelowFitRestoreThreshold {
                didNotifyRestoreDuringPinch = true
                let restore = onPinchBelowFitRelease
                DispatchQueue.main.async {
                    restore()
                }
            }
            reportZoomStateIfChanged(zoomed)
        }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            let lowest: CGFloat = min(lowestZoomScaleDuringPinch, scale)
            let settled: CGFloat = PhoneMediaViewerGesturePolicy.settledScale(scale)
            let alreadyRestored: Bool = didNotifyRestoreDuringPinch
            lowestZoomScaleDuringPinch = settled
            didNotifyZoomInDuringPinch = PhoneMediaViewerGesturePolicy.isZoomed(settled)
            didNotifyRestoreDuringPinch = false
            if settled != scale, settled == PhoneMediaViewerGesturePolicy.minimumZoomScale {
                scrollView.setZoomScale(settled, animated: !reduceMotion)
            }
            if !alreadyRestored,
               PhoneMediaViewerGesturePolicy.shouldRestoreChromeAfterPinch(
                lowestScale: lowest,
                settledScale: settled
               ) {
                let restore = onPinchBelowFitRelease
                DispatchQueue.main.async {
                    restore()
                }
            }
            reportZoomStateIfChanged(PhoneMediaViewerGesturePolicy.isZoomed(settled))
        }

        // MARK: Taps

        @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView else { return }
            toggleZoom(at: recognizer.location(in: scrollView.zoomContainerView), animated: !reduceMotion)
        }

        @objc func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
            onSingleTap()
        }

        // MARK: Helpers

        private func reportZoomStateIfChanged(_ zoomed: Bool) {
            guard zoomed != lastReportedZoomed else { return }
            lastReportedZoomed = zoomed
            // Delegate callbacks arrive inside UIKit's layout pass; tell
            // SwiftUI on the next turn so it never updates state mid-update.
            let callback = onZoomStateChange
            DispatchQueue.main.async {
                callback(zoomed)
            }
        }

        private static func isSame(_ a: CGSize, _ b: CGSize) -> Bool {
            abs(a.width - b.width) <= 0.5 && abs(a.height - b.height) <= 0.5
        }

        private static func perform(_ animation: Animation?, in view: UIView, _ changes: @escaping () -> Void) {
            if let animation, view.window != nil {
                UIView.animate(animation, changes: changes)
            } else {
                changes()
            }
        }
    }
}

/// The scroll view behind `PhoneNativeZoomScrollView`: one zoomed layer
/// (`zoomContainerView`) holding the RAM thumbnail, the sharp image above it,
/// and any hosted overlay, kept centred while it is smaller than the viewport.
final class PhoneZoomingScrollView: UIScrollView {
    /// False while typing, or on a page that is not the active one: pinches
    /// and double taps then leave the photo fitted.
    var isZoomInteractionEnabled: Bool = true

    let zoomContainerView = UIView()
    let ramImageView = PhoneZoomingScrollView.makeImageView()
    let sharpImageView = PhoneZoomingScrollView.makeImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        minimumZoomScale = PhoneMediaViewerGesturePolicy.minimumZoomScale
        maximumZoomScale = PhoneMediaViewerGesturePolicy.maximumZoomScale
        bounces = true
        bouncesZoom = true
        alwaysBounceVertical = false
        alwaysBounceHorizontal = false
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .normal
        delaysContentTouches = false
        canCancelContentTouches = true
        backgroundColor = .clear
        topEdgeEffect.isHidden = true
        bottomEdgeEffect.isHidden = true
        leftEdgeEffect.isHidden = true
        rightEdgeEffect.isHidden = true
        zoomContainerView.backgroundColor = .clear
        sharpImageView.alpha = 0
        zoomContainerView.addSubview(ramImageView)
        zoomContainerView.addSubview(sharpImageView)
        addSubview(zoomContainerView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Resting vertical offset (`<= 0`) applied only to the fitted photo's
    /// center inside `bounds` (safe-area centering above the bottom card or
    /// keyboard-up glide) so `bounds` and all gesture hit-testing stay locked
    /// to the full screen.
    private(set) var restingVerticalOffset: CGFloat = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        centerZoomContainer()
    }

    func setRestingVerticalOffset(_ offset: CGFloat, animated: Bool) {
        let target: CGFloat = offset.isFinite ? offset : 0
        guard abs(target - restingVerticalOffset) > 0.5 else { return }
        restingVerticalOffset = target
        guard !PhoneMediaViewerGesturePolicy.isZoomed(zoomScale) else { return }
        let apply = {
            self.centerZoomContainer()
        }
        if animated && window != nil && zoomContainerView.bounds.width > 0 {
            UIView.animate(
                withDuration: 0.28,
                delay: 0,
                usingSpringWithDamping: 0.92,
                initialSpringVelocity: 0,
                options: [.beginFromCurrentState, .allowUserInteraction],
                animations: apply
            )
        } else {
            apply()
        }
    }

    private var effectiveRestingVerticalOffset: CGFloat {
        guard restingVerticalOffset != 0 else { return 0 }
        let minScale: CGFloat = PhoneMediaViewerGesturePolicy.minimumZoomScale
        if zoomScale <= minScale {
            return restingVerticalOffset
        }
        let progress: CGFloat = min(1, max(0, (zoomScale - minScale) / 0.15))
        return restingVerticalOffset * (1 - progress)
    }

    /// Sizes the zoomed layer (at the fitted scale) to `fitted` and centres it
    /// in one geometry step without temporarily placing its origin at `(0, 0)`
    /// (which would animate from the top of the screen under `UIView.animate`).
    func layOutFitted(_ fitted: CGSize) {
        zoomContainerView.transform = .identity
        let centered: CGPoint = PhoneMediaViewerGesturePolicy.centeredContentCenter(
            contentSize: fitted,
            viewportSize: bounds.size,
            verticalOffset: effectiveRestingVerticalOffset
        )
        zoomContainerView.bounds = CGRect(origin: .zero, size: fitted)
        zoomContainerView.center = centered
        ramImageView.frame = zoomContainerView.bounds
        sharpImageView.frame = zoomContainerView.bounds
        contentSize = fitted
    }

    func centerZoomContainer() {
        zoomContainerView.center = PhoneMediaViewerGesturePolicy.centeredContentCenter(
            contentSize: zoomContainerView.frame.size,
            viewportSize: bounds.size,
            verticalOffset: effectiveRestingVerticalOffset
        )
    }

    override var accessibilityValue: String? {
        get { "\(Int((zoomScale * 100).rounded()))%" }
        set {}
    }

    /// True while two fingers are on the pinch recognizer or UIKit is actively
    /// zooming/bouncing this scroll view, so an outer system `.zoom` transition
    /// never mistakes a below-fit pinch for an interactive dismiss gesture.
    var isPinchGestureActive: Bool {
        if isZooming || isZoomBouncing {
            return true
        }
        guard let pinch = pinchGestureRecognizer else { return false }
        if pinch.numberOfTouches >= 2 {
            return true
        }
        return pinch.state == .began || pinch.state == .changed
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer {
            // Fitted: one finger belongs to the outer pager, the pull-down
            // close and the leading-edge back swipe.
            return PhoneMediaViewerGesturePolicy.isZoomed(zoomScale)
        }
        if gestureRecognizer === pinchGestureRecognizer {
            return isZoomInteractionEnabled
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    private static func makeImageView() -> UIImageView {
        let view = UIImageView()
        view.contentMode = .scaleAspectFill
        view.clipsToBounds = true
        view.isAccessibilityElement = false
        return view
    }
}

// MARK: - Native UIKit Full-Screen Photo Pager

/// Full-screen horizontal photo pager backed by UIKit's paging `UICollectionView`
/// with a `PhoneMediaViewerGesturePolicy.interPageSpacing` (40 pt) gap between
/// pages, aligning with Apple Photos:
/// - Synchronous Frame-0 landing on the initial photo (no `onAppear` `scrollTo`
///   or `deferred-fix`).
/// - Immediate 50% midpoint page switch during a slow drag so the header &
///   metadata update before finger release.
/// - Every page cell directly hosts a reused `PhoneZoomingScrollView` so pinch,
///   double-tap, zoomed pan, and below-fit rubber-band bounce run natively in
///   UIKit without SwiftUI body churn.
struct PhonePhotoPagerView: UIViewRepresentable {
    let photoIDs: [String]
    let activePhotoID: String
    let viewportSize: CGSize
    let displayScale: CGFloat
    let activeThumbnailEdition: Int
    let isScrollEnabled: Bool
    let isZoomEnabled: Bool
    let reduceMotion: Bool
    let resetZoomToken: Int
    let isRightToLeft: Bool
    let thumbnails: PhoneThumbnails
    var customImageLoader: PhoneLocalPhotoImageLoader? = nil
    let activePlaybackOverlay: AnyView?
    var restingVerticalOffset: CGFloat = 0
    var knownAspectRatio: ((String) -> Double?)? = nil
    let onActivePhotoIDChange: (String) -> Void
    let onBrightnessChange: (Double?) -> Void
    let onAspectRatioChange: (String, Double) -> Void
    let onZoomStateChange: (Bool) -> Void
    let onZoomGestureBegan: () -> Void
    let onWillZoomIn: () -> Void
    let onPinchBelowFitRelease: () -> Void
    let onSingleTap: () -> Void
    var onPinchStateProviderReady: ((@escaping () -> Bool) -> Void)? = nil
    var onZoomStateProviderReady: ((@escaping () -> Bool) -> Void)? = nil

    func makeUIView(context: Context) -> PhonePhotoPagerContainerView {
        let container = PhonePhotoPagerContainerView(frame: CGRect(origin: .zero, size: viewportSize))
        apply(to: container)
        onPinchStateProviderReady? { [weak container] in
            container?.isActiveCellPinching ?? false
        }
        onZoomStateProviderReady? { [weak container] in
            container?.isActiveCellZoomed ?? false
        }
        return container
    }

    func updateUIView(_ container: PhonePhotoPagerContainerView, context: Context) {
        apply(to: container)
        onPinchStateProviderReady? { [weak container] in
            container?.isActiveCellPinching ?? false
        }
        onZoomStateProviderReady? { [weak container] in
            container?.isActiveCellZoomed ?? false
        }
    }

    static func dismantleUIView(_ container: PhonePhotoPagerContainerView, coordinator: ()) {
        container.tearDown()
    }

    private func apply(to container: PhonePhotoPagerContainerView) {
        container.apply(
            PhonePhotoPagerConfiguration(
                photoIDs: photoIDs,
                activePhotoID: activePhotoID,
                viewportSize: viewportSize,
                displayScale: displayScale,
                activeThumbnailEdition: activeThumbnailEdition,
                isScrollEnabled: isScrollEnabled,
                isZoomEnabled: isZoomEnabled,
                reduceMotion: reduceMotion,
                resetZoomToken: resetZoomToken,
                isRightToLeft: isRightToLeft,
                thumbnails: thumbnails,
                customImageLoader: customImageLoader,
                activePlaybackOverlay: activePlaybackOverlay,
                restingVerticalOffset: restingVerticalOffset,
                knownAspectRatio: knownAspectRatio,
                onActivePhotoIDChange: onActivePhotoIDChange,
                onBrightnessChange: onBrightnessChange,
                onAspectRatioChange: onAspectRatioChange,
                onZoomStateChange: onZoomStateChange,
                onZoomGestureBegan: onZoomGestureBegan,
                onWillZoomIn: onWillZoomIn,
                onPinchBelowFitRelease: onPinchBelowFitRelease,
                onSingleTap: onSingleTap
            )
        )
    }
}

struct PhonePhotoPagerConfiguration {
    let photoIDs: [String]
    let activePhotoID: String
    let viewportSize: CGSize
    let displayScale: CGFloat
    let activeThumbnailEdition: Int
    let isScrollEnabled: Bool
    let isZoomEnabled: Bool
    let reduceMotion: Bool
    let resetZoomToken: Int
    let isRightToLeft: Bool
    let thumbnails: PhoneThumbnails
    var customImageLoader: PhoneLocalPhotoImageLoader? = nil
    let activePlaybackOverlay: AnyView?
    var restingVerticalOffset: CGFloat = 0
    var knownAspectRatio: ((String) -> Double?)? = nil
    let onActivePhotoIDChange: (String) -> Void
    let onBrightnessChange: (Double?) -> Void
    let onAspectRatioChange: (String, Double) -> Void
    let onZoomStateChange: (Bool) -> Void
    let onZoomGestureBegan: () -> Void
    let onWillZoomIn: () -> Void
    let onPinchBelowFitRelease: () -> Void
    let onSingleTap: () -> Void
}

private final class PhonePhotoPagerFlowLayout: UICollectionViewFlowLayout {
    override var flipsHorizontallyInOppositeLayoutDirection: Bool { true }
}

/// Paging `UICollectionView` that yields vertical pull-downs cleanly to
/// `PhotoDismissPanGesture` while owning horizontal page drags.
final class PhonePagingCollectionView: UICollectionView {
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        let begins: Bool = allowsBeginning(gestureRecognizer)
        #if DEBUG
        if gestureRecognizer === panGestureRecognizer {
            PhotoPullLog.shared?.ask("pager", pan: panGestureRecognizer, begins: begins)
        }
        #endif
        return begins
    }

    private func allowsBeginning(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer {
            guard isScrollEnabled else { return false }
            let translation: CGPoint = panGestureRecognizer.translation(in: self)
            let absX: CGFloat = abs(translation.x)
            let absY: CGFloat = abs(translation.y)
            let downwardYieldRatio = CGFloat(PhotoZoomDismissPolicy.downwardAxisRatio)
            if translation.y > 0 {
                if absY >= absX * downwardYieldRatio && absY > 2 {
                    return false
                }
            } else if absY > absX && absY > 2 {
                return false
            }
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

@MainActor
final class PhonePhotoPagerContainerView: UIView, UICollectionViewDataSource, UICollectionViewDelegate {
    private let flowLayout = PhonePhotoPagerFlowLayout()
    let collectionView: PhonePagingCollectionView

    private var configuration: PhonePhotoPagerConfiguration?
    private(set) var photoIDs: [String] = []
    private var indexByPhotoID: [String: Int] = [:]
    private(set) var currentIndex: Int = 0
    private var lastAppliedActivePhotoID: String?
    private var pendingEmittedPhotoID: String?
    private var laidOutViewportSize: CGSize = .zero
    private var lastResetZoomToken: Int = 0
    private var isProgrammaticScroll: Bool = false

    override init(frame: CGRect) {
        flowLayout.scrollDirection = .horizontal
        flowLayout.minimumLineSpacing = 0
        flowLayout.minimumInteritemSpacing = 0
        collectionView = PhonePagingCollectionView(frame: .zero, collectionViewLayout: flowLayout)
        super.init(frame: frame)

        backgroundColor = .clear
        clipsToBounds = true

        collectionView.backgroundColor = .clear
        collectionView.topEdgeEffect.isHidden = true
        collectionView.bottomEdgeEffect.isHidden = true
        collectionView.leftEdgeEffect.isHidden = true
        collectionView.rightEdgeEffect.isHidden = true
        collectionView.isPagingEnabled = true
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.showsVerticalScrollIndicator = false
        collectionView.alwaysBounceVertical = false
        collectionView.alwaysBounceHorizontal = false
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.decelerationRate = .fast
        collectionView.delaysContentTouches = false
        collectionView.canCancelContentTouches = true
        collectionView.accessibilityIdentifier = "writing.pager"
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(PhonePhotoPagerCell.self, forCellWithReuseIdentifier: PhonePhotoPagerCell.reuseIdentifier)
        addSubview(collectionView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let effectiveSize: CGSize = bounds.width > 0 && bounds.height > 0
            ? bounds.size
            : (configuration?.viewportSize ?? .zero)
        guard effectiveSize.width > 0, effectiveSize.height > 0 else { return }
        if !Self.isSame(effectiveSize, laidOutViewportSize) {
            updateCollectionGeometry(for: effectiveSize)
            snapToCurrentIndex(viewportWidth: effectiveSize.width)
        }
    }

    func apply(_ next: PhonePhotoPagerConfiguration) {
        let previous: PhonePhotoPagerConfiguration? = configuration
        configuration = next

        let effectiveViewport: CGSize = (bounds.width > 0 && bounds.height > 0)
            ? bounds.size
            : next.viewportSize
        let idsChanged: Bool = next.photoIDs != photoIDs
        let rtlChanged: Bool = previous?.isRightToLeft != next.isRightToLeft
        let sizeChanged: Bool = !Self.isSame(effectiveViewport, laidOutViewportSize)
        let resetChanged: Bool = next.resetZoomToken != lastResetZoomToken
        let isInteracting: Bool = collectionView.isTracking || collectionView.isDragging || collectionView.isDecelerating

        // Reconcile pending async page-switch emission so an unrelated
        // `updateUIView` arriving before SwiftUI consumes `onActivePhotoIDChange`
        // never snaps the pager back to the previous page.
        if let pending = pendingEmittedPhotoID {
            if next.activePhotoID == pending {
                pendingEmittedPhotoID = nil
            } else if next.activePhotoID != lastAppliedActivePhotoID {
                // Genuine external programmatic navigation to a different photo.
                pendingEmittedPhotoID = nil
            }
        }
        lastAppliedActivePhotoID = next.activePhotoID

        if rtlChanged {
            collectionView.semanticContentAttribute = next.isRightToLeft ? .forceRightToLeft : .forceLeftToRight
        }

        if sizeChanged, effectiveViewport.width > 0, effectiveViewport.height > 0 {
            updateCollectionGeometry(for: effectiveViewport)
        }

        if idsChanged {
            photoIDs = next.photoIDs
            rebuildIndexLookup()
        }

        let effectiveActiveID: String = pendingEmittedPhotoID ?? next.activePhotoID
        let targetIndex: Int = indexByPhotoID[effectiveActiveID]
            ?? indexByPhotoID[next.activePhotoID]
            ?? 0

        if idsChanged || rtlChanged {
            currentIndex = targetIndex
            collectionView.reloadData()
            // Position contentOffset BEFORE `layoutIfNeeded()` so UIKit
            // materializes only page `targetIndex` and never dequeues/decodes
            // page 0 when opening page K > 0.
            snapToCurrentIndex(viewportWidth: effectiveViewport.width)
            collectionView.layoutIfNeeded()
            if effectiveViewport.width > 0, !photoIDs.isEmpty {
                let expectedX: CGFloat = PhoneMediaViewerGesturePolicy.pageOffsetX(
                    forIndex: currentIndex,
                    viewportWidth: effectiveViewport.width,
                    pageCount: photoIDs.count
                )
                if abs(collectionView.contentOffset.x - expectedX) > 0.5 {
                    snapToCurrentIndex(viewportWidth: effectiveViewport.width)
                    collectionView.layoutIfNeeded()
                }
            }
        } else if sizeChanged {
            currentIndex = targetIndex
            snapToCurrentIndex(viewportWidth: effectiveViewport.width)
            collectionView.layoutIfNeeded()
        } else if !isInteracting, pendingEmittedPhotoID == nil, targetIndex != currentIndex {
            currentIndex = targetIndex
            snapToCurrentIndex(viewportWidth: effectiveViewport.width)
            collectionView.layoutIfNeeded()
        }

        collectionView.isScrollEnabled = next.isScrollEnabled && photoIDs.count > 1

        if resetChanged {
            lastResetZoomToken = next.resetZoomToken
            if let cell = activeCell {
                cell.coordinator.resetZoom(animated: !next.reduceMotion)
            }
        }

        refreshVisibleCells(with: next, viewportSize: effectiveViewport)
        updateAccessibility()
    }

    func tearDown() {
        for case let cell as PhonePhotoPagerCell in collectionView.visibleCells {
            cell.cancelLoadingAndOverlay()
        }
    }

    /// Exposed for unit tests inspecting inter-page geometry.
    var activeCell: PhonePhotoPagerCell? {
        guard photoIDs.indices.contains(currentIndex) else { return nil }
        return collectionView.cellForItem(at: IndexPath(item: currentIndex, section: 0)) as? PhonePhotoPagerCell
    }

    /// Synchronous check used by the outer system `.zoom` transition so a
    /// two-finger pinch below 1.0x rubber-bands inside `PhoneZoomingScrollView`
    /// instead of starting zoom dismissal.
    var isActiveCellPinching: Bool {
        if let active = activeCell, active.scrollView.isPinchGestureActive {
            return true
        }
        for case let cell as PhonePhotoPagerCell in collectionView.visibleCells where cell.scrollView.isPinchGestureActive {
            return true
        }
        return false
    }

    /// Synchronous check used by the outer system `.zoom` transition so
    /// downward panning right after double-tap or pinch zoom never races
    /// SwiftUI's async `@State` propagation and triggers zoom dismissal.
    var isActiveCellZoomed: Bool {
        if let active = activeCell,
           PhoneMediaViewerGesturePolicy.isZoomed(active.scrollView.zoomScale) {
            return true
        }
        for case let cell as PhonePhotoPagerCell in collectionView.visibleCells
        where PhoneMediaViewerGesturePolicy.isZoomed(cell.scrollView.zoomScale) {
            return true
        }
        return false
    }

    // MARK: Geometry & Positioning

    private func updateCollectionGeometry(for viewportSize: CGSize) {
        laidOutViewportSize = viewportSize
        let gap: CGFloat = PhoneMediaViewerGesturePolicy.interPageSpacing
        let strideWidth: CGFloat = PhoneMediaViewerGesturePolicy.pageStride(viewportWidth: viewportSize.width)
        collectionView.frame = CGRect(
            x: -gap * 0.5,
            y: 0,
            width: strideWidth,
            height: viewportSize.height
        )
        let newSize = CGSize(width: strideWidth, height: viewportSize.height)
        if !Self.isSame(flowLayout.itemSize, newSize) {
            flowLayout.itemSize = newSize
            flowLayout.invalidateLayout()
        }
    }

    private func rebuildIndexLookup() {
        var lookup: [String: Int] = [:]
        lookup.reserveCapacity(photoIDs.count)
        for (index, id) in photoIDs.enumerated() where lookup[id] == nil {
            lookup[id] = index
        }
        indexByPhotoID = lookup
    }

    private func snapToCurrentIndex(viewportWidth: CGFloat) {
        guard viewportWidth > 0, !photoIDs.isEmpty else { return }
        let offsetX: CGFloat = PhoneMediaViewerGesturePolicy.pageOffsetX(
            forIndex: currentIndex,
            viewportWidth: viewportWidth,
            pageCount: photoIDs.count
        )
        isProgrammaticScroll = true
        collectionView.contentOffset = CGPoint(x: offsetX, y: 0)
        isProgrammaticScroll = false
    }

    private func refreshVisibleCells(with config: PhonePhotoPagerConfiguration, viewportSize: CGSize) {
        let activeID: String = photoIDs.indices.contains(currentIndex) ? photoIDs[currentIndex] : config.activePhotoID
        for case let cell as PhonePhotoPagerCell in collectionView.visibleCells {
            guard let indexPath = collectionView.indexPath(for: cell),
                  photoIDs.indices.contains(indexPath.item) else { continue }
            let pageID: String = photoIDs[indexPath.item]
            configureCell(cell, pageID: pageID, activeID: activeID, config: config, viewportSize: viewportSize)
        }
    }

    private func configureCell(
        _ cell: PhonePhotoPagerCell,
        pageID: String,
        activeID: String,
        config: PhonePhotoPagerConfiguration,
        viewportSize: CGSize
    ) {
        let isActive: Bool = pageID == activeID
        // Attach a video/Live Photo overlay ONLY when SwiftUI's current
        // configuration actually belongs to this photo; never leak the
        // previous photo's player onto the incoming page during a 50% crossing.
        let cellOverlay: AnyView? = (isActive && pageID == config.activePhotoID)
            ? config.activePlaybackOverlay
            : nil
        cell.configure(
            photoID: pageID,
            isActivePage: isActive,
            viewportSize: viewportSize,
            displayScale: config.displayScale,
            isZoomEnabled: isActive && config.isZoomEnabled,
            reduceMotion: config.reduceMotion,
            thumbnails: config.thumbnails,
            customImageLoader: config.customImageLoader,
            overlay: cellOverlay,
            restingVerticalOffset: isActive ? config.restingVerticalOffset : 0,
            knownAspectRatio: config.knownAspectRatio?(pageID),
            onBrightnessChange: { [weak self] (brightness: Double?) in
                guard let self, self.currentPhotoID == pageID else { return }
                self.configuration?.onBrightnessChange(brightness)
            },
            onAspectRatioChange: { [weak self] (ratio: Double) in
                self?.configuration?.onAspectRatioChange(pageID, ratio)
            },
            onZoomStateChange: { [weak self] (zoomed: Bool) in
                guard let self, self.currentPhotoID == pageID else { return }
                self.configuration?.onZoomStateChange(zoomed)
            },
            onZoomGestureBegan: { [weak self] in
                guard let self, self.currentPhotoID == pageID else { return }
                self.configuration?.onZoomGestureBegan()
            },
            onWillZoomIn: { [weak self] in
                guard let self, self.currentPhotoID == pageID else { return }
                self.configuration?.onWillZoomIn()
            },
            onPinchBelowFitRelease: { [weak self] in
                guard let self, self.currentPhotoID == pageID else { return }
                self.configuration?.onPinchBelowFitRelease()
            },
            onSingleTap: { [weak self] in
                guard let self, self.currentPhotoID == pageID else { return }
                self.configuration?.onSingleTap()
            }
        )
    }

    private var currentPhotoID: String? {
        photoIDs.indices.contains(currentIndex) ? photoIDs[currentIndex] : nil
    }

    private func updateAccessibility() {
        let gapInt = Int(PhoneMediaViewerGesturePolicy.interPageSpacing.rounded())
        let displayIndex: Int = photoIDs.isEmpty ? 0 : (currentIndex + 1)
        collectionView.accessibilityValue = "\(displayIndex)/\(photoIDs.count)|gap=\(gapInt)"
    }

    // MARK: UICollectionViewDataSource

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        photoIDs.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        guard let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: PhonePhotoPagerCell.reuseIdentifier,
            for: indexPath
        ) as? PhonePhotoPagerCell else {
            return UICollectionViewCell()
        }
        guard let config = configuration, photoIDs.indices.contains(indexPath.item) else {
            return cell
        }
        let pageID: String = photoIDs[indexPath.item]
        let activeID: String = currentPhotoID ?? config.activePhotoID
        let viewportSize: CGSize = laidOutViewportSize.width > 0 ? laidOutViewportSize : config.viewportSize
        configureCell(cell, pageID: pageID, activeID: activeID, config: config, viewportSize: viewportSize)
        return cell
    }

    func collectionView(
        _ collectionView: UICollectionView,
        didEndDisplaying cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        guard let pagerCell = cell as? PhonePhotoPagerCell else { return }
        pagerCell.cancelLoad()
        pagerCell.coordinator.resetZoom(animated: false)
    }

    // MARK: UIScrollViewDelegate (Live 50% Midpoint Switch)

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isProgrammaticScroll,
              photoIDs.count > 1,
              scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating else { return }
        syncActiveIndexFromScrollOffset()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard !decelerate else { return }
        settleActiveIndex()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        settleActiveIndex()
    }

    private func syncActiveIndexFromScrollOffset() {
        let viewportWidth: CGFloat = laidOutViewportSize.width > 0
            ? laidOutViewportSize.width
            : (configuration?.viewportSize.width ?? 0)
        guard viewportWidth > 0, photoIDs.count > 1 else { return }
        let nextIndex: Int = PhoneMediaViewerGesturePolicy.activePageIndex(
            contentOffsetX: collectionView.contentOffset.x,
            viewportWidth: viewportWidth,
            pageCount: photoIDs.count
        )
        guard nextIndex != currentIndex else { return }
        currentIndex = nextIndex
        updateAccessibility()
        let nextID: String = photoIDs[nextIndex]
        pendingEmittedPhotoID = nextID
        if let config = configuration {
            let viewportSize: CGSize = laidOutViewportSize.width > 0 ? laidOutViewportSize : config.viewportSize
            refreshVisibleCells(with: config, viewportSize: viewportSize)
            let callback = config.onActivePhotoIDChange
            DispatchQueue.main.async {
                callback(nextID)
            }
        }
    }

    private func settleActiveIndex() {
        syncActiveIndexFromScrollOffset()
        if let config = configuration {
            let viewportSize: CGSize = laidOutViewportSize.width > 0 ? laidOutViewportSize : config.viewportSize
            refreshVisibleCells(with: config, viewportSize: viewportSize)
        }
    }

    private static func isSame(_ a: CGSize, _ b: CGSize) -> Bool {
        abs(a.width - b.width) <= 0.5 && abs(a.height - b.height) <= 0.5
    }
}

/// One cell of `PhonePhotoPagerContainerView`: owns a reused
/// `PhoneZoomingScrollView` inset horizontally by `interPageSpacing / 2` on
/// each side so consecutive pages show a crisp 40 pt gap while dragging.
@MainActor
final class PhonePhotoPagerCell: UICollectionViewCell {
    static let reuseIdentifier = "PhonePhotoPagerCell"

    let scrollView = PhoneZoomingScrollView(frame: .zero)
    let coordinator: PhoneNativeZoomScrollView.Coordinator

    private(set) var photoID: String?
    private var isActivePage: Bool = false
    private var loadedKey: String?
    private var sharpPhotoID: String?
    private var sharpImage: UIImage?
    private var sharpVisible: Bool = false
    private var sampledBrightnessPhotoID: String?
    private var loadTask: Task<Void, Never>?
    private var brightnessTask: Task<Void, Never>?

    override init(frame: CGRect) {
        coordinator = PhoneNativeZoomScrollView.Coordinator(
            onZoomStateChange: { _ in },
            onWillZoomIn: {},
            onSingleTap: {}
        )
        super.init(frame: frame)

        backgroundColor = .clear
        contentView.backgroundColor = .clear

        scrollView.delegate = coordinator
        scrollView.clipsToBounds = true
        coordinator.scrollView = scrollView

        let doubleTap = UITapGestureRecognizer(
            target: coordinator,
            action: #selector(PhoneNativeZoomScrollView.Coordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2
        let singleTap = UITapGestureRecognizer(
            target: coordinator,
            action: #selector(PhoneNativeZoomScrollView.Coordinator.handleSingleTap(_:))
        )
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        contentView.addSubview(scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let gap: CGFloat = PhoneMediaViewerGesturePolicy.interPageSpacing
        let targetFrame = CGRect(
            x: gap * 0.5,
            y: 0,
            width: max(0, contentView.bounds.width - gap),
            height: contentView.bounds.height
        )
        if scrollView.frame != targetFrame {
            scrollView.frame = targetFrame
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelLoadingAndOverlay()
        photoID = nil
        isActivePage = false
        loadedKey = nil
        sharpPhotoID = nil
        sharpImage = nil
        sharpVisible = false
        sampledBrightnessPhotoID = nil
        scrollView.accessibilityIdentifier = nil
        scrollView.setRestingVerticalOffset(0, animated: false)
        scrollView.setZoomScale(PhoneMediaViewerGesturePolicy.minimumZoomScale, animated: false)
    }

    func cancelLoad() {
        loadTask?.cancel()
        loadTask = nil
        brightnessTask?.cancel()
        brightnessTask = nil
        if sharpImage == nil {
            loadedKey = nil
        }
    }

    func cancelLoadingAndOverlay() {
        loadTask?.cancel()
        loadTask = nil
        brightnessTask?.cancel()
        brightnessTask = nil
        coordinator.setOverlay(nil)
    }

    func configure(
        photoID: String,
        isActivePage: Bool,
        viewportSize: CGSize,
        displayScale: CGFloat,
        isZoomEnabled: Bool,
        reduceMotion: Bool,
        thumbnails: PhoneThumbnails,
        customImageLoader: PhoneLocalPhotoImageLoader? = nil,
        overlay: AnyView?,
        restingVerticalOffset: CGFloat = 0,
        knownAspectRatio: Double? = nil,
        onBrightnessChange: @escaping (Double?) -> Void,
        onAspectRatioChange: @escaping (Double) -> Void,
        onZoomStateChange: @escaping (Bool) -> Void,
        onZoomGestureBegan: @escaping () -> Void,
        onWillZoomIn: @escaping () -> Void,
        onPinchBelowFitRelease: @escaping () -> Void,
        onSingleTap: @escaping () -> Void
    ) {
        let photoChanged: Bool = self.photoID != photoID
        self.photoID = photoID
        self.isActivePage = isActivePage

        coordinator.onZoomStateChange = onZoomStateChange
        coordinator.onZoomGestureBegan = onZoomGestureBegan
        coordinator.onWillZoomIn = onWillZoomIn
        coordinator.onPinchBelowFitRelease = onPinchBelowFitRelease
        coordinator.onSingleTap = onSingleTap
        coordinator.reduceMotion = reduceMotion
        scrollView.isZoomInteractionEnabled = isZoomEnabled
        scrollView.accessibilityIdentifier = isActivePage ? "writing.zoom" : nil

        let gap: CGFloat = PhoneMediaViewerGesturePolicy.interPageSpacing
        let targetFrame = CGRect(x: gap * 0.5, y: 0, width: viewportSize.width, height: viewportSize.height)
        if scrollView.frame != targetFrame {
            scrollView.frame = targetFrame
        }

        if photoChanged {
            sharpPhotoID = nil
            sharpImage = nil
            sharpVisible = false
            sampledBrightnessPhotoID = nil
            loadedKey = nil
            brightnessTask?.cancel()
            brightnessTask = nil
            scrollView.setRestingVerticalOffset(restingVerticalOffset, animated: false)
        } else {
            scrollView.setRestingVerticalOffset(restingVerticalOffset, animated: !reduceMotion)
        }

        let targetLongEdge: Int = PhoneThumbnails.quantizedScreenLongEdge(for: viewportSize, scale: displayScale)
        let edition: Int = customImageLoader != nil
            ? customImageLoader!.edition(photoID)
            : thumbnails.edition(of: photoID)
        let nextLoadKey = "\(photoID)-\(targetLongEdge)-\(edition)"
        let ramImage: UIImage? = customImageLoader != nil
            ? customImageLoader!.bestCachedImage(photoID)
            : thumbnails.bestCachedImage(for: photoID)

        if let cachedSharp = Self.cachedSharpImage(
            for: photoID,
            targetLongEdge: targetLongEdge,
            ramFallback: ramImage,
            thumbnails: thumbnails,
            customImageLoader: customImageLoader
        ) {
            sharpPhotoID = photoID
            sharpImage = cachedSharp
            sharpVisible = true
        }

        let activeSharp: UIImage? = (sharpPhotoID == photoID) ? sharpImage : nil
        let isDemo: Bool = customImageLoader != nil
            ? customImageLoader!.isSyntheticDemo(photoID)
            : thumbnails.isSyntheticDemo(photoID: photoID)
        let resolvedDemoAspect: Double? = isDemo
            ? (customImageLoader != nil
                ? customImageLoader!.displayAspectRatio(photoID, knownAspectRatio)
                : thumbnails.displayAspectRatio(for: photoID, shelfAspectRatio: knownAspectRatio))
            : nil
        let preferredAspect: Double? = isDemo ? resolvedDemoAspect : (activeSharp == nil ? knownAspectRatio : nil)
        coordinator.configure(
            photoID: photoID,
            ramImage: ramImage,
            sharpImage: activeSharp,
            sharpVisible: sharpVisible,
            viewportSize: viewportSize,
            animation: photoChanged ? nil : Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion),
            preferredAspectRatio: preferredAspect
        )
        coordinator.setOverlay(overlay)

        if loadedKey == nextLoadKey {
            // Re-sample brightness when a preloaded neighbor becomes active
            // without re-running high-res decoding.
            if isActivePage, sampledBrightnessPhotoID != photoID, let image = activeSharp ?? ramImage {
                brightnessTask?.cancel()
                brightnessTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.sampleBrightnessIfActive(
                        image,
                        photoID: photoID,
                        onBrightnessChange: onBrightnessChange
                    )
                }
            }
            return
        }
        loadedKey = nextLoadKey
        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.loadHighRes(
                photoID: photoID,
                targetLongEdge: targetLongEdge,
                viewportSize: viewportSize,
                reduceMotion: reduceMotion,
                thumbnails: thumbnails,
                customImageLoader: customImageLoader,
                knownAspectRatio: knownAspectRatio,
                onAspectRatioChange: onAspectRatioChange,
                onBrightnessChange: onBrightnessChange
            )
        }
    }

    private func loadHighRes(
        photoID: String,
        targetLongEdge: Int,
        viewportSize: CGSize,
        reduceMotion: Bool,
        thumbnails: PhoneThumbnails,
        customImageLoader: PhoneLocalPhotoImageLoader?,
        knownAspectRatio: Double?,
        onAspectRatioChange: @escaping (Double) -> Void,
        onBrightnessChange: @escaping (Double?) -> Void
    ) async {
        guard targetLongEdge > 0 else { return }
        let startedAt = ContinuousClock.now
        let ramThumbnail: UIImage? = customImageLoader != nil
            ? customImageLoader!.bestCachedImage(photoID)
            : thumbnails.bestCachedImage(for: photoID)
        let hadRAMThumbnail: Bool = ramThumbnail != nil
        let isDemo: Bool = customImageLoader != nil
            ? customImageLoader!.isSyntheticDemo(photoID)
            : thumbnails.isSyntheticDemo(photoID: photoID)
        let preferredAspect: Double? = isDemo
            ? (customImageLoader != nil
                ? customImageLoader!.displayAspectRatio(photoID, knownAspectRatio)
                : thumbnails.displayAspectRatio(for: photoID, shelfAspectRatio: knownAspectRatio))
            : nil

        if let cachedSharp = Self.cachedSharpImage(
            for: photoID,
            targetLongEdge: targetLongEdge,
            ramFallback: ramThumbnail,
            thumbnails: thumbnails,
            customImageLoader: customImageLoader
        ) {
            sharpPhotoID = photoID
            sharpImage = cachedSharp
            sharpVisible = true
            if let preferredAspect, preferredAspect.isFinite, preferredAspect > 0 {
                onAspectRatioChange(preferredAspect)
            } else {
                Self.reportAspectRatio(of: cachedSharp, to: onAspectRatioChange)
            }
            coordinator.configure(
                photoID: photoID,
                ramImage: ramThumbnail,
                sharpImage: cachedSharp,
                sharpVisible: true,
                viewportSize: viewportSize,
                animation: nil,
                preferredAspectRatio: preferredAspect
            )
            await sampleBrightnessIfActive(cachedSharp, photoID: photoID, onBrightnessChange: onBrightnessChange)
            return
        }

        if PhoneHighResLoadPolicy.shouldDeferDecodeBehindTransition(
            isActivePage: isActivePage,
            hasRAMThumbnail: hadRAMThumbnail
        ) {
            await TransitionFreezeGate.shared.waitUntilSettled()
            guard !Task.isCancelled, self.photoID == photoID else { return }
        }

        let loadedImage: UIImage?
        if let customImageLoader {
            loadedImage = await customImageLoader.loadImage(photoID, targetLongEdge)
        } else {
            loadedImage = await thumbnails.image(for: photoID, longEdgePixels: targetLongEdge)
        }
        guard let loaded: UIImage = loadedImage else {
            return
        }
        guard !Task.isCancelled, self.photoID == photoID else { return }

        if PhoneHighResLoadPolicy.shouldWaitForTransitionBeforeReveal(
            hasRAMThumbnail: hadRAMThumbnail,
            reduceMotion: reduceMotion
        ) {
            await TransitionFreezeGate.shared.waitUntilSettled()
            guard !Task.isCancelled, self.photoID == photoID else { return }
            let parts = startedAt.duration(to: .now).components
            let elapsed: Double = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
            let wait: Double = WritingPageLayout.sharpRevealDelay(elapsed: elapsed)
            if wait > 0 {
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled, self.photoID == photoID else { return }
            }
        }

        if let preferredAspect, preferredAspect.isFinite, preferredAspect > 0 {
            onAspectRatioChange(preferredAspect)
        } else {
            Self.reportAspectRatio(of: loaded, to: onAspectRatioChange)
        }

        sharpPhotoID = photoID
        sharpImage = loaded
        sharpVisible = true
        let refreshedRAM: UIImage? = customImageLoader != nil
            ? customImageLoader!.bestCachedImage(photoID)
            : thumbnails.bestCachedImage(for: photoID)
        coordinator.configure(
            photoID: photoID,
            ramImage: refreshedRAM,
            sharpImage: loaded,
            sharpVisible: true,
            viewportSize: viewportSize,
            animation: hadRAMThumbnail && !reduceMotion
                ? Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)
                : nil,
            preferredAspectRatio: preferredAspect
        )
        await sampleBrightnessIfActive(loaded, photoID: photoID, onBrightnessChange: onBrightnessChange)
    }

    private func sampleBrightnessIfActive(
        _ image: UIImage,
        photoID: String,
        onBrightnessChange: @escaping (Double?) -> Void
    ) async {
        guard isActivePage, self.photoID == photoID else { return }
        sampledBrightnessPhotoID = photoID
        let brightness: Double? = await Self.samplePlaneRegionBrightness(of: image)
        guard !Task.isCancelled, isActivePage, self.photoID == photoID else { return }
        onBrightnessChange(brightness)
    }

    private static func cachedSharpImage(
        for photoID: String,
        targetLongEdge: Int,
        ramFallback: UIImage?,
        thumbnails: PhoneThumbnails,
        customImageLoader: PhoneLocalPhotoImageLoader?
    ) -> UIImage? {
        let exact: UIImage?
        if let customImageLoader {
            exact = customImageLoader.exactCachedImage(photoID, targetLongEdge)
        } else {
            exact = thumbnails.cachedImage(for: photoID, longEdgePixels: targetLongEdge)
        }
        if let exact {
            return exact
        }
        if let ramFallback,
           let cgImage = ramFallback.cgImage,
           PhoneHighResLoadPolicy.isAlreadySharpEnough(
               pixelWidth: cgImage.width,
               pixelHeight: cgImage.height,
               targetLongEdge: targetLongEdge
           ) {
            return ramFallback
        }
        return nil
    }

    private static func reportAspectRatio(of image: UIImage, to callback: (Double) -> Void) {
        let width: Double = Double(image.size.width)
        let height: Double = Double(image.size.height)
        guard width > 0, height > 0 else { return }
        let ratio: Double = width / height
        guard ratio.isFinite, ratio > 0 else { return }
        callback(ratio)
    }

    private nonisolated static func samplePlaneRegionBrightness(of image: UIImage) async -> Double? {
        guard let cgImage = image.cgImage else { return nil }
        return await Task.detached(priority: .utility) { () -> Double? in
            let width = Double(cgImage.width)
            let height = Double(cgImage.height)
            guard width > 0, height > 0 else { return nil }
            let boxAspect: Double = PaperPlaneIntro.artworkBox.height / PaperPlaneIntro.artworkBox.width
            let sampleWidth: Double = width * PaperPlaneIntro.sentWidth
            let sampleHeight: Double = min(height, sampleWidth * boxAspect)
            let cropRect = CGRect(
                x: max(0, (width - sampleWidth) / 2),
                y: max(0, height * PaperPlaneIntro.sentCentre - sampleHeight / 2),
                width: min(width, sampleWidth),
                height: min(height, sampleHeight)
            ).integral
            let source: CGImage = cgImage.cropping(to: cropRect) ?? cgImage
            let side = 16
            var bytes = [UInt8](repeating: 0, count: side * side * 4)
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                    data: &bytes,
                    width: side,
                    height: side,
                    bitsPerComponent: 8,
                    bytesPerRow: side * 4,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return nil }
            context.interpolationQuality = .low
            context.draw(source, in: CGRect(x: 0, y: 0, width: side, height: side))
            return WritingPageLayout.meanLuminance(rgbaBytes: bytes)
        }.value
    }
}

/// Pure scheduling rules for full-screen high-resolution decoding in
/// `PhonePhotoPagerCell` (S-16 / tech #11):
/// - Any already-resident bitmap whose pixel long edge meets `targetLongEdge`
///   mounts on frame 0 without waiting on `TransitionFreezeGate`.
/// - Active pages begin off-main-thread decoding immediately so I/O and JPEG
///   decode overlap the opening transition, gating only the main-thread swap
///   when a RAM preview is already visible.
/// - Offscreen neighbor pages still defer decoding behind active transitions.
enum PhoneHighResLoadPolicy {
    static func isAlreadySharpEnough(
        pixelWidth: Int,
        pixelHeight: Int,
        targetLongEdge: Int
    ) -> Bool {
        guard targetLongEdge > 0, pixelWidth > 0, pixelHeight > 0 else { return false }
        return max(pixelWidth, pixelHeight) >= targetLongEdge
    }

    static func shouldDeferDecodeBehindTransition(
        isActivePage: Bool,
        hasRAMThumbnail: Bool
    ) -> Bool {
        !isActivePage
    }

    static func shouldWaitForTransitionBeforeReveal(
        hasRAMThumbnail: Bool,
        reduceMotion: Bool
    ) -> Bool {
        hasRAMThumbnail && !reduceMotion
    }
}
