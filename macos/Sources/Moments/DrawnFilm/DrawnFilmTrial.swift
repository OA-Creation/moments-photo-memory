#if DEBUG
// not-high-risk: Debug only: films in the temporary folder, for a synthetic library
import Foundation
import MomentsCore
import SwiftData

/// A maker whose AI is a text written before: it streams a film from a file
/// and is content with what it sees. Everything else is the real thing, and
/// nothing is sent or paid for. A Debug build of either app starts with it:
/// `-MomentsDrawnFilm YES -MomentsDrawnFilmTrial <path>`, only on a synthetic
/// library. Photos are called p1, p2, … in the text.
@MainActor
enum DrawnFilmTrial {
    static func openDeskIfAsked(container: ModelContainer, thumbnails: ThumbnailCache = .shared) {
        guard let path = UserDefaults.standard.string(forKey: "MomentsDrawnFilmTrial"),
              let answer = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        let shelf = DrawnFilmShelf(library: FileManager.default.temporaryDirectory.appendingPathComponent("DrawnFilmTrial", isDirectory: true))
        let maker: DrawnFilmMaker = maker(answer: answer, shelf: shelf, pace: .milliseconds(150)) { (chapterID: String) in try await read(chapterID, container: container) }
        DrawnFilmDesk.shared.open(maker: maker, shelf: shelf, container: container, thumbnails: thumbnails)
    }

    /// What a real AI would get of the chapter, so that the page before the
    /// start counts the same, but with a dot for each picture.
    private static func read(_ chapterID: String, container: ModelContainer) async throws -> DrawnFilmDrawing.Material {
        guard let trip: TimelineTrip = try DrawnFilmWorkshop.trip(chapterID, container: container) else { throw CocoaError(.fileNoSuchFile) }
        let isShared: Bool = DrawnFilmWorkshop.isCertainlyShared(chapterID, sharing: SharingController.current)
        return material(try DrawnFilmGathering.chapter(trip, isShared: isShared, container: container).source)
    }

    static func maker(answer: String, photos: [String], shelf: DrawnFilmShelf, pace: Duration) -> DrawnFilmMaker {
        let source = DrawnFilmSource(title: "Trial", isShared: false, photos: photos.map { DrawnFilmSource.Photo(id: $0, dayKey: "2026-01-02") })
        let given: DrawnFilmDrawing.Material = material(source)
        return maker(answer: answer, shelf: shelf, pace: pace) { _ in given }
    }

    /// - Parameter pace: between two pieces of 1,000 letters.
    private static func maker(
        answer: String, shelf: DrawnFilmShelf, pace: Duration, given: @escaping @MainActor @Sendable (String) async throws -> DrawnFilmDrawing.Material
    ) -> DrawnFilmMaker {
        let app = DrawnFilmMaker.App(
            endpoint: { AIEndpoint.anthropic(apiKey: "", model: "trial") }, packet: { chapterID in try? await given(chapterID).packet },
            tools: { chapterID, _ in tools(answer: answer, pace: pace) { try await given(chapterID) } },
            ended: { _, _ in }, defaults: UserDefaults(suiteName: "moments.drawnFilmTrial") ?? .standard
        )
        return DrawnFilmMaker(shelf: shelf, app: app)
    }

    private static func tools(answer: String, pace: Duration, given: @escaping @MainActor @Sendable () async throws -> DrawnFilmDrawing.Material) -> DrawnFilmDrawing.Tools {
        DrawnFilmDrawing.Tools(
            gather: { _ in try await given() },
            ask: { request, _, text in
                guard !request.turns.contains(where: \.isModel) else {
                    try text("可以。")
                    return .finished
                }
                var rest: Substring = answer[...]
                while !rest.isEmpty {
                    try await Task.sleep(for: pace)
                    try text(String(rest.prefix(1000)))
                    rest = rest.dropFirst(1000)
                }
                return .finished
            },
            look: { ids, film, folder in try await look(at: ids, of: film, in: folder) },
            changed: { _, _ in }
        )
    }

    private static func material(_ source: DrawnFilmSource) -> DrawnFilmDrawing.Material {
        var packet = DrawnFilmPacket.make(source)
        // The smallest thing that counts as a JPEG: nobody looks at it.
        let dot = DrawnFilmPicture(cleaning: Data([0xFF, 0xD8, 0xFF, 0xC0, 0, 8, 8, 0, 1, 0, 1, 0, 0xFF, 0xDA, 0, 2, 1, 0xFF, 0xD9]))
        let pictures: [String: DrawnFilmPicture] = packet.photoIDs.compactMapValues { _ in dot }
        // The film was written for a chapter with more photos than a synthetic
        // one may have: the rest of its names stand for the same photos again.
        let own: [String] = packet.facts.photos.compactMap { packet.photoIDs[$0.code] }
        if !own.isEmpty {
            for index in own.count..<max(own.count, DrawnFilmPacket.photoLimit) { packet.photoIDs["p\(index + 1)"] = own[index % own.count] }
        }
        return DrawnFilmDrawing.Material(packet: packet, pictures: pictures)
    }

    private static func look(at ids: [String], of film: DrawnFilm, in folder: DrawnFilmFolder) async throws -> (faults: [DrawnFilmFault], pictures: [DrawnFilmPicture]) {
        let stage = DrawnFilmStage()
        defer { stage.close() }
        let shots: [DrawnFilmStage.Shot] = try film.segments.filter { ids.contains($0.id) }.map { segment in
            DrawnFilmStage.Shot(id: segment.id, start: segment.start, end: segment.end, code: try folder.code(of: segment))
        }
        try await stage.show(cast: try folder.castCode(of: film), shots: shots, pictures: film.photos.map { DrawnFilmStage.Picture(id: $0, jpeg: nil) })
        var faults: [DrawnFilmFault] = []
        var pictures: [DrawnFilmPicture] = []
        for shot in shots {
            try Task.checkCancellation()
            if let fault = await stage.check(shot: shot.id).fault {
                // Debug only, and about a text from a file: the whole reason, for whoever watches the trial.
                print("drawn film trial: \(shot.id) \(fault.code.rawValue) \(fault.detail)") // design-allow: log the diagnostics keep only an error's code
                faults.append(fault)
            } else if pictures.isEmpty {
                let jpeg: Data = try await stage.still(shot: shot.id, at: (shot.start + shot.end) / 2, width: 512, style: film.style.base, blanks: true)
                if let picture = DrawnFilmPicture(cleaning: jpeg) { pictures.append(picture) }
            }
        }
        return (faults, pictures)
    }
}
#endif
