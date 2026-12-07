import Foundation
import XCTest
@testable import MomentsCore

/// What a chapter package holds, and what it never holds.
final class FilmPackageTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!

    private func photo(_ id: String, day: Int = 1, memories: Int = 0, comments: Int = 0, favorite: Bool = false, people: [String] = []) -> FilmPackage.Photo {
        FilmPackage.Photo(sourceID: id, day: day, takenAt: Date(timeIntervalSince1970: 1_775_000_000), place: "码头", favorite: favorite,
                          people: people, memoryCount: memories, commentCount: comments)
    }

    private func input(photos: [FilmPackage.Photo], memories: [FilmPackage.Memory] = [], route: [FilmPackage.RoutePoint] = []) -> FilmPackage.Input {
        FilmPackage.Input(
            title: "雨城三日", kind: "trip",
            startDate: Date(timeIntervalSince1970: 1_775_000_000), endDate: Date(timeIntervalSince1970: 1_775_172_800),
            people: [.init(key: "我", role: .me, label: "A"), .init(key: "恋人", role: .partner, label: "B")],
            days: [.init(day: 1, date: Date(timeIntervalSince1970: 1_775_000_000), places: ["码头", "老街面馆"])],
            route: route, photos: photos, memories: memories, fictional: true
        )
    }

    private func chapter(_ plan: FilmPackage.Plan) throws -> FilmJSON {
        try FilmJSON.decode(plan.chapterJSON)
    }

    func testPhotosAreKnownOnlyByAnOpaqueNumber() throws {
        let secret = "4F2C9A1E-SECRET-PHOTOS-ID/L0/001"
        let plan = try FilmPackage.plan(input(photos: [photo(secret, people: ["我", "陌生人"]), photo("second")],
                                              memories: [.init(scope: .photo(secret), by: "我", text: " 五分钟就到 ", comments: [.init(by: "恋人", text: "从来不是五分钟")])]),
                                        timeZone: utc)
        let text = String(decoding: plan.chapterJSON, as: UTF8.self)
        XCTAssertFalse(text.contains(secret))
        XCTAssertEqual(plan.packageIDs[secret], "p001")
        let json = try chapter(plan)
        XCTAssertEqual(json["format"]?.string, FilmPackage.format)
        let first = try XCTUnwrap(json["photos"]?.array?.first)
        XCTAssertEqual(first["id"]?.string, "p001")
        XCTAssertEqual(first["thumb"]?.string, "photos/thumb/p001.jpg")
        XCTAssertEqual(first["people"]?.array, [.string("我")], "only the people the package names")
        XCTAssertEqual(first["takenAt"]?.string, "2026-03-31T23:33:20Z")
        let memory = try XCTUnwrap(json["memories"]?.array?.first)
        XCTAssertEqual(memory["photo"]?.string, "p001")
        XCTAssertEqual(memory["text"]?.string, "五分钟就到")
        XCTAssertEqual(memory["comments"]?.array?.first?["by"]?.string, "恋人")
        XCTAssertEqual(memory["comments"]?.array?.first?["id"]?.string, "m1c1")
        XCTAssertEqual(json["people"]?["恋人"]?["label"]?.string, "B")
    }

    func testAMemoryOfAPhotoNotInThePackageIsLeftOut() throws {
        let plan = try FilmPackage.plan(input(photos: [photo("a")], memories: [
            .init(scope: .photo("elsewhere"), by: "我", text: "不在这个篇章"),
            .init(scope: .day(1), by: "恋人", text: "第一天"),
            .init(scope: .chapter, by: "我", text: "整趟"),
            .init(scope: .chapter, by: "我", text: "   "),
        ]), timeZone: utc)
        let memories = try XCTUnwrap(chapter(plan)["memories"]?.array)
        XCTAssertEqual(memories.compactMap { $0["text"]?.string }, ["第一天", "整趟"])
        XCTAssertEqual(memories.first?["day"]?.int, 1)
        XCTAssertEqual(memories.last?["photo"], .null)
    }

    func testTheRouteIsRoundedToAboutAKilometreAndPrivatePlacesStayHome() {
        let route = FilmPackage.route([
            .init(place: "家", latitude: 29.861234, longitude: 121.551234, isPrivate: true),
            .init(place: "码头", latitude: 29.861234, longitude: 121.551234, isPrivate: false),
            .init(place: "码头", latitude: 29.8634, longitude: 121.5523, isPrivate: false),
            .init(place: "老街面馆", latitude: 29.8749, longitude: 121.5651, isPrivate: false),
        ])
        XCTAssertEqual(route.map(\.place), ["码头", "老街面馆"])
        XCTAssertEqual(route.first?.latitude, 29.86)
        XCTAssertEqual(route.first?.longitude, 121.55)
        XCTAssertEqual(route.last?.latitude, 29.87)
        XCTAssertEqual(route.last?.longitude, 121.57)
    }

    func testEveryPhotoGetsAClearCopyInASmallChapter() {
        let photos = (1...12).map { photo("x\($0)") }
        XCTAssertEqual(FilmPackage.clearCopies(photos), photos.map(\.sourceID))
    }

    func testClearCopiesGoFirstToWhatWasWrittenAboutThenSpreadOverTheChapter() {
        var photos = (1...300).map { photo(String(format: "x%03d", $0), day: 1 + ($0 - 1) / 100) }
        photos[250].memoryCount = 1
        photos[10].favorite = true
        photos[120].commentCount = 2
        photos[120].memoryCount = 1
        let picked = FilmPackage.clearCopies(photos)
        XCTAssertEqual(picked.count, FilmPackage.clearCopyLimit)
        XCTAssertTrue(picked.contains("x251"))
        XCTAssertTrue(picked.contains("x011"))
        XCTAssertTrue(picked.contains("x121"))
        XCTAssertEqual(picked, picked.sorted(), "in package order")
        let days = Set(photos.filter { picked.contains($0.sourceID) }.map(\.day))
        XCTAssertEqual(days, [1, 2, 3], "every day gets some")
    }

    func testThePlanMarksOnlyTheChosenPhotosAsLarge() throws {
        let photos = (1...80).map { photo("x\($0)") }
        let plan = try FilmPackage.plan(input(photos: photos), timeZone: utc)
        let entries = try XCTUnwrap(chapter(plan)["photos"]?.array)
        XCTAssertEqual(entries.filter { $0["large"] != .null }.count, FilmPackage.clearCopyLimit)
        XCTAssertEqual(plan.clearCopies.count, FilmPackage.clearCopyLimit)
    }

    func testTheZipHoldsTheChapterThePicturesAndAnApprovedScript() throws {
        let plan = try FilmPackage.plan(input(photos: [photo("a"), photo("b")]), timeZone: utc)
        let zip = try FilmPackage.zip(plan: plan, thumbnails: ["a": Data([1, 2, 3]), "b": Data([4])], clear: ["a": Data([9, 9])],
                                      extra: ["script.json": Data("{}".utf8)])
        let reader = try XCTUnwrap(FilmZipReader(zip))
        XCTAssertEqual(reader.entries.map(\.name), ["chapter.json", "script.json", "photos/thumb/p001.jpg", "photos/large/p001.jpg", "photos/thumb/p002.jpg"])
        XCTAssertEqual(reader.contents(of: "photos/thumb/p001.jpg"), Data([1, 2, 3]))
        XCTAssertEqual(reader.contents(of: "chapter.json"), plan.chapterJSON)
    }

    func testZipChecksumsMatchTheStandard() {
        XCTAssertEqual(FilmZipWriter.crc32(Data("123456789".utf8)), 0xCBF4_3926)
    }

    func testZipRefusesNamesThatCouldEscapeAFolder() {
        var writer = FilmZipWriter()
        XCTAssertThrowsError(try writer.add("../x", Data()))
        XCTAssertThrowsError(try writer.add("/abs", Data()))
        XCTAssertNoThrow(try writer.add("ok/名字.json", Data()))
        XCTAssertThrowsError(try writer.add("ok/名字.json", Data()))
    }
}
