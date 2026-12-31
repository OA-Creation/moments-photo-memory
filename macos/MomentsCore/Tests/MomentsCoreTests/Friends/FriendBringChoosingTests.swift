import Foundation
import XCTest
@testable import MomentsCore

/// What Anna is offered, and that only what she saw and left ticked goes.
@MainActor
final class FriendBringChoosingTests: FriendBringTestCase {
    // MARK: Which chapter

    func testTheListSaysWhatIsAlikeAndNothingIsSent() async throws {
        let model = try await open()
        model.startBringing(tools)
        let flow = try XCTUnwrap(model.bringing)
        XCTAssertEqual(flow.page, .chapters)
        try await wait(until: "the chapters are listed") { flow.hasListed }
        XCTAssertEqual(flow.chapters.map(\.id), ["c", "other"])
        try await wait(until: "both are compared") { flow.same.count == 2 }
        XCTAssertEqual(flow.same, ["c": 1, "other": 0], "Only what is certain counts")
        XCTAssertEqual(model.writing?.mayAddPhotos, false, "Never two of them")
        await flow.pick("other")
        XCTAssertEqual(flow.page, .nothing)
        flow.chooseAnother()
        XCTAssertEqual(flow.page, .chapters)
        await flow.pick("c")
        XCTAssertEqual(flow.page, .choose)
        flow.cancel()
        XCTAssertNil(model.bringing)
        XCTAssertEqual(cloud.sent.count, 0)
    }

    func testWithoutAChapterOfTheirOwnTheListIsEmpty() async throws {
        hasChapter = false
        let model = try await open()
        model.startBringing(tools)
        XCTAssertEqual(model.bringing?.page, .chapters)
        XCTAssertEqual(model.bringing?.hasListed, false)
        try await wait(until: "the library was read") { model.bringing?.hasListed == true }
        XCTAssertEqual(model.bringing?.chapters, [])
    }

    func testNothingIsOfferedBeforeTheyAnswered() async throws {
        (mustAsk, history) = (true, .no)
        let model = try await open()
        let flow = try await start(model)
        XCTAssertEqual(flow.page, .asking)
        XCTAssertEqual(flow.doubt, .otherAccount)
        await flow.pick("c")
        XCTAssertNil(flow.choice)
        flow.answer(allMine: false)
        try await wait(until: "the chapters are listed") { flow.hasListed }
        await flow.pick("c")
        XCTAssertEqual(flow.choice?.rows.map(\.id), ["tree", "mine"], "No words, only photos to tick")
        XCTAssertEqual(flow.choice?.isEmpty, true, "Whose photos these are isn't known either")
    }

    func testAnUnreadLibraryOffersNothing() async throws {
        isReadable = false
        let model = try await open()
        let flow = try await start(model)
        XCTAssertEqual(flow.page, .unread)
        isReadable = true
        await flow.read()
        XCTAssertEqual(flow.page, .choose)
    }

    func testOfflineItSaysSoAndCanBeReadAgain() async throws {
        let model = try await open()
        server.isReachable = false
        let flow = try await start(model)
        XCTAssertEqual(flow.page, .unread)
        XCTAssertEqual(flow.trouble, .wait(seconds: 0))
        server.isReachable = true
        await flow.read()
        XCTAssertEqual(flow.page, .choose)
    }

    // MARK: Choosing

    func testOnlyWhatIsCertainIsFilledIn() async throws {
        let model = try await open()
        let flow = try await start(model)
        XCTAssertEqual(row(flow, "house")?.target, .photo(there[0]))
        XCTAssertEqual(row(flow, "tree")?.target, nil)
        XCTAssertEqual(row(flow, "tree")?.candidates, [there[1]])
        XCTAssertEqual(row(flow, "mine")?.target, .new)
        XCTAssertEqual(row(flow, "bens")?.target, nil)
        XCTAssertEqual(row(flow, "bens")?.mayGoAlong, false)
        XCTAssertEqual(flow.choice?.chosenPhotos, ["mine"])
        XCTAssertEqual(flow.choice?.chosenWords, ["w-house", "w-mine", "w-c"])
        flow.toggle(word: "w-tree")
        XCTAssertEqual(line(flow, "tree")?.isTicked, false, "First which photo it is")
        flow.put("bens", .new)
        XCTAssertNil(row(flow, "bens")?.target, "Somebody else's photo never goes along")
    }

    func testWhatThePersonDecidedIsWhatArrives() async throws {
        let model = try await open()
        let flow = try await start(model)
        flow.put("house", .photo(there[2]))
        flow.put("tree", .photo(there[1]))
        flow.put("bens", .chapter)
        flow.toggle(word: "w-c")
        XCTAssertEqual(flow.choice?.chosenWords, ["w-house", "w-tree", "w-mine", "w-bens"])
        XCTAssertEqual(cloud.sent.count, 0)
        await flow.add()
        XCTAssertNil(model.bringing)
        XCTAssertTrue(flow.isDone)
        try await rest(model)
        let now = try await reading()
        let mine = try XCTUnwrap(now.photos.first { $0.writer == anna }?.id)
        XCTAssertEqual(mine.time, time(40))
        let said = try await said()
        XCTAssertEqual(said, ["Our house": .photo(there[2]), "That tree": .photo(there[1]), "Only mine": .photo(mine), "His photo": .chapter])
        XCTAssertEqual(photos, 4, "Only her own photo went along")
        XCTAssertEqual(cloud.sent.count, 1)
        XCTAssertEqual(model.arrived, mine)
        XCTAssertEqual(try sender.notes(), [])
        XCTAssertNil(model.writing?.photoNotice)
        XCTAssertEqual(model.page?.photoCount, 4)
    }

    func testAPhotoTakenOutOfTheChoiceKeepsItsWordsHere() async throws {
        let model = try await open()
        let flow = try await start(model)
        flow.toggle(photo: "mine")
        XCTAssertEqual(flow.choice?.chosenWords, ["w-house", "w-c"])
        flow.toggle(word: "w-mine")
        XCTAssertEqual(line(flow, "mine")?.isTicked, false)
        flow.toggle(photo: "mine")
        XCTAssertEqual(line(flow, "mine")?.isTicked, true)
        flow.toggle(word: "w-mine")
        flow.toggle(word: "w-house")
        flow.toggle(word: "w-c")
        XCTAssertEqual(flow.choice?.chosenPhotos, ["mine"])
        XCTAssertEqual(flow.choice?.chosenWords, [])
        await flow.add()
        try await rest(model)
        let said = try await said()
        XCTAssertEqual(said, [:])
        XCTAssertEqual(photos, 4)
    }

    func testAWrongMatchOfOnesOwnPhotoCanGoAlongInstead() async throws {
        let model = try await open()
        let flow = try await start(model)
        flow.put("house", .new)
        XCTAssertEqual(flow.choice?.chosenPhotos, ["house", "mine"])
        XCTAssertEqual(line(flow, "house")?.isTicked, true)
        await flow.add()
        try await rest(model)
        XCTAssertEqual(photos, 5)
    }

    /// The same photo twice in her library, with the same words.
    func testTheSameWordsGoOnceToOnePlace() async throws {
        texts["tree"] = "Our house"
        let model = try await open()
        let flow = try await start(model)
        flow.put("tree", .photo(there[0]))
        XCTAssertEqual(flow.choice?.chosenWords.intersection(["w-house", "w-tree"]).count, 1)
        flow.toggle(word: "w-tree")
        XCTAssertEqual(line(flow, "tree")?.isTicked, true)
        XCTAssertEqual(line(flow, "house")?.isTicked, false)
        flow.toggle(word: "w-house")
        XCTAssertEqual(line(flow, "tree")?.isTicked, false)
        await flow.add()
        XCTAssertNil(model.bringing)
        XCTAssertEqual(words.count { $0 == "Our house" }, 1)
    }

    func testWhatIsThereAlreadyCannotGoAgain() async throws {
        let model = try await open()
        await (try await start(model)).add()
        try await rest(model)
        let flow = try await start(model)
        XCTAssertEqual(flow.page, .choose)
        XCTAssertEqual(line(flow, "house")?.state, .already)
        XCTAssertEqual(line(flow, "c")?.state, .already)
        flow.toggle(word: "w-house")
        XCTAssertEqual(line(flow, "house")?.isTicked, false)
        // Nobody could look at her photo there, so it isn't called another.
        XCTAssertEqual(flow.choice?.chosenPhotos, [])
        XCTAssertEqual(flow.choice?.isEmpty, true)
        XCTAssertFalse(flow.mayAdd)
    }

    func testWordsThatMayBeThereWaitForThePersonsAnswer() async throws {
        let model = try await open()
        let first = try await start(model)
        for id in ["mine"] { first.toggle(photo: id) }
        first.put("house", .photo(there[2]))
        await first.add()
        try await rest(model)
        let flow = try await start(model)
        XCTAssertEqual(row(flow, "house")?.target, .photo(there[0]))
        XCTAssertEqual(line(flow, "house")?.state, .free, "The photos were compared, and that is another one")
        flow.put("tree", .chapter)
        texts["tree"] = "Our house"
        await flow.add()
        XCTAssertTrue(flow.hasChanged)
        XCTAssertEqual(line(flow, "tree")?.state, .maybe)
        XCTAssertEqual(line(flow, "tree")?.isTicked, false)
        flow.toggle(word: "w-tree")
        XCTAssertEqual(line(flow, "tree")?.isTicked, false)
        flow.toggle(word: "w-tree", isNotThere: true)
        XCTAssertEqual(line(flow, "tree")?.isTicked, true)
        await flow.add()
        XCTAssertNil(model.bringing)
        XCTAssertEqual(words.count { $0 == "Our house" }, 3)
    }

    func testWhatNobodyCouldCompareIsAskedAbout() async throws {
        canSee = false
        let model = try await open()
        let flow = try await start(model)
        XCTAssertEqual(flow.choice?.rows.map(\.target), [nil, nil, nil, nil])
        XCTAssertEqual(flow.choice?.chosenWords, ["w-c"])
        flow.toggle(photo: "mine")
        XCTAssertEqual(flow.choice?.chosenPhotos, [])
        flow.put("mine", .new)
        XCTAssertEqual(flow.choice?.chosenPhotos, ["mine"])
        XCTAssertEqual(line(flow, "mine")?.isTicked, true)
    }

    /// Without words there is only the photo, and whether it is there is what
    /// the tick answers.
    func testAPhotoWithoutWordsThatMayBeThereIsNotTicked() async throws {
        texts["tree"] = nil
        let model = try await open()
        let flow = try await start(model)
        XCTAssertEqual(row(flow, "tree")?.isUnsure, true)
        XCTAssertEqual(row(flow, "tree")?.isTicked, false)
        flow.toggle(photo: "tree")
        XCTAssertEqual(flow.choice?.chosenPhotos, ["tree", "mine"])
    }

    func testAVideoNeverGoesAndItsWordsOnlyWhereThePersonPutsThem() async throws {
        (videos, library) = (["mine", "film"], library + [own("film", 55, nil)])
        let model = try await open()
        let flow = try await start(model)
        XCTAssertEqual(row(flow, "mine")?.target, nil)
        XCTAssertNil(row(flow, "film"))
        flow.put("mine", .new)
        XCTAssertNil(row(flow, "mine")?.target)
        flow.put("mine", .chapter)
        await flow.add()
        try await rest(model)
        let said = try await said()
        XCTAssertEqual(said["Only mine"], .chapter)
        XCTAssertEqual(photos, 3)
        XCTAssertEqual(prepared, [])
    }
}
