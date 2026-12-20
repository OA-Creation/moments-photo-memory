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

    func testOfflineOrPreSyncPartnerInlineRenameFailsClosedWhileOwnerStillRenames() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let ctx = container.mainContext
        let sharedTrip = Trip(id: "shared-1", name: "Kyoto", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: "_owner", overrideName: "Kyoto")
        let sharedPhoto = MediaItem(id: "p-shared", captureDate: t0, title: "Shrine", trip: sharedTrip, localDayKey: "2024-07-03")
        sharedPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        let ownTrip = Trip(id: "own-1", name: "Weekend", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: MomentsAccount.localID)
        let ownPhoto = MediaItem(id: "p-own", captureDate: t0, title: "Park", trip: ownTrip, localDayKey: "2024-07-04")
        ctx.insert(sharedTrip); ctx.insert(sharedPhoto); ctx.insert(ownTrip); ctx.insert(ownPhoto)
        try ctx.save()

        // Offline / pre-sync partner: role == .participant, syncedSharedTripIDs == [].
        let offlinePartner = SharingController()
        offlinePartner.configureForPrivateChapterNameTests(container: container, isOwner: false, syncedSharedTripIDs: [])
        let owner = SharingController()
        owner.configureForPrivateChapterNameTests(container: container, isOwner: true, syncedSharedTripIDs: ["shared-1"])

        XCTAssertFalse(offlinePartner.canSetPrivateChapterName(for: sharedTrip.id))
        XCTAssertTrue(TripRegrouping.isPartnerReceivedChapter(sharedTrip, sharing: offlinePartner, context: ctx))
        XCTAssertFalse(TripRenaming.rename(sharedTrip, to: "Offline Secret Name", context: ctx, sharing: offlinePartner))
        XCTAssertEqual(sharedTrip.overrideName, "Kyoto", "Offline partner rename must never mutate shared Trip.overrideName")
        XCTAssertFalse(PhotoInfoEditing.renameTrip(sharedTrip, to: "Offline Secret Name 2", sharing: offlinePartner))
        XCTAssertEqual(sharedTrip.overrideName, "Kyoto", "Offline partner PhotoInfoEditing rename must never mutate shared Trip.overrideName")

        // Partner can still rename her own local unshared trip.
        XCTAssertFalse(TripRegrouping.isPartnerReceivedChapter(ownTrip, sharing: offlinePartner, context: ctx))
        XCTAssertTrue(TripRenaming.rename(ownTrip, to: "My Weekend", context: ctx, sharing: offlinePartner))
        XCTAssertEqual(ownTrip.overrideName, "My Weekend")

        // Owner can still rename her own shared trip even when it holds partner-added sharedSourceRaw photos.
        XCTAssertFalse(TripRegrouping.isPartnerReceivedChapter(sharedTrip, sharing: owner, context: ctx))
        XCTAssertTrue(TripRenaming.rename(sharedTrip, to: "Owner Renamed Kyoto", context: ctx, sharing: owner))
        XCTAssertEqual(sharedTrip.overrideName, "Owner Renamed Kyoto")
    }

    func testGreyLineHiddenWhenOwnerRealTitleMatchesPartnerAlias() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let ctx = container.mainContext
        let trip = Trip(id: "shared-1", name: "Kyoto", startDate: t0, endDate: t0, updatedAt: t0)
        ctx.insert(trip)
        try ctx.save()
        LibraryDecisions.shared.configure(container: container, importingFrom: nil)

        let (partner, _) = makePartnerAndOwnerSharing(container: container, sharedTripIDs: ["shared-1"])
        XCTAssertTrue(partner.setPrivateChapterName("Kyoto Autumn", for: trip.id, realName: trip.effectiveName, now: t0.addingTimeInterval(10)))
        XCTAssertNotNil(PrivateChapterNamePolicy.greyLine(tripID: trip.id, realTitle: trip.effectiveName, sharing: partner, ownerDisplayName: "Lin"))

        // Owner later renames the chapter to match the partner's alias -> grey line must disappear.
        trip.overrideName = "Kyoto Autumn"
        XCTAssertNil(PrivateChapterNamePolicy.greyLine(tripID: trip.id, realTitle: trip.effectiveName, sharing: partner, ownerDisplayName: "Lin"))
        XCTAssertNil(PrivateChapterNamePolicy.greyLine(tripID: trip.id, realTitle: "  Kyoto Autumn  ", sharing: partner, ownerDisplayName: "Lin"))
    }

    func testPartnerPrivateNameMatchesSearchIndexDirectSearchAndAutocompleteWhileOwnerNeverSeesIt() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let ctx = container.mainContext
        let trip = Trip(id: "shared-1", name: "Kyoto", startDate: t0, endDate: t0, updatedAt: t0, overrideName: "Kyoto Autumn")
        let photo = MediaItem(id: "p1", captureDate: t0, title: "Leaves", trip: trip, localDayKey: "2024-07-03")
        ctx.insert(trip)
        ctx.insert(photo)
        try ctx.save()
        LibraryDecisions.shared.configure(container: container, importingFrom: nil)

        let store = LibraryStore()
        store.start(context: ctx)

        let (partner, owner) = makePartnerAndOwnerSharing(container: container, sharedTripIDs: ["shared-1"])
        XCTAssertTrue(partner.setPrivateChapterName("Secret Maple Hideaway", for: trip.id, realName: trip.effectiveName, now: t0.addingTimeInterval(10)))

        // Partner: autocomplete proposes alias (with real title in matchTerms), and BOTH alias and real title match search.
        SharingController.current = partner
        let partnerTripNames = LibraryTripNames(trips: [trip])
        let candidates = LibraryView.buildAutocompleteCandidates(
            peopleEntries: [], places: [], tripNames: partnerTripNames.names, realTripNames: partnerTripNames.realNames
        )
        let state = LibraryViewState()
        let cache = LibraryAutocompleteCache()
        func checkCache(_ names: LibraryTripNames) {
            state.tripNames = names
            let revision = LibraryAutocompleteCache.Revision(state: state, store: store, locale: .current)
            let fresh = LibraryView.buildAutocompleteCandidates(
                peopleEntries: [], places: [], tripNames: names.names, realTripNames: names.realNames
            )
            XCTAssertTrue(cache.suggestions(for: "Secret", revision: revision).isEmpty)
            cache.refresh(for: revision) { fresh }
            for query in ["Secret", "Kyoto", "Maple"] {
                XCTAssertEqual(cache.suggestions(for: query, revision: revision),
                               SearchAutocomplete.suggestions(for: query, candidates: fresh))
            }
        }
        checkCache(partnerTripNames)
        let chapterCandidate = try XCTUnwrap(candidates.first { $0.id == "chapter.shared-1" })
        XCTAssertEqual(chapterCandidate.title, "Secret Maple Hideaway")
        XCTAssertEqual(chapterCandidate.queryText, "Secret Maple Hideaway")
        XCTAssertTrue(chapterCandidate.matchTerms.contains("Kyoto Autumn"))

        XCTAssertTrue(LibraryFilterEngine.matchesSearch(photo, "Secret Maple Hideaway"))
        XCTAssertTrue(LibraryFilterEngine.matchesSearch(photo, "Kyoto Autumn"))
        XCTAssertEqual(LibrarySearchIndex.matchingIDs(query: "Secret Maple Hideaway", store: store, people: [], personIndex: [:], context: ctx), Set(["p1"]))
        XCTAssertEqual(LibrarySearchIndex.matchingIDs(query: "Kyoto Autumn", store: store, people: [], personIndex: [:], context: ctx), Set(["p1"]))

        // Owner: autocomplete and search NEVER see the partner's private alias.
        SharingController.current = owner
        let ownerTripNames = LibraryTripNames(trips: [trip])
        checkCache(ownerTripNames)
        XCTAssertEqual(ownerTripNames.names["shared-1"], "Kyoto Autumn")
        XCTAssertFalse(LibraryFilterEngine.matchesSearch(photo, "Secret Maple Hideaway"))
        XCTAssertEqual(LibrarySearchIndex.matchingIDs(query: "Secret Maple Hideaway", store: store, people: [], personIndex: [:], context: ctx), Set())
        XCTAssertEqual(LibrarySearchIndex.matchingIDs(query: "Kyoto Autumn", store: store, people: [], personIndex: [:], context: ctx), Set(["p1"]))

        // Partner restores -> alias no longer matches search, real title still matches.
        SharingController.current = partner
        XCTAssertTrue(partner.setPrivateChapterName(nil, for: trip.id, realName: trip.effectiveName, now: t0.addingTimeInterval(20)))
        XCTAssertFalse(LibraryFilterEngine.matchesSearch(photo, "Secret Maple Hideaway"))
        XCTAssertEqual(LibrarySearchIndex.matchingIDs(query: "Secret Maple Hideaway", store: store, people: [], personIndex: [:], context: ctx), Set())
        XCTAssertEqual(LibrarySearchIndex.matchingIDs(query: "Kyoto Autumn", store: store, people: [], personIndex: [:], context: ctx), Set(["p1"]))
    }
}
