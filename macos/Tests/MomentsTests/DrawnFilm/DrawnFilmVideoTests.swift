import AVFoundation
import MomentsCore
import XCTest
#if os(iOS)
@testable import MomentsPhone
#else
@testable import Moments
#endif

@MainActor
final class DrawnFilmVideoTests: XCTestCase {
    private let fine = "rect(0, 0, W, H, u < .5 ? '#ff0000' : '#0000ff', { flat: 1 });"

    /// Shots of one second each.
    private func reel(_ codes: [String]) -> DrawnFilmPlayer.Reel {
        var reel = DrawnFilmPlayer.Reel(film: DrawnFilm(title: "Test"), cast: "", codes: [:], pictures: [])
        reel.film.state = .done
        for (index, code) in codes.enumerated() {
            var segment = DrawnFilm.Segment(id: "s0\(index + 1)", title: "", start: Double(index), end: Double(index + 1), state: .ready)
            segment.rev = 1
            segment.sha256 = "\(index)"
            reel.film.segments.append(segment)
            reel.codes[segment.id] = code
        }
        return reel
    }

    private func player(_ codes: [String]) -> DrawnFilmPlayer {
        let made: DrawnFilmPlayer.Reel = reel(codes)
        return DrawnFilmPlayer { made }
    }

    private var files: Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: DrawnFilmVideo.folder.path)) ?? [])
    }

    func testEveryFrameIsThereAndABrokenShotIsLeftOut() async throws {
        let player: DrawnFilmPlayer = player([fine, "nope()", fine])
        defer { player.close() }
        var shares: [Double] = []
        let url: URL = try await player.saveVideo { shares.append($0) }
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(shares, shares.sorted())
        XCTAssertEqual(shares.last, 1)

        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .video).first
        let size: CGSize? = try await track?.load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 1920, height: 1080))
        let seconds: Double = try await asset.load(.duration).seconds
        XCTAssertEqual(seconds, 2, accuracy: 0.05)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        for (second, isRed) in [(0.2, true), (0.8, false), (1.2, true), (1.8, false)] {
            let image: CGImage = try await generator.image(at: CMTime(seconds: second, preferredTimescale: 600)).image
            let colour = try pixel(of: image)
            XCTAssertEqual(colour.red > 200, isRed, "\(second) s")
            XCTAssertEqual(colour.blue > 200, !isRed, "\(second) s")
        }
    }

    func testCancellingLeavesNoFile() async throws {
        let player: DrawnFilmPlayer = player([fine, fine, fine])
        defer { player.close() }
        let before: Set<String> = files
        var saving: Task<URL, any Error>?
        var reached = 0.0
        saving = Task { try await player.saveVideo { share in
            reached = share
            if share > 0.2 { saving?.cancel() }
        } }
        do {
            _ = try await saving?.value
            XCTFail("it went on")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertLessThan(reached, 0.5)
        XCTAssertEqual(files, before)
    }

    func testCancellingAShotThatHangsIsNoFailure() async throws {
        let player: DrawnFilmPlayer = player(["for (;;);"])
        defer { player.close() }
        let before: Set<String> = files
        let saving = Task { try await player.saveVideo { _ in } }
        try await Task.sleep(for: .seconds(1))
        saving.cancel()
        do {
            _ = try await saving.value
            XCTFail("it went on")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(files, before)
    }

    /// Saved while the film is being read: the first time, and with a new shot.
    func testSavingWhileTheFilmIsReadTakesAllOfIt() async throws {
        var now: DrawnFilmPlayer.Reel = reel([fine])
        let player = DrawnFilmPlayer {
            try? await Task.sleep(for: .milliseconds(100))
            return now
        }
        defer { player.close() }
        for (count, wait) in [(1, 20), (2, 150)] {
            now = reel(Array(repeating: fine, count: count))
            let reading = Task { await player.refresh() }
            try await Task.sleep(for: .milliseconds(wait))
            let url: URL = try await player.saveVideo { _ in }
            defer { try? FileManager.default.removeItem(at: url) }
            await reading.value
            let seconds: Double = try await AVURLAsset(url: url).load(.duration).seconds
            XCTAssertEqual(seconds, Double(count), accuracy: 0.05)
        }
    }

    func testAFilmThatCannotBeDrawnLeavesNoFile() async throws {
        let player: DrawnFilmPlayer = player(["nope()"])
        defer { player.close() }
        let before: Set<String> = files
        do {
            _ = try await player.saveVideo { _ in }
            XCTFail("there is nothing to save")
        } catch {
            XCTAssertNotNil(error as? DrawnFilmFault)
        }
        XCTAssertEqual(files, before)
    }

    /// The middle of the picture.
    private func pixel(of image: CGImage) throws -> (red: UInt8, blue: UInt8) {
        var bytes: [UInt8] = [0, 0, 0, 0]
        let context = try XCTUnwrap(CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (bytes[0], bytes[2])
    }
}
