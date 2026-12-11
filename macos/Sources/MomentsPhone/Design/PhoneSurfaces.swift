import SwiftUI

extension View {
    /// A card or list on the page: one step lighter than the canvas, rounded
    /// 26, lifted by a soft shadow, no outline. At night the shadow is
    /// darker and a faint light edge keeps the card off the dark canvas, as
    /// in the approved mock-up's "paper at night".
    func phoneCard(padding: CGFloat = 16) -> some View {
        modifier(PhoneCard(padding: padding))
    }
}

private struct PhoneCard: ViewModifier {
    let padding: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: PhoneRadius.card, style: .continuous)
        let night: Bool = colorScheme == .dark
        content
            .padding(padding)
            .background(Paper.raised, in: shape)
            .overlay(shape.strokeBorder(Paper.ink.opacity(night ? 0.05 : 0), lineWidth: 0.5))
            .shadow(color: Paper.shadow.opacity(night ? 0 : 0.04), radius: 1, y: 1)
            .shadow(color: Paper.shadow.opacity(night ? 0.28 : 0.06), radius: night ? 10 : 9, y: night ? 8 : 6)
    }
}

/// A notice across a page that asks one thing (the approved mock-up's "Sign
/// in to iCloud", "Only the 36 photos you chose", "Update Moments to keep
/// syncing"): an accent icon and a short line, what it means in a muted
/// line or two, and the answers (`PhoneActionButton`, small). Frosted
/// glass, rounded like a card. Like `Text`, a literal title is a key of the
/// String Catalog; the message is a `Text`.
struct PhoneNotice<Actions: View>: View {
    let title: Text
    let symbol: String
    var message: Text?
    @ViewBuilder var actions: Actions
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(_ titleKey: LocalizedStringKey, symbol: String, message: Text? = nil, @ViewBuilder actions: () -> Actions) {
        self.init(title: Text(titleKey), symbol: symbol, message: message, actions: actions())
    }

    @_disfavoredOverload
    init<S: StringProtocol>(_ title: S, symbol: String, message: Text? = nil, @ViewBuilder actions: () -> Actions) {
        self.init(title: Text(title), symbol: symbol, message: message, actions: actions())
    }

    private init(title: Text, symbol: String, message: Text?, actions: Actions) {
        self.title = title
        self.symbol = symbol
        self.message = message
        self.actions = actions
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label {
                title
            } icon: {
                Image(systemName: symbol)
                    .foregroundStyle(Paper.accent)
                    .accessibilityHidden(true)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Paper.ink)
            if let message {
                message
                    .font(.footnote)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if Actions.self != EmptyView.self {
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 8) {
                            actions
                        }
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 6) {
                                actions
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                actions
                            }
                        }
                    }
                }
                .padding(.top, 8)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular.tint(Paper.raised.opacity(0.75)), in: RoundedRectangle(cornerRadius: PhoneRadius.card, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

extension PhoneNotice where Actions == EmptyView {
    init(_ titleKey: LocalizedStringKey, symbol: String, message: Text? = nil) {
        self.init(titleKey, symbol: symbol, message: message, actions: { EmptyView() })
    }

    @_disfavoredOverload
    init<S: StringProtocol>(_ title: S, symbol: String, message: Text? = nil) {
        self.init(title, symbol: symbol, message: message, actions: { EmptyView() })
    }
}

/// A person's face, the same crop as on the Mac (maple 11-27: one person,
/// one picture everywhere). Without a face yet it is the well tone, as on
/// the Mac. As in the approved mock-up: small faces sit on photos and glass,
/// so they get a thin ring (white by day, the canvas at night); larger ones
/// a hairline and a soft shadow; one person's own page a wide light ring;
/// the chosen one an accent ring.
struct PhoneAvatar: View {
    enum Size {
        /// Beside a name in a line of text.
        case inline
        /// In a chip ("Shared", a person in a photo).
        case chip
        /// A suggestion row.
        case row
        /// The row of people at the top of Recent.
        case strip
        /// The People grid.
        case grid
        /// The top of one person's page.
        case header

        var side: CGFloat {
            switch self {
            case .inline: 20
            case .chip: 24
            case .row: 46
            case .strip: 60
            case .grid: 84
            case .header: 116
            }
        }
    }

    let face: Image?
    var size: Size = .strip
    var selected: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let side: CGFloat = size.side
        let night: Bool = colorScheme == .dark
        Group {
            if let face {
                face
                    .resizable()
                    .scaledToFill()
            } else {
                Paper.well
            }
        }
        .frame(width: side, height: side)
        .clipShape(Circle())
        .overlay { ring(night: night) }
        .shadow(color: Paper.shadow.opacity(shadowOpacity(night: night)), radius: size == .header ? 11 : 4, y: size == .header ? 8 : 3)
        .accessibilityHidden(true)
    }

    /// Drawn just outside the face, as the mock-up's rings are.
    @ViewBuilder
    private func ring(night: Bool) -> some View {
        if selected {
            Circle().strokeBorder(Paper.accent, lineWidth: 2.5).padding(-2.5)
        } else {
            switch size {
            case .inline, .chip:
                Circle().strokeBorder(night ? Paper.canvas.opacity(0.9) : Color.white.opacity(0.9), lineWidth: 1.5).padding(-1.5)
            case .header:
                Circle().strokeBorder(night ? Paper.ink.opacity(0.18) : Color.white.opacity(0.85), lineWidth: 3).padding(-3)
            case .row, .strip, .grid:
                Circle().strokeBorder(Paper.ink.opacity(night ? 0.12 : 0.14), lineWidth: 0.5).padding(-0.5)
            }
        }
    }

    private func shadowOpacity(night: Bool) -> Double {
        switch size {
        case .inline, .chip: 0
        case .header: night ? 0.45 : 0.22
        case .row, .strip, .grid: night ? 0.35 : 0.14
        }
    }
}

/// Who wrote about a photo: the small dot in its lower left corner (the
/// approved mock-up): terracotta for you, plum for your partner, half and
/// half for both.
enum PhoneWriters: Equatable {
    case me
    case partner
    case both
}

struct PhoneWriterDot: View {
    let writers: PhoneWriters

    var body: some View {
        Circle()
            .fill(fill)
            .frame(width: 10, height: 10)
            .overlay(Circle().strokeBorder(Color.white.opacity(0.95), lineWidth: 2).padding(-2))
            .shadow(color: Paper.shadow.opacity(0.25), radius: 1.5, y: 1)
            .accessibilityHidden(true)
    }

    private var fill: AnyShapeStyle {
        switch writers {
        case .me:
            AnyShapeStyle(Paper.accent)
        case .partner:
            AnyShapeStyle(Paper.partner)
        case .both:
            AnyShapeStyle(LinearGradient(
                stops: [
                    .init(color: Paper.accent, location: 0.5),
                    .init(color: Paper.partner, location: 0.5),
                ],
                startPoint: .leading,
                endPoint: .trailing
            ))
        }
    }
}

extension View {
    /// Marks a photo with who wrote about it, 8 points in from its lower
    /// left corner. Nothing when nobody has.
    func writerDot(_ writers: PhoneWriters?) -> some View {
        overlay(alignment: .bottomLeading) {
            if let writers {
                PhoneWriterDot(writers: writers)
                    .padding(8)
            }
        }
    }
}
