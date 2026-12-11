import CoreGraphics
import MomentsCore
import SwiftUI
import UIKit

/// The photo viewport behind `WritingPage`: always renders the photo at its
/// true uncropped aspect ratio (`.scaledToFit()` — Item 90 Option 1), draws an
/// already-decoded thumbnail on the first frame so the opening transition never
/// flashes blank, then fades the sharp image in no earlier than 0.18 seconds
/// (motion spec 6.1) while sampling luminance off the main actor so
/// `PhonePaperPlaneSent` picks light or dark lines automatically.
struct WritingPhotoBackdrop: View {
    let photoID: String
    let screenSize: CGSize
    var backgroundTone: Color = Paper.canvas
    let onBrightnessChange: (Double?) -> Void

    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(\.displayScale) private var displayScale

    @State private var loadedPhotoID: String?
    @State private var placeholder: UIImage?
    @State private var sharpImage: UIImage?
    @State private var sharpVisible = false

    var body: some View {
        ZStack {
            backgroundTone
            if let placeholder {
                photoLayer(placeholder)
            }
            if let sharpImage {
                photoLayer(sharpImage)
                    .opacity(sharpVisible ? 1 : 0)
            }
        }
        .frame(width: screenSize.width, height: screenSize.height)
        .clipped()
        .accessibilityHidden(true)
        .task(id: loadKey) {
            await loadPhoto()
        }
    }

    private var loadKey: String {
        let pixels = PhoneThumbnails.pixelSize(for: screenSize, scale: displayScale)
        let edition: Int = thumbnails.edition(of: photoID)
        return "\(photoID)-\(pixels.width)x\(pixels.height)-\(edition)"
    }

    private func photoLayer(_ image: UIImage) -> some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFit()
            .frame(maxWidth: screenSize.width, maxHeight: screenSize.height)
    }

    private func loadPhoto() async {
        guard screenSize.width > 0, screenSize.height > 0 else { return }
        if loadedPhotoID != photoID {
            loadedPhotoID = photoID
            placeholder = nil
            sharpImage = nil
            sharpVisible = false
        }
        let openedAt = ContinuousClock.now
        // Look up any cached size already in memory for the very first frame.
        if placeholder == nil {
            placeholder = thumbnails.cachedImage(for: photoID, size: screenSize, scale: displayScale)
                ?? thumbnails.cachedImage(for: photoID, width: 320, height: 320)
                ?? thumbnails.cachedImage(for: photoID, width: 200, height: 150)
        }
        guard let loaded: UIImage = await thumbnails.image(for: photoID, size: screenSize, scale: displayScale) else {
            return
        }
        guard !Task.isCancelled else { return }

        if placeholder == nil {
            placeholder = loaded
        } else {
            let elapsed: Double = openedAt.duration(to: .now).secondsValue
            let wait: Double = WritingPageLayout.sharpRevealDelay(elapsed: elapsed)
            if wait > 0 {
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled else { return }
            }
            sharpImage = loaded
            withAnimation(Motion.fadeIn) {
                sharpVisible = true
            }
        }

        let brightness: Double? = await Self.samplePlaneRegionBrightness(of: loaded)
        guard !Task.isCancelled else { return }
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
