import MomentsCore
import Observation
import SwiftUI

/// Where the film pages get the maker and the player from. Until both are
/// set, no page shows a way in, whatever the flag says.
@MainActor
@Observable
final class DrawnFilmDesk {
    static let shared: DrawnFilmDesk = {
        let desk = DrawnFilmDesk()
        #if DEBUG
        DrawnFilmStandInPlayer.openDeskIfAsked(desk)
        #endif
        return desk
    }()

    struct Screening {
        let player: any DrawnFilmPlaying
        /// The picture alone, without buttons.
        let picture: AnyView
    }

    var maker: (any DrawnFilmMaking)?
    var screening: ((_ chapterID: String) -> Screening)?
    @ObservationIgnored private var pages: [String: DrawnFilmPage] = [:]

    var isOpen: Bool {
        DrawnFilmFlag.isEnabled() && maker != nil && screening != nil
    }

    /// One page per chapter, kept while the app runs: words not sent yet and
    /// a video being saved are still there when the page opens again.
    func page(for chapterID: String) -> DrawnFilmPage? {
        guard isOpen, let maker, let screening else { return nil }
        if let page = pages[chapterID] { return page }
        let page = DrawnFilmPage(chapterID: chapterID, maker: maker, screening: screening(chapterID))
        pages[chapterID] = page
        return page
    }
}

/// What the Mac's and the iPhone's film page share: the state behind the
/// buttons. The pages only lay it out.
@MainActor
@Observable
final class DrawnFilmPage {
    enum Saving: Equatable {
        case idle
        case working(Double)
        case saved
        case failed
    }

    let chapterID: String
    let picture: AnyView
    private let maker: any DrawnFilmMaking
    private let player: any DrawnFilmPlaying

    private(set) var offer: DrawnFilmOffer?
    /// An AI was connected since the page last asked.
    private(set) var justConnected = false
    /// What should change, in the person's words.
    var wish = ""
    private(set) var saving: Saving = .idle
    var isSaving: Bool { if case .working = saving { true } else { false } }
    /// The page is on screen; a video that is ready later is not handed out.
    @ObservationIgnored private(set) var isShowing = false
    /// The parts of the change going on, to show them once they are ready.
    @ObservationIgnored private var changed: Set<String> = []

    init(chapterID: String, maker: any DrawnFilmMaking, screening: DrawnFilmDesk.Screening) {
        self.chapterID = chapterID
        self.maker = maker
        player = screening.player
        picture = screening.picture
    }

    var status: DrawnFilmStatus { maker.status(for: chapterID) }
    var screen: DrawnFilmScreen? { DrawnFilmScreen(status) }
    var timeline: DrawnFilmTimeline {
        DrawnFilmTimeline(segments: status.parts, stillDrawing: !status.isWhole)
    }

    var time: Double { player.time }
    var isPlaying: Bool { player.isPlaying }
    var isWaiting: Bool { player.isWaiting }
    var canPlay: Bool { (screen?.readyCount ?? 0) > 0 }

    // MARK: Drawing

    func ask() async {
        let answer: DrawnFilmOffer = await maker.offer(for: chapterID)
        if offer?.readiness == .noAI, answer.readiness == .ready { justConnected = true }
        offer = answer
    }

    func start() {
        saving = .idle
        maker.start(chapterID)
    }

    func resume() { maker.resume(chapterID) }
    func stop() { maker.stop(chapterID) }
    func redraw(_ part: String) { maker.redraw(chapterID, part: part) }
    func undo() { maker.undoRevision(chapterID); saving = .idle }

    func setStyle(_ id: String) {
        guard id != status.style else { return }
        maker.setStyle(chapterID, to: id)
        saving = .idle
    }

    var canSendWish: Bool {
        screen?.canRevise == true && !wish.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func sendWish() {
        guard canSendWish else { return }
        maker.revise(chapterID, saying: wish.trimmingCharacters(in: .whitespacesAndNewlines))
        wish = ""
        saving = .idle
    }

    // MARK: Watching

    func appear(reduceMotion: Bool) {
        isShowing = true
        comeBack()
        if canPlay, !reduceMotion, status.phase == .done { player.play() }
    }

    /// The app is in front again: a film that only stopped because the app
    /// was away goes on by itself.
    func comeBack() {
        if case .stopped(.interrupted) = status.phase { resume() }
    }

    func leave() {
        isShowing = false
        player.pause()
    }

    func pause() { player.pause() }

    /// The film moved on: starts playing with its first part, and shows a
    /// change from where it begins.
    func follow(from old: DrawnFilmStatus, to new: DrawnFilmStatus, reduceMotion: Bool) {
        if case .revising(let ids) = new.phase, !ids.isEmpty { changed = Set(ids) }
        let before: Int = DrawnFilmScreen(old)?.readyCount ?? 0
        let now: Int = DrawnFilmScreen(new)?.readyCount ?? 0
        if before == 0, now > 0, case .drawing = new.phase {
            player.seek(to: 0)
            if !reduceMotion { player.play() }
        }
        if new.phase == .done, !changed.isEmpty {
            if let first = new.parts.first(where: { changed.contains($0.id) }) {
                show(first.id)
                if !reduceMotion { player.play() }
            }
            changed = []
        }
    }

    func togglePlaying() {
        guard canPlay else { return }
        if player.isPlaying { player.pause() } else { player.play() }
    }

    func seek(to time: Double) { player.seek(to: time) }

    func show(_ part: String) {
        guard let span = timeline.spans.first(where: { $0.segment.id == part }) else { return }
        player.seek(to: span.start)
    }

    func picture(of part: String, style: String, width: Int) async -> CGImage? {
        await player.picture(part: part, style: style, width: width)
    }

    // MARK: Saving

    /// Makes the video, then hands it to `keep`, which puts it where the
    /// person wants it and answers whether it did (nil: they changed their mind).
    func save(keep: @escaping @MainActor (URL) async throws -> Bool?) async {
        guard !isSaving, screen?.canSave == true else { return }
        saving = .working(0)
        do {
            let file: URL = try await player.saveVideo { [weak self] (share: Double) in
                self?.saving = .working(share)
            }
            defer { try? FileManager.default.removeItem(at: file) }
            switch try await keep(file) {
            case true?: saving = .saved
            case false?: saving = .failed
            case nil: saving = .idle
            }
        } catch {
            MomentsLog.error(.trips, "drawn-film-save-failed", error: error)
            saving = .failed
        }
    }
}
