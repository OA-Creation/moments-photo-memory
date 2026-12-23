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

    struct Handout: Identifiable {
        let id = UUID()
        let url: URL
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
    /// A finished video for the page on screen to offer: it answers with
    /// `handedOut`, and the file is gone after that.
    private(set) var handout: Handout?
    @ObservationIgnored private var answer: CheckedContinuation<Bool?, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    /// Counts up when the film changes, so a video of the old one is dropped.
    @ObservationIgnored private var saveNumber = 0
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
        dropVideo()
        maker.start(chapterID)
    }

    func resume() { dropVideo(); maker.resume(chapterID) }
    func stop() { maker.stop(chapterID) }
    func redraw(_ part: String) { dropVideo(); maker.redraw(chapterID, part: part) }
    func undo() { dropVideo(); maker.undoRevision(chapterID) }

    func setStyle(_ id: String) {
        guard id != status.style else { return }
        dropVideo()
        maker.setStyle(chapterID, to: id)
    }

    var canSendWish: Bool {
        screen?.canRevise == true && !wish.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func sendWish() {
        guard canSendWish else { return }
        dropVideo()
        maker.revise(chapterID, saying: wish.trimmingCharacters(in: .whitespacesAndNewlines))
        wish = ""
    }

    // MARK: Watching

    func appear(reduceMotion: Bool) {
        isShowing = true
        // A change that ended while the page was closed is not jumped to later.
        if case .revising(let ids) = status.phase { changed = Set(ids) } else { changed = [] }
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
        handedOut(nil)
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
        if case .revising = old.phase, new.phase == .done, !changed.isEmpty {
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

    /// Makes the video and hands it to the page on screen, under the
    /// chapter's name. A change to the film drops the video being made.
    @discardableResult
    func save(title: String) -> Task<Void, Never>? {
        guard !isSaving, screen?.canSave == true else { return nil }
        saveNumber += 1
        saving = .working(0)
        let number: Int = saveNumber
        let before: Task<Void, Never>? = saveTask
        let task = Task {
            await before?.value
            await makeVideo(number, title: title)
        }
        saveTask = task
        return task
    }

    /// How the handing out went: kept, failed, or (nil) they changed their mind.
    func handedOut(_ kept: Bool?) {
        guard let answer else { return }
        self.answer = nil
        handout = nil
        answer.resume(returning: kept)
    }

    private func dropVideo() {
        saveNumber += 1
        saveTask?.cancel()
        handedOut(nil)
        saving = .idle
    }

    private func makeVideo(_ number: Int, title: String) async {
        guard number == saveNumber else { return }
        var ended: Saving = .idle
        do {
            let file: URL = try await player.saveVideo { [weak self] (share: Double) in
                guard let self, number == self.saveNumber, self.isSaving else { return }
                self.saving = .working(share)
            }
            defer { try? FileManager.default.removeItem(at: file) }
            if number == saveNumber, isShowing {
                let named: URL = try Self.named(file, title: title)
                defer { try? FileManager.default.removeItem(at: named.deletingLastPathComponent()) }
                let kept: Bool? = await withCheckedContinuation { (answer: CheckedContinuation<Bool?, Never>) in
                    self.answer = answer
                    handout = Handout(url: named)
                }
                if let kept { ended = kept ? .saved : .failed }
            }
        } catch {
            guard number == saveNumber else { return }
            MomentsLog.error(.trips, "drawn-film-save-failed", error: error)
            ended = .failed
        }
        if number == saveNumber { saving = ended }
    }

    /// The video under the chapter's own name, for the file the person keeps.
    static func named(_ file: URL, title: String) throws -> URL {
        let bad = CharacterSet(charactersIn: "/:\\").union(.controlCharacters)
        let name: String = title.components(separatedBy: bad).joined(separator: "-").trimmingCharacters(in: .whitespaces)
        let folder: URL = file.deletingLastPathComponent().appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let named: URL = folder.appending(path: name.isEmpty ? "Moments.mp4" : "\(name.prefix(80)).mp4")
        try FileManager.default.moveItem(at: file, to: named)
        return named
    }
}
