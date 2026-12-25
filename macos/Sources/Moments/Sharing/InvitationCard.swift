// high-risk: sharing: the picture that carries the one-time invitation link
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// The picture a person can send in place of the bare invitation link: a few
/// words and a code that holds the link. It names nobody: no photo, no
/// chapter, no sender. The link inside is a secret until someone joins, so
/// the picture stays in memory: never in a file, in Photos or in a log.
@MainActor
enum InvitationCard {
    /// 1080 by 1440 pixels.
    static let size = CGSize(width: 360, height: 480)
    static let scale: CGFloat = 3

    /// The finished card, or nil when it could not be drawn or its code does
    /// not read back as exactly `link`: then the plain link goes out.
    static func picture(for link: URL) -> CGImage? {
        guard let code = code(for: link) else { return nil }
        let renderer = ImageRenderer(content: InvitationCardView(code: code))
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

/// Fixed sizes and the light palette: it is a picture, not a page.
private struct InvitationCardView: View {
    let code: CGImage

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: "paperplane")
                    .font(.system(size: 40, weight: .light)) // design-allow: font-size 固定尺寸的图片
                    .foregroundStyle(light(Paper.accent))
                Spacer()
                Text(verbatim: "MOMENTS")
                    .font(.system(size: 10, weight: .medium)) // design-allow: font-size 固定尺寸的图片
                    .kerning(2.4)
                    .foregroundStyle(light(Paper.muted))
            }
            Spacer(minLength: 12)
            Text("Let’s write our memories together", tableName: "Settings")
                .font(.system(size: 38, weight: .semibold, design: .serif)) // design-allow: font-size 固定尺寸的图片
                .lineLimit(4)
                .minimumScaleFactor(0.5)
            Spacer(minLength: 12)
            Rectangle().fill(light(Paper.line)).frame(height: 1)
            HStack(spacing: 16) {
                Image(decorative: code, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 116, height: 116)
                VStack(alignment: .leading, spacing: 7) {
                    step(1, Text("Install Moments first.", tableName: "Settings"))
                    step(2, Text("Save this picture, then touch and hold the code in Photos.", tableName: "Settings"))
                    step(3, Text("The first person to open it joins, and nobody else.", tableName: "Settings"))
                }
                .font(.system(size: 12)) // design-allow: font-size 固定尺寸的图片
            }
            .padding(.top, 16)
        }
        .foregroundStyle(light(Paper.ink))
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(light(Paper.printPaper), in: RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous).strokeBorder(light(Paper.line), lineWidth: 1))
        .padding(16)
        .frame(width: InvitationCard.size.width, height: InvitationCard.size.height)
        .background(light(Paper.canvas))
        .environment(\.colorScheme, .light)
        .environment(\.dynamicTypeSize, .large)
    }

    private func step(_ number: Int, _ words: Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: "\(number)").fontWeight(.semibold).foregroundStyle(light(Paper.accent))
            words.fixedSize(horizontal: false, vertical: true)
        }
    }

    private func light(_ color: Color) -> Color { Color(cgColor: Paper.cgColor(color)) }
}
