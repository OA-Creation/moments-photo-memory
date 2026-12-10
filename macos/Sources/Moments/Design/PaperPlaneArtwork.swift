import MomentsCore
import SwiftUI

/// The app icon's paper plane, drawn at any moment of its one-second arrival
/// (`PaperPlaneIntro`), in either of the icon's two colourings.
///
/// These are the icon's own colours, not the palette's: they must match
/// `AppIcon.icon` (`art-light.svg`, `art-dark.svg`) exactly, so they live here
/// beside the drawing instead of in `Paper`, with the faint halo the approved
/// motion design draws around the plane on a photo. Nothing else uses them. Every
/// paper plane is drawn through this one function: the first-launch screen
/// on both apps (`PaperPlaneMark`) and the iPhone's sent memory
/// (`PhonePaperPlaneSent`).
enum PaperPlaneArtwork {
    /// The light icon: ivory paper, an ink trail and outline.
    case light
    /// The dark icon: warm dark paper, an apricot trail, a cream outline and
    /// the two wings swapped.
    case dark

    /// The icon's background.
    var paper: Color {
        switch self {
        case .light: Color(red: 0.949, green: 0.925, blue: 0.890)
        case .dark: Color(red: 0.153, green: 0.133, blue: 0.125)
        }
    }

    /// The dotted trail.
    var trail: Color {
        switch self {
        case .light: Color(red: 0.129, green: 0.102, blue: 0.086)
        case .dark: Color(red: 0.941, green: 0.710, blue: 0.404)
        }
    }

    /// The plane itself (asset catalog, vector), in this colouring.
    var planeImage: String {
        switch self {
        case .light: "PaperPlane"
        case .dark: "PaperPlaneNight"
        }
    }

    /// The faint ring that keeps the drawing readable straight on a photo,
    /// without a frame (motion design, paper plane): a pale glow around the
    /// dark lines, a soft dark shadow under the light ones.
    var halo: (color: Color, radius: CGFloat, y: CGFloat) {
        switch self {
        case .light: (color: Color(red: 1.000, green: 0.980, blue: 0.957).opacity(0.55), radius: 2.5, y: 0)
        case .dark: (color: Color(red: 0.078, green: 0.039, blue: 0.024).opacity(0.50), radius: 3, y: 1)
        }
    }

    /// Draws `frame` into a square of `size` (the icon's 1024-point canvas
    /// scaled to fit), on whatever is already there.
    func draw(_ frame: PaperPlaneIntro.Frame, in context: inout GraphicsContext, size: CGSize) {
        let unit: CGFloat = size.width / PaperPlaneIntro.canvas
        for (dot, state) in zip(PaperPlaneIntro.dots, frame.dots) where state.scale > 0 {
            let radius: CGFloat = dot.radius * state.scale * unit
            let rect = CGRect(x: dot.x * unit - radius, y: dot.y * unit - radius, width: radius * 2, height: radius * 2)
            context.fill(Path(ellipseIn: rect), with: .color(trail.opacity(state.opacity)))
        }
        var plane = context
        plane.opacity = frame.planeOpacity
        plane.translateBy(x: frame.planeX * unit, y: frame.planeY * unit)
        plane.rotate(by: .degrees(PaperPlaneIntro.heading))
        let scale: CGFloat = PaperPlaneIntro.planeUnit * frame.planeScale * unit
        plane.scaleBy(x: scale, y: scale)
        let box = PaperPlaneIntro.planeImageBox
        plane.draw(Image(planeImage), in: CGRect(x: box.x, y: box.y, width: box.width, height: box.height))
    }
}
