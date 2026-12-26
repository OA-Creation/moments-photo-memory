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
protocol PhoneAudioSessionBackend: AnyObject, Sendable {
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
/// background music resumes politely. The system calls run in `AudioSessionOrder`,
/// never on the main thread: they can take long enough to stop a page mid-swipe.
@MainActor
final class PhoneMediaAudioSessionController {
    static let shared = PhoneMediaAudioSessionController()
    /// Owner mandate: default sound ON (unmuted) on iPhone video/Live Photo playback.
    static let defaultIsMuted = false

    private let backend: any PhoneAudioSessionBackend
    private let order: AudioSessionOrder
    /// What was last asked for; the system follows a moment later.
    private(set) var isActive = false
    private(set) var currentCategory: AVAudioSession.Category?

    init(
        backend: any PhoneAudioSessionBackend = SystemPhoneAudioSessionBackend(),
        order: AudioSessionOrder = .shared
    ) {
        self.backend = backend
        self.order = order
    }

    /// `onReady` runs once the session is on, or could not be switched on.
    func activateForPlayback(isMuted: Bool, onReady: (@MainActor @Sendable () -> Void)? = nil) {
        applyCategory(isMuted: isMuted)
        isActive = true
        order.enqueue { [backend] in
            do {
                try backend.setActive(true, options: [])
            } catch {
                MomentsLog.error(.app, "phone-audio-session-activate-failed", error: error)
            }
            if let onReady {
                Task { @MainActor in onReady() }
            }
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
        order.enqueue { [backend] in
            do {
                try backend.setActive(false, options: .notifyOthersOnDeactivation)
            } catch {
                MomentsLog.error(.app, "phone-audio-session-deactivate-failed", error: error)
            }
        }
    }

    private func applyCategory(isMuted: Bool) {
        let category: AVAudioSession.Category = isMuted ? .ambient : .playback
        let mode: AVAudioSession.Mode = isMuted ? .default : .moviePlayback
        let options: AVAudioSession.CategoryOptions = isMuted ? [.mixWithOthers] : []
        currentCategory = category
        order.enqueue { [backend] in
            do {
                try backend.setCategory(category, mode: mode, options: options)
            } catch {
                MomentsLog.error(.app, "phone-audio-session-category-failed", error: error)
            }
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
    /// Micro-pinch deadzone above 1.0x fit matching Apple Photos: slight
    /// two-finger jitter below this scale neither hides chrome / enters zoomed
    /// mode nor sticks on release, snapping cleanly back to `minimumZoomScale`.
    static let zoomedThreshold: CGFloat = 1.05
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
        scale >= zoomedThreshold
    }

    static func clampedScale(_ proposed: CGFloat) -> CGFloat {
        guard proposed.isFinite else { return minimumZoomScale }
        return min(maximumZoomScale, max(minimumZoomScale, proposed))
    }

    static func settledScale(_ proposed: CGFloat) -> CGFloat {
        let clamped: CGFloat = clampedScale(proposed)
        return clamped < zoomedThreshold ? minimumZoomScale : clamped
    }

    /// Width of one full-screen pager stride: one viewport plus the inter-page
    /// gap (`interPageSpacing`).
    static func pageStride(viewportWidth: CGFloat) -> CGFloat {
        max(1, viewportWidth) + interPageSpacing
    }

    /// Horizontal `contentOffset.x` that centres page `index` inside the
    /// extended paging `UICollectionView`. `PhonePhotoPagerFlowLayout` sets
    /// `flipsHorizontallyInOppositeLayoutDirection = true`, so UIKit keeps
    /// layout coordinates and `contentOffset.x` in logical index order for
    /// both LTR and RTL.
    static func pageOffsetX(
        forIndex index: Int,
        viewportWidth: CGFloat,
        pageCount: Int
    ) -> CGFloat {
        guard pageCount > 0 else { return 0 }
        let clamped: Int = min(max(index, 0), pageCount - 1)
        return CGFloat(clamped) * pageStride(viewportWidth: viewportWidth)
    }

    /// Page index currently occupying the majority of the viewport: flips the
    /// instant a horizontal drag crosses the 50% midpoint between adjacent pages
    /// (matching Apple Photos' mid-drag metadata switch).
    static func activePageIndex(
        contentOffsetX: CGFloat,
        viewportWidth: CGFloat,
        pageCount: Int
    ) -> Int {
        guard pageCount > 1 else { return 0 }
        let stride: CGFloat = pageStride(viewportWidth: viewportWidth)
        let raw: CGFloat = (contentOffsetX / stride).rounded()
        guard raw.isFinite else { return 0 }
        return min(max(Int(raw), 0), pageCount - 1)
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
    static func centeredContentCenter(
        contentSize: CGSize,
        viewportSize: CGSize,
        verticalOffset: CGFloat = 0
    ) -> CGPoint {
        let insetX: CGFloat = max((viewportSize.width - contentSize.width) * 0.5, 0)
        let insetY: CGFloat = max((viewportSize.height - contentSize.height) * 0.5, 0)
        let appliedOffsetY: CGFloat
        if verticalOffset.isFinite, contentSize.height < viewportSize.height {
            appliedOffsetY = min(max(verticalOffset, -insetY), insetY)
        } else {
            appliedOffsetY = 0
        }
        return CGPoint(
            x: contentSize.width * 0.5 + insetX,
            y: contentSize.height * 0.5 + insetY + appliedOffsetY
        )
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

// design-allow: phone-data 按局部标识在后台线程解析 PHAsset，避免阻塞主线程
typealias PhoneMediaAssetFetcher = @Sendable (String) async -> PHAsset?

enum PhoneMediaAssetLookup {
    /// Runs a blocking lookup off the main actor while propagating parent
    /// task cancellation into the detached work unit.
    static func runCancellableDetached<T: Sendable>(
        priority: TaskPriority = .userInitiated,
        operation: @escaping @Sendable () -> T?
    ) async -> T? {
        guard !Task.isCancelled else { return nil }
        let work = Task.detached(priority: priority) { () -> T? in
            guard !Task.isCancelled else { return nil }
            return operation()
        }
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }

    // design-allow: phone-data 默认通过可取消的 Task.detached 在后台线程查询 PHAsset
    static let system: PhoneMediaAssetFetcher = { (localIdentifier: String) in
        await runCancellableDetached(priority: .userInitiated) {
            // design-allow: phone-data 仅按局部标识读取已解析的本地媒体 PHAsset 用于播放
            PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject
        }
    }
}

/// Pure clamping, end-of-media, progress, and timestamp rules for the compact
/// iPhone video scrubber so playback scrubbing math stays deterministic in unit tests.
enum PhoneVideoScrubbingPolicy {
    static let endThresholdSeconds: Double = 0.1

    static func clampedTime(_ seconds: Double, duration: Double) -> Double {
        guard seconds.isFinite, duration.isFinite, duration > 0 else { return 0 }
        return min(max(0, seconds), duration)
    }

    static func isAtEnd(_ seconds: Double, duration: Double) -> Bool {
        guard duration.isFinite, duration > 0 else { return false }
        return clampedTime(seconds, duration: duration) >= max(0, duration - endThresholdSeconds)
    }

    static func progress(currentTime: Double, duration: Double) -> Double {
        guard duration.isFinite, duration > 0 else { return 0 }
        return clampedTime(currentTime, duration: duration) / duration
    }

    static func formattedTimestamp(_ seconds: Double) -> String {
        let clamped: Double = seconds.isFinite ? max(0, seconds) : 0
        let totalSeconds = Int(clamped.rounded(.down))
        let hours: Int = totalSeconds / 3_600
        let minutes: Int = (totalSeconds % 3_600) / 60
        let remaining: Int = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remaining)
        }
        return String(format: "%d:%02d", minutes, remaining)
    }
}

/// Tracks in-flight slider session values so `Slider`'s `onEditingChanged(true)`
/// never clobbers a value already written by `Binding.set` in the same frame.
struct PhoneVideoScrubberSessionState: Equatable, Sendable {
    var isDragging = false
    var scrubTime: Double = 0
    var hasValueInCurrentDrag = false

    mutating func recordValue(_ value: Double) {
        scrubTime = value
        hasValueInCurrentDrag = true
    }

    mutating func beginEditing(fallbackTime: Double) {
        if !hasValueInCurrentDrag {
            scrubTime = fallbackTime
        }
        isDragging = true
    }

    mutating func endEditing(fallbackTime: Double) -> Double {
        let finalTime: Double = hasValueInCurrentDrag ? scrubTime : fallbackTime
        isDragging = false
        hasValueInCurrentDrag = false
        return finalTime
    }
}

@MainActor
@Observable
final class PhoneVideoPlaybackController {
    private(set) var player: AVPlayer?
    private(set) var isPlaying = false
    private(set) var isLoading = false
    private(set) var isDownloadingFromICloud = false
    private(set) var hasEnded = false
    private(set) var currentTime: Double = 0
    private(set) var duration: Double = 0
    private(set) var isScrubbing = false
    /// Owner mandate: default sound ON (`isMuted = false`).
    private(set) var isMuted: Bool = PhoneMediaAudioSessionController.defaultIsMuted

    @ObservationIgnored private let audioSession: PhoneMediaAudioSessionController
    @ObservationIgnored private let fetchAsset: PhoneMediaAssetFetcher
    @ObservationIgnored private var activeLocalIdentifier: String?
    @ObservationIgnored private var loadGeneration: UInt64 = 0
    @ObservationIgnored private var assetFetchTask: Task<Void, Never>?
    // design-allow: phone-data 跟踪进行中的 PhotoKit 视频流请求 ID 以便切图时取消
    @ObservationIgnored private var requestID: PHImageRequestID = PHInvalidImageRequestID
    @ObservationIgnored private var observedPlayer: AVPlayer?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var wasPlayingBeforeScrub = false
    @ObservationIgnored private var playRequest: UInt64 = 0
    @ObservationIgnored private var isSeekInProgress = false
    @ObservationIgnored private var pendingSeek: (time: CMTime, exact: Bool)?

    init(
        audioSession: PhoneMediaAudioSessionController? = nil,
        fetchAsset: @escaping PhoneMediaAssetFetcher = PhoneMediaAssetLookup.system
    ) {
        self.audioSession = audioSession ?? .shared
        self.fetchAsset = fetchAsset
    }

    deinit {
        assetFetchTask?.cancel()
        // design-allow: phone-data 释放控制器时取消遗留 PhotoKit 视频请求
        if requestID != PHInvalidImageRequestID {
            // design-allow: phone-data 释放时通过 PHImageManager 取消视频请求
            PHImageManager.default().cancelImageRequest(requestID)
        }
        if let timeObserver, let observedPlayer {
            observedPlayer.removeTimeObserver(timeObserver)
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        observedPlayer?.pause()
    }

    var currentGeneration: UInt64 { loadGeneration }

    func loadAndPlay(localIdentifier: String) {
        guard activeLocalIdentifier != localIdentifier || player == nil else {
            if !isPlaying, !hasEnded {
                resume()
            }
            return
        }
        stop()
        let generation: UInt64 = loadGeneration
        activeLocalIdentifier = localIdentifier
        isLoading = true
        isDownloadingFromICloud = false
        hasEnded = false

        let fetcher: PhoneMediaAssetFetcher = fetchAsset
        assetFetchTask = Task { @MainActor [weak self] in
            let asset = await fetcher(localIdentifier)
            guard let self,
                  !Task.isCancelled,
                  self.shouldAcceptCallback(generation: generation, localIdentifier: localIdentifier) else {
                return
            }
            self.assetFetchTask = nil
            guard let asset else {
                self.isLoading = false
                return
            }
            self.requestVideoItem(for: asset, localIdentifier: localIdentifier, generation: generation)
        }
    }

    // design-allow: phone-data 使用后台已解析的 PHAsset 向 PHImageManager 发起视频流请求
    private func requestVideoItem(for asset: PHAsset, localIdentifier: String, generation: UInt64) {
        // design-allow: phone-data 配置本地/iCloud 视频播放请求选项
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .automatic
        options.progressHandler = { [weak self] (progress: Double, _, _, _) in
            Task { @MainActor [weak self] in
                guard let self,
                      self.shouldAcceptCallback(generation: generation, localIdentifier: localIdentifier) else {
                    return
                }
                if progress < 1.0 {
                    self.isDownloadingFromICloud = true
                }
            }
        }

        // design-allow: phone-data 请求本地视频 AVPlayerItem 以实现原生播放
        requestID = PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { [weak self] (item: AVPlayerItem?, _) in
            Task { @MainActor [weak self] in
                guard let self,
                      self.shouldAcceptCallback(generation: generation, localIdentifier: localIdentifier) else {
                    return
                }
                // design-allow: phone-data 清除已完成的 PhotoKit 请求 ID
                self.requestID = PHInvalidImageRequestID
                self.isLoading = false
                self.isDownloadingFromICloud = false
                guard let item else { return }
                self.attachAndPlay(item: item, generation: generation)
            }
        }
    }

    func shouldAcceptCallback(generation: UInt64, localIdentifier: String) -> Bool {
        loadGeneration == generation && activeLocalIdentifier == localIdentifier
    }

    func togglePlayPause() {
        guard let player else { return }
        if isPlaying {
            pause()
        } else {
            if hasEnded || PhoneVideoScrubbingPolicy.isAtEnd(currentTime, duration: duration) {
                currentTime = 0
                hasEnded = false
                enqueueSeek(to: .zero, exact: true, on: player)
            }
            resume()
        }
    }

    func beginScrubbing() {
        guard !isScrubbing else { return }
        wasPlayingBeforeScrub = isPlaying
        isScrubbing = true
        if isPlaying {
            pause()
        }
    }

    func scrub(to seconds: Double, fallbackDuration: Double = 0, exact: Bool = false) {
        let effectiveDuration: Double = duration > 0 ? duration : fallbackDuration
        let clamped: Double = PhoneVideoScrubbingPolicy.clampedTime(seconds, duration: effectiveDuration)
        currentTime = clamped
        hasEnded = PhoneVideoScrubbingPolicy.isAtEnd(clamped, duration: effectiveDuration)
        guard let player else { return }
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        enqueueSeek(to: target, exact: exact, on: player)
    }

    func endScrubbing(at seconds: Double, fallbackDuration: Double = 0) {
        scrub(to: seconds, fallbackDuration: fallbackDuration, exact: true)
        let shouldResume: Bool = wasPlayingBeforeScrub && !hasEnded
        isScrubbing = false
        wasPlayingBeforeScrub = false
        if shouldResume {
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
        loadGeneration &+= 1
        assetFetchTask?.cancel()
        assetFetchTask = nil
        // design-allow: phone-data 取消未完成的 PhotoKit 视频请求避免后台泄漏
        if requestID != PHInvalidImageRequestID {
            // design-allow: phone-data 通过 PHImageManager 取消视频请求
            PHImageManager.default().cancelImageRequest(requestID)
            // design-allow: phone-data 重置请求 ID
            requestID = PHInvalidImageRequestID
        }
        detachPlayerObservers()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        activeLocalIdentifier = nil
        isPlaying = false
        isLoading = false
        isDownloadingFromICloud = false
        hasEnded = false
        currentTime = 0
        duration = 0
        isScrubbing = false
        wasPlayingBeforeScrub = false
        isSeekInProgress = false
        pendingSeek = nil
        audioSession.deactivateIfNeeded()
    }

    /// Exposed internally for deterministic lifecycle & observer tests.
    var hasActiveObservers: Bool {
        timeObserver != nil && endObserver != nil
    }

    private func detachPlayerObservers() {
        if let timeObserver, let observedPlayer {
            observedPlayer.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        observedPlayer = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }

    private func enqueueSeek(to target: CMTime, exact: Bool, on activePlayer: AVPlayer) {
        pendingSeek = (time: target, exact: exact)
        guard !isSeekInProgress else { return }
        flushNextSeek(on: activePlayer, generation: loadGeneration)
    }

    private func flushNextSeek(on activePlayer: AVPlayer, generation: UInt64) {
        guard loadGeneration == generation,
              player === activePlayer,
              let next = pendingSeek else {
            isSeekInProgress = false
            return
        }
        pendingSeek = nil
        isSeekInProgress = true
        let tolerance: CMTime = next.exact ? .zero : CMTime(seconds: 0.05, preferredTimescale: 600)
        activePlayer.seek(to: next.time, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self, weak activePlayer] _ in
            Task { @MainActor [weak self, weak activePlayer] in
                guard let self,
                      let activePlayer,
                      self.loadGeneration == generation,
                      self.player === activePlayer else {
                    return
                }
                self.isSeekInProgress = false
                if self.pendingSeek != nil {
                    self.flushNextSeek(on: activePlayer, generation: generation)
                }
            }
        }
    }

    private func resume() {
        guard let player else { return }
        player.isMuted = isMuted
        isPlaying = true
        playRequest &+= 1
        let request: UInt64 = playRequest
        audioSession.activateForPlayback(isMuted: isMuted) { [weak self, weak player] in
            // Paused, left or asked again while the session was switching on.
            guard let self, let player,
                  self.player === player, self.isPlaying, self.playRequest == request else { return }
            player.play()
        }
    }

    func attachAndPlay(item: AVPlayerItem, generation: UInt64? = nil, fallbackDuration: Double = 0) {
        let expectedGeneration: UInt64 = generation ?? loadGeneration
        guard expectedGeneration == loadGeneration else { return }

        // Always tear down any prior player and observers before mounting a new
        // item so duplicate deliveries can never leak AVPlayer/NotificationCenter observers.
        detachPlayerObservers()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        isSeekInProgress = false
        pendingSeek = nil

        let newPlayer = AVPlayer(playerItem: item).silencedInTests()
        newPlayer.isMuted = isMuted
        newPlayer.actionAtItemEnd = .pause
        player = newPlayer
        observedPlayer = newPlayer
        let initialDuration: Double = item.duration.seconds
        if initialDuration.isFinite && initialDuration > 0 {
            duration = initialDuration
        } else if fallbackDuration.isFinite && fallbackDuration > 0 {
            duration = fallbackDuration
        } else {
            duration = 0
        }
        currentTime = 0
        hasEnded = false

        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = newPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self, weak newPlayer, weak item] (time: CMTime) in
            MainActor.assumeIsolated {
                guard let self,
                      let newPlayer,
                      let item,
                      self.loadGeneration == expectedGeneration,
                      self.player === newPlayer,
                      self.player?.currentItem === item else {
                    return
                }
                self.handlePeriodicTime(time, itemDuration: item.duration)
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self, weak newPlayer, weak item] _ in
            MainActor.assumeIsolated {
                guard let self,
                      let newPlayer,
                      let item,
                      self.loadGeneration == expectedGeneration,
                      self.player === newPlayer,
                      self.player?.currentItem === item else {
                    return
                }
                self.handlePlaybackEnded()
            }
        }
        resume()
    }

    func handlePeriodicTime(_ time: CMTime, itemDuration: CMTime) {
        guard !isScrubbing else { return }
        let resolvedDuration: Double = itemDuration.seconds
        if resolvedDuration.isFinite && resolvedDuration > 0 {
            duration = resolvedDuration
        }
        let seconds: Double = time.seconds
        if seconds.isFinite && seconds >= 0 {
            currentTime = duration > 0 ? min(seconds, duration) : seconds
        }
    }

    func handlePlaybackEnded() {
        isPlaying = false
        hasEnded = true
        if duration > 0 {
            currentTime = duration
        }
        audioSession.deactivateIfNeeded()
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

    @ObservationIgnored private let fetchAsset: PhoneMediaAssetFetcher
    @ObservationIgnored private var activeLocalIdentifier: String?
    @ObservationIgnored private var loadGeneration: UInt64 = 0
    @ObservationIgnored private var assetFetchTask: Task<Void, Never>?
    // design-allow: phone-data 跟踪进行中的 Live Photo 请求 ID 以便切图时取消
    @ObservationIgnored private var requestID: PHImageRequestID = PHInvalidImageRequestID

    init(fetchAsset: @escaping PhoneMediaAssetFetcher = PhoneMediaAssetLookup.system) {
        self.fetchAsset = fetchAsset
    }

    deinit {
        assetFetchTask?.cancel()
        // design-allow: phone-data 释放加载器时取消遗留 Live Photo 请求
        if requestID != PHInvalidImageRequestID {
            // design-allow: phone-data 释放时通过 PHImageManager 取消 Live Photo 请求
            PHImageManager.default().cancelImageRequest(requestID)
        }
    }

    var currentGeneration: UInt64 { loadGeneration }

    func shouldAcceptCallback(generation: UInt64, localIdentifier: String) -> Bool {
        loadGeneration == generation && activeLocalIdentifier == localIdentifier
    }

    func load(localIdentifier: String, targetSize: CGSize) {
        guard activeLocalIdentifier != localIdentifier || livePhoto == nil else { return }
        stop()
        let generation: UInt64 = loadGeneration
        activeLocalIdentifier = localIdentifier
        isLoading = true

        let fetcher: PhoneMediaAssetFetcher = fetchAsset
        assetFetchTask = Task { @MainActor [weak self] in
            let asset = await fetcher(localIdentifier)
            guard let self,
                  !Task.isCancelled,
                  self.shouldAcceptCallback(generation: generation, localIdentifier: localIdentifier) else {
                return
            }
            self.assetFetchTask = nil
            guard let asset else {
                self.isLoading = false
                return
            }
            self.requestLivePhoto(for: asset, localIdentifier: localIdentifier, targetSize: targetSize, generation: generation)
        }
    }

    // design-allow: phone-data 使用后台已解析的 PHAsset 请求原生 PHLivePhoto 实例
    private func requestLivePhoto(for asset: PHAsset, localIdentifier: String, targetSize: CGSize, generation: UInt64) {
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
                guard let self,
                      self.shouldAcceptCallback(generation: generation, localIdentifier: localIdentifier) else {
                    return
                }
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
        loadGeneration &+= 1
        assetFetchTask?.cancel()
        assetFetchTask = nil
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
        PhoneGlassChip(String(localized: "Preview frame"), symbol: "film", glass: glass, size: .small)
            .accessibilityIdentifier("writing.video.previewOnly")
    }
}

/// Interactive `[◎ LIVE]` glass pill for Live Photos: tapping plays the full
/// Live Photo in addition to standard press-and-hold playback. Visual height
/// stays compact while preserving a full 44pt touch target and respecting
/// Reduce Motion.
struct PhoneLivePhotoBadgeButton: View {
    let isPlaying: Bool
    var glass: PhoneGlass = .regular
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "livephoto")
                    .symbolEffect(.pulse, isActive: isPlaying && !reduceMotion)
                    .accessibilityHidden(true)
                Text(verbatim: "LIVE")
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(glass.foreground)
            .padding(.horizontal, 10)
            .frame(minHeight: PhoneMetrics.smallChip)
            .glassEffect(glass.glass(interactive: true), in: Capsule())
            .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "Live Photos"))
        .accessibilityIdentifier("writing.livePhoto.badge")
    }
}

/// Compact floating playback & audio controls for native video playback on
/// `WritingPage` (play/pause + speaker mute/unmute toggle + compact scrubbing
/// progress capsule grouped inside `GlassEffectContainer`).
struct PhoneVideoControlsBar: View {
    let isPlaying: Bool
    let isMuted: Bool
    let durationText: String?
    var currentTime: Double = 0
    var duration: Double = 0
    let onTogglePlayPause: () -> Void
    let onToggleMute: () -> Void
    var onBeginScrubbing: (() -> Void)? = nil
    var onScrub: ((Double) -> Void)? = nil
    var onEndScrubbing: ((Double) -> Void)? = nil

    @State private var scrubberSession = PhoneVideoScrubberSessionState()

    var body: some View {
        let pauseLabel: String = String(localized: "Pause")
        let muteLabel: String = isMuted ? String(localized: "Unmute") : String(localized: "Mute")
        let resolvedDuration: Double = duration.isFinite && duration > 0 ? duration : 0
        let activeTime: Double = PhoneVideoScrubbingPolicy.clampedTime(
            scrubberSession.isDragging ? scrubberSession.scrubTime : currentTime,
            duration: resolvedDuration
        )

        GlassEffectContainer(spacing: 8) {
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

                if resolvedDuration > 0, let onScrub {
                    scrubberCapsule(
                        activeTime: activeTime,
                        totalDuration: resolvedDuration,
                        onScrub: onScrub
                    )
                } else if let durationText {
                    Text(verbatim: durationText)
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 10)
                        .frame(minHeight: PhoneMetrics.smallChip)
                        .glassEffect(PhoneGlass.onPhoto.glass(interactive: false), in: Capsule())
                        .accessibilityHidden(true)
                }
            }
        }
    }

    private func scrubberCapsule(
        activeTime: Double,
        totalDuration: Double,
        onScrub: @escaping (Double) -> Void
    ) -> some View {
        let valueBinding = Binding<Double>(
            get: { activeTime },
            set: { (updated: Double) in
                scrubberSession.recordValue(updated)
                onScrub(updated)
            }
        )
        return HStack(spacing: 8) {
            Text(verbatim: PhoneVideoScrubbingPolicy.formattedTimestamp(activeTime))
                .font(.caption2.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize()
                .accessibilityHidden(true)

            Slider(value: valueBinding, in: 0...totalDuration) { (editing: Bool) in
                if editing {
                    scrubberSession.beginEditing(fallbackTime: activeTime)
                    onBeginScrubbing?()
                } else {
                    let finalTime: Double = scrubberSession.endEditing(fallbackTime: activeTime)
                    onEndScrubbing?(finalTime)
                }
            }
            .tint(.white)
            .frame(minWidth: 96, maxWidth: 168)
            .accessibilityLabel("Playback position")
            .accessibilityIdentifier("writing.video.scrubber")

            Text(verbatim: durationText ?? PhoneVideoScrubbingPolicy.formattedTimestamp(totalDuration))
                .font(.caption2.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(Color.white.opacity(0.85))
                .lineLimit(1)
                .fixedSize()
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: PhoneMetrics.control)
        .glassEffect(PhoneGlass.onPhoto.glass(interactive: false), in: Capsule())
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
