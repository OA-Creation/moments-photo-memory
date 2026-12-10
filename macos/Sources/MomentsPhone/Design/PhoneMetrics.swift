import SwiftUI

/// The iPhone's corners, from the approved iPhone mock-up (12-03, v2).
///
/// Bigger than the Mac's (`PaperRadius`): on a phone held in the hand, the
/// system's own glass and sheets are rounder, and the mock-up's paper sits
/// inside them. Always drawn as continuous curves; round things use
/// `Capsule` or `Circle`. The table in `docs/design/ui.md` (iPhone) is
/// checked against these numbers.
enum PhoneRadius {
    /// A small photo in a row of text (the 52-point thumbnail of a list).
    static let thumbnail: CGFloat = 12
    /// A text field set into glass; a quoted note inside a panel.
    static let field: CGFloat = 18
    /// Photos shown on their own: a day's large photo, a carousel, a map.
    static let photo: CGFloat = 22
    /// A group of rows inside a sheet.
    static let group: CGFloat = 24
    /// Cards and lists on the page: a chapter card, a list of updates, a notice.
    static let card: CGFloat = 26
    /// The glass panel over a full-screen photo (the writing panel).
    static let panel: CGFloat = 34
}

/// The iPhone's fixed distances, from the approved mock-up. Spacing between
/// them still takes `PaperMetrics.steps` (10, 12, 14, 16, 20, 24…).
enum PhoneMetrics {
    /// Left and right of cards, lists and photos on a page.
    static let screenInset: CGFloat = 16
    /// Left and right of titles and running text on a page, a little more
    /// than the cards so text lines up inside them.
    static let textInset: CGFloat = 20
    /// The side of a round glass button, and the height of a glass button
    /// with words: Apple's smallest comfortable target.
    static let control: CGFloat = 44
    /// The height of a glass chip (a small label with an icon).
    static let chip: CGFloat = 32
    /// The height of a small chip on a card ("Shared").
    static let smallChip: CGFloat = 26
}
