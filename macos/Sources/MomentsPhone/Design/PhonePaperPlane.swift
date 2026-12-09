import MomentsCore
import SwiftUI

/// The paper plane on a photo whose memory was just written: drawn straight
/// on the photo, no frame, no card, no words (maple 12-04: it means "sent",
/// not "here is an icon"). Its one second is the icon's (`PaperPlaneIntro`);
/// it fades in as it starts, stays a moment once it has landed, then fades
/// out (`PaperPlaneIntro.sentOpacity`). It sits centred, a little above the
/// middle of the screen, and takes the light icon's colours on a bright
/// photo and the dark icon's on a dark one, with a faint halo so a busy
/// photo does not swallow it. Reduce Motion shows the still icon, fading
/// in and out.
///
/// Lay it over the full-screen photo (the same frame as the photo, safe
/// area ignored). It never takes a touch.
struct PhonePaperPlaneSent: View {
    /// Plays once each time it changes (not when the view appears again:
    /// coming back to the photo does not send the memory again).
    let trigger: Int
    /// The photo's mean luminance under the drawing, 0 to 1; nil when not
    /// known (counts as bright).
    var brightness: Double?

    @State private var startedAt: Date?

    var body: some View {
        ZStack {
            if let startedAt {
                TimelineView(.animation) { timeline in
                    PhonePaperPlaneFrame(time: timeline.date.timeIntervalSince(startedAt), brightness: brightness)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onChange(of: trigger) {
            startedAt = .now
        }
        .task(id: startedAt) {
            guard let startedAt else { return }
            let left: Double = PaperPlaneIntro.sentLength - Date.now.timeIntervalSince(startedAt)
            try? await Task.sleep(for: .seconds(max(0, left)))
            guard !Task.isCancelled else { return }
            self.startedAt = nil
        }
    }
}

/// One moment of `PhonePaperPlaneSent`, `time` seconds after it started,
/// laid out in the space it is given (the screen). The design showcase
/// shows it held still.
struct PhonePaperPlaneFrame: View {
    let time: Double
    var brightness: Double?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { (proxy: GeometryProxy) in
            drawing(in: proxy.size)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func drawing(in screen: CGSize) -> some View {
        let artwork: PaperPlaneArtwork = PaperPlaneIntro.drawsLight(onPhotoOfBrightness: brightness) ? .light : .dark
        let frame: PaperPlaneIntro.Frame = PaperPlaneIntro.sentFrame(at: time, reduceMotion: reduceMotion)
        let box = PaperPlaneIntro.artworkBox
        // Points per canvas unit, so the drawing's box is `sentWidth` of the screen.
        let unit: CGFloat = screen.width * PaperPlaneIntro.sentWidth / box.width
        let side: CGFloat = PaperPlaneIntro.canvas * unit
        let half: Double = PaperPlaneIntro.canvas / 2
        let halo = artwork.halo
        return Canvas { (context: inout GraphicsContext, size: CGSize) in
            artwork.draw(frame, in: &context, size: size)
        }
        .frame(width: side, height: side)
        .shadow(color: halo.color, radius: halo.radius, y: halo.y)
        .opacity(PaperPlaneIntro.sentOpacity(at: time))
        // The box's middle at the screen's horizontal middle and at
        // `sentCentre` of its height.
        .position(
            x: screen.width / 2 + (half - (box.x + box.width / 2)) * unit,
            y: screen.height * PaperPlaneIntro.sentCentre + (half - (box.y + box.height / 2)) * unit
        )
    }
}

/// The app's only two haptic taps (motion spec: "two light taps on the
/// iPhone, nowhere else").
enum PhoneFeedback {
    /// A memory was written and sent.
    case memorySent
    /// A photo pulled down past the point where letting go closes it.
    case closeThreshold
}

extension View {
    /// One light tap each time `trigger` changes.
    func phoneFeedback(_ kind: PhoneFeedback, trigger: some Equatable) -> some View {
        sensoryFeedback(.impact(weight: .light), trigger: trigger)
    }

    /// One light tap when `crossed` turns true, none when it turns back.
    func phoneFeedback(_ kind: PhoneFeedback, crossed: Bool) -> some View {
        sensoryFeedback(.impact(weight: .light), trigger: crossed) { (old: Bool, new: Bool) in
            new && !old
        }
    }
}
