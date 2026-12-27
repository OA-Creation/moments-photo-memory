#if os(macOS)
import CoreGraphics
import Foundation
import MomentsCore
import XCTest
@testable import Moments

/// TRIAL, never merged: one drawn film from made-up photos and words, written
/// by cloud runs on the owner's subscription through the film relay. Runs only
/// with `DRAWN_FILM_RELAY_TRIAL`, a folder with `invite.json` (one owner
/// invite) and `photos/c1-1.jpg` to `c1-5.jpg`; what it makes goes to `out/`.
/// The device key lives in memory only. It opens no library.
@MainActor
final class DrawnFilmRelayTrialTests: XCTestCase {
    /// The film and its second look; no repair runs.
    private nonisolated static let most = 2

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private let file: URL
        private let began = Date()
        private var text = ""
        private var asked = 0
        init(_ file: URL) { self.file = file }

        func say(_ words: String) {
            lock.withLock {
                text += String(format: "%6.1f min  ", Date().timeIntervalSince(began) / 60) + words + "\n"
                try? Data(text.utf8).write(to: file)
            }
        }
        func next() -> Int { lock.withLock { asked += 1; return asked } }
    }

    func testOneFilmOnTheSubscription() async throws {
        guard let path = ProcessInfo.processInfo.environment["DRAWN_FILM_RELAY_TRIAL"] else { throw XCTSkip("set DRAWN_FILM_RELAY_TRIAL") }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        let out: URL = folder.appendingPathComponent("out", isDirectory: true)
        // One go: a second start would take a second round of the subscription.
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path), "there is an out folder already")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let log = Log(out.appendingPathComponent("log.txt"))
        let jpegs: [Data] = try (1...5).map { try Data(contentsOf: folder.appendingPathComponent("photos/c1-\($0).jpg")) }
        let material: DrawnFilmDrawing.Material = try Self.material(jpegs)
        XCTAssertEqual(material.pictures.count, 5)

        let client: FilmRelayClient = try await Self.join(folder.appendingPathComponent("invite.json"))
        let status: FilmRelayStatus = try await client.status()
        XCTAssertTrue(status.isOwner)
        XCTAssertNil(status.pause)
        let model = "drawn-5-6"
        XCTAssertTrue(status.models.contains { $0.id == model })
        log.say("joined; the relay offers \(status.models.count) models")

        let shelf = DrawnFilmShelf(library: out.appendingPathComponent("library", isDirectory: true))
        let tools = DrawnFilmDrawing.Tools(
            gather: { _ in material },
            ask: { request, _, text in
                let number: Int = log.next()
                guard number <= Self.most else { throw AIFailure(.other, detail: "more than \(Self.most) runs") }
                log.say("request \(number): \(request.system.count) + \(Self.letters(request)) letters")
                let relay = DrawnFilmRelay(client: client, model: model, longest: .seconds(20 * 60)) { (moment: DrawnFilmRelay.Moment) in
                    switch moment {
                    case .sent: log.say("request \(number): sent")
                    case .step(let step): log.say("request \(number): \(step)")
                    case .session(let address): log.say("request \(number): session \(address.lastPathComponent)")
                    case .collected: log.say("request \(number): collected")
                    }
                }
                do {
                    let answer: String = try await relay.ask(request)
                    log.say("request \(number): answer of \(answer.count) letters")
                    try Data(answer.utf8).write(to: out.appendingPathComponent("answer-\(number).txt"))
                    try text(answer)
                    return .finished
                } catch {
                    log.say("request \(number): \(error)")
                    throw error
                }
            },
            look: { ids, film, kept in
                let seen = try await DrawnFilmWorkshop.look(at: ids, of: film, in: kept)
                log.say("tried \(ids.count) shots: \(seen.faults.map { "\($0.segment ?? "?") \($0.code.rawValue) \($0.detail)" })")
                return seen
            },
            changed: { _, _ in }
        )
        let drawing = DrawnFilmDrawing(shelf: shelf, tools: tools)
        let making: DrawnFilmShelf.Making = try drawing.begin("made-up", model: model)
        let stop: DrawnFilmStop? = try await drawing.run(making)
        log.say("ended: \(stop?.rawValue ?? "whole")")
        XCTAssertNil(stop)
        let left: Int = try await client.jobs().filter(\.mine).count
        log.say("left on the relay from this device: \(left)")
        XCTAssertEqual(left, 0)
        try await Self.save(making, shelf: shelf, jpegs: jpegs, to: out, log: log)
    }

    private nonisolated static func letters(_ request: DrawnFilmRequest) -> Int {
        request.turns.flatMap(\.parts).reduce(0) { sum, part in if case .text(let text) = part { sum + text.count } else { sum } }
    }

    private static func join(_ file: URL) async throws -> FilmRelayClient {
        let invite: FilmInvite = try FilmInvite.parse(try Data(contentsOf: file)).get()
        let key: Data = FilmDeviceKey.newPrivateKey()
        let joined = try await FilmRelayClient(base: invite.relay, signer: nil)
            .join(code: invite.code, deviceName: "drawn film trial", publicKey: try FilmDeviceKey.publicKey(of: key))
        return FilmRelayClient(base: invite.relay, signer: try FilmDeviceKey(deviceID: joined.deviceID, privateKeyData: key))
    }

    /// The made-up chapter of the live film of 12-24, so the two can be compared.
    private static func material(_ jpegs: [Data]) throws -> DrawnFilmDrawing.Material {
        let words: [[String]] = [
            ["面和得太硬，两个人轮流揉了半个小时"],
            ["一打喷嚏，面粉全飞到自己脸上", "我说是下雪了"],
            ["最大的那个馅太多，肚子破了，给它取名叫胖胖"],
            ["一掀锅盖，眼镜全白了"],
            ["胖胖留到最后，一人一半"],
        ]
        let photos: [DrawnFilmSource.Photo] = words.enumerated().map { (index: Int, texts: [String]) -> DrawnFilmSource.Photo in
            DrawnFilmSource.Photo(
                id: "round-\(index + 1)", dayKey: "2026-02-15", takenAt: Date(timeIntervalSince1970: 1_771_146_000 + Double(index) * 1_800),
                words: texts.map { DrawnFilmSource.Words(isOwn: true, text: $0) }
            )
        }
        let packet = DrawnFilmPacket.make(DrawnFilmSource(title: "第一次包饺子", isShared: false, photos: photos))
        var pictures: [String: DrawnFilmPicture] = [:]
        for (code, id) in packet.photoIDs {
            let index: Int = try XCTUnwrap(Int(id.dropFirst("round-".count))) - 1
            pictures[code] = try XCTUnwrap(DrawnFilmPicture(cleaning: jpegs[index]))
        }
        return DrawnFilmDrawing.Material(packet: packet, pictures: pictures)
    }

    private static func save(_ making: DrawnFilmShelf.Making, shelf: DrawnFilmShelf, jpegs: [Data], to out: URL, log: Log) async throws {
        let kept: DrawnFilmShelf.Making = try XCTUnwrap(shelf.shown(for: making.chapterID))
        let folder = DrawnFilmFolder(url: shelf.folder(chapterID: kept.chapterID, filmID: kept.filmID))
        let film: DrawnFilm = try folder.open().film
        var codes: [String: String] = [:]
        for segment in film.segments where segment.state == .ready { codes[segment.id] = try folder.code(of: segment) }
        let pictures: [DrawnFilmStage.Picture] = film.photos.map { (code: String) -> DrawnFilmStage.Picture in
            let index: Int? = kept.photoIDs[code].flatMap { Int($0.dropFirst("round-".count)) }
            return DrawnFilmStage.Picture(id: code, jpeg: index.map { jpegs[$0 - 1] })
        }
        let reel = DrawnFilmPlayer.Reel(film: film, cast: try folder.castCode(of: film), codes: codes, pictures: pictures)
        let player = DrawnFilmPlayer { reel }
        defer { player.close() }
        let video: URL = try await player.saveVideo { _ in }
        try FileManager.default.moveItem(at: video, to: out.appendingPathComponent("film.mp4"))
        log.say("saved: \(codes.count) of \(film.segments.count) shots")
        XCTAssertEqual(codes.count, film.segments.count)
    }
}
#endif
