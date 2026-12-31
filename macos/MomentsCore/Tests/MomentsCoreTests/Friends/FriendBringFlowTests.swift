import Foundation
import XCTest
@testable import MomentsCore

/// It goes once, never after something changed, and she learns what became of it.
@MainActor
final class FriendBringFlowTests: FriendBringTestCase {
    // MARK: Changes meanwhile

    func testAChangeInTheLibrarySendsNothingAndKeepsWhatWasDecided() async throws {
        let model = try await open()
        let flow = try await start(model)
        flow.put("tree", .photo(there[1]))
        flow.toggle(word: "w-c")
        texts["house"] = "Our old house"
        await flow.add()
        XCTAssertEqual(flow.page, .choose)
        XCTAssertTrue(flow.hasChanged)
        XCTAssertEqual(cloud.sent.count, 0)
        XCTAssertEqual(line(flow, "house")?.text, "Our old house")
        XCTAssertEqual(row(flow, "tree")?.target, .photo(there[1]))
        XCTAssertEqual(line(flow, "c")?.isTicked, false)
        await flow.add()
        let said = try await said()
        XCTAssertEqual(Set(said.keys), ["Our old house", "That tree", "Only mine"])
    }

    func testOnlyPhotosAreCheckedAgainToo() async throws {
        texts = [:]
        let model = try await open()
        let flow = try await start(model)
        partners.insert("mine")
        await flow.add()
        XCTAssertEqual(cloud.sent.count, 0)
        XCTAssertEqual(flow.choice?.chosenPhotos ?? [], [])
    }

    func testAPhotoTakenOutMeanwhileLetsItsWordsWait() async throws {
        let model = try await open()
        let flow = try await start(model)
        flow.put("tree", .photo(there[1]))
        server.send(.init(sender: ben, deletes: [there[1].name]))
        await flow.add()
        XCTAssertEqual(flow.page, .choose)
        XCTAssertTrue(flow.hasChanged)
        XCTAssertEqual(cloud.sent.count, 0)
        XCTAssertEqual(line(flow, "tree")?.isTicked == true && row(flow, "tree")?.target != .new, false)
    }

    /// Two windows, or her other device.
    func testTheSameFromAnotherWindowDoesNotGoTwice() async throws {
        let model = try await open(), other = try await open()
        let flow = try await start(model), second = try await start(other)
        await flow.add()
        try await rest(model)
        await second.add()
        try await rest(other)
        XCTAssertEqual(cloud.sent.count, 1)
        XCTAssertEqual(second.page, .choose)
        XCTAssertTrue(second.hasChanged)
        XCTAssertEqual(second.choice?.chosenWords, [])
        XCTAssertEqual(photos, 4)
    }

    func testRemovedMeanwhileNothingGoes() async throws {
        let model = try await open()
        let flow = try await start(model)
        admit(try XCTUnwrap(FriendWriting.admitted().after(.remove, by: ben, writer: anna, starter: ben)), anna)
        await flow.add()
        try await rest(model)
        XCTAssertEqual(cloud.sent.count, 0)
        XCTAssertEqual(flow.page, .notAdded)
        XCTAssertFalse(flow.mayTryAgain)
    }

    func testAChapterThatClosedTakesThePageAlong() async throws {
        let model = try await open()
        let flow = try await start(model)
        server.stop()
        await flow.add()
        try await wait(until: "the chapter is gone") { model.isGone }
        model.close()
        XCTAssertNil(model.bringing)
        XCTAssertTrue(flow.isDone)
        XCTAssertEqual(cloud.sent.count, 0)
    }

    func testAnotherAccountMeanwhileGetsNothing() async throws {
        let model = try await open()
        let flow = try await start(model)
        cloud.me = ben
        await flow.add()
        XCTAssertEqual(cloud.sent.count, 0)
        XCTAssertNotNil(model.bringing)
    }

    // MARK: Rounds

    func testWhatDoesNotFitWaitsForAnotherYes() async throws {
        library.append(own("more", 41, "ffff0000ffff0000"))
        size = { _ in 20_000_000 }
        let model = try await open()
        let flow = try await start(model)
        XCTAssertEqual(flow.choice?.chosenPhotos, ["mine", "more"])
        await flow.add()
        XCTAssertEqual(flow.page, .confirm)
        XCTAssertEqual(flow.round?.photos, ["mine"])
        XCTAssertEqual(flow.left, 1)
        XCTAssertEqual(cloud.sent.count, 0, "The button had named more")
        await flow.add()
        XCTAssertEqual(flow.page, .choose)
        XCTAssertTrue(flow.hasLanded)
        XCTAssertEqual(cloud.sent.count, 1)
        XCTAssertEqual(flow.choice?.chosenPhotos, ["more"])
        XCTAssertEqual(flow.choice?.chosenWords, [])
        XCTAssertEqual(line(flow, "mine")?.state, .already)
        await flow.add()
        XCTAssertNil(model.bringing)
        XCTAssertEqual(photos, 5)
        XCTAssertEqual(words.count, 3)
    }

    /// A photo that went in from here is no other one of hers, however alike
    /// they are: nothing that is ticked drops out of the choice for it.
    func testAPhotoLikeTheOneThatWentStaysTicked() async throws {
        library.append(own("more", 41, hers))
        library.append(own("burst", 40, "ffff0000ffff0000"))
        texts["burst"] = "In the same second"
        size = { _ in 20_000_000 }
        let model = try await open()
        let flow = try await start(model)
        XCTAssertEqual(flow.choice?.chosenPhotos, ["mine", "more", "burst"])
        await flow.add()
        await flow.add()
        XCTAssertEqual(flow.page, .choose)
        XCTAssertFalse(flow.hasChanged)
        XCTAssertEqual(line(flow, "house")?.state, .already, "It is still known where that went")
        XCTAssertEqual(flow.choice?.chosenPhotos, ["more", "burst"])
        XCTAssertEqual(flow.choice?.chosenWords, ["w-burst"])
        for _ in 0 ..< 3 { await flow.add() }
        XCTAssertNil(model.bringing)
        XCTAssertEqual(photos, 6)
        XCTAssertEqual(words.count, 4)
    }

    /// She said that it isn't there, and now it is: that is settled.
    func testAPhotoPutToTheNewOnesGoesOnce() async throws {
        size = { _ in 20_000_000 }
        let model = try await open()
        let flow = try await start(model)
        flow.put("tree", .new)
        await flow.add()
        XCTAssertEqual(flow.round?.photos, ["tree"])
        await flow.add()
        XCTAssertEqual(flow.choice?.chosenPhotos, ["mine"])
        XCTAssertEqual(row(flow, "tree")?.mayGoAlong, false)
        flow.put("tree", .new)
        XCTAssertEqual(flow.choice?.chosenPhotos, ["mine"])
        await flow.add()
        XCTAssertNil(model.bringing)
        XCTAssertEqual(photos, 5)
    }

    /// Somebody took it out again, or it can't be read just now: whether it
    /// goes once more is hers to say.
    func testAPhotoThatWentAndIsNotSeenAnyMoreIsNotTicked() async throws {
        library.append(own("more", 41, "ffff0000ffff0000"))
        size = { _ in 20_000_000 }
        let model = try await open()
        let flow = try await start(model)
        await flow.add()
        await flow.add()
        XCTAssertEqual(flow.choice?.chosenPhotos, ["more"])
        let mine = try XCTUnwrap(server.contents.values.first { $0.record.type == "PreviewAsset" && $0.record.creator == anna }?.record.name)
        server.send(.init(sender: ben, deletes: [mine]))
        whileAsked = { self.whileAsked = {}; self.texts["c"] = "Changed" }
        await flow.add()
        XCTAssertTrue(flow.hasChanged)
        XCTAssertEqual(flow.page, .choose)
        XCTAssertEqual(flow.choice?.chosenPhotos, ["more"])
        XCTAssertEqual(line(flow, "mine")?.isTicked, false)
        await flow.add()
        XCTAssertNil(model.bringing)
        XCTAssertEqual(photos, 4)
    }

    /// The rest isn't ticked any more because of something else: she sees it.
    func testWhatIsNotTickedAnyMoreAfterARoundIsSaid() async throws {
        library.append(own("more", 41, "ffff0000ffff0000"))
        size = { _ in 20_000_000 }
        let model = try await open()
        let flow = try await start(model)
        await flow.add()
        whileAsked = {
            self.whileAsked = {}
            let same = FriendPhotoID.newGroup([self.time(41)], period: FriendRecordName.newRandom())
            self.server.send(.init(sender: self.ben, saves: same.map { .init(type: "PreviewAsset", name: $0.name, tag: nil, fields: [:]) }))
        }
        await flow.add()
        XCTAssertEqual(flow.choice?.chosenPhotos, [])
        XCTAssertTrue(model.bringing === flow, "It would look as if everything went")
        XCTAssertEqual(flow.page, .choose)
        XCTAssertTrue(flow.hasChanged)
    }

    func testAnotherChapterCanFollowARound() async throws {
        library.append(own("more", 41, "ffff0000ffff0000"))
        size = { _ in 20_000_000 }
        let model = try await open()
        let flow = try await start(model)
        await flow.add()
        await flow.add()
        XCTAssertTrue(flow.hasLanded)
        flow.chooseAnother()
        XCTAssertEqual(flow.page, .chapters)
        await flow.pick("other")
        XCTAssertEqual(flow.page, .nothing)
    }

    func testAPhotoWithoutWordsThatMayBeThereByNowIsShownAgain() async throws {
        texts = [:]
        let model = try await open()
        let flow = try await start(model)
        flow.toggle(photo: "tree")
        flow.toggle(photo: "mine")
        XCTAssertEqual(flow.choice?.chosenPhotos, ["tree"])
        let same = FriendPhotoID.newGroup([time(21)], period: FriendRecordName.newRandom())
        server.send(.init(sender: anna, saves: same.map { .init(type: "PreviewAsset", name: $0.name, tag: nil, fields: [:]) }))
        await flow.add()
        XCTAssertEqual(cloud.sent.count, 0)
        XCTAssertEqual(flow.page, .choose)
        XCTAssertTrue(flow.hasChanged)
    }

    func testAPhotoThatTurnsOutToBeSomebodyElsesIsNotTicked() async throws {
        let model = try await open()
        let flow = try await start(model)
        flow.put("tree", .new)
        XCTAssertEqual(flow.choice?.chosenPhotos, ["tree", "mine"])
        partners.insert("tree")
        await flow.add()
        XCTAssertEqual(cloud.sent.count, 0)
        XCTAssertEqual(flow.choice?.chosenPhotos, ["mine"])
        XCTAssertNotEqual(row(flow, "tree")?.target, .new)
    }

    func testAPhotoThatCannotBeLoadedStaysHereWithItsWords() async throws {
        size = { _ in nil }
        let model = try await open()
        let flow = try await start(model)
        await flow.add()
        XCTAssertEqual(flow.page, .confirm)
        XCTAssertEqual(flow.choice?.failed, ["mine"])
        XCTAssertEqual(flow.round, .init(photos: [], words: ["w-house", "w-c"], bytes: 0))
        flow.back()
        flow.toggle(word: "w-house")
        flow.toggle(word: "w-c")
        await flow.add()
        XCTAssertEqual(flow.page, .choose)
        XCTAssertNil(flow.round)
        XCTAssertEqual(cloud.sent.count, 0)
    }

    // MARK: What can go wrong

    func testCancelWhileGettingReadyKeepsTheChoice() async throws {
        let model = try await open()
        let flow = try await start(model)
        flow.toggle(word: "w-c")
        whilePreparing = { flow.cancel() }
        await flow.add()
        XCTAssertEqual(flow.page, .choose)
        XCTAssertFalse(flow.isCalledOff)
        XCTAssertEqual(line(flow, "c")?.isTicked, false)
        XCTAssertEqual(cloud.sent.count, 0)
        whilePreparing = {}
        await flow.add()
        XCTAssertNil(model.bringing)
        XCTAssertEqual(cloud.sent.count, 1)
    }

    func testCancelRightBeforeSendingSendsNothing() async throws {
        let model = try await open()
        let flow = try await start(model)
        whileAsked = { flow.cancel() }
        await flow.add()
        XCTAssertEqual(flow.page, .choose)
        XCTAssertEqual(cloud.sent.count, 0)
        XCTAssertEqual(try sender.notes(), [])
    }

    func testCancellingOnlyPhotosGoesBackToTheChoice() async throws {
        texts = [:]
        let model = try await open()
        let flow = try await start(model)
        whileAsked = {
            flow.cancel()
            self.isReadable = false
        }
        await flow.add()
        XCTAssertEqual(flow.page, .choose)
        XCTAssertFalse(flow.hasChanged)
        XCTAssertEqual(flow.choice?.chosenPhotos, ["mine"])
        XCTAssertEqual(cloud.sent.count, 0)
    }

    func testOfflineNothingWasSentAndItCanGoAgain() async throws {
        let model = try await open()
        let flow = try await start(model)
        whileAsked = { self.server.isReachable = false }
        await flow.add()
        XCTAssertEqual(flow.page, .notKnown, "It may have left the device")
        whileAsked = {}
        server.isReachable = true
        await flow.check()
        XCTAssertEqual(flow.page, .notAdded)
        XCTAssertTrue(flow.wasNever)
        try await rest(model)
        await flow.tryAgain()
        XCTAssertNil(model.bringing)
        XCTAssertEqual(words.count, 3)
        XCTAssertEqual(prepared.count, 1)
    }

    func testAFullICloudIsSaidAndTheChoiceStays() async throws {
        let model = try await open()
        let flow = try await start(model)
        cloud.answering = { _ in
            var answer = FriendAnswer(records: [:], whole: nil)
            for save in self.cloud.sent.last ?? [] { answer.records[save.name] = .refused(.storageFull) }
            return answer
        }
        cloud.deliveries = [.never]
        await flow.add()
        XCTAssertEqual(flow.page, .notAdded)
        XCTAssertEqual(flow.trouble, .storageFull)
        XCTAssertNil(model.writing?.photoNotice, "The open page says it")
        flow.cancel()
        XCTAssertNil(model.writing?.photoNotice)
    }

    func testWithoutAnAnswerItLooksAndNeverSendsTwice() async throws {
        let model = try await open()
        let flow = try await start(model)
        cloud.deliveries = [.answerLost]
        cloud.meanwhile = { self.server.isReachable = false }
        await flow.add()
        XCTAssertEqual(flow.page, .notKnown)
        XCTAssertFalse(flow.mayTryAgain)
        await flow.tryAgain()
        cloud.meanwhile = {}
        server.isReachable = true
        try await rest(model)
        await flow.check()
        XCTAssertNil(model.bringing)
        try await rest(model)
        XCTAssertEqual(words.count, 3)
        XCTAssertEqual(model.page?.photoCount, 4)
    }

    /// The chapter's own look settles it while the page still says that it
    /// isn't known.
    func testWhatTheChapterFoundOutIsNotCalledNotAdded() async throws {
        texts["mine"] = nil
        for delivery in [Server.Delivery.never, .answerLost] {
            let model = try await open()
            let flow = try await start(model)
            flow.toggle(photo: "mine")
            cloud.deliveries = [delivery]
            cloud.meanwhile = { self.server.isReachable = false }
            await flow.add()
            XCTAssertEqual(flow.page, .notKnown)
            cloud.meanwhile = {}
            server.isReachable = true
            try await rest(model)
            await model.writing?.check()
            XCTAssertEqual(try sender.notes(), [])
            await flow.check()
            if delivery == .never { XCTAssertEqual(flow.page, .notAdded) } else { XCTAssertTrue(flow.isDone) }
            model.close()
        }
    }

    func testCalledOffItSaysWhatBecameOfIt() async throws {
        let model = try await open()
        var flow = try await start(model)
        cloud.deliveries = [.never]
        cloud.meanwhile = { [flow] in if flow.page == .sending { flow.cancel() }; self.cloud.meanwhile = {} }
        await flow.add()
        XCTAssertEqual(flow.page, .choose, "None of it is there, and it can go again")
        flow.cancel()
        XCTAssertNil(model.writing?.photoNotice)

        flow = try await start(model)
        cloud.deliveries = [.answerLost]
        cloud.meanwhile = { [flow] in flow.cancel(); self.cloud.meanwhile = {} }
        await flow.add()
        XCTAssertNil(model.bringing, "It was there already")
        XCTAssertEqual(words.count, 3)
    }

    func testWhoeverLeavesInTheMiddleIsToldInTheChapterAlsoAboutWords() async throws {
        texts["mine"] = nil
        var model = try await open()
        let flow = try await start(model)
        flow.toggle(photo: "mine")
        cloud.deliveries = [.never]
        cloud.meanwhile = { [flow] in flow.cancel(); flow.cancel(); self.cloud.meanwhile = {} }
        await flow.add()
        XCTAssertNil(model.bringing)
        try await rest(model)
        XCTAssertEqual(model.writing?.photoNotice, .init(count: 0, texts: 2, state: .notAdded))
        model.close()
        restart()
        model = try await open()
        XCTAssertEqual(model.writing?.photoNotice, .init(count: 0, texts: 2, state: .notAdded))
        model.writing?.hidePhotoNotice()
        XCTAssertNil(model.writing?.photoNotice)
        XCTAssertEqual(model.writing?.mayAddPhotos, true)
    }

    // MARK: Interrupted

    func testAfterARestartItIsLookedAtAndNothingGoesByItself() async throws {
        for (delivery, notice) in [
            (Server.Delivery.never, FriendWritingModel.PhotoNotice(count: 1, texts: 3, state: .notAdded)), (.answerLost, nil)
        ] as [(Server.Delivery, FriendWritingModel.PhotoNotice?)] {
            var model = try await open()
            let flow = try await start(model)
            cloud.deliveries = [delivery]
            cloud.meanwhile = { self.server.isReachable = false }
            await flow.add()
            XCTAssertEqual(flow.page, .notKnown)
            cloud.meanwhile = {}
            model.close()
            let posts = cloud.sent.count
            restart()
            server.isReachable = true
            model = try await open()
            XCTAssertEqual(model.writing?.photoNotice, notice)
            XCTAssertEqual(cloud.sent.dropFirst(posts).joined().filter { $0.type != "Trip" }.count, 0)
            XCTAssertEqual(model.page?.photoCount, notice == nil ? 4 : 3)
            model.writing?.hidePhotoNotice()
            model.close()
        }
    }
}
