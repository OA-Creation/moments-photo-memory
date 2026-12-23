// not-high-risk: a stand-in for tests; its video is an empty temporary file
#if DEBUG
import MomentsCore
import Observation
import SwiftUI

/// Plays coloured cards instead of a film, for UI tests and the release tour:
/// `-MomentsDrawnFilm YES -MomentsDrawnFilmStandIn <scene>`.
@MainActor
@Observable
final class DrawnFilmStandInPlayer: DrawnFilmPlaying {
    private(set) var time: Double = 0
    private(set) var isPlaying = false
    var isWaiting: Bool { isPlaying && time >= end }

    private let chapterID: String
    private let maker: DrawnFilmStandIn
    @ObservationIgnored private var clock: Task<Void, Never>?

    init(chapterID: String, maker: DrawnFilmStandIn) {
        self.chapterID = chapterID
        self.maker = maker
    }

    /// How far it can play: up to the first part that is not drawn.
    private var end: Double {
        maker.status(for: chapterID).parts.prefix { $0.state != .planned }.reduce(0) { $0 + $1.seconds }
    }

    func play() {
        guard !isPlaying else { return }
        isPlaying = true
        clock = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled else { return }
                self.time = min(self.time + 0.1, self.end)
            }
        }
    }

    func pause() {
        clock?.cancel()
        isPlaying = false
    }

    func seek(to time: Double) { self.time = min(max(0, time), end) }

    func picture(part id: String, style: String, width: Int) async -> CGImage? {
        let hue: Double = Double(id.suffix(1)).map { $0 / 7 } ?? 0
        let renderer = ImageRenderer(content: Color(hue: hue, saturation: 0.35, brightness: style == "chalk" ? 0.4 : 0.9)
            .frame(width: CGFloat(width), height: CGFloat(width) * 9 / 16))
        return renderer.cgImage
    }

    func saveVideo(progress: @escaping @MainActor (Double) -> Void) async throws -> URL {
        progress(0.5)
        let file: URL = FileManager.default.temporaryDirectory.appending(path: "stand-in-film.mp4")
        try Data().write(to: file)
        return file
    }

    /// Fills the desk when the app was started with a stand-in scene.
    static func openDeskIfAsked(_ desk: DrawnFilmDesk) {
        guard desk.maker == nil,
              let name = UserDefaults.standard.string(forKey: "MomentsDrawnFilmStandIn"),
              let scene = DrawnFilmStandIn.Scene(name) else { return }
        let maker = DrawnFilmStandIn(scene, pace: .milliseconds(700))
        desk.maker = maker
        desk.screening = { (chapterID: String) -> DrawnFilmDesk.Screening in
            let player = DrawnFilmStandInPlayer(chapterID: chapterID, maker: maker)
            return DrawnFilmDesk.Screening(player: player, picture: AnyView(StandInPicture(player: player)))
        }
    }

    private struct StandInPicture: View {
        let player: DrawnFilmStandInPlayer

        var body: some View {
            Color(hue: (player.time / 18).truncatingRemainder(dividingBy: 1), saturation: 0.35, brightness: 0.9)
        }
    }
}
#endif
