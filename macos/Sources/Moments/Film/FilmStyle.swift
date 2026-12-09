import Foundation
import MomentsCore

/// The seven ready-made styles a film can be drawn in. A style only decides
/// colouring, lines, texture and frame rate; what is drawn stays the same, so
/// a script never has to be written again for another style. The ids are the
/// film studio's (`addStyle({ id: … })` in its kit), the pictures one frame of
/// its fictional sample film in each style.
struct FilmStyle: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let line: String

    var imageName: String { "FilmStyle-\(id)" }

    static let all: [FilmStyle] = [
        FilmStyle(id: "paper", name: String(localized: "Paper Cut-out"), line: String(localized: "Paper pieces stacked up, a little jittery")),
        FilmStyle(id: "flat", name: String(localized: "Picture Book"), line: String(localized: "Clean blocks of colour, like a children's book")),
        FilmStyle(id: "brush", name: String(localized: "Brush and Ink"), line: String(localized: "Ink lines with light washes")),
        FilmStyle(id: "crayon", name: String(localized: "Crayon"), line: String(localized: "Crayon strokes at a slant")),
        FilmStyle(id: "water", name: String(localized: "Watercolour"), line: String(localized: "Soft colours that bleed at the edges")),
        FilmStyle(id: "pixel", name: String(localized: "Pixel Game"), line: String(localized: "Square by square, like a little game")),
        FilmStyle(id: "chalk", name: String(localized: "Chalkboard"), line: String(localized: "Chalk drawings on a blackboard")),
    ]

    static let defaultID = "flat"

    /// Where the self-described cards are kept (the film director's folder).
    nonisolated(unsafe) static var folder: FilmFolder?

    /// The style's name for a progress line: a self-described card by the
    /// name Claude gave it; an unknown id as it is.
    static func name(_ id: String) -> String {
        if FilmCustomStyle.isCustom(id) {
            let name: String = folder?.customStyle(id)?.name ?? ""
            return name.isEmpty ? String(localized: "Your Own Style") : name
        }
        return all.first { $0.id == id }?.name ?? id
    }
}
