// not-high-risk: plays what is there and keeps nothing
import MomentsCore
import SwiftUI
import WebKit

/// Plays a drawn film, also while it is still being drawn: it goes on into
/// each shot as it comes in, waits at the end of what there is, and leaves out
/// a shot that cannot be drawn. `DrawnFilmProjection` shows its picture.
@MainActor
@Observable
final class DrawnFilmPlayer {
    /// A film with everything it is drawn from.
    struct Reel: Equatable, Sendable {
        var film: DrawnFilm
        var cast: String
        /// The code of each segment that is ready, by its id.
        var codes: [String: String]
        var pictures: [DrawnFilmStage.Picture]

        var shots: [DrawnFilmStage.Shot] {
            film.segments.compactMap { segment in
                codes[segment.id].map { DrawnFilmStage.Shot(id: segment.id, start: segment.start, end: segment.end, code: $0) }
            }
        }
    }

    /// On the bar of `timeline`, which only counts what can be played.
    private(set) var time = 0.0
    private(set) var isPlaying = false
    /// Playback reached what is not drawn yet, and goes on when it is.
    private(set) var isWaiting = false
    /// The page has drawn something; until then it is white.
    private(set) var hasPicture = false
    /// No page could be opened, twice in a row. The next play or seek tries again.
    private(set) var cannotShow = false
    private(set) var timeline = DrawnFilmTimeline(segments: [], stillDrawing: true)
    /// How smoothly the last stretch played.
    private(set) var lastRun: DrawnFilmStage.Run?
    fileprivate private(set) var page: WKWebView?
    /// Reduced motion: one picture for each shot.
    var isCalm = false { didSet { if isCalm != oldValue { roll() } } }

    @ObservationIgnored let stage = DrawnFilmStage()
    @ObservationIgnored private let read: () async -> Reel?
    @ObservationIgnored private var reel: Reel?
    /// Shots that could not be drawn, with the version that could not.
    @ObservationIgnored private var broken: [String: String] = [:]
    /// Counts what was asked for, so that an older answer changes nothing.
    @ObservationIgnored private var turn = 0
    @ObservationIgnored private var reads = 0
    @ObservationIgnored private var readsUnderWay = 0
    @ObservationIgnored private var rolling = 0
    @ObservationIgnored private var lastPicture: Task<CGImage?, Never>?

    /// - Parameter read: the film as it is kept now; nil when there is none.
    init(read: @escaping () async -> Reel?) {
        self.read = read
        stage.pageChanged = { [weak self] page in
            self?.page = page
            self?.hasPicture = false
            // Lost while it stood still: the picture comes back by itself.
            if page == nil, self?.rolling == 0 { self?.roll() }
        }
    }

    func play() {
        guard !isPlaying else { return }
        if time >= timeline.seconds, !timeline.isGrowing { time = 0 }
        isPlaying = true
        // Closed by another window that showed it: read anew, and then played.
        if reel == nil { Task { await refresh() } } else { roll() }
    }

    func pause() {
        guard isPlaying else { return }
        isPlaying = false
        isWaiting = false
        turn += 1
        let mine: Int = turn
        Task {
            guard let stopped = await stage.rest(), mine == turn else { return }
            time = stopped
        }
    }

    /// Paused before the first picture was there, such as by leaving the app:
    /// the picture is drawn after all, and stands still.
    func showPicture() {
        if !hasPicture, !isPlaying, !cannotShow, reel != nil { roll() }
    }

    func seek(to time: Double) {
        self.time = min(max(0, time), timeline.seconds)
        isWaiting = false
        roll()
    }

    /// Reads the film again: a shot was added or drawn anew, or the style changed.
    func refresh() async {
        reads += 1
        readsUnderWay += 1
        defer { readsUnderWay -= 1 }
        let mine: Int = reads
        guard let new = await read(), mine == reads, new != reel else { return }
        if isPlaying, let now = await stage.now() { time = now }
        guard mine == reads else { return }
        let old: Reel? = reel
        reel = new
        if old?.codes != new.codes || old?.cast != new.cast || old?.pictures != new.pictures {
            if old?.cast != new.cast { broken = [:] }
            // A page that is lost here is made anew by the next question.
            try? await stage.show(cast: new.cast, shots: new.shots, pictures: new.pictures)
            // Not `reads`: a later reading that found the same film left this to us.
            guard reel == new else { return }
        }
        layOut()
        time = min(time, timeline.seconds)
        roll()
    }

    /// One shot in small, in any style; they are drawn one after the other.
    func picture(part id: String, style: String, width: Int) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        // All wait for one reading: each new one would put aside the one before, without end.
        if reel == nil, readsUnderWay == 0 { await refresh() }
        while reel == nil, readsUnderWay > 0, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
        let before: Task<CGImage?, Never>? = lastPicture
        let task = Task { () -> CGImage? in
            _ = await before?.value
            // A new shot is asked for as soon as it is known, which is before its code is read.
            var isReadAgain = false
            while reel != nil, !Task.isCancelled {
                if readsUnderWay > 0 {
                    try? await Task.sleep(for: .milliseconds(20))
                } else if reel?.codes[id] == nil, !isReadAgain {
                    isReadAgain = true
                    await refresh()
                } else { break }
            }
            guard !Task.isCancelled, let segment = reel?.film.segments.first(where: { $0.id == id }), reel?.codes[id] != nil,
                  let jpeg = try? await stage.still(shot: id, at: segment.start + segment.seconds * 0.6, width: width, style: style) else { return nil }
            return await Task.detached { ImageDecoding.image(from: jpeg) }.value
        }
        lastPicture = task
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// The film as it can be played now, as a temporary video file that is the
    /// caller's to move or delete. Cancel the task to stop; no file is left then.
    func saveVideo(progress: @escaping @MainActor (Double) -> Void) async throws -> URL {
        // Laid out from this very film: `timeline` lags behind while a change is read.
        var latest: Reel? = reel
        if latest == nil { latest = await read() }
        try Task.checkCancellation()
        guard let film = latest else { throw DrawnFilmFault(.missing) }
        return try await DrawnFilmVideo.make(film, spans: laidOut(film).spans, progress: progress)
    }

    /// Ends the page and its process. Showing the film again starts anew, where it was.
    func close() {
        turn += 1
        reads += 1
        isPlaying = false
        isWaiting = false
        reel = nil
        stage.close()
    }

    // MARK: - Rolling

    private func layOut() {
        if let reel { timeline = laidOut(reel) }
    }

    private func laidOut(_ reel: Reel) -> DrawnFilmTimeline {
        let out: [String] = reel.film.segments.filter { segment in
            reel.codes[segment.id] == nil && segment.state == .ready || broken[segment.id] != nil && broken[segment.id] == segment.sha256
        }.map(\.id)
        return DrawnFilmTimeline(reel.film, leavingOut: Set(out))
    }

    private func roll() {
        cannotShow = false
        turn += 1
        let mine: Int = turn
        Task { await roll(mine) }
    }

    private func roll(_ mine: Int) async {
        rolling += 1
        defer { rolling -= 1 }
        var lostAt: String?
        var hadNoPage = false
        while mine == turn, let style = reel?.film.style.base {
            guard !timeline.spans.isEmpty else {
                if !timeline.isGrowing { cannotShow = true }
                return arrive()
            }
            isWaiting = false
            let clock: Task<Void, Never>? = isPlaying ? follow(mine, from: time) : nil
            defer { clock?.cancel() }
            do {
                let run: DrawnFilmStage.Run = try await stage.roll(timeline.spans, from: time, style: style, plays: isPlaying, calm: isCalm) { mine == turn }
                guard mine == turn else { return }
                hasPicture = true
                time = run.time
                guard isPlaying else { return }
                lastRun = run
                return arrive()
            } catch {
                guard mine == turn, let shown = timeline.span(at: time) else { return }
                if error is DrawnFilmStage.NoPage {
                    guard hadNoPage else { hadNoPage = true; continue }
                    isPlaying = false
                    cannotShow = true
                    MomentsLog.error(.app, "drawnFilmNoPage", error: error)
                    return
                }
                let fault: DrawnFilmFault = (error as? DrawnFilmFault) ?? DrawnFilmFault(.engine)
                // A lost page is made anew once; twice at the same shot is the shot.
                if fault.code == .engine, lostAt != shown.segment.id {
                    lostAt = shown.segment.id
                    continue
                }
                lostAt = nil
                let id: String = fault.segment ?? shown.segment.id
                broken[id] = timeline.spans.first { $0.segment.id == id }?.segment.sha256 ?? ""
                MomentsLog.error(.app, "drawnFilmShotLeftOut", error: fault, id: id)
                layOut()
            }
        }
    }

    /// At the end of what there is.
    private func arrive() {
        guard isPlaying else { return }
        if timeline.isGrowing { isWaiting = true } else { isPlaying = false }
    }

    /// Moves the bar along, and finds out when the page hangs.
    private func follow(_ mine: Int, from start: Double) -> Task<Void, Never> {
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let now = await self?.stage.now() else { continue }
                guard !Task.isCancelled, let self, self.turn == mine else { return }
                // The page's clock only moves once a frame is drawn.
                if now > start { self.hasPicture = true }
                self.time = now
            }
        }
    }
}

/// The picture of a film and nothing else. It reads the film again whenever
/// `version` changes, such as the maker's status.
struct DrawnFilmProjection<Version: Equatable>: View {
    let player: DrawnFilmPlayer
    let version: Version
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        PageHost(page: player.page)
            .aspectRatio(16 / 9, contentMode: .fit)
            .accessibilityHidden(true)
            .task(id: version) { await player.refresh() }
            .onChange(of: reduceMotion, initial: true) { player.isCalm = reduceMotion }
            .onChange(of: scenePhase) {
                if scenePhase == .background { player.pause() }
                if scenePhase == .active { player.showPicture() }
            }
            .onDisappear { player.close() }
    }
}

/// Holds whichever page there is now: a lost one is replaced by another.
@MainActor
private struct PageHost {
    let page: WKWebView?

    #if os(macOS)
    typealias Host = NSView
    #else
    typealias Host = UIView
    #endif

    private func fill(_ host: Host) {
        guard page?.superview !== host || page == nil else { return }
        host.subviews.forEach { $0.removeFromSuperview() }
        guard let page else { return }
        page.frame = host.bounds
        #if os(macOS)
        page.autoresizingMask = [.width, .height]
        #else
        page.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        #endif
        host.addSubview(page)
    }
}

#if os(macOS)
extension PageHost: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ host: NSView, context: Context) { fill(host) }
}
#else
extension PageHost: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView { UIView() }
    func updateUIView(_ host: UIView, context: Context) { fill(host) }
}
#endif
