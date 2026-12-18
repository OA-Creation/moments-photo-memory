import Foundation
import MomentsCore
import XCTest
@testable import Moments

/// What the Mac notifications for the other person's words say (issue #28).
@MainActor
final class PartnerNotifierTests: XCTestCase {
    func testEachKindHasItsOwnTitleAndTheWordsAsBody() {
        let memory = PartnerNotifier.content(
            for: .single(SyncArrival(kind: .memory, recordID: "mem", memoryID: "mem", text: "Synthetic words")),
            partner: "Sam"
        )
        XCTAssertEqual(memory, PartnerNotifier.Content(title: "Sam wrote a memory", body: "Synthetic words", memoryID: "mem"))
        let comment = PartnerNotifier.content(
            for: .single(SyncArrival(kind: .comment, recordID: "c", memoryID: "mem", text: "Nice")),
            partner: "Sam"
        )
        XCTAssertEqual(comment.title, "Sam replied to your memory")
        let reply = PartnerNotifier.content(
            for: .single(SyncArrival(kind: .reply, recordID: "r", memoryID: "mem", text: "Yes")),
            partner: "Sam"
        )
        XCTAssertEqual(reply.title, "Sam replied to you")
        XCTAssertEqual(reply.memoryID, "mem")
    }

    func testManyAtOnceIsOneSummary() {
        let summary = PartnerNotifier.content(for: .summary(count: 7), partner: "Sam")
        XCTAssertEqual(summary.title, "Sam wrote 7 memories and replies")
        XCTAssertEqual(summary.body, "Open Moments to see them.")
        XCTAssertNil(summary.memoryID)
    }

    func testLongWordsAreCutToOneLine() {
        let long = String(repeating: "word ", count: 60) + "\nsecond line"
        let body = PartnerNotifier.shortened(long)
        XCTAssertLessThanOrEqual(body.count, PartnerNotifier.bodyLimit)
        XCTAssertTrue(body.hasSuffix("…"))
        XCTAssertFalse(body.contains("\n"))
        XCTAssertEqual(PartnerNotifier.shortened("one\ntwo"), "one two")
    }

    func testHerNewMemoryComesInLikeInkButABatchDoesNot() {
        let memoryID: String = "ink-\(UUID().uuidString)"
        let commentID: String = "ink-\(UUID().uuidString)"
        PartnerNotifier.armInk(for: [
            .single(SyncArrival(kind: .memory, recordID: memoryID, memoryID: memoryID, text: "Synthetic words")),
            .single(SyncArrival(kind: .comment, recordID: "c", memoryID: commentID, text: "Nice")),
            .summary(count: 7),
        ])
        XCTAssertTrue(InkReveal.consume(InkReveal.memoryKey(memoryID)))
        XCTAssertFalse(InkReveal.isArmed(InkReveal.memoryKey(commentID)), "A comment is not her memory")
    }

    func testDailyMomentAndReplyNoticesCarryDailyMomentIDAndCircleContext() {
        let couplePhoto = PartnerNotifier.content(
            for: .single(SyncArrival(
                kind: .dailyMoment, recordID: "dm-1", memoryID: nil,
                text: "Sunset walk", dailyMomentID: "dm-1", authorName: "Lina", circleName: nil
            )),
            partner: "Sam"
        )
        XCTAssertEqual(couplePhoto.title, "Lina shared a photo")
        XCTAssertEqual(couplePhoto.body, "Sunset walk")
        XCTAssertNil(couplePhoto.memoryID)
        XCTAssertEqual(couplePhoto.dailyMomentID, "dm-1")

        let circlePhotoOnly = PartnerNotifier.content(
            for: .single(SyncArrival(
                kind: .dailyMoment, recordID: "dm-2", memoryID: nil,
                text: "", dailyMomentID: "dm-2", authorName: "Ajie", circleName: "Good Friends"
            )),
            partner: "Sam"
        )
        XCTAssertEqual(circlePhotoOnly.title, "Ajie (Good Friends) shared a photo")
        XCTAssertEqual(circlePhotoOnly.body, "Open Moments to see it.")
        XCTAssertEqual(circlePhotoOnly.dailyMomentID, "dm-2")

        let circleReply = PartnerNotifier.content(
            for: .single(SyncArrival(
                kind: .dailyReply, recordID: "dr-1", memoryID: nil,
                text: "Love this!", dailyMomentID: "dm-2", authorName: "Mia", circleName: "Good Friends"
            )),
            partner: "Sam"
        )
        XCTAssertEqual(circleReply.title, "Mia (Good Friends) replied in Daily")
        XCTAssertEqual(circleReply.body, "Love this!")
        XCTAssertEqual(circleReply.dailyMomentID, "dm-2")

        // Defense-in-depth: a sealed arrival on the daily path never leaks text either.
        let sealedDaily = SyncArrival(
            kind: .dailyMoment, recordID: "dm-sealed", memoryID: nil,
            text: "Secret daily words", isSealed: true, dailyMomentID: "dm-sealed", authorName: "Lina"
        )
        XCTAssertEqual(sealedDaily.text, "")
        let sealedDailyOff = PartnerNotifier.content(for: .single(sealedDaily), partner: "Sam", coupleRitualsEnabled: false)
        XCTAssertEqual(sealedDailyOff.body, "")
        let sealedDailyOn = PartnerNotifier.content(for: .single(sealedDaily), partner: "Sam", coupleRitualsEnabled: true)
        XCTAssertFalse(sealedDailyOn.body.contains("Secret"))
    }

    func testDailySummaryAttributesDailyNotPartnerRoutesToDailyFeedAndUsesDeterministicRequestIDs() throws {
        let dailySummary = PartnerNotifier.content(for: .dailySummary(count: 5), partner: "Sam")
        XCTAssertEqual(dailySummary.title, "5 new daily shares")
        XCTAssertFalse(dailySummary.title.contains("Sam"))
        XCTAssertEqual(dailySummary.body, "Open Moments to see them.")
        XCTAssertNil(dailySummary.memoryID)
        XCTAssertNil(dailySummary.dailyMomentID)
        XCTAssertTrue(dailySummary.isDailySummary)
        XCTAssertTrue(dailySummary.opensDailyFeed)

        let payload = PartnerNotifier.notificationPayload(for: dailySummary)
        XCTAssertEqual(payload.threadIdentifier, "moments.daily")
        XCTAssertEqual(PageLink(notification: payload.userInfo), .daily(nil))

        let singleArrival = SyncArrival(kind: .dailyMoment, recordID: "dm-9", memoryID: nil, text: "Hi", dailyMomentID: "dm-9")
        XCTAssertEqual(PartnerNotifier.requestIdentifier(for: .single(singleArrival)), "moments.arrival.dailyMoment.dm-9")
        XCTAssertEqual(PartnerNotifier.requestIdentifier(for: .summary(count: 4)), "moments.summary.partner")
        XCTAssertEqual(PartnerNotifier.requestIdentifier(for: .dailySummary(count: 5)), "moments.summary.daily")
    }

    func testCircleAndDailySummaryTitlesResolveInCompiledBundleLocales() throws {
        let appBundle = Bundle.main
        let zhPath = try XCTUnwrap(appBundle.path(forResource: "zh-Hans", ofType: "lproj"))
        let dePath = try XCTUnwrap(appBundle.path(forResource: "de", ofType: "lproj"))
        let zhBundle = try XCTUnwrap(Bundle(path: zhPath))
        let deBundle = try XCTUnwrap(Bundle(path: dePath))

        let sender = "Ajie"
        let circle = "Good Friends"
        XCTAssertNotEqual(zhBundle.localizedString(forKey: "%@ (%@) shared a photo", value: "<MISSING>", table: "Recent"), "<MISSING>")
        XCTAssertNotEqual(deBundle.localizedString(forKey: "%@ (%@) shared a photo", value: "<MISSING>", table: "Recent"), "<MISSING>")
        XCTAssertNotEqual(zhBundle.localizedString(forKey: "%@ (%@) replied in Daily", value: "<MISSING>", table: "Recent"), "<MISSING>")
        XCTAssertNotEqual(deBundle.localizedString(forKey: "%@ (%@) replied in Daily", value: "<MISSING>", table: "Recent"), "<MISSING>")
        let zhPhoto = String(localized: "\(sender) (\(circle)) shared a photo", table: "Recent", bundle: zhBundle)
        let dePhoto = String(localized: "\(sender) (\(circle)) shared a photo", table: "Recent", bundle: deBundle)
        XCTAssertEqual(zhPhoto, "Ajie（Good Friends）分享了一张照片")
        XCTAssertEqual(dePhoto, "Ajie (Good Friends) hat ein Foto geteilt")

        let zhReply = String(localized: "\(sender) (\(circle)) replied in Daily", table: "Recent", bundle: zhBundle)
        let deReply = String(localized: "\(sender) (\(circle)) replied in Daily", table: "Recent", bundle: deBundle)
        XCTAssertEqual(zhReply, "Ajie（Good Friends）在日常里留了言")
        XCTAssertEqual(deReply, "Ajie (Good Friends) hat im Alltag geantwortet")

        let count = 5
        let zhSummary = String(localized: "\(count) new daily shares", table: "Recent", bundle: zhBundle)
        let deSummary = String(localized: "\(count) new daily shares", table: "Recent", bundle: deBundle)
        XCTAssertEqual(zhSummary, "5 条新日常分享")
        XCTAssertEqual(deSummary, "5 neue Alltagsfotos")

        XCTAssertEqual(String(localized: "New photo in \(circle)", table: "Recent", bundle: zhBundle), "Good Friends有新照片")
        XCTAssertEqual(String(localized: "New reply in \(circle)", table: "Recent", bundle: deBundle), "Neue Antwort in Good Friends")
    }

    func testMissingNameFriendCircleArrivalNeverAttributesToPartner() {
        let missingFriendPhoto = PartnerNotifier.content(
            for: .single(SyncArrival(
                kind: .dailyMoment, recordID: "dm-anon", memoryID: nil,
                text: "Sunny bench", dailyMomentID: "dm-anon", authorName: nil, circleName: "Good Friends", isCircle: true
            )),
            partner: "Sam"
        )
        XCTAssertEqual(missingFriendPhoto.title, "New photo in Good Friends")
        XCTAssertFalse(missingFriendPhoto.title.contains("Sam"))

        let missingFriendNoCircleName = PartnerNotifier.content(
            for: .single(SyncArrival(
                kind: .dailyReply, recordID: "dr-anon", memoryID: nil,
                text: "Haha", dailyMomentID: "dm-anon", authorName: nil, circleName: nil, isCircle: true
            )),
            partner: "Sam"
        )
        XCTAssertEqual(missingFriendNoCircleName.title, "New reply in Daily")
        XCTAssertFalse(missingFriendNoCircleName.title.contains("Sam"))
    }

    func testSealedBlindBoxArrivalHidesTextSkipsInkAndSkipsTranslation() async throws {
        let sealedID = "sealed-\(UUID().uuidString)"
        let sealed = SyncArrival(kind: .memory, recordID: sealedID, memoryID: sealedID, text: "Secret anniversary note", isSealed: true)
        XCTAssertEqual(sealed.text, "")

        // Flag off: title only, empty body (never exposes text).
        let flagOffContent = PartnerNotifier.content(for: .single(sealed), partner: "Sam", coupleRitualsEnabled: false)
        XCTAssertEqual(flagOffContent, PartnerNotifier.Content(title: "Sam wrote a memory", body: "", memoryID: sealedID))

        // Flag on: title + approved blind-box placeholder (never exposes text).
        let flagOnContent = PartnerNotifier.content(for: .single(sealed), partner: "Sam", coupleRitualsEnabled: true)
        XCTAssertEqual(flagOnContent.title, "Sam wrote a memory")
        XCTAssertEqual(flagOnContent.memoryID, sealedID)
        XCTAssertFalse(flagOnContent.body.isEmpty)
        XCTAssertFalse(flagOnContent.body.contains("Secret"))

        // Sealed arrival must not arm ink reveal.
        PartnerNotifier.armInk(for: [.single(sealed)])
        XCTAssertFalse(InkReveal.isArmed(InkReveal.memoryKey(sealedID)))

        // Sealed arrival must never be sent to TranslationSyncBridge prewarm or notification translation.
        XCTAssertTrue(TranslationSyncBridge.itemInputs(from: [sealed]).isEmpty)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("PartnerNotifierSealedTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let suiteName = "com.moments.tests.partner-notifier-sealed.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let stubEngine = T5StubEngine { _ in "Should never translate sealed memory" }
        let bridge = TranslationSyncBridge(
            engine: stubEngine,
            cache: TranslationCache(directoryURL: tempDir),
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            transitionGate: nil
        )

        CoupleRitualsFlag.setEnabled(false, in: defaults)
        let preparedOff = await PartnerNotifier.prepareContents(
            for: [.single(sealed)], partner: "Sam", defaults: defaults, timeout: .seconds(1), bridge: bridge
        )
        XCTAssertEqual(preparedOff, [flagOffContent])
        XCTAssertEqual(stubEngine.batchCallCount, 0)

        CoupleRitualsFlag.setEnabled(true, in: defaults)
        let preparedOn = await PartnerNotifier.prepareContents(
            for: [.single(sealed)], partner: "Sam", defaults: defaults, timeout: .seconds(1), bridge: bridge
        )
        XCTAssertEqual(preparedOn, [flagOnContent])
        XCTAssertEqual(stubEngine.batchCallCount, 0)
    }
}
