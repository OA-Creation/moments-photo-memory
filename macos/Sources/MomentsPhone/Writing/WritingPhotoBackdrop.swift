import CoreGraphics
import MomentsCore
import SwiftUI
import UIKit

/// Frame-0 zero-flash photo backdrop for `WritingPage` (Item 106 M2):
/// - Reads `PhoneThumbnails.bestCachedImage(for: photoID)` synchronously in
///   `body` so any 3× grid/cover bitmap already in RAM paints on Frame 0 with
///   zero blank flash and zero `nil` wipe on horizontal swipe.
/// - Keys high-resolution decodes strictly by the quantized screen long edge
///   (`TextureSizeBucket.phoneFullScreenLongEdge`), remaining 100% invariant to
///   chrome, overlay, and keyboard height changes.
/// - Awaits `TransitionFreezeGate.shared.waitUntilSettled()` before decoding
///   full-res bitmaps or sampling paper-plane luminance, then cross-dissolves
///   the sharp image over the RAM thumbnail no earlier than 0.18 s (motion
///   spec 6.1).
/// - Shows both inside the system zoom container (`PhoneNativeZoomScrollView`,
///   maple 2026-12-12), which owns pinch, double-tap and zoomed panning.
struct WritingPhotoBackdrop: View {
    let photoID: String
    let screenSize: CGSize
    var backgroundTone: Color = Paper.canvas
    var isActivePage: Bool = true
    var isZoomEnabled: Bool = true
    var resetZoomToken: Int = 0
    /// A playing video or Live Photo, shown inside the zoomed layer above the
    /// still image so it zooms and pans with it.
    var overlay: AnyView? = nil
    let onBrightnessChange: (Double?) -> Void
    var onAspectRatioChange: ((Double) -> Void)? = nil
    var onZoomStateChange: (Bool) -> Void = { _ in }
    var onWillZoomIn: () -> Void = {}
    var onSingleTap: () -> Void = {}

    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var sharpPhotoID: String?
    @State private var sharpImage: UIImage?
    @State private var sharpVisible = false

    var body: some View {
        let ramImage: UIImage? = thumbnails.bestCachedImage(for: photoID)
        let activeSharp: UIImage? = (sharpPhotoID == photoID) ? sharpImage : nil

        ZStack {
            backgroundTone
            PhoneNativeZoomScrollView(
                photoID: photoID,
                ramImage: ramImage,
                sharpImage: activeSharp,
                sharpVisible: sharpVisible,
                viewportSize: screenSize,
                isZoomEnabled: isZoomEnabled,
                reduceMotion: reduceMotion,
                resetZoomToken: resetZoomToken,
                overlay: overlay,
                onZoomStateChange: onZoomStateChange,
                onWillZoomIn: onWillZoomIn,
                onSingleTap: onSingleTap
            )
        }
        .frame(width: screenSize.width, height: screenSize.height)
        .clipped()
        .accessibilityHidden(true)
        .task(id: loadKey) {
            await loadHighResPhoto()
        }
    }

    private var targetLongEdge: Int {
        PhoneThumbnails.quantizedScreenLongEdge(for: screenSize, scale: displayScale)
    }

    private var loadKey: String {
        let edition: Int = thumbnails.edition(of: photoID)
        return "\(photoID)-\(targetLongEdge)-\(edition)"
    }

    private func loadHighResPhoto() async {
        let longEdge: Int = targetLongEdge
        guard longEdge > 0 else { return }

        let startedAt = ContinuousClock.now
        let ramThumbnail: UIImage? = thumbnails.bestCachedImage(for: photoID)
        let hadRAMThumbnail: Bool = ramThumbnail != nil
        if let ramThumbnail {
            reportAspectRatio(of: ramThumbnail)
        }

        if sharpPhotoID != photoID {
            sharpPhotoID = photoID
            sharpImage = nil
            sharpVisible = false
        }

        // Fast path: if the quantized high-res bitmap is already warm in RAM
        // (for example, pre-warmed neighbor i-1 / i+1), bind it immediately.
        if let cachedSharp = thumbnails.cachedImage(for: photoID, longEdgePixels: longEdge) {
            sharpPhotoID = photoID
            sharpImage = cachedSharp
            sharpVisible = true
            reportAspectRatio(of: cachedSharp)
            await sampleBrightnessIfActive(cachedSharp)
            return
        }

        // Never compete with an active push/zoom/page transition for main-thread
        // or decode bandwidth; Frame-0 RAM texture stays visible while settling.
        await TransitionFreezeGate.shared.waitUntilSettled()
        guard !Task.isCancelled else { return }

        guard let loaded: UIImage = await thumbnails.image(for: photoID, longEdgePixels: longEdge) else {
            return
        }
        guard !Task.isCancelled else { return }
        reportAspectRatio(of: loaded)

        if hadRAMThumbnail && !reduceMotion {
            let elapsed: Double = startedAt.duration(to: .now).secondsValue
            let wait: Double = WritingPageLayout.sharpRevealDelay(elapsed: elapsed)
            if wait > 0 {
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled else { return }
            }
            sharpPhotoID = photoID
            sharpImage = loaded
            withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) {
                sharpVisible = true
            }
        } else {
            sharpPhotoID = photoID
            sharpImage = loaded
            sharpVisible = true
        }

        await sampleBrightnessIfActive(loaded)
    }

    private func reportAspectRatio(of image: UIImage) {
        let width: Double = Double(image.size.width)
        let height: Double = Double(image.size.height)
        guard width > 0, height > 0 else { return }
        let ratio: Double = width / height
        guard ratio.isFinite, ratio > 0 else { return }
        onAspectRatioChange?(ratio)
    }

    private func sampleBrightnessIfActive(_ image: UIImage) async {
        guard isActivePage else { return }
        let brightness: Double? = await Self.samplePlaneRegionBrightness(of: image)
        guard !Task.isCancelled, isActivePage else { return }
        onBrightnessChange(brightness)
    }

    /// Samples mean luminance in the area where `PhonePaperPlaneSent` sits
    /// (centred horizontally across `sentWidth`, vertically at `sentCentre`),
    /// off the main actor on a tiny 16x16 downsample.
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

private extension Duration {
    var secondsValue: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
