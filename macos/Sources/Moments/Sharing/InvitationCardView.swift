// high-risk: sharing: what is drawn around the one-time invitation link
import MomentsCore
import SwiftUI

/// The cards a person can choose from (maple 2026-12-28). The first is chosen
/// each time the page opens.
enum InvitationCardStyle: String, CaseIterable, Identifiable {
    case cat, receipt, photos, door, hey, fridge

    static let first: InvitationCardStyle = .cat
    var id: String { rawValue }

    /// For VoiceOver; on the page the small card itself is the name.
    var name: String {
        switch self {
        case .cat: String(localized: "Cat in a box", table: "Settings")
        case .receipt: String(localized: "Receipt", table: "Settings")
        case .photos: String(localized: "Scattered photos", table: "Settings")
        case .door: String(localized: "Open door", table: "Settings")
        case .hey: String(localized: "Just a hey", table: "Settings")
        case .fridge: String(localized: "Fridge door", table: "Settings")
        }
    }

    /// The drawing in the asset catalog, 360 by 480, with the paper the code
    /// lies on. Fixed drawings: never one of the person's photos.
    var artwork: String { "Invitation" + rawValue.capitalized }

    /// Where the code's paper lies in the drawing.
    var codePlace: (x: CGFloat, y: CGFloat, side: CGFloat, degrees: Double) {
        switch self {
        case .cat: (122, 264, 116, -2)
        case .receipt: (122, 272, 112, 0)
        case .photos: (222, 330, 114, 0)
        case .door: (198, 348, 112, 0)
        case .hey: (28, 328, 124, 0)
        case .fridge: (196, 206, 122, -2)
        }
    }

    /// The handwritten line on the fridge is a drawing too, one for each
    /// language: "给你贴了几张", "Stuck a few up", "Für dich angepinnt".
    static func fridgeWords(language: String?) -> String {
        switch language?.prefix(2) {
        case "zh": "InvitationFridgeWords-zh"
        case "de": "InvitationFridgeWords-de"
        default: "InvitationFridgeWords-en"
        }
    }
}

/// Fixed sizes and colours: it is a picture, not a page.
struct InvitationCardView: View {
    let code: CGImage
    let style: InvitationCardStyle
    /// The code opens the page, which says the rest; else the card must say
    /// how to open the iCloud link.
    let opensPage: Bool

    /// The approved drawing's own tones, the same day and night.
    private enum Tone: UInt32 {
        case ink = 0x2B211C, soft = 0x4C3D35, faint = 0x6B5A50
        case cream = 0xFFF3E6, lamp = 0xFFF6E0, dusk = 0xE9E2F5

        var color: Color {
            Color(.sRGB, red: Double(rawValue >> 16 & 0xFF) / 255, green: Double(rawValue >> 8 & 0xFF) / 255,
                  blue: Double(rawValue & 0xFF) / 255)
        }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Image(decorative: style.artwork).resizable()
            words
            codeOnItsPaper
        }
        .frame(width: InvitationCard.size.width, height: InvitationCard.size.height)
        .clipped()
        .environment(\.colorScheme, .light)
        .environment(\.dynamicTypeSize, .large)
    }

    private var codeOnItsPaper: some View {
        let place = style.codePlace
        // The code brings one empty module on each side; it needs three.
        let side: CGFloat = place.side * CGFloat(code.width) / CGFloat(code.width + 4)
        return Image(decorative: code, scale: 1)
            .interpolation(.none)
            .resizable()
            .frame(width: side, height: side)
            .rotationEffect(.degrees(place.degrees))
            .blendMode(.multiply)
            .position(x: place.x + place.side / 2, y: place.y + place.side / 2)
    }

    @ViewBuilder private var words: some View {
        switch style {
        case .cat:
            line(Text("Drop by anytime", tableName: "Settings"), 40, .black, x: 24, y: 47, width: 312, .center)
            line(Text("The photos are in here. Just look.", tableName: "Settings"), 15, x: 24, y: 89, width: 312, .center)
            steps(wide: true, x: 24, y: opensPage ? 434 : 424, width: 312, .center)
        case .receipt:
            line(Text("Just browsing", tableName: "Settings"), 30, .black, x: 68, y: 61, width: 224, .center)
            line(Text("MOMENTS PHOTO SHOP", tableName: "Settings"), 13, x: 68, y: 91, width: 224, .center, .faint)
            entry(Text("Blurry cat", tableName: "Settings"), Text(verbatim: "× 1"), y: 138)
            entry(Text("Same dinner, again", tableName: "Settings"), Text(verbatim: "× 6"), y: 166)
            entry(Text("Clouds", tableName: "Settings"), Text(verbatim: "× 3"), y: 194)
            entry(Text("Total", tableName: "Settings"), Text("Free", tableName: "Settings"), 18, .black, y: 240)
            steps(wide: true, x: opensPage ? 56 : 60, y: opensPage ? 396 : 388, width: opensPage ? 248 : 240, .center, .soft)
        case .photos:
            line(Text("Lately,\nin photos", tableName: "Settings"), 30, .black, x: 24, y: 338, width: 190, lines: 2)
            steps(x: 24, y: 386, width: 184)
        case .door:
            let title: String = String(localized: "Door’s\nopen", table: "Settings")
            VStack(alignment: .leading, spacing: 8) {
                text(Text(title), title.contains("\n") ? 40 : 46, .black, .lamp).fixedSize()
                text(Text("Come see the photos.", tableName: "Settings"), 15, .regular, .dusk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: 140, alignment: .leading)
            .offset(x: 24, y: 58)
            steps(x: 24, y: 394, width: opensPage ? 128 : 116, .leading, .dusk)
        case .hey:
            line(Text("Hey", tableName: "Settings"), 210, .black, x: 20, y: 134, width: 306, .leading, .cream)
            line(Text("Photos are in here.", tableName: "Settings"), 22, .bold, x: 28, y: 277, width: 300, .leading, .cream)
            steps(x: 168, y: 384, width: 170, .leading, .cream)
        case .fridge:
            Image(decorative: InvitationCardStyle.fridgeWords(language: Bundle.main.preferredLocalizations.first)).resizable()
            line(Text("Have a peek when you pass by.", tableName: "Settings"), 13, x: 66, y: 111, width: 254, .center)
                .rotationEffect(.degrees(2), anchor: UnitPoint(x: 193.0 / 360, y: 111.0 / 480))
            steps(x: 192, y: 340, width: 132, .center)
                .rotationEffect(.degrees(-2), anchor: UnitPoint(x: 258.0 / 360, y: 371.0 / 480))
        }
    }

    private func text(_ words: Text, _ size: CGFloat, _ weight: Font.Weight, _ tone: Tone) -> some View {
        words
            .font(.system(size: size, weight: weight)) // design-allow: font-size 固定尺寸的图片
            .foregroundStyle(tone.color)
    }

    /// One line, or `lines`, whose middle is at `y`; long words get smaller.
    private func line(_ words: Text, _ size: CGFloat, _ weight: Font.Weight = .regular, x: CGFloat, y: CGFloat, width: CGFloat,
                      lines: Int = 1, _ alignment: TextAlignment = .leading, _ tone: Tone = .ink) -> some View {
        text(words, size, weight, tone)
            .multilineTextAlignment(alignment)
            .lineLimit(lines)
            .minimumScaleFactor(0.4)
            .frame(width: width, height: size * 1.5 * CGFloat(lines), alignment: alignment == .center ? .center : .leading)
            .position(x: x + width / 2, y: y)
    }

    /// One row of the receipt.
    private func entry(_ what: Text, _ amount: Text, _ size: CGFloat = 15, _ weight: Font.Weight = .regular, y: CGFloat) -> some View {
        HStack(spacing: 8) {
            text(what, size, weight, .ink).minimumScaleFactor(0.6)
            Spacer(minLength: 0)
            text(amount, size, weight, .ink).fixedSize()
        }
        .lineLimit(1)
        .frame(width: 224, height: size * 1.5)
        .position(x: 180, y: y)
    }

    /// How to open it, from `y` down.
    private func steps(wide: Bool = false, x: CGFloat, y: CGFloat, width: CGFloat, _ alignment: TextAlignment = .leading,
                       _ tone: Tone = .ink) -> some View {
        let words: Text = if opensPage {
            wide
                ? Text("Touch and hold the code to look.", tableName: "Settings")
                : Text("Touch and hold\nthe code to look.", tableName: "Settings")
        } else {
            wide
                ? Text("Save to Photos, then hold the code.\nYou’ll need Moments first.", tableName: "Settings")
                : Text("Save to Photos,\nthen hold the code.\nYou’ll need Moments first.", tableName: "Settings")
        }
        return text(words, opensPage ? 15 : 12, .regular, tone)
            .multilineTextAlignment(alignment)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: width, alignment: alignment == .center ? .center : .leading)
            .offset(x: x, y: y)
            .frame(width: InvitationCard.size.width, height: InvitationCard.size.height, alignment: .topLeading)
    }
}

/// One small card to choose from; the chosen one has a ring around it.
struct InvitationCardChoice: View {
    let style: InvitationCardStyle
    let isChosen: Bool
    let width: CGFloat
    let choose: () -> Void

    /// A code that opens nothing: too small to read, so the one-time link
    /// need not be in it.
    private static let sampleCode: CGImage? = {
        guard let link = URL(string: "https://example.invalid/share") else { return nil }
        return InvitationCard.code(for: link, brown: InvitationPage.address != nil)
    }()

    var body: some View {
        Button(action: choose) {
            ZStack {
                if let code = Self.sampleCode {
                    InvitationCardView(code: code, style: style, opensPage: InvitationPage.address != nil)
                        .scaleEffect(width / InvitationCard.size.width, anchor: .topLeading)
                }
            }
            .frame(width: width, height: width * InvitationCard.size.height / InvitationCard.size.width, alignment: .topLeading)
            .clipShape(RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
            .padding(6)
            .overlay {
                if isChosen {
                    RoundedRectangle(cornerRadius: PaperRadius.panel, style: .continuous).strokeBorder(Paper.accent, lineWidth: 3)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(style.name)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        .accessibilityIdentifier("sharing.card.style.\(style.rawValue)")
    }
}
