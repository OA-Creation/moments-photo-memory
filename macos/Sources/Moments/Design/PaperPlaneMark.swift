import MomentsCore
import SwiftUI

/// The app icon's paper plane at the top of the first-launch screen, on the
/// Mac and on the iPhone.
///
/// When the screen appears, the dotted trail writes itself on toward the plane
/// while the plane glides the last little way into place (about a second,
/// once; see `PaperPlaneIntro`). With Reduce Motion it is drawn still. Either
/// way it ends on exactly the icon's artwork.
struct PaperPlaneMark: View {
    var side: CGFloat = 112

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var startedAt: Date?
    @State private var finished = false

    /// The icon's artwork for this appearance (`AppIcon.icon`): the Mac is
    /// always light; the iPhone shows the dark icon in dark appearance.
    private var artwork: PaperPlaneArtwork {
        #if os(iOS)
        colorScheme == .dark ? .dark : .light
        #else
        .light
        #endif
    }

    var body: some View {
        let art: PaperPlaneArtwork = artwork
        TimelineView(.animation(paused: finished || reduceMotion)) { timeline in
            let frame: PaperPlaneIntro.Frame = PaperPlaneIntro.frame(at: elapsed(at: timeline.date))
            Canvas { context, size in
                art.draw(frame, in: &context, size: size)
            }
        }
        .frame(width: side, height: side)
        .background(art.paper)
        .clipShape(RoundedRectangle(cornerRadius: side * 0.225, style: .continuous))
        .shadow(color: Paper.shadow.opacity(0.2), radius: 4, y: 2)
        .accessibilityHidden(true)
        .task {
            guard !reduceMotion else { return }
            startedAt = .now
            try? await Task.sleep(for: .seconds(PaperPlaneIntro.duration))
            finished = true
        }
    }

    private func elapsed(at date: Date) -> Double {
        if reduceMotion || finished { return PaperPlaneIntro.duration }
        guard let startedAt else { return 0 }
        return date.timeIntervalSince(startedAt)
    }
}
