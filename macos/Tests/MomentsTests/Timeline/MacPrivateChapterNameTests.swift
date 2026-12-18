import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

@MainActor
final class MacPrivateChapterNameTests: XCTestCase {
    private var tempRoot: URL!
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!
    private var authorSuiteName: String!
    private var authorDefaults: UserDefaults!
    private var previousSharing: SharingController?
    private let t0 = Date(timeIntervalSince1970: 1_720_000_000)

    override func setUp() {
        super.setUp()
        previousSharing = SharingController.current
        let base = FileManager.default.temporaryDirectory.standardizedFileURL
        let id = UUID().uuidString
        tempRoot = base.appendingPathComponent("Moments-MacPrivateName-\(id)", isDirectory: true)
        precondition(tempRoot.standardizedFileURL.path.hasPrefix(base.path), "Temp dir must stay inside temporaryDirectory")
        defaultsSuiteName = "com.momentsphotomemory.tests.privname.\(id)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)
        authorSuiteName = "com.momentsphotomemory.tests.privname.authors.\(id)"
        authorDefaults = UserDefaults(suiteName: authorSuiteName)
    }

    override func tearDown() {
        SharingController.current = previousSharing
        LibraryFilterOptionsCache.resetForTests()
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        if let defaultsSuiteName { defaults?.removePersistentDomain(forName: defaultsSuiteName) }
        if let authorSuiteName { authorDefaults?.removePersistentDomain(forName: authorSuiteName) }
        defaults = nil
        authorDefaults = nil
        tempRoot = nil
        super.tearDown()
    }

    private func makePartnerAndOwnerSharing(
        container: ModelContainer,
        sharedTripIDs: Set<String>
    ) -> (partner: SharingController, owner: SharingController) {
        let partner = SharingController()
        partner.configureForPrivateChapterNameTests(container: container, isOwner: false, syncedSharedTripIDs: sharedTripIDs)
        let owner = SharingController()
        owner.configureForPrivateChapterNameTests(container: container, isOwner: true, syncedSharedTripIDs: sharedTripIDs)
        return (partner, owner)
    }

    func testMenuVisibilityRuleOnlyShowsForPartnerOnReceivedSharedChapter() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let (partner, owner) = makePartnerAndOwnerSharing(container: container, sharedTripIDs: ["shared-1"])

        XCTAssertFalse(PrivateChapterNamePolicy.canShowMenuItem(for: "shared-1", sharing: nil))
        XCTAssertFalse(PrivateChapterNamePolicy.canShowMenuItem(for: "shared-1", sharing: owner), "Owner must never see Rename for me…")
        XCTAssertFalse(PrivateChapterNamePolicy.canShowMenuItem(for: "own-unshared", sharing: partner), "Partner's own unshared chapter must not show Rename for me…")
        XCTAssertTrue(PrivateChapterNamePolicy.canShowMenuItem(for: "shared-1", sharing: partner), "Partner on received shared chapter must see Rename for me…")
    }

    func testTitleResolutionGreyLineRestoreAndOwnerNeverSeesAlias() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let ctx = container.mainContext
        let trip = Trip(id: "shared-1", name: "Kyoto", startDate: t0, endDate: t0, updatedAt: t0, overrideName: "Kyoto Autumn")
        ctx.insert(trip)
        try ctx.save()
        LibraryDecisions.shared.configure(container: container, importingFrom: nil)

        let (partner, owner) = makePartnerAndOwnerSharing(container: container, sharedTripIDs: ["shared-1"])
        XCTAssertEqual(PrivateChapterNamePolicy.displayTitle(for: trip, sharing: partner), "Kyoto Autumn")
        XCTAssertFalse(PrivateChapterNamePolicy.hasAlias(for: trip.id, sharing: partner))
        XCTAssertNil(PrivateChapterNamePolicy.greyLine(tripID: trip.id, realTitle: trip.effectiveName, sharing: partner, ownerDisplayName: "Lin"))

        // Partner sets a private alias.
        XCTAssertTrue(partner.setPrivateChapterName("Our First Autumn", for: trip.id, realName: trip.effectiveName, now: t0.addingTimeInterval(10)))
        XCTAssertEqual(PrivateChapterNamePolicy.displayTitle(for: trip, sharing: partner), "Our First Autumn")
        XCTAssertTrue(PrivateChapterNamePolicy.hasAlias(for: trip.id, sharing: partner))

        // Grey line shows owner's display name when present, fallback when absent.
        let namedGrey = try XCTUnwrap(PrivateChapterNamePolicy.greyLine(tripID: trip.id, realTitle: trip.effectiveName, sharing: partner, ownerDisplayName: "Lin"))
        XCTAssertTrue(namedGrey.contains("Lin") && namedGrey.contains("Kyoto Autumn"))
        let unnamedGrey = try XCTUnwrap(PrivateChapterNamePolicy.greyLine(tripID: trip.id, realTitle: trip.effectiveName, sharing: partner, ownerDisplayName: "   "))
        XCTAssertFalse(unnamedGrey.contains("Lin"))
        XCTAssertTrue(unnamedGrey.contains("Kyoto Autumn"))

        // Owner NEVER sees partner's alias or grey line, and realTitleForSharing is always real.
        XCTAssertEqual(PrivateChapterNamePolicy.displayTitle(for: trip, sharing: owner), "Kyoto Autumn")
        XCTAssertFalse(PrivateChapterNamePolicy.hasAlias(for: trip.id, sharing: owner))
        XCTAssertNil(PrivateChapterNamePolicy.greyLine(tripID: trip.id, realTitle: trip.effectiveName, sharing: owner, ownerDisplayName: "Lin"))
        XCTAssertEqual(ChapterDisplayTitleResolver.realTitleForSharing(trip), "Kyoto Autumn")
        XCTAssertEqual(trip.name, "Kyoto")
        XCTAssertEqual(trip.overrideName, "Kyoto Autumn")

        // Partner restores original name.
        XCTAssertTrue(partner.setPrivateChapterName(nil, for: trip.id, realName: trip.effectiveName, now: t0.addingTimeInterval(20)))
        XCTAssertEqual(PrivateChapterNamePolicy.displayTitle(for: trip, sharing: partner), "Kyoto Autumn")
        XCTAssertFalse(PrivateChapterNamePolicy.hasAlias(for: trip.id, sharing: partner))
        XCTAssertNil(PrivateChapterNamePolicy.greyLine(tripID: trip.id, realTitle: trip.effectiveName, sharing: partner, ownerDisplayName: "Lin"))
    }

    func testEditableTripRenamingAndPhotoInfoEditingUpdateAliasOnlyForPartnerSharedChapter() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let ctx = container.mainContext
        let trip = Trip(id: "shared-1", name: "Kyoto", startDate: t0, endDate: t0, updatedAt: t0, overrideName: "Kyoto Autumn")
        ctx.insert(trip)
        try ctx.save()
        LibraryDecisions.shared.configure(container: container, importingFrom: nil)

        let (partner, owner) = makePartnerAndOwnerSharing(container: container, sharedTripIDs: ["shared-1"])

        // TripRenaming (used by EditableTripTitle) routes to private alias for partner shared chapter.
        TripRenaming.rename(trip, to: "Maple Walk", context: ctx, sharing: partner)
        XCTAssertEqual(trip.name, "Kyoto", "Trip.name must stay untouched")
        XCTAssertEqual(trip.overrideName, "Kyoto Autumn", "Trip.overrideName must stay untouched")
        XCTAssertEqual(PrivateChapterNamePolicy.displayTitle(for: trip, sharing: partner), "Maple Walk")

        // PhotoInfoEditing.renameTrip also routes to private alias for partner shared chapter.
        PhotoInfoEditing.renameTrip(trip, to: "Tea in Uji", now: t0.addingTimeInterval(30), sharing: partner)
        XCTAssertEqual(trip.overrideName, "Kyoto Autumn")
        XCTAssertEqual(PrivateChapterNamePolicy.displayTitle(for: trip, sharing: partner), "Tea in Uji")

        // Clearing via PhotoInfoEditing restores original without clearing Trip.overrideName.
        PhotoInfoEditing.renameTrip(trip, to: "", now: t0.addingTimeInterval(40), sharing: partner)
        XCTAssertEqual(trip.overrideName, "Kyoto Autumn")
        XCTAssertEqual(PrivateChapterNamePolicy.displayTitle(for: trip, sharing: partner), "Kyoto Autumn")

        // Owner still edits Trip.overrideName directly.
        PhotoInfoEditing.renameTrip(trip, to: "Kyoto & Nara", now: t0.addingTimeInterval(50), sharing: owner)
        XCTAssertEqual(trip.overrideName, "Kyoto & Nara")
    }

    func testLibraryFilterArchiveAndWidgetUsePartnerAliasWhileOwnerAndShareKeepRealName() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let ctx = container.mainContext
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 12))!
        let pastDate = cal.date(from: DateComponents(year: 2024, month: 12, day: 18, hour: 10))!

        let trip = Trip(id: "shared-1", name: "Kyoto", startDate: pastDate, endDate: pastDate, updatedAt: pastDate, overrideName: "Kyoto Autumn")
        let photo = MediaItem(id: "p1", captureDate: pastDate, title: "Leaves", trip: trip, localDayKey: "2024-12-18")
        ctx.insert(trip)
        ctx.insert(photo)
        ctx.insert(Favorite(mediaID: photo.id, accountID: MomentsAccount.localID, isFavorite: true, mediaItem: photo))
        ctx.insert(Memory(id: "m1", text: "Warm tea by the temple.", author: .me, authorAccountID: MomentsAccount.localID, createdAt: pastDate, updatedAt: pastDate, mediaItem: photo))
        try ctx.save()
        LibraryDecisions.shared.configure(container: container, importingFrom: nil)

        let (partner, owner) = makePartnerAndOwnerSharing(container: container, sharedTripIDs: ["shared-1"])
        XCTAssertTrue(partner.setPrivateChapterName("My Kyoto Secret", for: trip.id, realName: trip.effectiveName, now: now))

        // 1) Partner sees alias in LibraryTripNames and LibraryFilterOptionsCache.
        SharingController.current = partner
        LibraryFilterOptionsCache.resetForTests()
        XCTAssertEqual(LibraryTripNames(trips: [trip]).names["shared-1"], "My Kyoto Secret")
        let partnerOpts = LibraryFilterOptionsCache.options(for: [photo], key: LibraryFilterOptionsCache.key(revision: 1, trips: [trip]))
        XCTAssertEqual(partnerOpts.tripNames["shared-1"], "My Kyoto Secret")

        // 2) Partner's own text archive export uses alias (NQ2 A); owner archive keeps real title.
        let partnerArchive = try MemoryBookCollector.archive(
            container: container,
            partnerPrivateNames: partner.privateChapterNameLedger(),
            partnerSharedTripIDs: partner.syncedSharedTripIDs
        )
        XCTAssertEqual(partnerArchive.chapters.first(where: { $0.id == "shared-1" })?.title, "My Kyoto Secret")
        let ownerArchive = try MemoryBookCollector.archive(container: container)
        XCTAssertEqual(ownerArchive.chapters.first(where: { $0.id == "shared-1" })?.title, "Kyoto Autumn")

        // 3) Partner's own WidgetSnapshotCoordinator uses alias (NQ2 A); owner widget keeps real title.
        let writer = WidgetSnapshotWriter(
            containerURL: tempRoot, defaults: defaults, defaultsSuiteName: defaultsSuiteName,
            reloadTimelines: { }
        )
        let coordinator = WidgetSnapshotCoordinator(
            writer: writer, authorNamesDefaults: authorDefaults, minimumInterval: 30,
            now: { now }, calendar: { cal }, thumbnailLoader: { _ in nil }
        )
        coordinator.configure(container: container, triggerInitialRefresh: false)
        defer { coordinator.stop() }
        let partnerRefreshed = await coordinator.refreshNow()
        XCTAssertTrue(partnerRefreshed)
        XCTAssertEqual(writer.readSnapshot()?.onThisDay.first?.placeTitle, "My Kyoto Secret")

        // Switch to owner -> LibraryTripNames, FilterOptions, and Widget all revert to real title.
        SharingController.current = owner
        LibraryFilterOptionsCache.resetForTests()
        XCTAssertEqual(LibraryTripNames(trips: [trip]).names["shared-1"], "Kyoto Autumn")
        let ownerOpts = LibraryFilterOptionsCache.options(for: [photo], key: LibraryFilterOptionsCache.key(revision: 2, trips: [trip]))
        XCTAssertEqual(ownerOpts.tripNames["shared-1"], "Kyoto Autumn")
        let ownerRefreshed = await coordinator.refreshNow()
        XCTAssertTrue(ownerRefreshed)
        XCTAssertEqual(writer.readSnapshot()?.onThisDay.first?.placeTitle, "Kyoto Autumn")

        // 4) SmartShareSuggestionLoader keeps realTitleForSharing.
        let timelineTrip = TimelineTrip(id: "shared-1", name: "Kyoto Autumn", days: [], startDate: pastDate, plannedEndDate: pastDate)
        let candidates = SmartShareSuggestionLoader.candidates(from: [timelineTrip], knownTripIDs: ["shared-1"], sharedTripIDs: [], isShared: { _ in false })
        XCTAssertEqual(candidates.first?.title, "Kyoto Autumn")
    }
}
