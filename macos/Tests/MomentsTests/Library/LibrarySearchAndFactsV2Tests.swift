import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Verifies App-level Search v2 integration, instant place-rename search
/// refresh (eliminating the 10-second blind spot S-10), LibraryPhotoFactsCache
/// favorite-toggle non-wipe fix (S-12), and MiniMapStops manual coordinates.
@MainActor
final class LibrarySearchAndFactsV2Tests: XCTestCase {
    private var container: ModelContainer?

    override func setUp() async throws {
        LibrarySearchIndex.reset()
    }

    override func tearDown() async throws {
        LibrarySearchIndex.reset()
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

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return condition()
    }

    // MARK: - S-10 / Q22: Instant Place-Rename Refresh (0s blind spot)

    func testRenamedPlaceIsSearchableImmediatelyWithoutTenSecondWait() async throws {
        let context = try makeContext()
        let pier = Place(id: "place-pier", name: "Old Dock", kind: .city, latitude: 31.2304, longitude: 121.4737)
        let photo = MediaItem(
            id: "photo-pier",
            captureDate: Date(timeIntervalSince1970: 1_750_000_000),
            latitude: 31.2304,
            longitude: 121.4737,
            place: pier,
            localDayKey: "2025-06-15"
        )
        context.insert(pier)
        context.insert(photo)
        try context.save()
        let store = makeStore(context: context)
        let calendar = utcCalendar()

        // Warm and index initial state (fullReadInterval stays at default 10 seconds!).
        XCTAssertEqual(
            LibrarySearchIndex.matchingIDs(query: "Old Dock", store: store, people: [], personIndex: [:], context: context, calendar: calendar),
            ["photo-pier"]
        )
        #if DEBUG
        LibrarySearchIndex.finishReading()
        #endif

        // Rename place to "老码头" and immediately search without waiting 10 seconds!
        let oldRev = store.placeRevision
        pier.name = "老码头"
        try context.save()
        let moved = await waitUntil(timeout: 3) { store.placeRevision != oldRev }
        XCTAssertTrue(moved)

        let started = ContinuousClock.now
        let foundNew = LibrarySearchIndex.matchingIDs(query: "老码头", store: store, people: [], personIndex: [:], context: context, calendar: calendar)
        let elapsed = ContinuousClock.now - started
        let foundOld = LibrarySearchIndex.matchingIDs(query: "Old Dock", store: store, people: [], personIndex: [:], context: context, calendar: calendar)

        XCTAssertEqual(foundNew, ["photo-pier"], "Renamed place must be searchable immediately at t+0.01s")
        XCTAssertEqual(foundOld, [], "Old place name must no longer match after rename")
        XCTAssertLessThan(elapsed, .milliseconds(250))
    }

    // MARK: - Multilingual Hierarchy, CJK Segmentation, Pinyin, EN/DE Relations & fieldsMatch Parity

    func testMultilingualHierarchyPinyinRelationsAndReplicaFieldsMatch() throws {
        let context = try makeContext()
        let cqCity = Place(id: "city-cq", name: "重庆", kind: .city, latitude: 29.5630, longitude: 106.5516)
        let cqSpot = Place(id: "spot-hyd", name: "洪崖洞", kind: .spot, latitude: 29.5630, longitude: 106.5516, parent: cqCity)
        let casaCity = Place(id: "city-casa", name: "卡萨布兰卡", kind: .city, latitude: 33.5731, longitude: -7.5898)
        let photoCQ = MediaItem(
            id: "p-cq",
            captureDate: Date(timeIntervalSince1970: 1_778_000_000),
            latitude: 29.5630,
            longitude: 106.5516,
            kind: .photo,
            title: "IMG_HOTPOT_NIGHT.JPG",
            place: cqSpot,
            localDayKey: "2026-05-05"
        )
        let photoCasa = MediaItem(
            id: "p-casa",
            captureDate: Date(timeIntervalSince1970: 1_760_500_000),
            latitude: 33.5731,
            longitude: -7.5898,
            kind: .video,
            place: casaCity,
            localDayKey: "2025-10-15"
        )
        context.insert(cqCity)
        context.insert(cqSpot)
        context.insert(casaCity)
        context.insert(photoCQ)
        context.insert(photoCasa)
        context.insert(Memory(text: "江边吃火锅", author: .me, mediaItem: photoCQ))
        context.insert(Memory(text: "海边日落", author: .me, mediaItem: photoCasa))
        context.insert(Favorite(mediaID: photoCasa.id, isFavorite: true, mediaItem: photoCasa))
        try context.save()

        let store = makeStore(context: context)
        let calendar = utcCalendar()
        let maple = Person(id: "p-maple", name: "Maple")
        let sarah = Person(id: "p-sarah", name: "Sarah")
        let xiaoyu = Person(id: "p-xy", name: "林小雨")
        PeopleRelationStore.set(.kind(.me), for: maple.id)
        PeopleRelationStore.set(.kind(.partner), for: sarah.id)
        PeopleRelationStore.set(.kind(.bestFriend), for: xiaoyu.id)

        let people = [maple, sarah, xiaoyu]
        let personIndex: [String: Set<String>] = [
            "p-cq": [maple.id, xiaoyu.id],
            "p-casa": [maple.id, sarah.id],
        ]
        // Anchor date: 2026-12-11
        let anchorDate = Date(timeIntervalSince1970: 1_796_947_200)
        func search(_ q: String) -> Set<String>? {
            LibrarySearchIndex.matchingIDs(query: q, store: store, people: people, personIndex: personIndex, context: context, calendar: calendar, now: anchorDate)
        }

        // Full ancestor place hierarchy: searching "重庆" / "重慶" / "chongqing" / "cq" finds spot "洪崖洞"
        XCTAssertEqual(search("重庆"), ["p-cq"])
        XCTAssertEqual(search("重慶"), ["p-cq"])
        XCTAssertEqual(search("chongqing"), ["p-cq"])
        XCTAssertEqual(search("cq"), ["p-cq"])
        XCTAssertEqual(search("重庆火锅"), ["p-cq"])
        XCTAssertEqual(search("lxy"), ["p-cq"])
        XCTAssertEqual(search("IMG_HOTPOT_NIGHT"), ["p-cq"])

        // OfflinePlaces country hierarchy + CJK compound + EN natural language + facets
        XCTAssertEqual(search("摩洛哥"), ["p-casa"])
        XCTAssertEqual(search("Morocco"), ["p-casa"])
        XCTAssertEqual(search("Marokko"), ["p-casa"])
        XCTAssertEqual(search("卡萨布兰卡日落"), ["p-casa"])
        XCTAssertEqual(search("Me and Sarah in Morocco last fall"), ["p-casa"])
        XCTAssertEqual(search("Sarah Morocco video"), ["p-casa"])
        XCTAssertEqual(search("摩洛哥 收藏"), ["p-casa"])

        // Negative traps: "in" must NOT match Casablanca/partner ("Partner/in")
        // and "her" must NOT match relations! (Note: "p-cq" contains "China"/"Chongqing".)
        XCTAssertFalse(search("in")?.contains("p-casa") ?? true)
        XCTAssertEqual(search("her"), [])

        // Verify PhotoRecord <-> MediaItem fieldsMatch parity stays 100% equal!
        #if DEBUG
        let placeTable = PlaceRecord.placeTable([cqCity, cqSpot, casaCity], correctedNames: [:])
        for item in [photoCQ, photoCasa] {
            let record = PhotoRecord(item)
            let names = PhotoPlaceNames(placeOverrideName: record.placeOverrideName, place: record.placeID.flatMap { placeTable.byID[$0] })
            XCTAssertTrue(LibrarySearchIndex.fieldsMatch(item, record, names: names, calendar: calendar))
        }
        #endif
    }

    // MARK: - S-12: Toggling Favorites Filter Never Wipes LibraryPhotoFactsCache

    func testTogglingFavoritesFilterDoesNotWipeFactsCache() async throws {
        let context = try makeContext()
        var items: [MediaItem] = []
        for i in 0..<25 {
            let item = MediaItem(id: "photo-\(i)", captureDate: Date(timeIntervalSince1970: 1_750_000_000 + Double(i * 60)))
            context.insert(item)
            items.append(item)
        }
        try context.save()
        let store = makeStore(context: context)
        let cache = LibraryPhotoFactsCache()

        // 1. Initial warm read with favoritesMatter: false.
        let initial = await cache.facts(store: store, memories: [], overrides: [], favoritesMatter: false)
        XCTAssertEqual(initial?.regular.count, 25)
        let readsAfterWarm = cache.readCount
        XCTAssertEqual(readsAfterWarm, 25)

        // 2. Favorite ONE photo while Favorites filter is still off.
        let favRevBefore = store.favoriteRevision
        let fav = Favorite(mediaID: items[3].id, isFavorite: true, mediaItem: items[3])
        items[3].updatedAt = .now
        context.insert(fav)
        try context.save()
        let bumped = await waitUntil(timeout: 3) { store.favoriteRevision != favRevBefore }
        XCTAssertTrue(bumped)

        // Process the change while favoritesMatter is still false (normal Library browsing).
        _ = await cache.facts(store: store, memories: [], overrides: [], favoritesMatter: false)
        let readsAfterHeart = cache.readCount
        XCTAssertLessThanOrEqual(readsAfterHeart - readsAfterWarm, 1, "Only the favorited photo should be re-read")

        // 3. Now toggle Favorites filter ON (`favoritesMatter: true`).
        // Previously this wiped all 25 (or 50,000!) cached entries in `byID = [:]`.
        let withFavFilter = await cache.facts(store: store, memories: [], overrides: [], favoritesMatter: true)
        XCTAssertEqual(cache.readCount, readsAfterHeart, "Enabling Favorites filter must NOT wipe the facts cache")
        let favoritedFact = withFavFilter?.regular.first { $0.id == "photo-3" }
        XCTAssertEqual(favoritedFact?.isFavorite, true)
    }

    // MARK: - MiniMapStops honors manual PlaceOverride coordinates

    func testMiniMapStopsUsesManualOverrideLocation() throws {
        let context = try makeContext()
        let filmPhoto = MediaItem(id: "film-1", captureDate: .now, latitude: nil, longitude: nil)
        let manual = PlaceOverride(
            mediaID: filmPhoto.id,
            nameOverride: "Rabat Beach",
            latitude: 34.0209,
            longitude: -6.8416,
            mediaItem: filmPhoto
        )
        context.insert(filmPhoto)
        context.insert(manual)
        try context.save()

        let stops = MiniMapStops.make([filmPhoto])
        XCTAssertEqual(stops.count, 1)
        XCTAssertEqual(stops[0].latitude, 34.0209, accuracy: 0.001)
        XCTAssertEqual(stops[0].longitude, -6.8416, accuracy: 0.001)
    }
}
