import Foundation
import XCTest
@testable import MomentsCore

/// What the AI is told, and what is taken out of its own code before it goes back.
final class DrawnFilmBriefTests: XCTestCase {
    func testOnlyWithdrawnWordsAreBlottedOut() {
        let told = ["我们第一次一起看雪", "热可可", "晚安"]
        XCTAssertEqual(DrawnFilmBrief.blot("a('第一次一起看雪'); b('热可可'); c('晚安')", told: told, now: ["热可可"]), "a('…'); b('热可可'); c('…')")
        XCTAssertEqual(DrawnFilmBrief.blot("const A = 1;", told: told, now: told), "const A = 1;")
    }

    /// The AI is told it may shorten what it quotes, and it breaks long lines in two.
    func testAShortPieceOfWithdrawnWordsIsBlottedOutToo() {
        let told = ["今天好冷啊，还是去看雪了", "明天见"], now = ["明天见"]
        XCTAssertEqual(DrawnFilmBrief.blot("say('好冷啊', 480, 90); say('还是去', 1); say('看雪了', 2);", told: told, now: now), "say('…', 480, 90); say('…', 1); say('…', 2);")
        XCTAssertEqual(DrawnFilmBrief.blot("say('明天见', 1); // 画猫", told: told, now: now), "say('明天见', 1); // 画猫")
    }

    /// The AI goes on with this code: a function called "…ise" would not run.
    func testAShortWordIsNotBlottedOutOfALongerOne() {
        XCTAssertEqual(DrawnFilmBrief.blot("noise(1); say('no', 2);", told: ["no"], now: []), "noise(1); say('…', 2);")
    }

    func testTheQuotedPiecesAreEnoughToBlotWith() {
        let told = ["今天好冷啊，还是去看雪了", "we went up the hill together", "晚安", "no", "没有用到的一句话"]
        let code = "say('好冷啊'); say('看雪了'); say('up the hill'); say('晚安'); noise(); // 画一座山"
        let quoted = DrawnFilmBrief.quoted(told, in: code)
        XCTAssertEqual(quoted, ["好冷啊", "看雪了", "up the hill", "晚安"])
        for gone in told.indices {
            let now = told.enumerated().filter { $0.offset != gone }.map(\.element)
            XCTAssertEqual(DrawnFilmBrief.blot(code, told: quoted, now: now), DrawnFilmBrief.blot(code, told: told, now: now))
        }
        XCTAssertEqual(DrawnFilmBrief.blot(code, told: quoted, now: []), "say('…'); say('…'); say('…'); say('…'); noise(); // 画一座山")
    }

    /// The page puts on outline, paper and the slight shake; a film moves and rests.
    func testTheRulesLeaveOutlineAndPaperToThePage() {
        let rules = DrawnFilmBrief.rules(photoWay: 0)
        XCTAssertTrue(rules.contains("有动有停") && rules.contains("都由播放的程序加在每个形状上"))
        XCTAssertFalse(rules.contains("不要让人站着不动") || rules.contains("镜头也在动"))
        XCTAssertFalse(rules.contains("{照片办法}"))
    }

    /// What real AIs got wrong when they were asked for whole films: a transparency
    /// called like a function, sentences pushed off the left side, a scarf nobody wore.
    func testTheRulesSayWhatTheTrialFilmsGotWrong() {
        let rules = DrawnFilmBrief.rules(photoWay: 0)
        XCTAssertTrue(rules.contains("globalAlpha 是一个数，不是函数"))
        XCTAssertTrue(rules.contains("x 是一行字的正中间，不是左边"))
        XCTAssertTrue(rules.contains("照片里没有的，把从「可去掉」到「去到这里」的那几行删掉"))
        XCTAssertTrue(rules.contains("不要让两个人从头到尾站在同一个位置"))
    }

    /// The look the owner chose: people keep their shape and stop where they arrive.
    func testTheRulesAskForPeopleWhoMoveLikePeople() {
        let rules = DrawnFilmBrief.rules(photoWay: 0)
        XCTAssertTrue(rules.contains("不冲过头，不弹回来") && rules.contains("约占身高 36%"))
        XCTAssertTrue(rules.contains("function person(x, y, s, w, p) {"), "the figure goes with them")
        XCTAssertFalse(rules.contains("pop(") || rules.contains("落地再压扁"))
    }

    func testTheWayPhotosComeInChangesFromFilmToFilm() {
        var films: [DrawnFilmShelf.Making] = []
        for index in DrawnFilmLook.photoWays.indices {
            var film = DrawnFilmShelf.Making(chapterID: "trip-\(index)", filmID: UUID(), startedAt: Date(timeIntervalSince1970: Double(index)), photoIDs: [:], model: "m")
            film.photoWay = DrawnFilmBrief.photoWay(after: films)
            films.append(film)
        }
        XCTAssertEqual(Set(films.compactMap(\.photoWay)).count, DrawnFilmLook.photoWays.count)
        XCTAssertEqual(DrawnFilmBrief.photoWay(after: films), films[0].photoWay, "then from the first again")
        XCTAssertFalse(DrawnFilmBrief.rules(photoWay: 0).contains("{照片办法}"))
    }

    /// A film kept from before there were ways, or from when the list was longer.
    func testAWayThatIsNotInTheListFallsBackToTheFirst() {
        XCTAssertEqual(DrawnFilmBrief.rules(photoWay: 99), DrawnFilmBrief.rules(photoWay: 0))
        XCTAssertEqual(DrawnFilmBrief.rules(photoWay: -1), DrawnFilmBrief.rules(photoWay: 0))
        let films = [nil, 99].map { way in
            var film = DrawnFilmShelf.Making(chapterID: "trip", filmID: UUID(), startedAt: Date(timeIntervalSince1970: 0), photoIDs: [:], model: "m")
            film.photoWay = way
            return film
        }
        XCTAssertEqual(DrawnFilmBrief.photoWay(after: films), 0)
        XCTAssertTrue(DrawnFilmBrief.chapter("{照片办法}").contains("{照片办法}"), "their own words stay as they are")
    }

    /// Given back as its own words, the film reads the same.
    func testAFilmGivenBackReadsAsItWas() throws {
        let folder = DrawnFilmFolder(url: FileManager.default.temporaryDirectory.appendingPathComponent("brief-\(UUID().uuidString)", isDirectory: true))
        defer { try? FileManager.default.removeItem(at: folder.url) }
        var film = DrawnFilm(title: "Snow \"at\" last")
        try folder.save(film)
        film = try folder.putCast("function cat() {}\n", in: film)
        film = try folder.append("cat();\n", title: "One", start: 0, end: 2.5, to: film)
        var reader = DrawnFilmReader()
        let parts = try reader.take(DrawnFilmBrief.film(film, in: folder)) + reader.finish()
        XCTAssertEqual(parts.count, 3)
        guard case .film(let title, _) = parts[0] else { return XCTFail("no title") }
        XCTAssertEqual(title, "Snow \"at\" last")
        XCTAssertEqual(parts[1], .cast("function cat() {}\n\n"), "a blank line more changes nothing")
        XCTAssertEqual(parts[2], .shot(title: "One", start: 0, end: 2.5, code: "cat();\n"))
    }
}
