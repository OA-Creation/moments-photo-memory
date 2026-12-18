import AppKit
import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

@MainActor
final class WidgetSnapshotCoordinatorTests: XCTestCase {
    private var tempRoot: URL!
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!
    private var authorSuiteName: String!
    private var authorDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        let id = UUID().uuidString
        tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("Moments-WidgetCoord-\(id)", isDirectory: true)
        defaultsSuiteName = "com.momentsphotomemory.tests.widgetcoord.\(id)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)
        authorSuiteName = "com.momentsphotomemory.tests.widgetauthors.\(id)"
        authorDefaults = UserDefaults(suiteName: authorSuiteName)
    }

    override func tearDown() {
        _ = MacNotificationRouter.shared.consumePendingLink()
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        if let defaultsSuiteName { defaults?.removePersistentDomain(forName: defaultsSuiteName) }
        if let authorSuiteName { authorDefaults?.removePersistentDomain(forName: authorSuiteName) }
        defaults = nil
        authorDefaults = nil
        tempRoot = nil
        super.tearDown()
    }

    private func makeTestImage(width: Int = 240, height: Int = 180) throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(Paper.cgColor(Paper.accent))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(ctx.makeImage())
    }

    func testCoordinatorBuildsSnapshotRespectingBlindBoxCoarseCityAndOffMainThumbnails() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext

        let city = Place(id: "place-city", name: "Kyoto", kind: .city)
        let spot = Place(id: "place-spot", name: "Private Home Street 42", kind: .spot, parent: city)
        let trip = Trip(id: "trip-kyoto", name: "Kyoto Trip")
        context.insert(city)
        context.insert(spot)
        context.insert(trip)

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 12))!
        let pastDate = cal.date(from: DateComponents(year: 2024, month: 12, day: 17, hour: 10))!

        let otdPhoto = MediaItem(
            id: "otd-photo-1", captureDate: pastDate, title: "Lanterns",
            place: spot, trip: trip, localDayKey: "2024-12-17"
        )
        let partnerPhoto = MediaItem(
            id: "partner-photo-2", captureDate: now, title: "Tea",
            place: spot, trip: trip, localDayKey: "2026-12-17"
        )
        context.insert(otdPhoto)
        context.insert(partnerPhoto)
        context.insert(Favorite(mediaID: otdPhoto.id, accountID: MomentsAccount.localID, isFavorite: true, mediaItem: otdPhoto))
        context.insert(Memory(
            id: "mem-own-otd", text: "Warm dusk walk.", author: .me,
            authorAccountID: MomentsAccount.localID, createdAt: pastDate, updatedAt: pastDate, mediaItem: otdPhoto
        ))
        let sealedSecret = "SEALED_BLIND_BOX_SECRET_TEXT"
        context.insert(Memory(
            id: "mem-partner-sealed", text: sealedSecret, author: .partner,
            authorAccountID: "partner-account", createdAt: now, updatedAt: now,
            mediaItem: partnerPhoto, sealedUntilBothWritten: true
        ))
        try context.save()

        authorDefaults.set("OA", forKey: AuthorNames.myNameKey)
        authorDefaults.set("MeiMei", forKey: AuthorNames.partnerNameKey)

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var reloads = 0
            private(set) var writeWasOffMain = false
            func markReload(offMain: Bool) {
                lock.lock(); reloads += 1; writeWasOffMain = offMain; lock.unlock()
            }
        }
        let counter = Counter()
        let writer = WidgetSnapshotWriter(
            containerURL: tempRoot, defaults: defaults, defaultsSuiteName: defaultsSuiteName,
            reloadTimelines: { counter.markReload(offMain: !Thread.isMainThread) }
        )
        let sampleCGImage = try makeTestImage()
        let coordinator = WidgetSnapshotCoordinator(
            writer: writer, authorNamesDefaults: authorDefaults, minimumInterval: 30,
            now: { now }, calendar: { cal },
            thumbnailLoader: { _ in sampleCGImage }
        )
        coordinator.configure(container: container, triggerInitialRefresh: false)
        defer { coordinator.stop() }

        let wrote = await coordinator.refreshNow()
        XCTAssertTrue(wrote)
        XCTAssertEqual(counter.reloads, 1)
        XCTAssertTrue(counter.writeWasOffMain, "Thumbnail encoding and snapshot write must run off the main thread")

        let snapshot = try XCTUnwrap(writer.readSnapshot())
        XCTAssertEqual(snapshot.onThisDay.count, 1)
        XCTAssertEqual(snapshot.onThisDay.first?.photoID, "otd-photo-1")
        XCTAssertEqual(snapshot.onThisDay.first?.coarseCity, "Kyoto")
        XCTAssertNotNil(snapshot.onThisDay.first?.thumbnailFilename)

        let partner = try XCTUnwrap(snapshot.latestFromPartner)
        XCTAssertEqual(partner.partnerDisplayName, "MeiMei")
        XCTAssertEqual(partner.authorInitial, "M")
        XCTAssertTrue(partner.isBlindBoxMasked)
        XCTAssertNil(partner.memorySnippet)
        XCTAssertEqual(partner.deepLinkPath, "memory/mem-partner-sealed")

        let redacted = try XCTUnwrap(writer.readLockScreenSnapshot())
        XCTAssertEqual(redacted.onThisDay?.coarseCity, "Kyoto")
        let redactedJSON = String(data: try WidgetSnapshotStoreReader.makeEncoder().encode(redacted), encoding: .utf8) ?? ""
        XCTAssertFalse(redactedJSON.contains(sealedSecret))
        XCTAssertFalse(redactedJSON.contains("Private Home Street 42"))
        XCTAssertFalse(redactedJSON.contains("MeiMei"))
    }

    func testCoordinatorEmptyLibraryAndUnavailableWriterNoOp() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)

        final class Spy: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var reloads = 0
            private(set) var thumbLoads = 0
            func reload() { lock.lock(); reloads += 1; lock.unlock() }
            func thumb() { lock.lock(); thumbLoads += 1; lock.unlock() }
        }
        let spy = Spy()

        // Unavailable / unsigned writer: complete no-op, zero reloads, zero thumbnail loads.
        let unavailableWriter = WidgetSnapshotWriter(
            containerURL: nil, defaults: nil, reloadTimelines: { spy.reload() }
        )
        let noopCoord = WidgetSnapshotCoordinator(
            writer: unavailableWriter, authorNamesDefaults: authorDefaults,
            thumbnailLoader: { _ in spy.thumb(); return nil }
        )
        noopCoord.configure(container: container, triggerInitialRefresh: true)
        noopCoord.requestRefresh()
        let wroteNoop = await noopCoord.refreshNow()
        noopCoord.stop()
        XCTAssertFalse(wroteNoop)
        XCTAssertEqual(spy.reloads, 0)
        XCTAssertEqual(spy.thumbLoads, 0)

        // Available writer with empty library writes clean empty snapshot.
        let writer = WidgetSnapshotWriter(
            containerURL: tempRoot, defaults: defaults, defaultsSuiteName: defaultsSuiteName,
            reloadTimelines: { spy.reload() }
        )
        let coord = WidgetSnapshotCoordinator(
            writer: writer, authorNamesDefaults: authorDefaults,
            thumbnailLoader: { _ in spy.thumb(); return nil }
        )
        coord.configure(container: container, triggerInitialRefresh: false)
        defer { coord.stop() }
        let wroteEmpty = await coord.refreshNow()
        XCTAssertTrue(wroteEmpty)
        let snapshot = try XCTUnwrap(writer.readSnapshot())
        XCTAssertTrue(snapshot.onThisDay.isEmpty)
        XCTAssertNil(snapshot.latestFromPartner)
        XCTAssertEqual(spy.thumbLoads, 0)
        XCTAssertEqual(spy.reloads, 1)
    }

    func testMacDeepLinkRoutingHandlesPhotoMemoryChapterAndDelegateOpenURLs() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let trip = Trip(id: "trip-dl", name: "Autumn")
        let photo = MediaItem(id: "photo-dl", title: "Bridge", trip: trip)
        let detachedPhoto = MediaItem(id: "photo-detached", title: "River")
        let memory = Memory(id: "mem-dl", text: "Partner note", author: .partner, mediaItem: nil, mediaID: "photo-detached")
        context.insert(trip)
        context.insert(photo)
        context.insert(detachedPhoto)
        context.insert(memory)
        try context.save()

        // Delegate application(_:open:) routes valid moments:// URLs and ignores invalid ones.
        let delegate = MomentsAppDelegate()
        delegate.application(NSApp, open: [
            try XCTUnwrap(URL(string: "https://example.com/photo/photo-dl")),
            try XCTUnwrap(URL(string: "moments://open/memory/mem-dl")),
        ])
        let routedLink = try XCTUnwrap(MacNotificationRouter.shared.consumePendingLink())
        XCTAssertEqual(routedLink, .memory("mem-dl"))

        let selection = SelectionModel()
        MomentsApp.openPageLink(routedLink, selection: selection, container: container)
        XCTAssertEqual(selection.viewerRequest?.itemID, "photo-detached")
        XCTAssertEqual(selection.viewerRequest?.showInfo, true)

        // Photo link
        XCTAssertTrue(MacNotificationRouter.shared.handleDeepLinkURL(try XCTUnwrap(URL(string: "moments://open/photo/photo-dl"))))
        let photoLink = try XCTUnwrap(MacNotificationRouter.shared.consumePendingLink())
        MomentsApp.openPageLink(photoLink, selection: selection, container: container)
        XCTAssertEqual(selection.viewerRequest?.itemID, "photo-dl")

        // Chapter link (existing Trip and custom chapter UserGroup)
        let customChapter = UserGroup(id: "group-chapter-dl", name: "Summer", kind: .chapter)
        let nonChapterGroup = UserGroup(id: "group-stack-dl", name: "Stack", kind: .stack)
        context.insert(customChapter)
        context.insert(nonChapterGroup)
        try context.save()

        XCTAssertTrue(MacNotificationRouter.shared.handleDeepLinkURL(try XCTUnwrap(URL(string: "moments://open/chapter/trip-dl"))))
        let chapterLink = try XCTUnwrap(MacNotificationRouter.shared.consumePendingLink())
        MomentsApp.openPageLink(chapterLink, selection: selection, container: container)
        XCTAssertEqual(selection.openTripID, "trip-dl")
        XCTAssertEqual(selection.requestedDestination, .trips)

        XCTAssertTrue(MacNotificationRouter.shared.handleDeepLinkURL(try XCTUnwrap(URL(string: "moments://open/chapter/group-chapter-dl"))))
        let customChapterLink = try XCTUnwrap(MacNotificationRouter.shared.consumePendingLink())
        MomentsApp.openPageLink(customChapterLink, selection: selection, container: container)
        XCTAssertEqual(selection.openTripID, "group-chapter-dl")
        XCTAssertEqual(selection.requestedDestination, .trips)

        // Unknown, unassigned, and non-chapter group IDs must never open a bogus trip; fall back to Chapters list.
        for badChapterID in ["does-not-exist", TimelineBuilder.unassignedTripID, "group-stack-dl"] {
            selection.openViewer("photo-dl", in: ["photo-dl"])
            selection.openTripID = "trip-dl"
            MomentsApp.openPageLink(.chapter(badChapterID), selection: selection, container: container)
            XCTAssertNil(selection.openTripID, "Invalid chapter ID \(badChapterID) must fall back to Chapters list")
            XCTAssertNil(selection.viewerRequest)
            XCTAssertEqual(selection.requestedDestination, .trips)
        }

        // Invalid link rejected without mutating pendingLink
        XCTAssertFalse(MacNotificationRouter.shared.handleDeepLinkURL(try XCTUnwrap(URL(string: "moments://wrong/photo/photo-dl"))))
        XCTAssertFalse(MacNotificationRouter.shared.handleDeepLinkURL(try XCTUnwrap(URL(string: "moments://open/photo/photo-dl?x=1"))))
        XCTAssertNil(MacNotificationRouter.shared.consumePendingLink())
    }

    func testCoordinatorHandlesDuplicateTripIDsAndResolvesDetachedLocalFavorites() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 12))!
        let pastDate = cal.date(from: DateComponents(year: 2024, month: 12, day: 17, hour: 10))!

        // Two Trip rows sharing the same ID must never trap Dictionary(uniqueKeysWithValues:) and must pick deterministically.
        context.insert(Trip(id: "trip-dup", name: "Older Trip Name", updatedAt: pastDate))
        context.insert(Trip(id: "trip-dup", name: "Newest Trip Name", updatedAt: now))

        // Live photo with detached local Favorite (mediaItem == nil, mediaID set) and no memories.
        let liveDetached = MediaItem(
            id: "detached-fav-live", captureDate: pastDate, title: "Coast",
            tripID: "trip-dup", localDayKey: "2024-12-17"
        )
        let deletedDetached = MediaItem(
            id: "detached-fav-deleted", captureDate: pastDate, title: "Trashed",
            tripID: "trip-dup", localDayKey: "2024-12-17"
        )
        deletedDetached.deletedAt = now
        let partnerOnlyFav = MediaItem(
            id: "detached-fav-partner", captureDate: cal.date(from: DateComponents(year: 2023, month: 12, day: 17, hour: 10))!,
            title: "PartnerFav", tripID: "trip-dup", localDayKey: "2023-12-17"
        )
        context.insert(liveDetached)
        context.insert(deletedDetached)
        context.insert(partnerOnlyFav)
        context.insert(Favorite(mediaID: liveDetached.id, accountID: MomentsAccount.localID, isFavorite: true, mediaItem: nil))
        context.insert(Favorite(mediaID: deletedDetached.id, accountID: MomentsAccount.localID, isFavorite: true, mediaItem: nil))
        context.insert(Favorite(mediaID: partnerOnlyFav.id, accountID: "partner-account", isFavorite: true, mediaItem: nil))
        try context.save()

        let writer = WidgetSnapshotWriter(
            containerURL: tempRoot, defaults: defaults, defaultsSuiteName: defaultsSuiteName, reloadTimelines: {}
        )
        let coordinator = WidgetSnapshotCoordinator(
            writer: writer, authorNamesDefaults: authorDefaults, now: { now }, calendar: { cal }, thumbnailLoader: { _ in nil }
        )
        coordinator.configure(container: container, triggerInitialRefresh: false)
        defer { coordinator.stop() }

        let wrote = await coordinator.refreshNow()
        XCTAssertTrue(wrote)
        let snapshot = try XCTUnwrap(writer.readSnapshot())
        XCTAssertEqual(snapshot.onThisDay.map(\.photoID), ["detached-fav-live"])
        XCTAssertEqual(snapshot.onThisDay.first?.placeTitle, "Newest Trip Name")
        XCTAssertEqual(snapshot.onThisDay.first?.isFavorite, true)
    }
}
