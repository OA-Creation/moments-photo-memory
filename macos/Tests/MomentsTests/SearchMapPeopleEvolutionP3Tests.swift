import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// End-to-end Mac unit tests for Wave 1 Package P3:
/// - A-08: Multi-signal relevance scoring & Relevance/Time ordering
/// - C-08: Restrained entity autocomplete candidates (Person/Relation/Place/Chapter, max 4)
/// - C-02: Zero-size `VNClassifyImageRequest` scene tagging cache, VisionLane sweep, and trilingual search
/// - A-09: Multi-city globe cluster labels & Map/Footprints year scrubber filtering
/// - C-09 & B-10: Auto-appearing People relation filter capsules (>= 15 named) & relation-derived groups
@MainActor
final class SearchMapPeopleEvolutionP3Tests: XCTestCase {
    private var container: ModelContainer?

    override func setUp() async throws {
        LibrarySearchIndex.reset()
        VisualSceneTagger.shared.resetForTests()
    }

    override func tearDown() async throws {
        LibrarySearchIndex.reset()
        VisualSceneTagger.shared.resetForTests()
        LibraryDecisions.shared.removeObject(forKey: PeopleRelationStore.key)
        container = nil
    }

    private func makeContext() throws -> ModelContext {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        return container.mainContext
    }

    private func makeStore(context: ModelContext) -> LibraryStore {
        let store = LibraryStore()
        store.start(context: context)
        return store
    }

    private func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }

    private func makeTinyCGImage() throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: 8,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 32,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }

    // MARK: - A-08: Search relevance ranking end-to-end

    func testRelevanceSearchSurfacesCoreChongqingTripAboveNewerCommentMention() throws {
        let context = try makeContext()
        let cqPlace = Place(id: "place-cq", name: "重庆", kind: .city, latitude: 29.5630, longitude: 106.5516)
        let bjPlace = Place(id: "place-bj", name: "北京", kind: .city, latitude: 39.9042, longitude: 116.4074)
        let cqTrip = Trip(
            id: "trip-cq",
            name: "重庆之旅",
            startDate: Date(timeIntervalSince1970: 1_746_000_000),
            endDate: Date(timeIntervalSince1970: 1_746_400_000)
        )

        let olderCorePhoto = MediaItem(
            id: "photo-cq-core",
            captureDate: Date(timeIntervalSince1970: 1_746_100_000),
            latitude: 29.5630,
            longitude: 106.5516,
            place: cqPlace,
            trip: cqTrip,
            localDayKey: "2025-05-02"
        )
        olderCorePhoto.tripID = cqTrip.id
        let fav = Favorite(id: "fav-cq", isFavorite: true, mediaItem: olderCorePhoto)

        let newerCommentPhoto = MediaItem(
            id: "photo-bj-comment",
            captureDate: Date(timeIntervalSince1970: 1_796_000_000),
            latitude: 39.9042,
            longitude: 116.4074,
            place: bjPlace,
            localDayKey: "2026-12-01"
        )
        let bjMemory = Memory(id: "mem-bj", text: "冬日午后", mediaItem: newerCommentPhoto)
        let cqComment = Comment(id: "com-cq", memoryID: bjMemory.id, text: "明年想去重庆看江景")

        context.insert(cqPlace)
        context.insert(bjPlace)
        context.insert(cqTrip)
        context.insert(olderCorePhoto)
        context.insert(fav)
        context.insert(newerCommentPhoto)
        context.insert(bjMemory)
        context.insert(cqComment)
        try context.save()

        let store = makeStore(context: context)
        let calendar = utcCalendar()

        _ = LibrarySearchIndex.matchingIDs(query: "重庆", store: store, people: [], personIndex: [:], context: context, calendar: calendar)
        LibrarySearchIndex.finishReading()

        let result = try XCTUnwrap(
            LibrarySearchIndex.matchingResult(query: "重庆", store: store, people: [], personIndex: [:], context: context, calendar: calendar)
        )
        XCTAssertEqual(result.ids, ["photo-cq-core", "photo-bj-comment"])

        let ordered = LibraryView.relevanceOrderedIDs(
            itemIDs: ["photo-bj-comment", "photo-cq-core"],
            scores: result.scores,
            captureDateByID: [
                "photo-cq-core": olderCorePhoto.effectiveCaptureDate ?? .distantPast,
                "photo-bj-comment": newerCommentPhoto.effectiveCaptureDate ?? .distantPast,
            ]
        )
        XCTAssertEqual(ordered, ["photo-cq-core", "photo-bj-comment"], "Under Relevance, core Chongqing photo must surface above newer comment mention")
    }

    // MARK: - C-08: Entity autocomplete candidates

    func testLibraryAutocompleteBuildsPeopleRelationsPlacesAndChaptersWithinLimit() throws {
        let context = try makeContext()
        let place = Place(id: "pl-casa", name: "卡萨布兰卡", kind: .city, latitude: 33.5731, longitude: -7.5898)
        context.insert(place)
        try context.save()

        let peopleEntries: [PeopleStripEntry] = [
            PeopleStripEntry(id: "p1", personID: "p1", clusterID: nil, name: "萨拉", cover: nil, mediaIDs: Set((1...42).map { "s-\($0)" }), relation: .kind(.partner)),
            PeopleStripEntry(id: "p2", personID: "p2", clusterID: nil, name: "妈妈", cover: nil, mediaIDs: Set((1...18).map { "m-\($0)" }), relation: .kind(.mother)),
        ]
        let candidates = LibraryView.buildAutocompleteCandidates(
            peopleEntries: peopleEntries,
            places: [place],
            tripNames: ["t1": "卡萨布兰卡日落之旅"]
        )

        let casaHits = SearchAutocomplete.suggestions(for: "卡萨", candidates: candidates, limit: 4)
        XCTAssertLessThanOrEqual(casaHits.count, 4)
        XCTAssertTrue(casaHits.contains(where: { $0.kind == .place && $0.title == "卡萨布兰卡" }))
        XCTAssertTrue(casaHits.contains(where: { $0.kind == .chapter && $0.title == "卡萨布兰卡日落之旅" }))

        let partnerHits = SearchAutocomplete.suggestions(for: "萨", candidates: candidates, limit: 4)
        XCTAssertEqual(partnerHits.first?.kind, .person)
        XCTAssertEqual(partnerHits.first?.title, "萨拉")
    }

    func testCachedAutocompleteMatchesFreshBuildAcrossQueriesAndEntityEdits() throws {
        let context = try makeContext()
        let city = Place(id: "city", name: "München", kind: .city)
        let spot = Place(id: "spot", name: "Café am See", parent: city)
        context.insert(city)
        context.insert(spot)
        try context.save()
        let store = makeStore(context: context)
        let state = LibraryViewState()
        let trip = Trip(id: "trip", name: "重庆之旅", startDate: .now, endDate: .now)
        state.tripNames = LibraryTripNames(trips: [trip])
        func person(_ name: String, _ count: Int, _ relation: PersonRelation) -> PeopleStripEntry {
            PeopleStripEntry(id: "person.p", personID: "p", clusterID: nil, name: name, cover: nil,
                             mediaIDs: Set((0..<count).map(String.init)), relation: relation)
        }
        let other = PeopleStripEntry(id: "person.q", personID: "q", clusterID: nil, name: "Élise",
                                     cover: nil, mediaIDs: ["1", "2"], relation: .kind(.mother))
        state.peopleEntries = [person("Élodie", 3, .kind(.mother)), other]
        let cache = LibraryAutocompleteCache()
        var builds = 0
        func check(_ queries: [String], locale: Locale = Locale(identifier: "de_DE")) {
            let before = builds
            for query in queries {
                let revision = LibraryAutocompleteCache.Revision(state: state, store: store, locale: locale)
                func fresh() -> [SearchAutocomplete.Candidate] {
                    LibraryView.buildAutocompleteCandidates(
                        peopleEntries: state.peopleEntries, places: store.places,
                        tripNames: state.tripNames!.names, realTripNames: state.tripNames!.realNames
                    )
                }
                cache.refresh(for: revision) {
                    builds += 1
                    return fresh()
                }
                let expected = fresh()
                XCTAssertEqual(cache.candidates(for: revision), expected)
                XCTAssertEqual(cache.suggestions(for: query, revision: revision),
                               SearchAutocomplete.suggestions(for: query, candidates: expected), query)
            }
            XCTAssertEqual(builds, before + 1)
        }
        check(["", "  ", "e", "el", "elo", "élod", "  Café am  ", "mun", "Mün", "Familie", "重庆", "重庆之旅"])
        state.peopleEntries[0] = person("Élodie", 1, .kind(.mother))
        check(["el", "el", "Familie"])
        state.peopleEntries[0] = person("李梅", 1, .kind(.mother))
        check(["elo", "李"])
        state.peopleEntries[0].relation = .kind(.partner)
        check(["partnerin", "家庭"])
        state.peopleEntries[0] = person("李梅", 12, .kind(.partner))
        check(["李"])
        city.name = "Köln"
        try context.save()
        store.refreshNow()
        check(["Mün", "kol"])
        context.delete(spot)
        try context.save()
        store.refreshNow()
        XCTAssertFalse(store.places.contains { $0.id == "spot" })
        check(["cafe", "kö"])
        trip.overrideName = "上海之旅"
        state.tripNames = LibraryTripNames(trips: [trip])
        check(["重庆", "上海"])
        check(["上海"], locale: Locale(identifier: "zh_CN"))
    }

    // MARK: - C-02: Zero-size Vision scene search & VisionLane sweep

    func testVisualSceneSweepRunsOnVisionLaneCachesAndMakesPhotosSearchableTrilingually() async throws {
        let context = try makeContext()
        let container = try XCTUnwrap(self.container)
        let beachPhoto = MediaItem(
            id: "photo-beach",
            captureDate: Date(timeIntervalSince1970: 1_750_000_000),
            kind: .photo,
            title: "IMG_0001.JPG",
            localDayKey: "2025-06-15"
        )
        beachPhoto.photosLocalIdentifier = "asset-beach"
        let catPhoto = MediaItem(
            id: "photo-cat",
            captureDate: Date(timeIntervalSince1970: 1_750_100_000),
            kind: .photo,
            title: "IMG_0002.JPG",
            localDayKey: "2025-06-16"
        )
        catPhoto.photosLocalIdentifier = "asset-cat"
        context.insert(beachPhoto)
        context.insert(catPhoto)
        try context.save()

        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("visual-scene-tags-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let cache = VisualSceneTagCache(fileURL: tempFile, version: "test-v1")
        let dummyImage = try makeTinyCGImage()
        let queueNames = LockedQueueNames()

        let outcome = await VisualSceneSweep.run(
            container: container,
            cache: cache,
            batchSize: 10,
            throttleNanoseconds: 0,
            load: { _ in dummyImage },
            classify: { _ in
                queueNames.append(OperationQueue.current?.name ?? "unknown")
                return [("beach", 0.91), ("sunset", 0.84), ("cat", 0.78)]
            }
        )

        XCTAssertEqual(outcome.classified, 2)
        XCTAssertEqual(outcome.tagged, 2)
        XCTAssertTrue(queueNames.snapshot().allSatisfy { $0 == "Moments.VisionLane" }, "Scene classification must execute on VisionLane")

        // Reload from disk to verify cache persistence
        let reloaded = VisualSceneTagCache(fileURL: tempFile, version: "test-v1")
        XCTAssertTrue(reloaded.hasClassified("photo-beach"))
        XCTAssertEqual(reloaded.identifiers(for: "photo-beach"), ["beach", "sunset", "cat"])

        // Feed scene identifiers into LibrarySearchIndex and verify trilingual search
        let store = makeStore(context: context)
        let calendar = utcCalendar()
        VisualSceneTagger.shared.setIdentifiersForTests([
            "photo-beach": ["beach", "sunset"],
            "photo-cat": ["cat"],
        ])

        XCTAssertEqual(
            LibrarySearchIndex.matchingIDs(query: "海滩", store: store, people: [], personIndex: [:], context: context, calendar: calendar),
            ["photo-beach"]
        )
        LibrarySearchIndex.finishReading()

        XCTAssertEqual(
            LibrarySearchIndex.matchingIDs(query: "Strand", store: store, people: [], personIndex: [:], context: context, calendar: calendar),
            ["photo-beach"]
        )
        XCTAssertEqual(
            LibrarySearchIndex.matchingIDs(query: "日落", store: store, people: [], personIndex: [:], context: context, calendar: calendar),
            ["photo-beach"]
        )
        XCTAssertEqual(
            LibrarySearchIndex.matchingIDs(query: "猫", store: store, people: [], personIndex: [:], context: context, calendar: calendar),
            ["photo-cat"]
        )
        XCTAssertEqual(
            LibrarySearchIndex.matchingIDs(query: "Katze", store: store, people: [], personIndex: [:], context: context, calendar: calendar),
            ["photo-cat"]
        )
    }

    // MARK: - A-09: Multi-city cluster label & Map year scrubber

    func testMapMergedClusterLabelFormattingAndYearScrubberFiltering() {
        XCTAssertEqual(MapScreen.formatMergedClusterLabel(primaryName: "Casablanca", extraPlaceCount: 0), "Casablanca")
        let multi = MapScreen.formatMergedClusterLabel(primaryName: "Casablanca", extraPlaceCount: 3)
        XCTAssertTrue(multi.contains("Casablanca"))
        XCTAssertTrue(multi.contains("3"))

        let cal = utcCalendar()
        let d2024 = cal.date(from: DateComponents(year: 2024, month: 4, day: 10))!
        let d2025 = cal.date(from: DateComponents(year: 2025, month: 8, day: 20))!
        let d2026 = cal.date(from: DateComponents(year: 2026, month: 11, day: 5))!

        let facts: [MapPhotoFacts] = [
            MapPhotoFacts(id: "p1", date: d2024, latitude: 35.68, longitude: 139.76),
            MapPhotoFacts(id: "p2", date: d2025, latitude: 33.57, longitude: -7.59),
            MapPhotoFacts(id: "p3", date: d2026, latitude: 29.56, longitude: 106.55),
            MapPhotoFacts(id: "p4", date: nil, latitude: 48.13, longitude: 11.58),
        ]

        let years = FootprintsYearFilter.years(in: facts, calendar: cal)
        XCTAssertEqual(years, [2024, 2025, 2026])
        XCTAssertGreaterThanOrEqual(years.count, FootprintsYearFilter.minimumYears)

        // All years keeps every stop
        XCTAssertEqual(FootprintsYearFilter.filtering(facts, year: nil, calendar: cal).count, 4)

        // Filtering to 2025 narrows both map stops and Footprints city/country counts
        let only2025 = FootprintsYearFilter.filtering(facts, year: 2025, calendar: cal)
        XCTAssertEqual(only2025.map(\.id), ["p2"])
        let snapshot2025 = FootprintsCalculator.snapshot(
            for: FootprintsInput(stops: MapPhotoStops.footprintStops(only2025, manualCoordinates: [:]))
        )
        XCTAssertEqual(snapshot2025.cityClusters.count, 1)
        XCTAssertEqual(snapshot2025.photoCount, 1)

        // Single-year library hides scrubber (< 2 distinct years)
        XCTAssertLessThan(FootprintsYearFilter.years(in: only2025, calendar: cal).count, FootprintsYearFilter.minimumYears)
    }

    // MARK: - C-09 & B-10: People relation filter capsules & derived membership

    func testPeopleRelationFilterCapsulesAndRelationDerivedGroupParity() {
        var entries: [PeopleStripEntry] = [
            PeopleStripEntry(id: "p-me", personID: "p-me", clusterID: nil, name: "Maple", cover: nil, mediaIDs: ["a"], relation: .kind(.me)),
            PeopleStripEntry(id: "p-partner", personID: "p-partner", clusterID: nil, name: "Sarah", cover: nil, mediaIDs: ["b"], relation: .kind(.partner)),
            PeopleStripEntry(id: "p-mom", personID: "p-mom", clusterID: nil, name: "Mom", cover: nil, mediaIDs: ["c"], relation: .kind(.mother)),
            PeopleStripEntry(id: "p-friend", personID: "p-friend", clusterID: nil, name: "Lin", cover: nil, mediaIDs: ["d"], relation: .kind(.bestFriend)),
        ]
        for idx in 5...15 {
            entries.append(PeopleStripEntry(
                id: "p-\(idx)",
                personID: "p-\(idx)",
                clusterID: nil,
                name: "Person \(idx)",
                cover: nil,
                mediaIDs: ["x-\(idx)"],
                relation: nil
            ))
        }
        entries.append(PeopleStripEntry(id: "unnamed-1", personID: nil, clusterID: "c1", name: nil, cover: nil, mediaIDs: ["u-1"], relation: nil))

        let namedCount = entries.filter { $0.personID != nil }.count
        XCTAssertEqual(namedCount, 15)
        XCTAssertTrue(PersonRelationFilter.shouldShow(namedPeopleCount: namedCount))
        XCTAssertFalse(PersonRelationFilter.shouldShow(namedPeopleCount: 14))

        XCTAssertEqual(LibraryView.filteredPeopleEntries(entries, by: .all).count, 16)
        XCTAssertEqual(LibraryView.filteredPeopleEntries(entries, by: .meAndPartner).map(\.id), ["p-me", "p-partner"])
        XCTAssertEqual(LibraryView.filteredPeopleEntries(entries, by: .family).map(\.id), ["p-mom"])
        XCTAssertEqual(LibraryView.filteredPeopleEntries(entries, by: .friends).map(\.id), ["p-friend"])

        // B-10: PeopleGroupStore.relationDerivedMembers matches PersonRelation derivation
        let relations = PersonRelations([
            "p-me": .kind(.me),
            "p-partner": .kind(.partner),
            "p-mom": .kind(.mother),
            "p-friend": .kind(.bestFriend),
        ])
        XCTAssertEqual(PeopleGroupStore.relationDerivedMembers(for: .meAndPartner, relations: relations), ["p-me", "p-partner"])
        XCTAssertEqual(PeopleGroupStore.relationDerivedMembers(for: .family, relations: relations), ["p-mom"])
        XCTAssertEqual(PeopleGroupStore.relationDerivedMembers(for: .friends, relations: relations), ["p-friend"])
    }
}

private final class LockedQueueNames: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String] = []

    func append(_ name: String) {
        lock.lock()
        names.append(name)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return names
    }
}
