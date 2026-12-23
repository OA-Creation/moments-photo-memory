// not-high-risk: reads the kept films, and photos already on this device
import Foundation
import MomentsCore
import SwiftData
import SwiftUI

extension DrawnFilmPlayer: DrawnFilmPlaying {}

extension DrawnFilmDesk {
    /// With the person's own AI and library, once either is open; `folder` is
    /// where the library is kept. Tests open a desk of their own.
    static func openOwn(container: ModelContainer, folder: URL) {
        guard DrawnFilmFlag.isEnabled(), !TestDataIsolationGuard.isTestProcess else { return }
        // Another library: what was being drawn for the one before stops.
        (shared.maker as? DrawnFilmMaker)?.interrupt()
        shared.open(maker: DrawnFilmWorkshop.maker(container: container, library: folder), shelf: DrawnFilmShelf(library: folder), container: container)
    }

    /// Opens the way in: from now on the film pages draw with `maker` and play
    /// what it keeps on `shelf`. Each app calls this once its library is open.
    func open(maker: any DrawnFilmMaking, shelf: DrawnFilmShelf, container: ModelContainer, thumbnails: ThumbnailCache = .shared) {
        let prints = DrawnFilmPrints(container: container, thumbnails: thumbnails)
        screening = { (chapterID: String) -> Screening in
            let player = DrawnFilmPlayer { await DrawnFilmPlayer.Reel.read(chapterID, from: shelf, prints: prints) }
            return Screening(player: player, picture: AnyView(Showing(player: player, maker: maker, chapterID: chapterID)))
        }
        self.maker = maker
        forgetPages()
    }

    /// Reads the film again whenever the maker says that something changed.
    private struct Showing: View {
        let player: DrawnFilmPlayer
        let maker: any DrawnFilmMaking
        let chapterID: String

        var body: some View {
            DrawnFilmProjection(player: player, version: maker.status(for: chapterID))
        }
    }
}

extension DrawnFilmPlayer.Reel {
    private struct Kept: Sendable {
        var film: DrawnFilm
        var cast: String
        var codes: [String: String]
        var photoIDs: [String: String]
    }

    /// The chapter's film as it is kept now, wherever that is: a change is
    /// drawn in a folder of its own and takes the old one's place when done.
    static func read(_ chapterID: String, from shelf: DrawnFilmShelf, prints: DrawnFilmPrints) async -> Self? {
        let kept: Kept? = await Task.detached(priority: .userInitiated) { () -> Kept? in
            guard let making = shelf.shown(for: chapterID) else { return nil }
            let folder = DrawnFilmFolder(url: shelf.folder(chapterID: chapterID, filmID: making.filmID))
            guard var opened = try? folder.open() else { return nil }
            // Nothing more comes to a film that was finished once: a shot that is damaged is passed over, not waited for.
            if making.finishedAt != nil { opened.film.state = .done }
            var codes: [String: String] = [:]
            // Without the figures no shot can be drawn; they all wait for them.
            let isCastLost: Bool = opened.faults.contains { $0.segment == "cast" }
            for segment in opened.film.segments where segment.state == .ready && !isCastLost {
                codes[segment.id] = try? folder.code(of: segment)
            }
            return Kept(film: opened.film, cast: (try? folder.castCode(of: opened.film)) ?? "", codes: codes, photoIDs: making.photoIDs)
        }.value
        guard let kept else { return nil }
        let jpegs: [String: Data] = await prints.jpegs(of: kept.film.photos.compactMap { kept.photoIDs[$0] })
        let pictures: [DrawnFilmStage.Picture] = kept.film.photos.map { code in
            DrawnFilmStage.Picture(id: code, jpeg: kept.photoIDs[code].flatMap { jpegs[$0] })
        }
        return Self(film: kept.film, cast: kept.cast, codes: kept.codes, pictures: pictures)
    }
}

/// The photos a film shows, from images already on this device: nothing is
/// downloaded for them. One that was deleted is an empty print.
actor DrawnFilmPrints {
    static let pixels = 1280

    private let container: ModelContainer
    private let thumbnails: ThumbnailCache
    /// Of the film read last, which is read again with every new shot.
    private var made: [String: Data] = [:]

    init(container: ModelContainer, thumbnails: ThumbnailCache) {
        self.container = container
        self.thumbnails = thumbnails
    }

    func jpegs(of ids: [String]) async -> [String: Data] {
        let context = ModelContext(container)
        let items: [MediaItem] = (try? context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { ids.contains($0.id) }))) ?? []
        let sources: [ThumbnailSource] = items.filter { $0.deletedAt == nil }.map { ThumbnailSource(item: $0) }
        var jpegs: [String: Data] = [:]
        for source in sources {
            if let before = made[source.id] {
                jpegs[source.id] = before
            } else if let image = await thumbnails.lookImage(for: source, width: Self.pixels, height: Self.pixels) {
                jpegs[source.id] = ChapterCoverLooks.jpeg(image, maximumPixels: Self.pixels)
            }
        }
        made = jpegs
        return jpegs
    }
}
