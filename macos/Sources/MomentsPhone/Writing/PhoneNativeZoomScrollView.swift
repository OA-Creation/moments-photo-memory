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
struct PhoneNativeZoomScrollView: UIViewRepresentable {
    let photoID: String
    let ramImage: UIImage?
    let sharpImage: UIImage?
    let sharpVisible: Bool
    let viewportSize: CGSize
    let isZoomEnabled: Bool
    let reduceMotion: Bool
    let resetZoomToken: Int
    var overlay: AnyView? = nil
    let onZoomStateChange: (Bool) -> Void
    let onWillZoomIn: () -> Void
    let onSingleTap: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onZoomStateChange: onZoomStateChange,
            onWillZoomIn: onWillZoomIn,
            onSingleTap: onSingleTap
        )
    }

    func makeUIView(context: Context) -> PhoneZoomingScrollView {
        let scrollView = PhoneZoomingScrollView(frame: CGRect(origin: .zero, size: viewportSize))
        scrollView.delegate = context.coordinator
        scrollView.isZoomInteractionEnabled = isZoomEnabled

        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2
        let singleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleSingleTap(_:))
        )
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        let coordinator = context.coordinator
        coordinator.scrollView = scrollView
        coordinator.reduceMotion = reduceMotion
        coordinator.lastResetToken = resetZoomToken
        coordinator.configure(
            photoID: photoID,
            ramImage: ramImage,
            sharpImage: sharpImage,
            sharpVisible: sharpVisible,
            viewportSize: viewportSize,
            animation: nil
        )
        coordinator.setOverlay(overlay)
        return scrollView
    }

    func updateUIView(_ scrollView: PhoneZoomingScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onZoomStateChange = onZoomStateChange
        coordinator.onWillZoomIn = onWillZoomIn
        coordinator.onSingleTap = onSingleTap
        coordinator.reduceMotion = reduceMotion
        scrollView.isZoomInteractionEnabled = isZoomEnabled

        if coordinator.lastResetToken != resetZoomToken {
            coordinator.lastResetToken = resetZoomToken
            coordinator.resetZoom(animated: !reduceMotion)
        }

        coordinator.configure(
            photoID: photoID,
            ramImage: ramImage,
            sharpImage: sharpImage,
            sharpVisible: sharpVisible,
            viewportSize: viewportSize,
            // The sharp image's cross-fade and the fitted frame's change when
            // its aspect differs from the thumbnail's follow `Motion.fadeIn`,
            // the same as the SwiftUI cross-fade they replace (motion.md 6.1).
            animation: Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)
        )
        coordinator.setOverlay(overlay)
    }

    static func dismantleUIView(_ scrollView: PhoneZoomingScrollView, coordinator: Coordinator) {
        coordinator.setOverlay(nil)
    }

    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var scrollView: PhoneZoomingScrollView?
        var onZoomStateChange: (Bool) -> Void
        var onWillZoomIn: () -> Void
        var onSingleTap: () -> Void
        var reduceMotion: Bool = false
        var lastResetToken: Int = 0

        private var currentPhotoID: String?
        private var lastViewportSize: CGSize = .zero
        private var lastFittedSize: CGSize = .zero
        private var lastReportedZoomed: Bool = false
        private var overlayHost: UIHostingController<AnyView>?

        init(
            onZoomStateChange: @escaping (Bool) -> Void,
            onWillZoomIn: @escaping () -> Void,
            onSingleTap: @escaping () -> Void
        ) {
            self.onZoomStateChange = onZoomStateChange
            self.onWillZoomIn = onWillZoomIn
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
            animation: Animation?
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

            let referenceSize: CGSize = (sharpImage ?? ramImage)?.size ?? .zero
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
                  PhoneMediaViewerGesturePolicy.isZoomed(scrollView.zoomScale) else { return }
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
                scrollView.setZoomScale(PhoneMediaViewerGesturePolicy.minimumZoomScale, animated: animated)
                return
            }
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
            onWillZoomIn()
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            (scrollView as? PhoneZoomingScrollView)?.centerZoomContainer()
            reportZoomStateIfChanged(PhoneMediaViewerGesturePolicy.isZoomed(scrollView.zoomScale))
        }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            let settled: CGFloat = PhoneMediaViewerGesturePolicy.settledScale(scale)
            if settled != scale, settled == PhoneMediaViewerGesturePolicy.minimumZoomScale {
                scrollView.setZoomScale(settled, animated: !reduceMotion)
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

    override func layoutSubviews() {
        super.layoutSubviews()
        centerZoomContainer()
    }

    /// Sizes the zoomed layer (at the fitted scale) to `fitted` and centres it.
    func layOutFitted(_ fitted: CGSize) {
        zoomContainerView.transform = .identity
        zoomContainerView.frame = CGRect(origin: .zero, size: fitted)
        ramImageView.frame = zoomContainerView.bounds
        sharpImageView.frame = zoomContainerView.bounds
        contentSize = fitted
        centerZoomContainer()
    }

    func centerZoomContainer() {
        zoomContainerView.center = PhoneMediaViewerGesturePolicy.centeredContentCenter(
            contentSize: zoomContainerView.frame.size,
            viewportSize: bounds.size
        )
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
        view.contentMode = .scaleAspectFit
        view.clipsToBounds = true
        return view
    }
}
