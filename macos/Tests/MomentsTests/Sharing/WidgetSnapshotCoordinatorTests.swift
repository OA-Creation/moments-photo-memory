import AppKit
import CoreGraphics
import Foundation
import ImageIO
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
        defaults = temporaryDefaults(defaultsSuiteName)
        authorSuiteName = "com.momentsphotomemory.tests.widgetauthors.\(id)"
        authorDefaults = temporaryDefaults(authorSuiteName)
    }

    override func tearDown() {
        _ = MacNotificationRouter.shared.consumePendingLink()
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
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

    private struct LegacyInputs: Sendable {
        let selectedInputs: [WidgetSnapshotBuilder.PhotoInput]; let filenames: [String: String]
    }

    private nonisolated static func legacyBuildSnapshotInputs(
        container: ModelContainer, myName: String, partnerName: String,
        defaultMy: String, defaultPartner: String, now: Date, calendar: Calendar, policy: WidgetPrivacyPolicy,
        partnerPrivateNames: PrivateChapterNameLedger? = nil,
        partnerSharedTripIDs: Set<String> = []
    ) -> LegacyInputs {
        let context = ModelContext(container)
        let memories = (try? context.fetch(FetchDescriptor<Memory>())) ?? []
        let favorites = (try? context.fetch(FetchDescriptor<Favorite>(predicate: #Predicate { $0.isFavorite }))) ?? []
        let trips = (try? context.fetch(FetchDescriptor<Trip>())) ?? []
        let displayTitle: (Trip) -> String = { trip in
            let viewer: ChapterTitleViewer = (partnerSharedTripIDs.contains(trip.id) ? partnerPrivateNames.map(ChapterTitleViewer.partner) : nil) ?? .owner
            return ChapterDisplayTitleResolver.displayTitle(for: trip, viewer: viewer)
        }
        let tripNames = Dictionary(trips.compactMap { t -> (String, (updatedAt: Date, name: String))? in
            guard t.id != TimelineBuilder.unassignedTripID else { return nil }
            let n = displayTitle(t).trimmingCharacters(in: .whitespacesAndNewlines)
            return n.isEmpty ? nil : (t.id, (t.updatedAt, n))
        }, uniquingKeysWith: { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt ? rhs : lhs }
            return lhs.name <= rhs.name ? lhs : rhs
        })
        var favoriteIDs: Set<String> = []; var itemsByID: [String: MediaItem] = [:]; var missingIDs: Set<String> = []
        for fav in favorites {
            if let item = fav.mediaItem {
                guard item.deletedAt == nil else { continue }
                if fav.accountID == MomentsAccount.localID { favoriteIDs.insert(item.id) }
                itemsByID[item.id] = item
            } else if fav.accountID == MomentsAccount.localID, let mid = fav.mediaID, !mid.isEmpty {
                favoriteIDs.insert(mid)
                if itemsByID[mid] == nil { missingIDs.insert(mid) }
            }
        }
        var memoriesByPhoto: [String: [WidgetSnapshotBuilder.MemoryInput]] = [:]
        for mem in memories {
            let text = mem.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let pid: String?
            if let item = mem.mediaItem { guard item.deletedAt == nil else { continue }; itemsByID[item.id] = item; pid = item.id }
            else if let mid = mem.mediaID, !mid.isEmpty { if itemsByID[mid] == nil { missingIDs.insert(mid) }; pid = mid }
            else { continue }
            guard let pid else { continue }
            memoriesByPhoto[pid, default: []].append(.init(id: mem.id, text: text, isOwn: mem.isOwn, createdAt: mem.createdAt,
                                                           updatedAt: mem.updatedAt, isSealedUntilBothWritten: mem.isSealedUntilBothWritten))
        }
        for mid in missingIDs where itemsByID[mid] == nil {
            var d = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == mid && $0.deletedAt == nil }); d.fetchLimit = 1
            if let item = try? context.fetch(d).first { itemsByID[item.id] = item }
        }
        let inputByID: [String: WidgetSnapshotBuilder.PhotoInput] = Dictionary(itemsByID.values.compactMap { item -> (String, WidgetSnapshotBuilder.PhotoInput)? in
            guard item.deletedAt == nil else { return nil }
            let tripName = item.trip.flatMap { $0.id == TimelineBuilder.unassignedTripID ? nil : displayTitle($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            let chapter = (tripName?.isEmpty == false ? tripName : nil) ?? item.tripID.flatMap { tripNames[$0]?.name }
            return (item.id, .init(
                photoID: item.id, tripID: item.tripID, chapterName: chapter, placeName: item.namedPlace,
                coarseCity: legacyStrictCoarseCity(of: item.place), captureDate: item.effectiveCaptureDate,
                localDayKey: item.localDayKey, isFavorite: favoriteIDs.contains(item.id),
                isScreenshot: item.isScreenshot, memories: memoriesByPhoto[item.id] ?? []
            ))
        }, uniquingKeysWith: { first, _ in first })
        let preview = WidgetSnapshotBuilder.build(
            photos: Array(inputByID.values), myDisplayName: myName, partnerDisplayName: partnerName,
            defaultMyName: defaultMy, defaultPartnerName: defaultPartner, now: now, calendar: calendar, privacyPolicy: policy
        )
        var selectedIDs = Set(preview.onThisDay.map(\.photoID))
        if let pid = preview.latestFromPartner?.photoID { selectedIDs.insert(pid) }
        let filenames = itemsByID.compactMapValues { WidgetSnapshotCoordinator.thumbnailFilename(for: $0.persistentModelID) }
        return LegacyInputs(selectedInputs: selectedIDs.compactMap { inputByID[$0] }, filenames: filenames)
    }

    private nonisolated static func legacyStrictCoarseCity(of place: Place?) -> String? {
        var current = place; var depth = 0
        while let candidate = current, depth < 4 {
            if candidate.kind == .city, let name = PlaceDisplayName.ownName(of: candidate) { return name }
            current = candidate.parent; depth += 1
        }
        return nil
    }

    func testSnapshotBytesMatchOriginalLinkedAndDetachedInputs() async throws {
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let container = try MomentsPersistence.makeContainer(url: tempRoot.appendingPathComponent("fixture.store"))
        let context = container.mainContext
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let calendar = utc
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 12))!
        let past = calendar.date(byAdding: .year, value: -2, to: now)!
        let previous = SharingController.current
        defer { SharingController.current = previous }
        let partner = SharingController()
        partner.configureForPrivateChapterNameTests(container: container, isOwner: false, syncedSharedTripIDs: ["shared"])
        SharingController.current = partner
        authorDefaults.set("Ari", forKey: AuthorNames.myNameKey)
        authorDefaults.set("Lee", forKey: AuthorNames.partnerNameKey)
        let writer = WidgetSnapshotWriter(containerURL: tempRoot, defaults: defaults,
                                          defaultsSuiteName: defaultsSuiteName, reloadTimelines: {})
        let syntheticImage = try makeTestImage()
        let coordinator = WidgetSnapshotCoordinator(
            writer: writer, authorNamesDefaults: authorDefaults, now: { now }, calendar: { calendar },
            thumbnailLoader: { source in
                if source.id == "photo" {
                    XCTAssertFalse(source.isOwnPhoto)
                    XCTAssertNil(source.photosCloudIdentifier)
                }
                return syntheticImage
            }
        )
        defer { coordinator.stop() }

        // The checked reference is produced by the test-only origin/main extractor below.
        func check(line: UInt = #line) async throws {
            coordinator.configure(container: container, triggerInitialRefresh: false)
            let wrote = await coordinator.refreshNow()
            coordinator.stop()
            XCTAssertTrue(wrote, line: line)
            let legacy = Self.legacyBuildSnapshotInputs(
                container: container, myName: "Ari", partnerName: "Lee", defaultMy: "Me", defaultPartner: "Partner",
                now: now, calendar: calendar,
                policy: .init(hidePrivateTextOnLockScreen: true, alwaysHideTextOnLockScreen: writer.alwaysHideTextOnLockScreen),
                partnerPrivateNames: partner.privateChapterNameLedger(), partnerSharedTripIDs: partner.syncedSharedTripIDs
            )
            let original = WidgetSnapshotBuilder.build(
                photos: legacy.selectedInputs, myDisplayName: "Ari", partnerDisplayName: "Lee", now: now, calendar: calendar,
                privacyPolicy: .init(hidePrivateTextOnLockScreen: true, alwaysHideTextOnLockScreen: writer.alwaysHideTextOnLockScreen),
                thumbnailFilenameForPhotoID: { legacy.filenames[$0] }
            )
            let encoder = WidgetSnapshotStoreReader.makeEncoder()
            XCTAssertEqual(try Data(contentsOf: WidgetAppGroupChannel.snapshotURL(in: tempRoot)),
                           try encoder.encode(original), line: line)
            XCTAssertEqual(try Data(contentsOf: WidgetAppGroupChannel.lockScreenSnapshotURL(in: tempRoot)),
                           try encoder.encode(original.lockScreenRedacted()), line: line)
        }
        try await check()
        let trip = Trip(id: "shared", name: "Owner title")
        let city = Place(id: "reference-city", name: "Kyoto", kind: .city)
        let place = Place(id: "reference-place", name: "Lantern district", parent: city)
        let photo = MediaItem(id: "photo", captureDate: past, title: "Private", place: place, trip: trip, localDayKey: "2024-12-17")
        photo.isScreenshot = true
        photo.ownerAccountID = "peer"
        photo.photosLocalIdentifier = "synthetic-local"
        photo.photosCloudIdentifier = "synthetic-cloud"
        let note = Memory(id: "note", text: " Hidden ", author: .partner, createdAt: now, updatedAt: now,
                          mediaItem: photo, sealedUntilBothWritten: true)
        let favorite = Favorite(isFavorite: true, mediaItem: photo)
        let deleted = MediaItem(id: "deleted", title: "Removed")
        deleted.deletedAt = now
        let duplicatePrivateTrip = Trip(id: "duplicate-private-trip", name: "Private duplicate chapter")
        let duplicatePrivatePhoto = MediaItem(id: "photo", title: "Private duplicate", trip: duplicatePrivateTrip)
        duplicatePrivatePhoto.ownerAccountID = MomentsAccount.localID
        duplicatePrivatePhoto.photosLocalIdentifier = "duplicate-local-photo"
        duplicatePrivatePhoto.photosCloudIdentifier = "duplicate-cloud-photo"
        context.insert(trip)
        context.insert(city)
        context.insert(place)
        context.insert(photo)
        context.insert(note)
        context.insert(favorite)
        context.insert(deleted)
        context.insert(duplicatePrivateTrip)
        context.insert(duplicatePrivatePhoto)
        for id in ["deleted", "missing"] {
            context.insert(Memory(id: id, text: "Unavailable", author: .partner, createdAt: now,
                                  updatedAt: now.addingTimeInterval(1), mediaID: id))
        }
        try context.save()
        LibraryDecisions.shared.configure(container: container, importingFrom: nil)
        XCTAssertTrue(partner.setPrivateChapterName("Alias", for: trip.id, realName: trip.name, now: now))
        try await check()
        // A stale denormalized ID must never redirect a linked memory or favorite.
        note.mediaID = "missing"
        favorite.mediaID = nil
        try context.save()
        try await check()
        note.mediaItem = nil
        note.mediaID = photo.id
        favorite.mediaItem = nil
        favorite.mediaID = photo.id
        // The legacy first-match lookup is a valid reference only for a unique live row.
        duplicatePrivatePhoto.deletedAt = now
        try context.save()
        try await check()
        context.insert(Memory(id: "own", text: "Private prose", createdAt: past, updatedAt: past, mediaItem: photo))
        try context.save()
        writer.setAlwaysHideTextOnLockScreen(true)
        try await check()
    }

    func testDuplicatePhotoIDsRequireAnUnambiguousMemoryLinkInEitherInsertionOrder() async throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let calendar = utc
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 12))!
        for privateFirst in [false, true] {
            let container = try MomentsPersistence.makeContainer(inMemory: true)
            let context = container.mainContext
            let shared = MediaItem(id: "collision", title: "Partner")
            shared.ownerAccountID = "peer"
            shared.photosLocalIdentifier = "synthetic-partner"
            let local = MediaItem(id: shared.id, title: "Private")
            local.ownerAccountID = MomentsAccount.localID
            local.photosCloudIdentifier = "synthetic-private"
            for item in privateFirst ? [local, shared] : [shared, local] {
                item.localDayKey = "2024-12-17"
                item.captureDate = calendar.date(byAdding: .year, value: -2, to: now)
                context.insert(item)
                try context.save()
            }
            let note = Memory(id: "note", text: "Partner note", author: .partner, mediaID: shared.id)
            let favorite = Favorite(mediaID: shared.id, isFavorite: true)
            context.insert(note)
            context.insert(favorite)
            try context.save()
            let writer = WidgetSnapshotWriter(containerURL: tempRoot, defaults: defaults,
                                              defaultsSuiteName: defaultsSuiteName, reloadTimelines: {})
            let image = try makeTestImage()
            func check(linked: Bool, line: UInt = #line) async throws {
                let coordinator = WidgetSnapshotCoordinator(
                    writer: writer, authorNamesDefaults: authorDefaults,
                    now: { now }, calendar: { calendar },
                    thumbnailLoader: { source in
                        XCTAssertTrue(linked, "Ambiguous photo reached the loader", line: line)
                        XCTAssertFalse(source.isOwnPhoto, line: line)
                        XCTAssertNil(source.photosCloudIdentifier, line: line)
                        return image
                    }
                )
                coordinator.configure(container: container, triggerInitialRefresh: false)
                defer { coordinator.stop() }
                let wrote = await coordinator.refreshNow()
                XCTAssertTrue(wrote, line: line)
                let snapshot = try XCTUnwrap(writer.readSnapshot())
                let redacted = try XCTUnwrap(writer.readLockScreenSnapshot())
                XCTAssertTrue(snapshot.onThisDay.isEmpty, line: line)
                XCTAssertNil(redacted.onThisDay, line: line)
                if linked {
                    XCTAssertEqual(snapshot.latestFromPartner?.memoryID, note.id, line: line)
                    XCTAssertNotNil(snapshot.latestFromPartner?.thumbnailFilename, line: line)
                    XCTAssertNotNil(redacted.latestFromPartner, line: line)
                } else {
                    XCTAssertNil(snapshot.latestFromPartner, line: line)
                    XCTAssertNil(redacted.latestFromPartner, line: line)
                }
            }
            try await check(linked: false)
            // The linked favorite is legitimate on its own. Keep it off today's
            // list so the remaining checks isolate the partner memory.
            for item in [shared, local] {
                item.localDayKey = nil
                item.captureDate = nil
            }
            favorite.mediaItem = local
            try context.save()
            try await check(linked: false)
            note.mediaItem = shared
            try context.save()
            try await check(linked: true)
            // A linked reply cannot prove that a detached partner note belongs to it.
            note.mediaItem = nil
            note.mediaID = shared.id
            favorite.mediaItem = nil
            favorite.mediaID = shared.id
            context.insert(Memory(text: "Reply", mediaItem: shared))
            try context.save()
            try await check(linked: false)
            note.mediaItem = shared
            context.insert(Memory(text: "Unrelated", mediaItem: local))
            try context.save()
            try await check(linked: false)
        }
    }

    func testDuplicatePhotoIDsLoadOnlySelectedRowsPixelsAcrossCacheAndRefreshes() async throws {
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let calendar = utc
        let now = utc.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 12))!
        let past = utc.date(from: DateComponents(year: 2024, month: 12, day: 17, hour: 12))!
        let redImage = try makeSolidTestImage(red: 0.95, blue: 0.02)
        let blueImage = try makeSolidTestImage(red: 0.02, blue: 0.95)
        let redURL = tempRoot.appendingPathComponent("private.jpg")
        let blueURL = tempRoot.appendingPathComponent("partner.jpg")
        try XCTUnwrap(WidgetSnapshotWriter.prepareThumbnailJPEGData(from: redImage)).write(to: redURL)
        try XCTUnwrap(WidgetSnapshotWriter.prepareThumbnailJPEGData(from: blueImage)).write(to: blueURL)
        let privatePhoto = MediaItem(id: "shared-public-id", captureDate: past, trip: Trip(id: "private", name: "Private"),
                                     localDayKey: "2024-12-17")
        privatePhoto.ownerAccountID = MomentsAccount.localID
        privatePhoto.originalBookmarkData = try redURL.bookmarkData()
        let partnerPhoto = MediaItem(id: privatePhoto.id, captureDate: past, trip: Trip(id: "shared", name: "Shared"),
                                     localDayKey: "2024-12-17")
        partnerPhoto.ownerAccountID = "partner"
        partnerPhoto.originalBookmarkData = try blueURL.bookmarkData()
        context.insert(privatePhoto)
        context.insert(partnerPhoto)
        context.insert(Favorite(isFavorite: true, mediaItem: privatePhoto))
        try context.save()

        let cache = ThumbnailCache(directory: tempRoot.appendingPathComponent("thumbnail-cache", isDirectory: true),
                                   photos: nil)
        let warmed = await cache.image(for: ThumbnailSource(item: privatePhoto), width: 600, height: 450)
        XCTAssertNotNil(warmed)
        let overwritten = await cache.image(for: ThumbnailSource(item: partnerPhoto), width: 600, height: 450)
        XCTAssertNotNil(overwritten)
        XCTAssertNotNil(cache.cachedImage(for: privatePhoto.id, width: 600, height: 450))
        let writer = WidgetSnapshotWriter(containerURL: tempRoot.appendingPathComponent("widget-output", isDirectory: true),
                                          defaults: defaults, defaultsSuiteName: defaultsSuiteName, reloadTimelines: {})
        let coordinator = WidgetSnapshotCoordinator(writer: writer, authorNamesDefaults: authorDefaults,
                                                    now: { now }, calendar: { calendar }, thumbnailCache: cache)
        func assertColor(_ filename: String?, red: Bool, line: UInt = #line) throws {
            let color = try pixel(filename, writer: writer, line: line)
            XCTAssertGreaterThan(red ? color.red : color.blue, 0.85, line: line)
            XCTAssertLessThan(red ? color.blue : color.red, 0.12, line: line)
        }

        // Observe only during explicit refreshes. A save-triggered refresh
        // could otherwise purge the disk fixture between priming and checking it.
        func refresh(in store: ModelContainer) async throws {
            coordinator.configure(container: store, triggerInitialRefresh: false)
            defer { coordinator.stop() }
            let wrote = await coordinator.refreshNow()
            XCTAssertTrue(wrote)
        }
        try await refresh(in: container)
        let first = try XCTUnwrap(writer.readSnapshot()?.onThisDay.first)
        try assertColor(first.thumbnailFilename, red: true)

        let note = Memory(text: "Partner note", author: .partner, mediaItem: partnerPhoto)
        context.insert(note)
        try context.save()
        try await refresh(in: container)
        let snapshot = try XCTUnwrap(writer.readSnapshot())
        let second = try XCTUnwrap(snapshot.latestFromPartner)
        XCTAssertEqual(second.memoryID, note.id)
        XCTAssertEqual(second.tripID, "shared")
        XCTAssertEqual(snapshot.onThisDay.count, 1)
        XCTAssertEqual(snapshot.onThisDay.first?.isFavorite, false)
        XCTAssertEqual(snapshot.onThisDay.first?.thumbnailFilename, second.thumbnailFilename)
        XCTAssertNotEqual(first.thumbnailFilename, second.thumbnailFilename)
        try assertColor(second.thumbnailFilename, red: false)
        XCTAssertNil(WidgetSnapshotStoreReader.thumbnailURL(filename: first.thumbnailFilename, in: tempRoot.appendingPathComponent("widget-output")))

        _ = await cache.image(for: ThumbnailSource(item: privatePhoto), width: 600, height: 450)
        cache.dropMemoryForProbe()
        XCTAssertNil(cache.cachedImage(for: privatePhoto.id, width: 600, height: 450))
        let files = try FileManager.default.contentsOfDirectory(atPath: tempRoot.appendingPathComponent("thumbnail-cache").path)
        XCTAssertTrue(files.contains { $0.hasSuffix("-600x450.jpg") })
        try await refresh(in: container)
        let diskOnly = try XCTUnwrap(writer.readSnapshot()?.latestFromPartner)
        XCTAssertEqual(diskOnly.thumbnailFilename, second.thumbnailFilename)
        try assertColor(diskOnly.thumbnailFilename, red: false)

        note.mediaItem = privatePhoto
        try context.save()
        try await refresh(in: container)
        let changedWinner = try XCTUnwrap(writer.readSnapshot()?.latestFromPartner)
        try assertColor(changedWinner.thumbnailFilename, red: true)
        XCTAssertNotEqual(changedWinner.thumbnailFilename, second.thumbnailFilename)
        partnerPhoto.originalBookmarkData = nil
        note.mediaItem = partnerPhoto
        note.sealedUntilBothWritten = true
        context.insert(Memory(text: "Detached reply", mediaID: partnerPhoto.id))
        try context.save()
        try await refresh(in: container)
        let missing = try XCTUnwrap(writer.readSnapshot()?.latestFromPartner)
        XCTAssertEqual(missing.memoryID, note.id)
        XCTAssertTrue(missing.isBlindBoxMasked)
        XCTAssertNil(missing.memorySnippet)
        XCTAssertNil(missing.thumbnailFilename)
        note.mediaItem = privatePhoto
        context.delete(partnerPhoto)
        try context.save()
        try await refresh(in: container)
        let uniqueAgain = try XCTUnwrap(writer.readSnapshot()?.latestFromPartner)
        try assertColor(uniqueAgain.thumbnailFilename, red: true)
        XCTAssertEqual(uniqueAgain.thumbnailFilename, changedWinner.thumbnailFilename)

        // A cached red row must be forgotten at permanent deletion even after
        // the widget previously refreshed while both rows were present.
        let survivor = MediaItem(id: privatePhoto.id, captureDate: past,
                                 trip: Trip(id: "survivor", name: "Shared"), localDayKey: "2024-12-17")
        survivor.ownerAccountID = "partner"
        survivor.originalBookmarkData = try blueURL.bookmarkData()
        context.insert(survivor)
        note.mediaItem = survivor
        note.sealedUntilBothWritten = false
        try context.save()
        try await refresh(in: container)
        try assertColor(writer.readSnapshot()?.latestFromPartner?.thumbnailFilename, red: false)
        _ = await cache.image(for: ThumbnailSource(item: privatePhoto), width: 600, height: 450)
        XCTAssertNotNil(cache.cachedImage(for: privatePhoto.id, width: 600, height: 450))
        _ = RecentlyDeleted.moveToTrash([privatePhoto], context: context)
        XCTAssertEqual(RecentlyDeleted.deletePermanently([privatePhoto], context: context, previewFiles: nil,
                                                         thumbnailCache: cache), 1)
        try await refresh(in: container)
        let afterPurge = try XCTUnwrap(writer.readSnapshot()?.latestFromPartner)
        XCTAssertEqual(afterPurge.memoryID, note.id)
        try assertColor(afterPurge.thumbnailFilename, red: false)

        // A same-ID partner arrival invalidates an earlier unique private hit,
        // even when the private row is purged before the next widget refresh.
        // Isolate the second favorite from the first scenario's same-year highlight.
        let burstContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let burstContext = burstContainer.mainContext
        let burstPrivate = MediaItem(id: "arrival-public-id", captureDate: past,
                                     trip: Trip(id: "arrival-private", name: "Private"), localDayKey: "2024-12-17")
        burstPrivate.ownerAccountID = MomentsAccount.localID
        burstPrivate.originalBookmarkData = try redURL.bookmarkData()
        burstContext.insert(burstPrivate)
        burstContext.insert(Favorite(isFavorite: true, mediaItem: burstPrivate))
        try burstContext.save()
        try await refresh(in: burstContainer)
        let warmUnique = try XCTUnwrap(writer.readSnapshot()?.onThisDay.first { $0.photoID == burstPrivate.id })
        try assertColor(warmUnique.thumbnailFilename, red: true)
        XCTAssertNotNil(cache.cachedImage(for: burstPrivate.id, width: 600, height: 450))
        let arrivalNote = Memory(text: "Arrival note", author: .partner,
                                 mediaItem: MediaItem(id: burstPrivate.id, captureDate: past,
                                                      trip: Trip(id: "arrival-shared", name: "Shared"),
                                                      localDayKey: "2024-12-17"))
        let burstPartner = try XCTUnwrap(arrivalNote.mediaItem)
        burstPartner.ownerAccountID = "partner"
        burstPartner.originalBookmarkData = try blueURL.bookmarkData()
        burstContext.insert(burstPartner)
        burstContext.insert(arrivalNote)
        try burstContext.save()
        XCTAssertNil(cache.cachedImage(for: burstPrivate.id, width: 600, height: 450),
                     "A same-ID row insertion must invalidate the earlier unique row's RAM pixels")
        _ = RecentlyDeleted.moveToTrash([burstPrivate], context: burstContext)
        XCTAssertEqual(RecentlyDeleted.deletePermanently([burstPrivate], context: burstContext, previewFiles: nil,
                                                         thumbnailCache: cache), 1)
        try await refresh(in: burstContainer)
        let afterArrivalPurge = try XCTUnwrap(writer.readSnapshot()?.latestFromPartner)
        XCTAssertEqual(afterArrivalPurge.memoryID, arrivalNote.id)
        try assertColor(afterArrivalPurge.thumbnailFilename, red: false)
    }

    private func pixel(_ filename: String?, writer: WidgetSnapshotWriter, line: UInt = #line) throws -> (red: CGFloat, blue: CGFloat) {
        let url = try XCTUnwrap(WidgetSnapshotStoreReader.thumbnailURL(filename: filename, in: try XCTUnwrap(writer.containerURL)), line: line)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil), line: line)
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil), line: line)
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), line: line)
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
        return (CGFloat(bytes[0]) / 255, CGFloat(bytes[2]) / 255)
    }

    private final class ReplacingPhotos: PhotosAssetSource, DirectThumbnailImageSource, Sendable {
        final class Observation: PhotosChangeObservation {
            func invalidate() {}
        }

        let authorizationStatus: PhotosAuthorizationStatus = .authorized
        @MainActor var replace: (() throws -> Void)?
        @MainActor var requests: [String] = []

        func requestAuthorization() async -> PhotosAuthorizationStatus { .authorized }
        func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] { [] }
        func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
            Observation()
        }
        func thumbnailData(forLocalIdentifier id: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? {
            XCTFail("Unexpected data fallback")
            return nil
        }
        func thumbnailImage(forLocalIdentifier id: String, targetSize: CGSize, networkAccessAllowed: Bool) async -> CGImage? {
            XCTAssertFalse(networkAccessAllowed)
            await MainActor.run {
                requests.append(id)
                let action = replace
                replace = nil
                do { try action?() } catch { XCTFail("Replacement failed: \(error)") }
            }
            return nil // Let the real cache fall back to the captured bookmark.
        }
    }

    func testPendingSourceSurvivesPurgeAndReplacementDuringRefresh() async throws {
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let calendar = utc
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 12)))
        func bookmark(_ name: String, red: CGFloat, blue: CGFloat) throws -> Data {
            let url = tempRoot.appendingPathComponent(name)
            let image = try makeSolidTestImage(red: red, blue: blue, width: 600, height: 450)
            try XCTUnwrap(WidgetSnapshotWriter.prepareThumbnailJPEGData(from: image)).write(to: url)
            return try url.bookmarkData()
        }
        let red = try bookmark("private.jpg", red: 1, blue: 0)
        let blue = try bookmark("partner.jpg", red: 0, blue: 1)
        func photo(_ index: Int, shared: Bool) -> MediaItem {
            let year = 2024 - index
            let trip = Trip(id: shared ? "shared-\(index)" : "private-\(index)", name: shared ? "Shared" : "Private")
            let item = MediaItem(id: "reused-\(index)", captureDate: calendar.date(byAdding: .year, value: year - 2026, to: now),
                                 trip: trip, localDayKey: "\(year)-12-17")
            item.ownerAccountID = shared ? "partner" : MomentsAccount.localID
            item.originalBookmarkData = shared ? blue : red
            item.photosLocalIdentifier = shared ? nil : "synthetic-\(index)"
            context.insert(item)
            return item
        }
        let originals = [photo(0, shared: false), photo(1, shared: false)]
        for item in originals { context.insert(Favorite(isFavorite: true, mediaItem: item)) }
        try context.save()

        let photos = ReplacingPhotos()
        let cache = ThumbnailCache(directory: tempRoot.appendingPathComponent("cache"), photos: photos)
        photos.replace = {
            // Both bookmarks are captured. Only the first has entered the cache.
            for item in originals { item.photosLocalIdentifier = nil }
            XCTAssertEqual(RecentlyDeleted.moveToTrash(originals, context: context).count, 2)
            XCTAssertEqual(RecentlyDeleted.deletePermanently(originals, context: context, previewFiles: nil,
                                                             thumbnailCache: cache), 2)
            for index in 0..<2 {
                let replacement = photo(index, shared: true)
                context.insert(Memory(text: "Partner \(index)", author: .partner, mediaItem: replacement))
            }
            try context.save()
        }
        defer { photos.replace = nil }
        let writer = WidgetSnapshotWriter(containerURL: tempRoot.appendingPathComponent("widget"), defaults: defaults,
                                          defaultsSuiteName: defaultsSuiteName, reloadTimelines: {})
        let coordinator = WidgetSnapshotCoordinator(writer: writer, authorNamesDefaults: authorDefaults,
                                                    now: { now }, calendar: { calendar }, thumbnailCache: cache)
        coordinator.configure(container: container, triggerInitialRefresh: false)
        defer { coordinator.stop() }
        let obsolete = await coordinator.refreshNow()
        XCTAssertFalse(obsolete, "The obsolete selection must not commit")
        let current = await coordinator.refreshNow()
        XCTAssertTrue(current)
        XCTAssertEqual(photos.requests.count, 1, "The queued private source must never start")
        let entries = try XCTUnwrap(writer.readSnapshot()).onThisDay
        XCTAssertEqual(entries.count, 2)
        for index in 0..<2 {
            let entry = try XCTUnwrap(entries.first { $0.photoID == "reused-\(index)" })
            XCTAssertEqual(entry.tripID, "shared-\(index)")
            XCTAssertEqual(entry.partnerMemory?.snippet, "Partner \(index)")
            let color = try pixel(entry.thumbnailFilename, writer: writer)
            XCTAssertGreaterThan(color.blue, 0.85)
            XCTAssertLessThan(color.red, 0.12)
        }
    }

    private func makeSolidTestImage(red: CGFloat, blue: CGFloat, width: Int = 240, height: Int = 180) throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: cs,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: red, green: 0.02, blue: blue, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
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

        // Delegate application(_:open:) routes valid com.momentsphotomemory.moments:// URLs and ignores invalid ones.
        let delegate = MomentsAppDelegate()
        delegate.application(NSApp, open: [
            try XCTUnwrap(URL(string: "https://example.com/photo/photo-dl")),
            try XCTUnwrap(URL(string: "com.momentsphotomemory.moments://open/memory/mem-dl")),
        ])
        let routedLink = try XCTUnwrap(MacNotificationRouter.shared.consumePendingLink())
        XCTAssertEqual(routedLink, .memory("mem-dl"))

        let selection = SelectionModel()
        MomentsApp.openPageLink(routedLink, selection: selection, container: container)
        XCTAssertEqual(selection.viewerRequest?.itemID, "photo-detached")
        XCTAssertEqual(selection.viewerRequest?.showInfo, true)

        // Photo link
        XCTAssertTrue(MacNotificationRouter.shared.handleDeepLinkURL(try XCTUnwrap(URL(string: "com.momentsphotomemory.moments://open/photo/photo-dl"))))
        let photoLink = try XCTUnwrap(MacNotificationRouter.shared.consumePendingLink())
        MomentsApp.openPageLink(photoLink, selection: selection, container: container)
        XCTAssertEqual(selection.viewerRequest?.itemID, "photo-dl")

        // Chapter link (existing Trip and custom chapter UserGroup)
        let customChapter = UserGroup(id: "group-chapter-dl", name: "Summer", kind: .chapter)
        let nonChapterGroup = UserGroup(id: "group-stack-dl", name: "Stack", kind: .stack)
        context.insert(customChapter)
        context.insert(nonChapterGroup)
        try context.save()

        XCTAssertTrue(MacNotificationRouter.shared.handleDeepLinkURL(try XCTUnwrap(URL(string: "com.momentsphotomemory.moments://open/chapter/trip-dl"))))
        let chapterLink = try XCTUnwrap(MacNotificationRouter.shared.consumePendingLink())
        MomentsApp.openPageLink(chapterLink, selection: selection, container: container)
        XCTAssertEqual(selection.openTripID, "trip-dl")
        XCTAssertEqual(selection.requestedDestination, .trips)

        // Custom chapter UserGroup accepts both bare group ID and chapter.<group ID>, opening group.chapterPageID.
        for customURL in ["com.momentsphotomemory.moments://open/chapter/group-chapter-dl", "com.momentsphotomemory.moments://open/chapter/chapter.group-chapter-dl"] {
            selection.openTripID = nil
            selection.requestedDestination = nil
            XCTAssertTrue(MacNotificationRouter.shared.handleDeepLinkURL(try XCTUnwrap(URL(string: customURL))))
            let customChapterLink = try XCTUnwrap(MacNotificationRouter.shared.consumePendingLink())
            MomentsApp.openPageLink(customChapterLink, selection: selection, container: container)
            XCTAssertEqual(selection.openTripID, customChapter.chapterPageID, "Custom chapter \(customURL) must open group.chapterPageID")
            XCTAssertEqual(selection.requestedDestination, .trips)
        }

        // Unknown, unassigned, and non-chapter group IDs must be a complete no-op (leaving selection unchanged).
        for badChapterID in ["does-not-exist", TimelineBuilder.unassignedTripID, "group-stack-dl", "chapter.group-stack-dl", "chapter."] {
            selection.page = .library
            selection.requestedDestination = nil
            selection.openTripID = "trip-dl"
            selection.openViewer("photo-dl", in: ["photo-dl"])
            let beforeViewer = selection.viewerRequest
            let beforeBackStack = selection.backStack
            MomentsApp.openPageLink(.chapter(badChapterID), selection: selection, container: container)
            XCTAssertEqual(selection.page, .library, "Invalid chapter ID \(badChapterID) must not change page")
            XCTAssertEqual(selection.openTripID, "trip-dl", "Invalid chapter ID \(badChapterID) must not change openTripID")
            XCTAssertNil(selection.requestedDestination, "Invalid chapter ID \(badChapterID) must not set requestedDestination")
            XCTAssertEqual(selection.viewerRequest, beforeViewer, "Invalid chapter ID \(badChapterID) must not dismiss viewer")
            XCTAssertEqual(selection.backStack, beforeBackStack, "Invalid chapter ID \(badChapterID) must not mutate backStack")
        }

        // Invalid link rejected without mutating pendingLink
        XCTAssertFalse(MacNotificationRouter.shared.handleDeepLinkURL(try XCTUnwrap(URL(string: "com.momentsphotomemory.moments://wrong/photo/photo-dl"))))
        XCTAssertFalse(MacNotificationRouter.shared.handleDeepLinkURL(try XCTUnwrap(URL(string: "com.momentsphotomemory.moments://open/photo/photo-dl?x=1"))))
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

    private actor RefreshGate {
        private var started = false
        private var cancelled = false
        private var released = false
        private var calls = 0
        private var startWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiters: [(id: UUID, cont: CheckedContinuation<Bool, Never>)] = []

        func waitUntilStarted() async {
            if started { return }
            await withCheckedContinuation { startWaiters.append($0) }
        }

        func blockFirstCallOnly() async -> Bool {
            calls += 1
            if calls > 1 { return true }
            started = true
            let sw = startWaiters; startWaiters.removeAll()
            for c in sw { c.resume() }
            if released { return true }
            if Task.isCancelled { cancelled = true; return false }
            let id = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    if released { cont.resume(returning: true) }
                    else if Task.isCancelled { cancelled = true; cont.resume(returning: false) }
                    else { releaseWaiters.append((id, cont)) }
                }
            } onCancel: {
                Task { await self.cancelWaiter(id) }
            }
        }

        func release() {
            released = true
            let rw = releaseWaiters; releaseWaiters.removeAll()
            for w in rw { w.cont.resume(returning: true) }
        }

        func wasCancelled() -> Bool { cancelled }
        func callCount() -> Int { calls }

        private func cancelWaiter(_ id: UUID) {
            cancelled = true
            guard let idx = releaseWaiters.firstIndex(where: { $0.id == id }) else { return }
            let w = releaseWaiters.remove(at: idx)
            w.cont.resume(returning: false)
        }
    }

    func testCoordinatorCancellingQueuedRefreshPreservesActiveAndStopAbortsQueued() async throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let cal = utc
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 12))!

        func makeLibrary(photoID: String, memoryID: String, text: String) throws -> ModelContainer {
            let container = try MomentsPersistence.makeContainer(inMemory: true)
            let photo = MediaItem(id: photoID, captureDate: now, title: "Pier", localDayKey: "2026-12-17")
            container.mainContext.insert(photo)
            container.mainContext.insert(Memory(
                id: memoryID, text: text, author: .partner,
                authorAccountID: "partner-account", createdAt: now, updatedAt: now, mediaItem: photo
            ))
            try container.mainContext.save()
            return container
        }

        // 1. Cancelling a queued refresh unwinds promptly without cancelling the active refresh.
        let gate1 = RefreshGate()
        let container1 = try makeLibrary(photoID: "cancel-p1", memoryID: "cancel-m1", text: "Active write must survive.")
        let writer1 = WidgetSnapshotWriter(
            containerURL: tempRoot.appendingPathComponent("cancel-case", isDirectory: true),
            defaults: defaults, defaultsSuiteName: defaultsSuiteName, reloadTimelines: {}
        )
        let coord1 = WidgetSnapshotCoordinator(
            writer: writer1, authorNamesDefaults: authorDefaults, minimumInterval: 30,
            now: { now }, calendar: { cal },
            thumbnailLoader: { _ in _ = await gate1.blockFirstCallOnly(); return nil }
        )
        coord1.configure(container: container1, triggerInitialRefresh: false)
        defer { coord1.stop() }

        let active = Task { @MainActor in await coord1.refreshNow() }
        await gate1.waitUntilStarted()

        let queued = Task { @MainActor in await coord1.refreshNow() }
        try? await Task.sleep(for: .milliseconds(25))
        let clock = ContinuousClock()
        let cancelAt = clock.now
        queued.cancel()
        let queuedResult = await queued.value
        XCTAssertFalse(queuedResult)
        XCTAssertLessThan(clock.now - cancelAt, .seconds(2), "Cancelling a queued refresh must unwind promptly")
        let activeWasCancelled = await gate1.wasCancelled()
        XCTAssertFalse(activeWasCancelled, "Cancelling a queued caller must not cancel the active refresh")

        await gate1.release()
        let activeResult = await active.value
        XCTAssertTrue(activeResult, "Active refresh must complete and write its snapshot")
        XCTAssertEqual(writer1.readSnapshot()?.latestFromPartner?.memoryID, "cancel-m1")

        // 2. stop() aborts both the active refresh and any queued caller without launching a post-stop refresh.
        let gate2 = RefreshGate()
        let container2 = try makeLibrary(photoID: "stop-p1", memoryID: "stop-m1", text: "Must not write after stop.")
        final class ReloadBox: @unchecked Sendable {
            private let lock = NSLock(); private(set) var count = 0
            func inc() { lock.lock(); count += 1; lock.unlock() }
        }
        let reloads2 = ReloadBox()
        let writer2 = WidgetSnapshotWriter(
            containerURL: tempRoot.appendingPathComponent("stop-case", isDirectory: true),
            defaults: defaults, defaultsSuiteName: defaultsSuiteName, reloadTimelines: { reloads2.inc() }
        )
        let coord2 = WidgetSnapshotCoordinator(
            writer: writer2, authorNamesDefaults: authorDefaults, minimumInterval: 30,
            now: { now }, calendar: { cal },
            thumbnailLoader: { _ in _ = await gate2.blockFirstCallOnly(); return nil }
        )
        coord2.configure(container: container2, triggerInitialRefresh: false)

        let active2 = Task { @MainActor in await coord2.refreshNow() }
        await gate2.waitUntilStarted()
        let queued2 = Task { @MainActor in await coord2.refreshNow() }
        try? await Task.sleep(for: .milliseconds(25))

        coord2.stop()
        let (rActive2, rQueued2) = await (active2.value, queued2.value)
        XCTAssertFalse(rActive2)
        XCTAssertFalse(rQueued2, "Queued caller woken by stop() must not start a post-stop refresh")
        let calls2 = await gate2.callCount()
        XCTAssertEqual(calls2, 1)
        XCTAssertEqual(reloads2.count, 0)
        XCTAssertNil(writer2.readSnapshot())
    }

    func testCoordinatorSerializesOverlappingDebouncerAndDirectRefresh() async throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let cal = utc
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 12))!
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let photo = MediaItem(id: "overlap-p1", captureDate: now, title: "Train", localDayKey: "2026-12-17")
        container.mainContext.insert(photo)
        container.mainContext.insert(Memory(
            id: "overlap-m1", text: "Before sync.", author: .partner,
            authorAccountID: "partner-account", createdAt: now.addingTimeInterval(-60),
            updatedAt: now.addingTimeInterval(-60), mediaItem: photo
        ))
        try container.mainContext.save()

        final class ReloadBox: @unchecked Sendable {
            private let lock = NSLock(); private(set) var count = 0
            func inc() { lock.lock(); count += 1; lock.unlock() }
        }
        let reloads = ReloadBox()
        let gate = RefreshGate()
        let writer = WidgetSnapshotWriter(
            containerURL: tempRoot.appendingPathComponent("overlap-case", isDirectory: true),
            defaults: defaults, defaultsSuiteName: defaultsSuiteName, reloadTimelines: { reloads.inc() }
        )
        let coord = WidgetSnapshotCoordinator(
            writer: writer, authorNamesDefaults: authorDefaults, minimumInterval: 30,
            now: { now }, calendar: { cal },
            thumbnailLoader: { _ in _ = await gate.blockFirstCallOnly(); return nil }
        )
        // Leading refresh via debouncer overlaps with a direct refreshNow() after new data arrives.
        coord.configure(container: container, triggerInitialRefresh: true)
        defer { coord.stop() }

        await gate.waitUntilStarted()
        container.mainContext.insert(Memory(
            id: "overlap-m2", text: "Arrived from sync.", author: .partner,
            authorAccountID: "partner-account", createdAt: now, updatedAt: now, mediaItem: photo
        ))
        try container.mainContext.save()

        let directTask = Task { @MainActor in await coord.refreshNow() }
        try? await Task.sleep(for: .milliseconds(25))
        await gate.release()

        let wroteDirect = await directTask.value
        XCTAssertTrue(wroteDirect, "Direct refresh overlapping leading debouncer refresh must complete without MainActor livelock")
        XCTAssertEqual(reloads.count, 2)
        XCTAssertEqual(writer.readSnapshot()?.latestFromPartner?.memoryID, "overlap-m2")
        XCTAssertEqual(writer.readSnapshot()?.latestFromPartner?.memorySnippet, "Arrived from sync.")
    }

    func testStopClearSnapshotBlocksInFlightDetachedWriteResurrection() async throws {
        XCTAssertTrue(
            tempRoot.standardizedFileURL.path.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path),
            "Test storage must stay inside temporaryDirectory"
        )
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let cal = utc
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 12))!

        let containerA = try MomentsPersistence.makeContainer(inMemory: true)
        let photoA = MediaItem(id: "resurrect-pA", captureDate: now, title: "OldAccount", localDayKey: "2026-12-17")
        containerA.mainContext.insert(photoA)
        containerA.mainContext.insert(Memory(
            id: "resurrect-mA", text: "OLD_ACCOUNT_SECRET", author: .partner,
            authorAccountID: "partner-a", createdAt: now, updatedAt: now, mediaItem: photoA
        ))
        try containerA.mainContext.save()

        let sampleCGImage = try makeTestImage()
        let sampleJPEG = try XCTUnwrap(WidgetSnapshotWriter.prepareThumbnailJPEGData(from: sampleCGImage))
        let thumbName = try XCTUnwrap(WidgetSnapshotBuilder.thumbnailFilename(forPhotoID: "resurrect-pA"))
        let writer = WidgetSnapshotWriter(
            containerURL: tempRoot.appendingPathComponent("resurrect-case", isDirectory: true),
            defaults: defaults, defaultsSuiteName: defaultsSuiteName, reloadTimelines: {}
        )
        let seedSnapshot = WidgetSnapshot(
            generatedAt: now, calendarDayKey: "2026-12-17",
            latestFromPartner: WidgetPartnerMomentItem(
                id: "resurrect-mA", photoID: "resurrect-pA", memoryID: "resurrect-mA",
                authorInitial: "P", partnerDisplayName: "PartnerA",
                memorySnippet: "OLD_ACCOUNT_SECRET", writtenAt: now, thumbnailFilename: thumbName
            )
        )
        XCTAssertTrue(writer.write(snapshot: seedSnapshot, thumbnailDataByFilename: [thumbName: sampleJPEG]))
        XCTAssertNotNil(writer.readSnapshot())
        XCTAssertNotNil(WidgetSnapshotStoreReader.thumbnailURL(filename: thumbName, in: try XCTUnwrap(writer.containerURL)))

        let gate = RefreshGate()
        let coord = WidgetSnapshotCoordinator(
            writer: writer, authorNamesDefaults: authorDefaults, minimumInterval: 30,
            now: { now }, calendar: { cal },
            thumbnailLoader: { _ in
                _ = await gate.blockFirstCallOnly()
                return sampleCGImage
            }
        )
        coord.configure(container: containerA, triggerInitialRefresh: false)
        let staleEpoch = writer.currentWriteEpoch

        // Start an in-flight refresh, then stop(clearSnapshot: true) before it can write.
        let inFlight = Task { @MainActor in await coord.refreshNow() }
        await gate.waitUntilStarted()
        coord.stop(clearSnapshot: true)

        XCTAssertNil(writer.readSnapshot(), "stop(clearSnapshot: true) must immediately clear persisted snapshot")
        XCTAssertNil(writer.readLockScreenSnapshot(), "stop(clearSnapshot: true) must immediately clear lock-screen snapshot")
        XCTAssertNil(WidgetSnapshotStoreReader.thumbnailURL(filename: thumbName, in: try XCTUnwrap(writer.containerURL)))

        await gate.release()
        let wroteAfterStop = await inFlight.value
        XCTAssertFalse(wroteAfterStop)
        XCTAssertNil(writer.readSnapshot(), "Cancelled in-flight refresh must never resurrect cleared data")

        // Even if a detached writeTask already passed !Task.isCancelled before stop(clearSnapshot: true),
        // the writeEpoch check under ioLock must reject it without resurrecting files.
        XCTAssertFalse(writer.write(snapshot: seedSnapshot, thumbnailDataByFilename: [thumbName: sampleJPEG], expectedEpoch: staleEpoch))
        XCTAssertNil(writer.readSnapshot())
        XCTAssertNil(WidgetSnapshotStoreReader.thumbnailURL(filename: thumbName, in: try XCTUnwrap(writer.containerURL)))

        // Reconfiguring to a new container also advances writeEpoch so stale pre-configure writes cannot overwrite it.
        let containerB = try MomentsPersistence.makeContainer(inMemory: true)
        let epochBeforeReconfigure = writer.currentWriteEpoch
        coord.configure(container: containerB, triggerInitialRefresh: false)
        defer { coord.stop() }
        XCTAssertNotEqual(writer.currentWriteEpoch, epochBeforeReconfigure)
        XCTAssertFalse(writer.write(snapshot: seedSnapshot, expectedEpoch: epochBeforeReconfigure))
        XCTAssertNil(writer.readSnapshot())
    }
}
