// high-risk: sharing: the picture that carries the one-time invitation link
import CoreImage
import CoreImage.CIFilterBuiltins
import MomentsCore
import SwiftUI

/// The picture a person can send in place of the bare invitation link: a
/// drawing they chose, a few words and a code. The code holds the link, or the
/// page that hands it on once there is one (`InvitationPage`). It names nobody: no photo, no
/// chapter, no sender. The link inside is a secret until someone joins, so
/// the picture stays in memory: never in a file, in Photos or in a log.
@MainActor
enum InvitationCard {
    /// 1080 by 1440 pixels.
    static let size = CGSize(width: 360, height: 480)
    static let scale: CGFloat = 3

    /// The finished card, or nil when it could not be drawn or its code does
    /// not read back exactly: then the plain link goes out.
    static func picture(for link: URL, style: InvitationCardStyle = .first, page: URL? = InvitationPage.address) -> CGImage? {
        var content: URL = link
        if let page {
            guard let pageLink = InvitationPage.link(for: link, page: page) else {
                MomentsLog.notice(.sharing, "invitation-card-link-not-known")
                return nil
            }
            content = pageLink
        }
        guard let code = code(for: content, brown: page != nil) else { return nil }
        let renderer = ImageRenderer(content: InvitationCardView(code: code, style: style, opensPage: page != nil))
        renderer.scale = scale
        renderer.isOpaque = true
        guard let picture = renderer.cgImage, read(picture) == content.absoluteString else {
            MomentsLog.notice(.sharing, "invitation-card-not-made")
            return nil
        }
        return picture
    }

    /// Black, or the brown of the page cards' words.
    static func code(for link: URL, brown: Bool = false) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(link.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard var output = filter.outputImage else { return nil }
        if brown {
            let tint = CIFilter.falseColor()
            tint.inputImage = output
            tint.color0 = CIColor(red: 0x2B / 255, green: 0x21 / 255, blue: 0x1C / 255)
            tint.color1 = CIColor.white
            guard let tinted = tint.outputImage else { return nil }
            output = tinted
        }
        return CIContext().createCGImage(output, from: output.extent)
    }

    /// What a camera reads from the code in a picture.
    static func read(_ picture: CGImage) -> String? {
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        let found = detector?.features(in: CIImage(cgImage: picture)) ?? []
        return found.lazy.compactMap { ($0 as? CIQRCodeFeature)?.messageString }.first
    }
}
