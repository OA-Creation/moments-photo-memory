// high-risk: sharing: the picture that carries the one-time invitation link
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// The picture a person can send in place of the bare invitation link: a
/// drawing they chose, a few words and a code that holds the link. It names nobody: no photo, no
/// chapter, no sender. The link inside is a secret until someone joins, so
/// the picture stays in memory: never in a file, in Photos or in a log.
@MainActor
enum InvitationCard {
    /// 1080 by 1440 pixels.
    static let size = CGSize(width: 360, height: 480)
    static let scale: CGFloat = 3

    /// The finished card, or nil when it could not be drawn or its code does
    /// not read back as exactly `link`: then the plain link goes out.
    static func picture(for link: URL, style: InvitationCardStyle = .first) -> CGImage? {
        guard let code = code(for: link) else { return nil }
        let renderer = ImageRenderer(content: InvitationCardView(code: code, style: style))
        renderer.scale = scale
        renderer.isOpaque = true
        guard let picture = renderer.cgImage, read(picture) == link.absoluteString else {
            MomentsLog.notice(.sharing, "invitation-card-not-made")
            return nil
        }
        return picture
    }

    static func code(for link: URL) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(link.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }

    /// What a camera reads from the code in a picture.
    static func read(_ picture: CGImage) -> String? {
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        let found = detector?.features(in: CIImage(cgImage: picture)) ?? []
        return found.lazy.compactMap { ($0 as? CIQRCodeFeature)?.messageString }.first
    }
}
