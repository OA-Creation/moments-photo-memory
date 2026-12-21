import CoreText
import MomentsCore
import SwiftUI
import UIKit

/// One photo of the Moments grid, drawn by UIKit: the picture filling a
/// rounded square (the tier's corner), the favourite heart, who wrote about
/// it and the video or Live Photo badge, as `MomentsGridSection` drew them
/// in SwiftUI before (maple 2026-12-12).
///
/// The collection view's cells and the pinch's two drawings of the grid
/// (`MomentsGridPinchCanvas`) use this same view, so a photo looks the same
/// while the fingers move as when they lift.
///
/// Pictures follow the three flicker rules (docs/design/motion.md, 防闪三问):
/// the picture this tile loaded for its photo, else the exact size in
/// memory, else any size of the same photo in memory, on the first frame;
/// a new size or edition keeps the old picture until the sharper one fades
/// in; only another photo clears it.
@MainActor
final class MomentsPhotoTileView: UIView {
    /// Gentle warm-paper breathing half-cycle duration (shared `MotionTiming.breath`).
    static let breathingDuration: TimeInterval = MotionTiming.breath

    private let surface = UIView()
    private let imageView = UIImageView()
    // Collection cells and both pinch layers reuse these views once installed.
    // Insert in the original stacking order, whichever state arrives first.
    private var failure: (overlay: UIView, icon: UIImageView, retry: UIButton)?
    private var selectionWash: UIView?
    private var heart: UIImageView?
    private var writerDot: MomentsWriterDotView?
    private var mediaBadge: MomentsMediaBadgeView?
    private var selectionBadge: MomentsSelectionBadgeView?

    private(set) var photoID: String?
    private(set) var tier: MomentsGridZoomTier = .defaultTier
    private(set) var isSelecting = false
    private(set) var isTileSelected = false
    private(set) var isShowingFailedState = false
    private var hasMediaBadge = false
    private var loadFailed = false
    private var slot = ThumbnailSlot<UIImage>()
    /// The edition the slot's picture was loaded at.
    private var slotEdition: Int?
    private var loadTask: Task<Void, Never>?
    private var loadKey: String?
    private weak var thumbnails: PhoneThumbnails?
    private var displayScale: CGFloat = 3
    private var reduceMotion = false
    private var isBreathing = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        surface.backgroundColor = UIColor(Paper.well)
        surface.layer.cornerCurve = .continuous
        surface.clipsToBounds = true
        addSubview(surface)
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        surface.addSubview(imageView)

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (tile: MomentsPhotoTileView, _: UITraitCollection) in
            if let heart = tile.heart { Self.dropShadow(on: heart, opacity: 0.45, radius: 2) }
            tile.updateSelectionWashColor()
            tile.updateFailedColors()
        }
    }

    private func installFailureControls() {
        let failedOverlay = UIView()
        let failedIcon = UIImageView()
        let retryButton = UIButton(type: .system)
        failedOverlay.isHidden = true
        failedOverlay.isUserInteractionEnabled = true
        failedIcon.image = UIImage(systemName: "arrow.clockwise.icloud")
        failedIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body, scale: .medium)
        failedIcon.tintColor = UIColor(Paper.muted)
        failedIcon.contentMode = .scaleAspectFit
        failedOverlay.addSubview(failedIcon)

        var retryConfig = UIButton.Configuration.filled()
        retryConfig.title = String(localized: "Retry")
        retryConfig.image = UIImage(systemName: "arrow.clockwise")
        retryConfig.imagePadding = 4
        retryConfig.cornerStyle = .capsule
        retryConfig.baseBackgroundColor = UIColor(Paper.raised)
        retryConfig.baseForegroundColor = UIColor(Paper.ink)
        retryConfig.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 10, bottom: 5, trailing: 10)
        retryConfig.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .caption2)
        retryConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            let base = UIFont.preferredFont(forTextStyle: .caption2)
            let semibold = base.fontDescriptor.addingAttributes([
                .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.semibold],
            ])
            outgoing.font = UIFont(descriptor: semibold, size: 0)
            return outgoing
        }
        retryButton.configuration = retryConfig
        retryButton.accessibilityIdentifier = "phone.tile.retry"
        retryButton.addTarget(self, action: #selector(retryTapped), for: .touchUpInside)
        failedOverlay.addSubview(retryButton)
        surface.insertSubview(failedOverlay, aboveSubview: imageView)
        failure = (failedOverlay, failedIcon, retryButton)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isShowingFailedState, !isSelecting, let (failedOverlay, _, retryButton) = failure,
              !retryButton.isHidden, bounds.contains(point) else {
            return nil
        }
        // Expand invisible hit target to 44×44 pt (`PhoneMetrics.control`) so
        // tapping Retry never triggers cell navigation while keeping taps
        // elsewhere on the tile free for opening the photo.
        let minSide: CGFloat = PhoneMetrics.control
        let visualFrame: CGRect = retryButton.frame
        let dx: CGFloat = max(0, (minSide - visualFrame.width) / 2)
        let dy: CGFloat = max(0, (minSide - visualFrame.height) / 2)
        let hitRect: CGRect = visualFrame.insetBy(dx: -dx, dy: -dy)
        let pointInFailed: CGPoint = convert(point, to: failedOverlay)
        return hitRect.contains(pointInFailed) ? retryButton : nil
    }

    private func updateFailedColors() {
        guard let (_, failedIcon, retryButton) = failure else { return }
        failedIcon.tintColor = UIColor(Paper.muted)
        var config = retryButton.configuration
        config?.baseBackgroundColor = UIColor(Paper.raised)
        config?.baseForegroundColor = UIColor(Paper.ink)
        retryButton.configuration = config
    }

    @objc private func retryTapped() {
        guard let photoID, let thumbnails else { return }
        loadFailed = false
        updateFailedState()
        thumbnails.retry(photoID: photoID)
        refreshPicture()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The picture on screen (for the page that opens the photo, so it
    /// starts from the same bitmap).
    var shownImage: UIImage? { imageView.image }

    /// `Paper.shadow` under a mark drawn on a photo, in the view's light or
    /// dark.
    static func dropShadow(on view: UIView, opacity: Float, radius: CGFloat) {
        let layer: CALayer = view.layer
        layer.shadowColor = UIColor(Paper.shadow).resolvedColor(with: view.traitCollection).cgColor
        layer.shadowOpacity = opacity
        layer.shadowRadius = radius
        layer.shadowOffset = CGSize(width: 0, height: 1)
    }

    // MARK: Showing a photo

    func configure(
        photo: MomentsPhotoEntry,
        tier: MomentsGridZoomTier,
        thumbnails: PhoneThumbnails,
        actions: PhoneActions?,
        displayScale: CGFloat,
        reduceMotion: Bool,
        isSelecting: Bool = false,
        isSelected: Bool = false
    ) {
        let isNewPhoto: Bool = photo.id != photoID
        if isNewPhoto {
            cancelLoad()
            slot.begin(photo.id)
            slotEdition = nil
            loadFailed = false
        }
        photoID = photo.id
        self.tier = tier
        self.thumbnails = thumbnails
        self.displayScale = displayScale
        self.reduceMotion = reduceMotion

        surface.layer.cornerRadius = Self.tileCornerRadius(for: tier)
        layer.cornerCurve = .continuous
        layer.cornerRadius = Self.tileCornerRadius(for: tier)
        let favorite = tier.showsFavoriteHeart && photo.isFavorite
        if favorite, heart == nil {
            let icon = UIImageView()
            icon.image = UIImage(systemName: "heart.fill")
            icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption2)
            icon.tintColor = .white
            insertSubview(icon, aboveSubview: surface)
            Self.dropShadow(on: icon, opacity: 0.45, radius: 2)
            heart = icon
        }
        heart?.isHidden = !favorite
        if tier.showsWriterDot, let writers = photo.writers {
            if writerDot == nil {
                let dot = MomentsWriterDotView()
                insertSubview(dot, aboveSubview: heart ?? surface)
                writerDot = dot
            }
            writerDot?.isHidden = false
            writerDot?.writers = writers
        } else {
            writerDot?.isHidden = true
        }
        let duration: Double? = tier.showsMediaDurationText ? actions?.mediaDuration(for: photo.id) : nil
        let isLive = tier.showsMediaBadge && (actions?.isLivePhoto(for: photo.id) ?? false)
        hasMediaBadge = tier.showsMediaBadge && (photo.isVideo || isLive)
        if hasMediaBadge {
            if mediaBadge == nil {
                let badge = MomentsMediaBadgeView()
                if let selectionBadge {
                    insertSubview(badge, belowSubview: selectionBadge)
                } else {
                    addSubview(badge)
                }
                mediaBadge = badge
            }
            mediaBadge?.show(isVideo: photo.isVideo, duration: duration, isLivePhoto: isLive)
        }
        setSelectionState(isSelecting: isSelecting, isSelected: isSelected)
        refreshPicture()
        updateBreathing()
        setNeedsLayout()
    }

    /// Updates the tile's Reduce Motion state immediately without rebuilding
    /// its thumbnail request.
    func setReduceMotion(_ reduceMotion: Bool) {
        guard self.reduceMotion != reduceMotion else { return }
        self.reduceMotion = reduceMotion
        updateBreathing()
    }

    /// Updates only the selection wash and bottom-trailing checkmark without
    /// touching thumbnail loading, keeping 120Hz drag-selection flicker-free.
    func setSelectionState(isSelecting: Bool, isSelected: Bool) {
        self.isSelecting = isSelecting
        self.isTileSelected = isSelected
        let showSelected: Bool = isSelecting && isSelected
        if showSelected, selectionBadge == nil {
            let wash = UIView()
            surface.addSubview(wash)
            selectionWash = wash
            updateSelectionWashColor()
            let badge = MomentsSelectionBadgeView()
            addSubview(badge)
            selectionBadge = badge
            setNeedsLayout()
        }
        selectionWash?.isHidden = !showSelected
        selectionBadge?.isHidden = !showSelected
        // Hide the bottom-trailing media badge when the selection checkmark
        // occupies that corner, matching Apple Photos.
        let hideMedia = !hasMediaBadge || showSelected
        if let mediaBadge, mediaBadge.isHidden != hideMedia {
            mediaBadge.isHidden = hideMedia
            setNeedsLayout()
        }
        updateFailedState()
    }

    private func updateSelectionWashColor() {
        let isDark: Bool = traitCollection.userInterfaceStyle == .dark
        let alpha: CGFloat = isDark ? 0.18 : 0.26
        selectionWash?.backgroundColor = UIColor(Paper.printPaper).resolvedColor(with: traitCollection).withAlphaComponent(alpha)
    }

    static func tileCornerRadius(for tier: MomentsGridZoomTier) -> CGFloat {
        switch tier {
        case .oneColumn: PhoneRadius.photo
        case .threeColumns: PhoneRadius.thumbnail
        case .fiveColumns: PaperRadius.mark
        case .nineColumns: .zero
        }
    }

    /// Draws the best picture in memory now and loads a sharper one when
    /// the tile needs it (after its photo was edited in Photos, or when it
    /// grew past the picture it has).
    func refreshPicture() {
        guard let photoID, let thumbnails else { return }
        let side = CGFloat(tier.thumbnailTargetSidePoints)
        let target = CGSize(width: side, height: side)
        let edition: Int = thumbnails.edition(of: photoID)
        let own: UIImage? = slot.photoID == photoID ? slot.picture : nil
        if let own, slotEdition == edition, isSharpEnough(own, side: side) {
            show(own, animated: false)
            return
        }
        if let exact = thumbnails.cachedImage(for: photoID, size: target, scale: displayScale) {
            slot.finish(photoID, loaded: exact)
            slotEdition = edition
            show(exact, animated: false)
            return
        }
        show(slot.shown(for: photoID, exact: nil, best: thumbnails.bestCachedImage(for: photoID)), animated: false)
        load(photoID: photoID, target: target, edition: edition)
    }

    /// Starts the load again if it was stopped when the tile scrolled away.
    func resumeLoading() {
        guard loadTask == nil else { return }
        refreshPicture()
    }

    /// Stops loading (the tile scrolled away); what it shows stays.
    func cancelLoad() {
        loadTask?.cancel()
        loadTask = nil
        loadKey = nil
    }

    /// Shows nothing and holds no picture (a pinch canvas's spare tile,
    /// between pinches); the next `configure` starts afresh.
    func reset() {
        cancelLoad()
        photoID = nil
        slot = ThumbnailSlot<UIImage>()
        slotEdition = nil
        loadFailed = false
        imageView.layer.removeAllAnimations()
        imageView.image = nil
        updateFailedState()
        updateBreathing()
    }

    private func load(photoID: String, target: CGSize, edition: Int) {
        let key = "\(photoID)|\(edition)|\(Int(target.width))|\(Int(displayScale))"
        guard key != loadKey || loadTask == nil else { return }
        loadTask?.cancel()
        loadKey = key
        loadFailed = false
        updateFailedState()
        let scale: CGFloat = displayScale
        loadTask = Task { @MainActor [weak self, weak thumbnails] in
            guard let thumbnails else { return }
            // While iCloud sends the sharp copy (Optimize iPhone Storage),
            // the smaller copy already on this phone stands in, as in Photos;
            // it never replaces a picture already shown.
            let loaded: UIImage? = await thumbnails.tileImage(
                for: photoID,
                size: target,
                scale: scale,
                onOpportunisticPreview: { [weak self, weak thumbnails] (preview: UIImage) in
                    guard let self, self.photoID == photoID, self.slot.acceptsPreview(for: photoID) else { return }
                    let best: UIImage? = thumbnails?.bestCachedImage(for: photoID)
                    guard self.imageView.image == nil, best == nil || best === preview else { return }
                    self.loadFailed = false
                    self.show(preview, animated: true)
                }
            )
            guard let self, !Task.isCancelled, self.photoID == photoID else { return }
            self.loadTask = nil
            guard let loaded else {
                if self.imageView.image == nil {
                    self.loadFailed = true
                    self.updateFailedState()
                    self.updateBreathing()
                }
                return
            }
            self.loadFailed = false
            self.slot.finish(photoID, loaded: loaded)
            self.slotEdition = edition
            self.show(loaded, animated: true)
        }
    }

    private func isSharpEnough(_ image: UIImage, side: CGFloat) -> Bool {
        max(image.size.width, image.size.height) * image.scale >= side * displayScale * 0.98
    }

    private func show(_ picture: UIImage?, animated: Bool) {
        guard imageView.image !== picture else { return }
        let fade: Bool = animated && !reduceMotion && window != nil
        if fade, imageView.image == nil {
            imageView.alpha = 0
            imageView.image = picture
            UIView.animate(withDuration: MotionTiming.fadeIn, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                self.imageView.alpha = 1
            }
        } else if fade {
            UIView.transition(
                with: imageView,
                duration: MotionTiming.fadeIn,
                options: [.transitionCrossDissolve, .curveEaseOut, .allowUserInteraction]
            ) {
                self.imageView.image = picture
            }
        } else {
            imageView.layer.removeAllAnimations()
            imageView.alpha = 1
            imageView.image = picture
        }
        if picture != nil {
            loadFailed = false
        }
        updateFailedState()
        updateBreathing()
    }

    private func updateFailedState() {
        let showFailed: Bool = loadFailed && imageView.image == nil
        isShowingFailedState = showFailed
        if showFailed, failure == nil { installFailureControls() }
        failure?.overlay.isHidden = !showFailed
        let showRetryPill: Bool = showFailed && !isSelecting && (tier == .oneColumn || tier == .threeColumns)
        failure?.retry.isHidden = !showRetryPill
        isUserInteractionEnabled = showRetryPill
        if showFailed {
            setNeedsLayout()
        }
    }

    // MARK: The grey tile breathing while it waits

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateBreathing()
    }

    static let breathingAnimationKey = "moments.tile.breathing"

    /// Active opacity breathing animation on the placeholder surface, if any.
    var breathingAnimation: CAAnimation? {
        surface.layer.animation(forKey: Self.breathingAnimationKey)
    }

    private func updateBreathing() {
        let wanted: Bool = imageView.image == nil && !loadFailed && !reduceMotion && window != nil
        guard wanted != isBreathing else { return }
        isBreathing = wanted
        let key = Self.breathingAnimationKey
        guard wanted else {
            surface.layer.removeAnimation(forKey: key)
            return
        }
        let breath = CABasicAnimation(keyPath: "opacity")
        breath.fromValue = 1.0
        breath.toValue = 0.58
        breath.duration = Self.breathingDuration
        breath.autoreverses = true
        breath.repeatCount = .infinity
        breath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        surface.layer.add(breath, forKey: key)
    }

    // MARK: Layout

    // A reused plain tile often gets another layout pass at the same size.
    // Keep measuring visible text, symbols and retry controls on trait changes.
    private var lastPlainBounds: CGRect?

    override func layoutSubviews() {
        super.layoutSubviews()
        let plain = heart == nil && writerDot == nil && selectionBadge == nil
            && mediaBadge == nil && !isShowingFailedState
        if plain, lastPlainBounds == bounds { return }
        lastPlainBounds = plain ? bounds : nil
        if surface.frame != bounds { surface.frame = bounds }
        if imageView.frame != surface.bounds { imageView.frame = surface.bounds }
        if let (failedOverlay, failedIcon, retryButton) = failure, !failedOverlay.isHidden {
            failedOverlay.frame = surface.bounds
            let iconSize = failedIcon.sizeThatFits(surface.bounds.size)
            if retryButton.isHidden {
                failedIcon.frame = CGRect(
                    x: (surface.bounds.width - iconSize.width) / 2,
                    y: (surface.bounds.height - iconSize.height) / 2,
                    width: iconSize.width,
                    height: iconSize.height
                )
            } else {
                let buttonSize = retryButton.sizeThatFits(surface.bounds.size)
                let spacing: CGFloat = 6
                let totalHeight = iconSize.height + spacing + buttonSize.height
                let topY = max(4, (surface.bounds.height - totalHeight) / 2)
                failedIcon.frame = CGRect(
                    x: (surface.bounds.width - iconSize.width) / 2,
                    y: topY,
                    width: iconSize.width,
                    height: iconSize.height
                )
                retryButton.frame = CGRect(
                    x: (surface.bounds.width - buttonSize.width) / 2,
                    y: topY + iconSize.height + spacing,
                    width: buttonSize.width,
                    height: buttonSize.height
                )
            }
        }
        if let selectionWash, selectionWash.frame != surface.bounds { selectionWash.frame = surface.bounds }
        if let heart {
            let inset: CGFloat = tier == .fiveColumns ? 4 : 6
            heart.sizeToFit()
            heart.frame.origin = CGPoint(x: bounds.width - inset - heart.bounds.width, y: inset)
        }
        if let writerDot {
            let dotPadding: CGFloat = tier == .fiveColumns ? 5 : 8
            let dotSide = MomentsWriterDotView.side
            let center = CGPoint(x: dotPadding + dotSide / 2, y: bounds.height - dotPadding - dotSide / 2)
            let size = CGSize(width: dotSide, height: dotSide)
            let transform = tier == .fiveColumns ? CGAffineTransform(scaleX: 0.8, y: 0.8) : .identity
            if writerDot.bounds.size != size { writerDot.bounds.size = size }
            if writerDot.center != center { writerDot.center = center }
            if writerDot.transform != transform { writerDot.transform = transform }
        }
        if let mediaBadge {
            let badge: CGSize = mediaBadge.sizeThatFits(bounds.size)
            let frame = CGRect(
                x: bounds.width - MomentsMediaBadgeView.margin - badge.width,
                y: bounds.height - MomentsMediaBadgeView.margin - badge.height,
                width: badge.width,
                height: badge.height
            )
            if mediaBadge.frame != frame { mediaBadge.frame = frame }
        }
        if let selectionBadge {
            let checkSide: CGFloat = MomentsSelectionBadgeView.side(for: tier)
            let checkInset: CGFloat = MomentsSelectionBadgeView.inset(for: tier)
            let frame = CGRect(
                x: bounds.width - checkInset - checkSide,
                y: bounds.height - checkInset - checkSide,
                width: checkSide,
                height: checkSide
            )
            if selectionBadge.frame != frame { selectionBadge.frame = frame }
        }
    }
}

/// Bottom-trailing selection checkmark badge shown on selected tiles in
/// selection mode (aligns 1:1 with Apple Photos' white-ringed filled circle,
/// tinted with `Paper.accent`).
@MainActor
final class MomentsSelectionBadgeView: UIView {
    private let ring = CAShapeLayer()
    private let fill = CAShapeLayer()
    private let checkmark = UIImageView()

    static func side(for tier: MomentsGridZoomTier) -> CGFloat {
        switch tier {
        case .oneColumn, .threeColumns: 22
        case .fiveColumns: 18
        case .nineColumns: 14
        }
    }

    static func inset(for tier: MomentsGridZoomTier) -> CGFloat {
        switch tier {
        case .oneColumn, .threeColumns: 6
        case .fiveColumns: 4
        case .nineColumns: 2
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.addSublayer(ring)
        layer.addSublayer(fill)

        checkmark.image = UIImage(systemName: "checkmark")
        checkmark.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption2)
            .applying(UIImage.SymbolConfiguration(weight: .bold))
        checkmark.tintColor = .white
        checkmark.contentMode = .scaleAspectFit
        addSubview(checkmark)

        MomentsPhotoTileView.dropShadow(on: self, opacity: 0.32, radius: 2)
        updateColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (badge: MomentsSelectionBadgeView, _: UITraitCollection) in
            badge.updateColors()
            MomentsPhotoTileView.dropShadow(on: badge, opacity: 0.32, radius: 2)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var laidOutBounds: CGRect?

    override func layoutSubviews() {
        super.layoutSubviews()
        guard laidOutBounds != bounds else { return }
        laidOutBounds = bounds
        let box: CGRect = bounds
        ring.path = UIBezierPath(ovalIn: box).cgPath
        let stroke: CGFloat = box.width <= 15 ? 1.2 : 1.6
        fill.path = UIBezierPath(ovalIn: box.insetBy(dx: stroke, dy: stroke)).cgPath
        let iconInset: CGFloat = box.width * 0.24
        checkmark.frame = box.insetBy(dx: iconInset, dy: iconInset)
        updateColors()
    }

    private func updateColors() {
        ring.fillColor = UIColor.white.withAlphaComponent(0.96).cgColor
        // Day terracotta in both appearances (`PhoneGlass.accentFill`), matching
        // `PhoneGlass.prominent` so the white checkmark keeps > 5:1 contrast at night.
        fill.fillColor = UIColor(PhoneGlass.accentFill).cgColor
    }
}

/// Who wrote about a photo, 10 points round with a white ring
/// (`PhoneWriterDot` in UIKit).
@MainActor
final class MomentsWriterDotView: UIView {
    static let side: CGFloat = 10
    private let ring = CAShapeLayer()
    private let fill = CAShapeLayer()
    private let partnerHalf = CAShapeLayer()

    var writers: PhoneWriters = .me {
        didSet {
            guard writers != oldValue else { return }
            updateColors()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.addSublayer(ring)
        layer.addSublayer(fill)
        layer.addSublayer(partnerHalf)
        MomentsPhotoTileView.dropShadow(on: self, opacity: 0.25, radius: 1.5)
        updateColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (dot: MomentsWriterDotView, _: UITraitCollection) in
            dot.updateColors()
            MomentsPhotoTileView.dropShadow(on: dot, opacity: 0.25, radius: 1.5)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var laidOutBounds: CGRect?

    override func layoutSubviews() {
        super.layoutSubviews()
        guard laidOutBounds != bounds else { return }
        laidOutBounds = bounds
        let box: CGRect = bounds
        ring.path = UIBezierPath(ovalIn: box.insetBy(dx: -2, dy: -2)).cgPath
        fill.path = UIBezierPath(ovalIn: box).cgPath
        let half = UIBezierPath()
        half.addArc(
            withCenter: CGPoint(x: box.midX, y: box.midY),
            radius: box.width / 2,
            startAngle: -.pi / 2,
            endAngle: .pi / 2,
            clockwise: true
        )
        half.close()
        partnerHalf.path = half.cgPath
        updateColors()
    }

    private func updateColors() {
        let traits: UITraitCollection = traitCollection
        ring.fillColor = UIColor.white.withAlphaComponent(0.95).cgColor
        let accent: CGColor = UIColor(Paper.accent).resolvedColor(with: traits).cgColor
        let partner: CGColor = UIColor(Paper.partner).resolvedColor(with: traits).cgColor
        switch writers {
        case .me:
            fill.fillColor = accent
            partnerHalf.isHidden = true
        case .partner:
            fill.fillColor = partner
            partnerHalf.isHidden = true
        case .both:
            fill.fillColor = accent
            partnerHalf.fillColor = partner
            partnerHalf.isHidden = false
        }
    }
}

/// The bottom-trailing badge of a video (▶ and its length) or a Live Photo
/// (`PhoneMediaTileBadge` in UIKit).
@MainActor
final class MomentsMediaBadgeView: UIView {
    /// From the photo's edge.
    static let margin: CGFloat = 6
    private let capsule = UIView()
    private let symbol = UIImageView()
    private let label = UILabel()
    private var hasText = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        capsule.backgroundColor = UIColor(Paper.shadow.opacity(0.45))
        capsule.layer.cornerCurve = .continuous
        addSubview(capsule)
        symbol.tintColor = .white
        symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption2)
        addSubview(symbol)
        let caption = UIFont.preferredFont(forTextStyle: .caption2)
        let semibold = caption.fontDescriptor.addingAttributes([
            .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.semibold],
            .featureSettings: [[
                UIFontDescriptor.FeatureKey.type: kNumberSpacingType,
                UIFontDescriptor.FeatureKey.selector: kMonospacedNumbersSelector,
            ]],
        ])
        label.font = UIFont(descriptor: semibold, size: 0)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .white
        addSubview(label)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(isVideo: Bool, duration: Double?, isLivePhoto: Bool) {
        if isVideo {
            isHidden = false
            capsule.isHidden = false
            symbol.image = UIImage(systemName: "play.fill")
            symbol.layer.shadowOpacity = 0
            let text: String? = PhoneMediaDurationFormat.text(for: duration)
            label.text = text
            label.isHidden = text == nil
            hasText = text != nil
        } else if isLivePhoto {
            isHidden = false
            capsule.isHidden = true
            label.isHidden = true
            hasText = false
            symbol.image = UIImage(systemName: "livephoto")
            MomentsPhotoTileView.dropShadow(on: symbol, opacity: 0.45, radius: 2)
        } else {
            isHidden = true
        }
        setNeedsLayout()
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        guard !isHidden else { return .zero }
        let icon: CGSize = symbol.sizeThatFits(size)
        guard !capsule.isHidden else { return icon }
        let text: CGSize = hasText ? label.sizeThatFits(size) : .zero
        let horizontal: CGFloat = hasText ? 6 : 4
        let width: CGFloat = horizontal * 2 + icon.width + (hasText ? 3 + text.width : 0)
        let height: CGFloat = 3 * 2 + max(icon.height, text.height)
        return CGSize(width: width.rounded(.up), height: height.rounded(.up))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let icon: CGSize = symbol.sizeThatFits(bounds.size)
        guard !capsule.isHidden else {
            symbol.frame = CGRect(origin: .zero, size: icon)
            return
        }
        capsule.frame = bounds
        capsule.layer.cornerRadius = bounds.height / 2
        let horizontal: CGFloat = hasText ? 6 : 4
        symbol.frame = CGRect(x: horizontal, y: (bounds.height - icon.height) / 2, width: icon.width, height: icon.height)
        if hasText {
            let text: CGSize = label.sizeThatFits(bounds.size)
            label.frame = CGRect(x: symbol.frame.maxX + 3, y: (bounds.height - text.height) / 2, width: text.width, height: text.height)
        }
    }
}

/// The grid's cell: one `MomentsPhotoTileView`, read by VoiceOver and the
/// UI tests as the photo (`moments.photo`).
@MainActor
final class MomentsPhotoCell: UICollectionViewCell {
    static let reuseIdentifier = "moments.photo"
    let tile = MomentsPhotoTileView()
    /// The grid's data version this cell was last configured with.
    var configuredVersion: Int = .min

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(tile)
        isAccessibilityElement = true
        accessibilityIdentifier = "moments.photo"
        accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        // Defensively restore visibility in case an interrupted iOS 26 system
        // zoom transition left a recycled cell or tile hidden.
        isHidden = false
        alpha = 1
        tile.isHidden = false
        tile.alpha = 1
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if tile.frame != contentView.bounds { tile.frame = contentView.bounds }
    }

    func applySelectionAccessibility(isSelecting: Bool, isSelected: Bool) {
        if isSelecting {
            accessibilityTraits = isSelected ? [.button, .selected] : .button
        } else {
            accessibilityTraits = .button
        }
        accessibilityValue = nil
    }
}

/// A section's header: the chapter's (or daily life's) serif title, its
/// dates and counts, and a chevron when it opens the chapter.
@MainActor
final class MomentsSectionHeaderView: UIView {
    private let title = UILabel()
    private let subtitle = UILabel()
    private let chevron = UIImageView()
    private(set) var showsDisclosure = false

    static let titleToSubtitle: CGFloat = 2
    static let chevronGap: CGFloat = 8

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        title.font = Self.titleFont()
        title.adjustsFontForContentSizeCategory = true
        title.numberOfLines = 2
        title.textColor = UIColor(Paper.ink)
        addSubview(title)
        subtitle.font = Self.subtitleFont()
        subtitle.adjustsFontForContentSizeCategory = true
        subtitle.numberOfLines = 2
        subtitle.lineBreakMode = .byTruncatingTail
        subtitle.textColor = UIColor(Paper.muted)
        addSubview(subtitle)
        let chevronFont: UIFont = UIFont.preferredFont(forTextStyle: .footnote)
        chevron.image = UIImage(systemName: "chevron.forward")
        chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(font: chevronFont, scale: .default)
            .applying(UIImage.SymbolConfiguration(weight: .semibold))
        chevron.tintColor = UIColor(Paper.muted)
        addSubview(chevron)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// `PaperType.title` on the iPhone: the serif title 3, semibold.
    static func titleFont() -> UIFont {
        let base: UIFontDescriptor = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .title3)
        let serif: UIFontDescriptor = base.withDesign(.serif) ?? base
        let semibold: UIFontDescriptor = serif.addingAttributes([
            .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.semibold],
        ])
        return UIFont(descriptor: semibold, size: 0)
    }

    /// `.footnote` with figures of one width.
    static func subtitleFont() -> UIFont {
        let base: UIFontDescriptor = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .footnote)
        let monospaced: UIFontDescriptor = base.addingAttributes([
            .featureSettings: [[
                UIFontDescriptor.FeatureKey.type: kNumberSpacingType,
                UIFontDescriptor.FeatureKey.selector: kMonospacedNumbersSelector,
            ]],
        ])
        return UIFont(descriptor: monospaced, size: 0)
    }

    func configure(title: String, subtitle: String, showsDisclosure: Bool) {
        self.title.text = title
        self.subtitle.text = subtitle
        self.subtitle.isHidden = subtitle.isEmpty
        self.showsDisclosure = showsDisclosure
        chevron.isHidden = !showsDisclosure
        setNeedsLayout()
    }

    /// The header's height at `width` (the grid's width).
    func height(forWidth width: CGFloat) -> CGFloat {
        let textWidth: CGFloat = self.textWidth(in: width)
        let fit = CGSize(width: textWidth, height: .greatestFiniteMagnitude)
        var height: CGFloat = title.sizeThatFits(fit).height
        if !subtitle.isHidden {
            height += Self.titleToSubtitle + subtitle.sizeThatFits(fit).height
        }
        return max(height.rounded(.up), chevron.intrinsicContentSize.height)
    }

    private func textWidth(in width: CGFloat) -> CGFloat {
        var textWidth: CGFloat = width - 2 * PhoneMetrics.textInset
        if showsDisclosure {
            textWidth -= chevron.intrinsicContentSize.width + Self.chevronGap
        }
        return max(textWidth, 1)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let textWidth: CGFloat = self.textWidth(in: bounds.width)
        let fit = CGSize(width: textWidth, height: .greatestFiniteMagnitude)
        let titleHeight: CGFloat = title.sizeThatFits(fit).height
        let subtitleHeight: CGFloat = subtitle.isHidden ? 0 : subtitle.sizeThatFits(fit).height
        let textHeight: CGFloat = titleHeight + (subtitle.isHidden ? 0 : Self.titleToSubtitle + subtitleHeight)
        var y: CGFloat = max((bounds.height - textHeight) / 2, 0)
        title.frame = CGRect(x: PhoneMetrics.textInset, y: y, width: textWidth, height: titleHeight)
        y += titleHeight + Self.titleToSubtitle
        subtitle.frame = CGRect(x: PhoneMetrics.textInset, y: y, width: textWidth, height: subtitleHeight)
        let size: CGSize = chevron.intrinsicContentSize
        chevron.frame = CGRect(
            x: bounds.width - PhoneMetrics.textInset - size.width,
            y: (bounds.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
    }
}

/// The section header in the collection view; a chapter's opens the
/// chapter when tapped.
@MainActor
final class MomentsSectionHeaderCell: UICollectionReusableView {
    static let kind = "moments.section.header"
    static let reuseIdentifier = "moments.section.header"
    let header = MomentsSectionHeaderView()
    var onTap: (() -> Void)?
    private lazy var tap = UITapGestureRecognizer(target: self, action: #selector(tapped))

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(header)
        addGestureRecognizer(tap)
        isAccessibilityElement = true
        accessibilityIdentifier = "moments.section.header"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(title: String, subtitle: String, opensChapter: Bool) {
        header.configure(title: title, subtitle: subtitle, showsDisclosure: opensChapter)
        tap.isEnabled = opensChapter
        accessibilityLabel = subtitle.isEmpty ? title : "\(title), \(subtitle)"
        accessibilityTraits = opensChapter ? .button : .header
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        header.frame = bounds
    }

    @objc private func tapped() {
        onTap?()
    }
}
