import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import XCTest
#if os(macOS)
@testable import Moments
#else
@testable import MomentsPhone
#endif

/// The app's side of making a drawn film. Synthetic library, no AI and no network.
@MainActor
final class DrawnFilmWorkshopTests: XCTestCase {
    private func library() throws -> (container: ModelContainer, photo: MediaItem) {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let photo = MediaItem(id: "photo-1", captureDate: Date(timeIntervalSince1970: 951_998_400), width: 1200, height: 800, title: "one", localDayKey: "2000-03-02")
        container.mainContext.insert(photo)
        return (container, photo)
    }

    func testAKeptKeyIsNotUsedWhileAIIsOffOrStaysOnTheDevice() {
        var settings = AISettings()
        settings.engine = .cloud
        settings.provider = .claude
        settings.model = "claude-opus-5-5"
        let key: (CloudProvider) -> String? = { _ in "kept-key" }
        XCTAssertNotNil(DrawnFilmWorkshop.connectedAI(settings: settings, apiKey: key))
        settings.enabled = false
        XCTAssertNil(DrawnFilmWorkshop.connectedAI(settings: settings, apiKey: key), "AI is off")
        settings.enabled = true
        settings.engine = .onDevice
        XCTAssertNil(DrawnFilmWorkshop.connectedAI(settings: settings, apiKey: key), "the model on the device is chosen")
    }

    func testNothingMoreIsSentOnceTheAIIsOffOrAnother() async throws {
        let film = AIEndpoint.anthropic(apiKey: "test-key", model: "a")
        let request = URLRequest(url: film.url)
        struct Sent: Error {}
        func sends(connected: AIEndpoint?) async throws -> Bool {
            do {
                _ = try await DrawnFilmWorkshop.send(request, to: film, connected: connected, open: { _ in throw Sent() })
                return true
            } catch is Sent {
                return true
            } catch let failure as AIFailure {
                XCTAssertEqual(failure.kind, .notSetUp)
                return false
            }
        }
        let stillOn: Bool = try await sends(connected: .anthropic(apiKey: "test-key", model: "b"))
        XCTAssertTrue(stillOn, "the same service, another model")
        let off: Bool = try await sends(connected: nil)
        XCTAssertFalse(off)
        let other = AIEndpoint(style: .openAICompatible, url: URL(string: "https://ai.example.org/v1/chat/completions")!, apiKey: "test-key", model: "a")
        let elsewhere: Bool = try await sends(connected: other)
        XCTAssertFalse(elsewhere)
    }

    func testTheOthersPhotosGoOnlyWhileTheChapterIsSharedForSure() {
        func isShared(_ phase: SharingController.Phase, chosen: Set<String> = [], received: Set<String> = []) -> Bool {
            DrawnFilmWorkshop.isCertainlyShared("a", phase: phase, chosen: chosen, received: received)
        }
        XCTAssertTrue(isShared(.shared(isOwner: true), chosen: ["a"]))
        XCTAssertFalse(isShared(.shared(isOwner: true), received: ["a"]), "taken out of the share, still on its way")
        XCTAssertTrue(isShared(.shared(isOwner: false), received: ["a"]))
        XCTAssertFalse(isShared(.shared(isOwner: false), chosen: ["a"]))
        XCTAssertFalse(isShared(.checking, chosen: ["a"], received: ["a"]))
        XCTAssertFalse(isShared(.notShared, chosen: ["a"], received: ["a"]))
        XCTAssertFalse(DrawnFilmWorkshop.isCertainlyShared("a", sharing: nil))
    }

    func testAChapterIsReadWithThePhotosItHasNow() throws {
        let (container, photo) = try library()
        let context: ModelContext = container.mainContext
        let trip = Trip(id: "trip-1", name: "Synthetic trip")
        context.insert(trip)
        photo.trip = trip
        try context.save()
        XCTAssertEqual(try DrawnFilmWorkshop.trip("trip-1", container: container)?.orderedItems.map(\.id), ["photo-1"])
        photo.deletedAt = Date(timeIntervalSince1970: 951_998_500)
        try context.save()
        XCTAssertEqual(try DrawnFilmWorkshop.trip("trip-1", container: container)?.orderedItems.count ?? 0, 0)
        XCTAssertNil(try DrawnFilmWorkshop.trip("trip-2", container: container))
    }

    func testFilmsGoThirtyDaysAfterTheirChapter() throws {
        let (container, _) = try library()
        let context: ModelContext = container.mainContext
        let trip = Trip(id: "trip-1", name: "Synthetic trip")
        let group = UserGroup(id: "event-1", name: "Synthetic event", kind: .chapter)
        context.insert(trip)
        context.insert(group)
        try context.save()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("films-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let shelf = DrawnFilmShelf(library: folder)
        let start = Date(timeIntervalSince1970: 951_998_400)
        for id in ["trip-1", group.chapterPageID] {
            try shelf.save(DrawnFilmShelf.Making(chapterID: id, filmID: UUID(), startedAt: start, photoIDs: [:], model: "test"))
        }
        let late: Date = start.addingTimeInterval(RecentlyDeleted.retention)
        XCTAssertEqual(DrawnFilmWorkshop.letGo(shelf, container: container, now: start), [])
        XCTAssertEqual(DrawnFilmWorkshop.letGo(shelf, container: container, now: late), [], "both chapters are there")
        context.delete(trip)
        try context.save()
        for day in 0..<RecentlyDeleted.retentionDays {
            XCTAssertEqual(DrawnFilmWorkshop.letGo(shelf, container: container, now: late.addingTimeInterval(Double(day) * 86_400)), [])
        }
        XCTAssertEqual(DrawnFilmWorkshop.letGo(shelf, container: container, now: late.addingTimeInterval(RecentlyDeleted.retention)), ["trip-1"])
        XCTAssertEqual(shelf.films(of: group.chapterPageID).count, 1)
    }

    func testAChapterThatIsNoTripIsReadToo() throws {
        let (container, _) = try library()
        let context: ModelContext = container.mainContext
        let group = UserGroup(id: "event", name: "Synthetic event", kind: .chapter)
        context.insert(group)
        context.insert(UserGroupItem(groupID: "event", mediaID: "photo-1"))
        context.insert(UserGroupItem(groupID: "event", mediaID: "photo-2", excluded: true))
        try context.save()
        XCTAssertEqual(try DrawnFilmWorkshop.trip("chapter.event", container: container)?.orderedItems.map(\.id), ["photo-1"])
    }

    func testStillsAreLaidOutInOrderAndSmallEnoughToSend() throws {
        let stills: [Data] = try (0..<7).map { index in
            let context = try XCTUnwrap(CGContext(
                data: nil, width: 256, height: 144, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            // The second still is white, the others black.
            context.setFillColor(gray: index == 1 ? 1 : 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 256, height: 144))
            return try XCTUnwrap(ChapterCoverLooks.jpeg(try XCTUnwrap(context.makeImage()), maximumPixels: 256))
        }
        let sheets: [DrawnFilmPicture] = DrawnFilmSheet.sheets(of: stills)
        XCTAssertEqual(sheets.count, 2)
        let first: CGImage = try XCTUnwrap(ImageDecoding.image(from: sheets[0].jpeg))
        XCTAssertEqual([first.width, first.height], [512, 432])
        XCTAssertLessThan(try brightness(of: first, x: 128, y: 72), 40, "first cell, top left")
        XCTAssertGreaterThan(try brightness(of: first, x: 384, y: 72), 215, "second cell, top right")
        XCTAssertLessThan(try brightness(of: first, x: 384, y: 360), 40)
    }

    /// `x` and `y` count from the top left.
    private func brightness(of image: CGImage, x: Int, y: Int) throws -> Int {
        let part: CGImage = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        var pixel: [UInt8] = [0]
        let context = try XCTUnwrap(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.draw(part, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Int(pixel[0])
    }

    func testOnlyAFilmThatEndedByItselfIsTold() {
        XCTAssertNotNil(DrawnFilmWords.notification(.done))
        XCTAssertNotNil(DrawnFilmWords.notification(.stopped(.offline)))
        XCTAssertNil(DrawnFilmWords.notification(.stopped(.byPerson)))
        XCTAssertNil(DrawnFilmWords.notification(.stopped(.interrupted)))
        XCTAssertNil(DrawnFilmWords.notification(.drawing))
    }
}
