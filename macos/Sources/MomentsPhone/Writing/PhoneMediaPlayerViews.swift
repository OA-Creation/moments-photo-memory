import AVFoundation
import CoreGraphics
import MomentsCore
import Observation
// design-allow: phone-data 原生视频与 Live Photo 播放器需要通过 PhotoKit 加载本地媒体流
@preconcurrency import Photos
import PhotosUI
import SwiftUI
import UIKit

/// Injectable `AVAudioSession` abstraction so audio-session activation, mute
/// category switching, and polite deactivation are deterministic in unit tests.
protocol PhoneAudioSessionBackend: AnyObject {
    func setCategory(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) throws
    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws
}

final class SystemPhoneAudioSessionBackend: PhoneAudioSessionBackend {
    func setCategory(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) throws {
        try AVAudioSession.sharedInstance().setCategory(category, mode: mode, options: options)
    }

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        try AVAudioSession.sharedInstance().setActive(active, options: options)
    }
}

/// Manages iOS `AVAudioSession` for iPhone video and Live Photo playback.
///
/// Videos and Live Photos open **unmuted (`defaultIsMuted == false`)** per the
/// owner's explicit preference: active unmuted playback uses `.playback` so real
/// sound plays immediately, muting switches to `.ambient` + `.mixWithOthers`,
/// and pausing/closing deactivates with `.notifyOthersOnDeactivation` so
/// background music resumes politely.
@MainActor
final class PhoneMediaAudioSessionController {
    static let shared = PhoneMediaAudioSessionController()
    /// Owner mandate: default sound ON (unmuted) on iPhone video/Live Photo playback.
    static let defaultIsMuted = false

    private let backend: any PhoneAudioSessionBackend
    private(set) var isActive = false
    private(set) var currentCategory: AVAudioSession.Category?

    init(backend: any PhoneAudioSessionBackend = SystemPhoneAudioSessionBackend()) {
        self.backend = backend
    }

    func activateForPlayback(isMuted: Bool) {
        applyCategory(isMuted: isMuted)
        do {
            try backend.setActive(true, options: [])
            isActive = true
        } catch {
            MomentsLog.error(.app, "phone-audio-session-activate-failed", error: error)
        }
    }

    func updateMuteState(isMuted: Bool) {
        guard isActive else { return }
        applyCategory(isMuted: isMuted)
    }

    func deactivateIfNeeded() {
        guard isActive else { return }
        isActive = false
        currentCategory = nil
        do {
            try backend.setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            MomentsLog.error(.app, "phone-audio-session-deactivate-failed", error: error)
        }
    }

    private func applyCategory(isMuted: Bool) {
        let category: AVAudioSession.Category = isMuted ? .ambient : .playback
        let mode: AVAudioSession.Mode = isMuted ? .default : .moviePlayback
        let options: AVAudioSession.CategoryOptions = isMuted ? [.mixWithOthers] : []
        do {
            try backend.setCategory(category, mode: mode, options: options)
            currentCategory = category
        } catch {
            MomentsLog.error(.app, "phone-audio-session-category-failed", error: error)
        }
    }
}

/// Resolved playback mode for a photo opened in `WritingPage`.
enum PhoneMediaPlaybackMode: Equatable, Sendable {
    case stillPhoto
    case playableVideo(localIdentifier: String)
    case previewOnlyVideo
    case playableLivePhoto(localIdentifier: String)

    static func resolve(
        info: PhoneMediaPlaybackInfo?,
        resolvedLocalIdentifier: String?
    ) -> PhoneMediaPlaybackMode {
        guard let info else { return .stillPhoto }
        let localID: String? = resolvedLocalIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validLocalID: String? = (localID?.isEmpty == false) ? localID : nil
        switch info.kind {
        case .video:
            if let validLocalID {
                return .playableVideo(localIdentifier: validLocalID)
            }
            return .previewOnlyVideo
        case .live:
            if let validLocalID {
                return .playableLivePhoto(localIdentifier: validLocalID)
            }
            return .stillPhoto
        case .photo:
            return .stillPhoto
        }
    }
}

/// Legacy Option-1 viewport metrics retained solely for backwards compatibility
/// with existing unit tests (`PhoneMediaAndRecentEvolutionP9Tests`).
/// `WritingPage` (Item 106 M2) now renders a fixed full-viewport `.scaledToFit()`
/// media stage (`WritingComposerMetrics.mediaViewportDimensions`) that never
/// shrinks in typing or reading mode.
enum WritingMediaLayoutMetrics {
    /// Option 1 always uses `.scaledToFit()` (never `.scaledToFill()` cropping).
    static let usesAspectFit = true

    static func typingHeaderHeight(containerHeight: CGFloat, isAccessibilitySize: Bool) -> CGFloat {
        let ratio: CGFloat = isAccessibilitySize ? 0.20 : 0.26
        let minHeight: CGFloat = isAccessibilitySize ? 76 : 104
        let maxHeight: CGFloat = isAccessibilitySize ? 128 : 176
        return min(maxHeight, max(minHeight, containerHeight * ratio))
    }

    static func readingMinPhotoViewportHeight(containerHeight: CGFloat) -> CGFloat {
        max(150, min(260, containerHeight * 0.32))
    }
}

/// Pure gesture disambiguation and zoom geometry for `WritingPage` and its
/// system zoom container (`PhoneNativeZoomScrollView`), preserving
/// `PhoneInteractivePopPolicy` leading-edge swipe-back safety.
enum PhoneMediaViewerGesturePolicy {
    static let minimumZoomScale: CGFloat = 1.0
    static let maximumZoomScale: CGFloat = 4.0
    /// Aligns with Apple Photos measured double-tap magnification (~2.0x).
    static let doubleTapZoomScale: CGFloat = 2.0
    static let zoomedThreshold: CGFloat = 1.01
    /// Aligns with Apple Photos measured inter-page gap during horizontal
    /// full-screen paging (38–40 pt, median 39 pt).
    static let interPageSpacing: CGFloat = 40.0
    /// Below-fit pinch scale threshold that exits immersive fullscreen and
    /// restores chrome on release (Apple Photos rubber-bands down to ~0.68x
    /// without closing and restores chrome on release).
    static let pinchBelowFitRestoreThreshold: CGFloat = 0.92

    enum DragAxis: Equatable, Sendable {
        case verticalDismiss
        case horizontalPage
        case ignored
    }

    static func isZoomed(_ scale: CGFloat) -> Bool {
        scale > zoomedThreshold
    }

    static func clampedScale(_ proposed: CGFloat) -> CGFloat {
        guard proposed.isFinite else { return minimumZoomScale }
        return min(maximumZoomScale, max(minimumZoomScale, proposed))
    }

    static func settledScale(_ proposed: CGFloat) -> CGFloat {
        let clamped: CGFloat = clampedScale(proposed)
        return clamped < 1.05 ? minimumZoomScale : clamped
    }

    /// Width of one full-screen pager stride: one viewport plus the inter-page
    /// gap (`interPageSpacing`).
    static func pageStride(viewportWidth: CGFloat) -> CGFloat {
        max(1, viewportWidth) + interPageSpacing
    }

    /// Horizontal `contentOffset.x` that centres page `index` inside the
    /// extended paging `UICollectionView`, accounting for layout direction.
    static func pageOffsetX(
        forIndex index: Int,
        viewportWidth: CGFloat,
        pageCount: Int,
        isRightToLeft: Bool = false
    ) -> CGFloat {
        guard pageCount > 0 else { return 0 }
        let clamped: Int = min(max(index, 0), pageCount - 1)
        let visualIndex: Int = isRightToLeft ? (pageCount - 1 - clamped) : clamped
        return CGFloat(visualIndex) * pageStride(viewportWidth: viewportWidth)
    }

    /// Page index currently occupying the majority of the viewport: flips the
    /// instant a horizontal drag crosses the 50% midpoint between adjacent pages
    /// (matching Apple Photos' mid-drag title switch).
    static func activePageIndex(
        contentOffsetX: CGFloat,
        viewportWidth: CGFloat,
        pageCount: Int,
        isRightToLeft: Bool = false
    ) -> Int {
        guard pageCount > 1 else { return 0 }
        let stride: CGFloat = pageStride(viewportWidth: viewportWidth)
        let raw: CGFloat = (contentOffsetX / stride).rounded()
        guard raw.isFinite else { return 0 }
        let visualIndex: Int = min(max(Int(raw), 0), pageCount - 1)
        return isRightToLeft ? (pageCount - 1 - visualIndex) : visualIndex
    }

    /// True when a pinch went below fit (`lowestScale < 0.92`) and settled back
    /// at fit, so immersive chrome & canvas restore on release (without closing).
    static func shouldRestoreChromeAfterPinch(
        lowestScale: CGFloat,
        settledScale: CGFloat
    ) -> Bool {
        !isZoomed(settledScale) && lowestScale < pinchBelowFitRestoreThreshold
    }

    /// The size a photo of `imageSize` takes when fitted whole into
    /// `container`: the zoom container's frame at the fitted scale. With no
    /// image yet it fills the container.
    static func aspectFitSize(imageSize: CGSize, in container: CGSize) -> CGSize {
        guard container.width > 0, container.height > 0 else { return .zero }
        guard imageSize.width > 0, imageSize.height > 0 else { return container }
        let scale: CGFloat = min(container.width / imageSize.width, container.height / imageSize.height)
        return CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
    }

    /// Where the zoomed photo's centre goes in its scroll view: in the middle
    /// of the viewport along an axis where the photo is smaller than it
    /// (letterbox bars stay even while zooming), else at the content's own
    /// centre so it can pan edge to edge.
    static func centeredContentCenter(contentSize: CGSize, viewportSize: CGSize) -> CGPoint {
        let insetX: CGFloat = max((viewportSize.width - contentSize.width) * 0.5, 0)
        let insetY: CGFloat = max((viewportSize.height - contentSize.height) * 0.5, 0)
        return CGPoint(x: contentSize.width * 0.5 + insetX, y: contentSize.height * 0.5 + insetY)
    }

    /// The rectangle (in the fitted photo's own coordinates) a double tap at
    /// `point` zooms to, so the tapped spot lands in the middle of the
    /// viewport at `scale` (UIKit then keeps the rectangle inside the photo).
    /// A tap on the letterbox bars counts as a tap on the nearest edge.
    static func doubleTapZoomRect(
        around point: CGPoint,
        contentSize: CGSize,
        viewportSize: CGSize,
        scale: CGFloat
    ) -> CGRect {
        guard scale > 0 else { return CGRect(origin: .zero, size: contentSize) }
        let x: CGFloat = min(max(point.x, 0), contentSize.width)
        let y: CGFloat = min(max(point.y, 0), contentSize.height)
        let width: CGFloat = viewportSize.width / scale
        let height: CGFloat = viewportSize.height / scale
        return CGRect(x: x - width * 0.5, y: y - height * 0.5, width: width, height: height)
    }

    /// Locks the drag axis for an unzoomed full-screen photo. Never intercepts
    /// horizontal drags beginning inside `PhoneInteractivePopPolicy.leadingEdgeBand`
    /// so UIKit's leading-edge interactive pop gesture always wins cleanly.
    static func lockDragAxis(
        leadingEdgeDistance: CGFloat,
        translation: CGSize,
        canPageHorizontally: Bool
    ) -> DragAxis? {
        let absX: CGFloat = abs(translation.width)
        let absY: CGFloat = abs(translation.height)
        if leadingEdgeDistance < PhoneInteractivePopPolicy.leadingEdgeBand && absX >= absY {
            return .ignored
        }
        if translation.height > 0 && absY > absX {
            return .verticalDismiss
        }
        if absX >= absY && absX >= PhoneInteractivePopPolicy.horizontalLockThreshold {
            return canPageHorizontally ? .horizontalPage : .ignored
        }
        return nil
    }

    /// Decides whether a horizontal swipe advances to the next (`+1`), previous
    /// (`-1`), or current (`0`) photo, respecting layout direction.
    static func pageStep(
        translationX: CGFloat,
        velocityX: CGFloat,
        containerWidth: CGFloat,
        isRightToLeft: Bool
    ) -> Int {
        let threshold: CGFloat = max(60, containerWidth * 0.22)
        let triggered: Bool = abs(translationX) >= threshold || abs(velocityX) >= 450
        guard triggered else { return 0 }
        let directionalValue: CGFloat = abs(translationX) >= 8 ? translationX : velocityX
        let forwardDelta: CGFloat = isRightToLeft ? directionalValue : -directionalValue
        if forwardDelta > 0 { return 1 }
        if forwardDelta < 0 { return -1 }
        return 0
    }
}

// MARK: - Native Video Player (AVFoundation + PhotoKit)

@MainActor
@Observable
final class PhoneVideoPlaybackController {
    private(set) var player: AVPlayer?
    private(set) var isPlaying = false
    private(set) var isLoading = false
    private(set) var isDownloadingFromICloud = false
    private(set) var hasEnded = false
    /// Owner mandate: default sound ON (`isMuted = false`).
    private(set) var isMuted: Bool = PhoneMediaAudioSessionController.defaultIsMuted

    @ObservationIgnored private let audioSession: PhoneMediaAudioSessionController
    @ObservationIgnored private var activeLocalIdentifier: String?
    // design-allow: phone-data 跟踪进行中的 PhotoKit 视频流请求 ID 以便切图时取消
    @ObservationIgnored private var requestID: PHImageRequestID = PHInvalidImageRequestID
    @ObservationIgnored private var endObserver: NSObjectProtocol?

    init(audioSession: PhoneMediaAudioSessionController? = nil) {
        self.audioSession = audioSession ?? .shared
    }

    func loadAndPlay(localIdentifier: String) {
        guard activeLocalIdentifier != localIdentifier || player == nil else {
            if !isPlaying, !hasEnded {
                resume()
            }
            return
        }
        stop()
        activeLocalIdentifier = localIdentifier
        isLoading = true
        isDownloadingFromICloud = false
        hasEnded = false

        // design-allow: phone-data 仅按局部标识读取已解析的本地视频 PHAsset 用于播放
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject else {
            isLoading = false
            return
        }

        // design-allow: phone-data 配置本地/iCloud 视频播放请求选项
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .automatic
        options.progressHandler = { [weak self] (progress: Double, _, _, _) in
            Task { @MainActor [weak self] in
                guard let self, self.activeLocalIdentifier == localIdentifier else { return }
                if progress < 1.0 {
                    self.isDownloadingFromICloud = true
                }
            }
        }

        // design-allow: phone-data 请求本地视频 AVPlayerItem 以实现原生播放
        requestID = PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { [weak self] (item: AVPlayerItem?, _) in
            Task { @MainActor [weak self] in
                guard let self, self.activeLocalIdentifier == localIdentifier else { return }
                // design-allow: phone-data 清除已完成的 PhotoKit 请求 ID
                self.requestID = PHInvalidImageRequestID
                self.isLoading = false
                self.isDownloadingFromICloud = false
                guard let item else { return }
                self.attachAndPlay(item: item)
            }
        }
    }

    func togglePlayPause() {
        guard let player else { return }
        if isPlaying {
            pause()
        } else {
            if hasEnded {
                player.seek(to: .zero)
                hasEnded = false
            }
            resume()
        }
    }

    func toggleMute() {
        isMuted.toggle()
        player?.isMuted = isMuted
        if isPlaying {
            audioSession.updateMuteState(isMuted: isMuted)
        }
    }

    func pause() {
        player?.pause()
        isPlaying = false
        audioSession.deactivateIfNeeded()
    }

    func stop() {
        // design-allow: phone-data 取消未完成的 PhotoKit 视频请求避免后台泄漏
        if requestID != PHInvalidImageRequestID {
            // design-allow: phone-data 通过 PHImageManager 取消视频请求
            PHImageManager.default().cancelImageRequest(requestID)
            // design-allow: phone-data 重置请求 ID
            requestID = PHInvalidImageRequestID
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        activeLocalIdentifier = nil
        isPlaying = false
        isLoading = false
        isDownloadingFromICloud = false
        hasEnded = false
        audioSession.deactivateIfNeeded()
    }

    private func resume() {
        guard let player else { return }
        player.isMuted = isMuted
        audioSession.activateForPlayback(isMuted: isMuted)
        player.play()
        isPlaying = true
    }

    private func attachAndPlay(item: AVPlayerItem) {
        let newPlayer = AVPlayer(playerItem: item)
        newPlayer.isMuted = isMuted
        newPlayer.actionAtItemEnd = .pause
        player = newPlayer
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isPlaying = false
                self.hasEnded = true
                self.audioSession.deactivateIfNeeded()
            }
        }
        resume()
    }
}

/// Lightweight `AVPlayerLayer` host without SwiftUI's chrome overlay so video
/// always renders at its true uncropped aspect ratio (`.resizeAspect`).
struct PhoneVideoPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerContainerView {
        let view = PlayerContainerView()
        view.backgroundColor = .clear
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
        if uiView.playerLayer.videoGravity != .resizeAspect {
            uiView.playerLayer.videoGravity = .resizeAspect
        }
    }

    final class PlayerContainerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

// MARK: - Native Live Photo Loader & PHLivePhotoView

@MainActor
@Observable
final class PhoneLivePhotoLoader {
    // design-allow: phone-data 持有已加载的 PHLivePhoto 供 PHLivePhotoView 渲染
    private(set) var livePhoto: PHLivePhoto?
    private(set) var isLoading = false

    @ObservationIgnored private var activeLocalIdentifier: String?
    // design-allow: phone-data 跟踪进行中的 Live Photo 请求 ID 以便切图时取消
    @ObservationIgnored private var requestID: PHImageRequestID = PHInvalidImageRequestID

    func load(localIdentifier: String, targetSize: CGSize) {
        guard activeLocalIdentifier != localIdentifier || livePhoto == nil else { return }
        stop()
        activeLocalIdentifier = localIdentifier
        isLoading = true

        // design-allow: phone-data 按局部标识获取本地 Live Photo PHAsset
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject else {
            isLoading = false
            return
        }

        // design-allow: phone-data 配置 Live Photo 加载请求选项
        let options = PHLivePhotoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat

        // design-allow: phone-data 请求原生 PHLivePhoto 实例
        requestID = PHImageManager.default().requestLivePhoto(
            for: asset,
            targetSize: targetSize,
            contentMode: .aspectFit,
            options: options
        ) { [weak self] (photo, info) in
            // design-allow: phone-data 判断是否为低清占位回调
            let isDegraded: Bool = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
            Task { @MainActor [weak self] in
                guard let self, self.activeLocalIdentifier == localIdentifier else { return }
                if let photo {
                    self.livePhoto = photo
                }
                if !isDegraded {
                    // design-allow: phone-data 清除已完成的 Live Photo 请求 ID
                    self.requestID = PHInvalidImageRequestID
                    self.isLoading = false
                }
            }
        }
    }

    func stop() {
        // design-allow: phone-data 取消未完成的 Live Photo 请求
        if requestID != PHInvalidImageRequestID {
            // design-allow: phone-data 通过 PHImageManager 取消 Live Photo 请求
            PHImageManager.default().cancelImageRequest(requestID)
            // design-allow: phone-data 重置请求 ID
            requestID = PHInvalidImageRequestID
        }
        activeLocalIdentifier = nil
        livePhoto = nil
        isLoading = false
    }
}

/// Native `PHLivePhotoView` wrapper supporting press-and-hold playback with
/// audio enabled by default, true uncropped `.scaleAspectFit` framing, and
/// programmatic trigger from the `[◎ LIVE]` pill.
struct PhoneLivePhotoPlayerView: UIViewRepresentable {
    // design-allow: phone-data 传入已解析的 PHLivePhoto 供系统视图播放
    let livePhoto: PHLivePhoto
    let isMuted: Bool
    let playTrigger: Int
    let onPlaybackChange: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(isMuted: isMuted, onPlaybackChange: onPlaybackChange)
    }

    // design-allow: phone-data 创建系统 PHLivePhotoView 支持长按播放
    func makeUIView(context: Context) -> PHLivePhotoView {
        // design-allow: phone-data 实例化 PHLivePhotoView
        let view = PHLivePhotoView()
        view.backgroundColor = .clear
        view.livePhoto = livePhoto
        view.isMuted = isMuted
        view.contentMode = .scaleAspectFit
        view.delegate = context.coordinator
        context.coordinator.lastPlayTrigger = playTrigger
        return view
    }

    // design-allow: phone-data 更新系统 PHLivePhotoView 状态与触发播放
    func updateUIView(_ uiView: PHLivePhotoView, context: Context) {
        context.coordinator.isMuted = isMuted
        context.coordinator.onPlaybackChange = onPlaybackChange
        if uiView.livePhoto !== livePhoto {
            uiView.livePhoto = livePhoto
        }
        if uiView.isMuted != isMuted {
            uiView.isMuted = isMuted
        }
        if uiView.contentMode != .scaleAspectFit {
            uiView.contentMode = .scaleAspectFit
        }
        if context.coordinator.lastPlayTrigger != playTrigger {
            context.coordinator.lastPlayTrigger = playTrigger
            uiView.startPlayback(with: .full)
        }
    }

    // design-allow: phone-data 监听 PHLivePhotoView 播放生命周期以管理音频会话
    final class Coordinator: NSObject, PHLivePhotoViewDelegate {
        var isMuted: Bool
        var onPlaybackChange: (Bool) -> Void
        var lastPlayTrigger = 0

        init(isMuted: Bool, onPlaybackChange: @escaping (Bool) -> Void) {
            self.isMuted = isMuted
            self.onPlaybackChange = onPlaybackChange
        }

        // design-allow: phone-data Live Photo 开始播放时激活对应音频会话
        func livePhotoView(_ livePhotoView: PHLivePhotoView, willBeginPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
            Task { @MainActor [isMuted, onPlaybackChange] in
                PhoneMediaAudioSessionController.shared.activateForPlayback(isMuted: isMuted)
                onPlaybackChange(true)
            }
        }

        // design-allow: phone-data Live Photo 结束播放时礼貌释放音频会话
        func livePhotoView(_ livePhotoView: PHLivePhotoView, didEndPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
            Task { @MainActor [onPlaybackChange] in
                PhoneMediaAudioSessionController.shared.deactivateIfNeeded()
                onPlaybackChange(false)
            }
        }
    }
}

// MARK: - Media Overlay Pills & Grid Badges

/// Honest glass pill shown when viewing a partner's (or remote) video that
/// currently carries only a synced still preview frame.
struct PhoneVideoPreviewOnlyPill: View {
    var glass: PhoneGlass = .regular

    var body: some View {
        // design-allow: phone-copy 伴侣视频静态预览胶囊，待 Wave 2 合并后统一入字串表
        let label = String(localized: "Preview frame", defaultValue: "Preview frame")
        PhoneGlassChip(label, symbol: "film", glass: glass, size: .small)
            .accessibilityIdentifier("writing.video.previewOnly")
    }
}

/// Interactive `[◎ LIVE]` glass pill for Live Photos: tapping plays the full
/// Live Photo in addition to standard press-and-hold playback.
struct PhoneLivePhotoBadgeButton: View {
    let isPlaying: Bool
    var glass: PhoneGlass = .regular
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "livephoto")
                    .symbolEffect(.pulse, isActive: isPlaying)
                    .accessibilityHidden(true)
                Text(verbatim: "LIVE")
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(glass.foreground)
            .padding(.horizontal, 10)
            .frame(minHeight: PhoneMetrics.smallChip)
            .glassEffect(glass.glass(interactive: true), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "Live Photos"))
        .accessibilityIdentifier("writing.livePhoto.badge")
    }
}

/// Compact floating playback & audio controls for native video playback on
/// `WritingPage` (play/pause + speaker mute/unmute toggle + optional duration).
struct PhoneVideoControlsBar: View {
    let isPlaying: Bool
    let isMuted: Bool
    let durationText: String?
    let onTogglePlayPause: () -> Void
    let onToggleMute: () -> Void

    var body: some View {
        // design-allow: phone-copy 视频暂停无障碍文案，待 Wave 2 合并后统一入字串表
        let pauseLabel = String(localized: "Pause", defaultValue: "Pause")
        // design-allow: phone-copy 视频静音切换无障碍文案，待 Wave 2 合并后统一入字串表
        let muteLabel = isMuted
            // design-allow: phone-copy 取消静音无障碍文案，待 Wave 2 合并后统一入字串表
            ? String(localized: "Unmute", defaultValue: "Unmute")
            // design-allow: phone-copy 静音无障碍文案，待 Wave 2 合并后统一入字串表
            : String(localized: "Mute", defaultValue: "Mute")

        HStack(spacing: 8) {
            PhoneGlassButton(
                isPlaying ? pauseLabel : String(localized: "Play"),
                symbol: isPlaying ? "pause.fill" : "play.fill",
                glass: .onPhoto,
                iconOnly: true,
                action: onTogglePlayPause
            )
            .accessibilityIdentifier("writing.video.playPause")

            PhoneGlassButton(
                muteLabel,
                symbol: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                glass: .onPhoto,
                iconOnly: true,
                action: onToggleMute
            )
            .accessibilityIdentifier("writing.video.mute")

            if let durationText {
                Text(verbatim: durationText)
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(minHeight: PhoneMetrics.smallChip)
                    .glassEffect(PhoneGlass.onPhoto.glass(interactive: false), in: Capsule())
                    .accessibilityHidden(true)
            }
        }
    }
}

/// Compact bottom-trailing badge for video duration (`▶ 0:14`) or Live Photo
/// indicator on `MomentsGridSection` and `RecentPhotoTileView` tiles.
struct PhoneMediaTileBadge: View {
    let isVideo: Bool
    let duration: Double?
    var isLivePhoto: Bool = false

    var body: some View {
        if isVideo {
            let durationText: String? = PhoneMediaDurationFormat.text(for: duration)
            HStack(spacing: 3) {
                Image(systemName: "play.fill")
                    .font(.caption2)
                if let durationText {
                    Text(verbatim: durationText)
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, durationText == nil ? 4 : 6)
            .padding(.vertical, 3)
            .background(Paper.shadow.opacity(0.45), in: Capsule())
            .padding(6)
            .accessibilityHidden(true)
        } else if isLivePhoto {
            Image(systemName: "livephoto")
                .font(.caption2)
                .foregroundStyle(.white)
                .shadow(color: Paper.shadow.opacity(0.45), radius: 2, y: 1)
                .padding(6)
                .accessibilityHidden(true)
        }
    }
}
