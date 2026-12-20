import Foundation
import MomentsCore
import XCTest
@testable import Moments

/// What the Mac notifications for the other person's words say (issue #28).
@MainActor
final class PartnerNotifierTests: XCTestCase {
    // Keep rendered copy independent of the catalogs used by the notifier.
    private enum Expected {
        private static func text(en: String, de: String, zh: String) -> String {
            switch Bundle.main.preferredLocalizations.first {
            case "zh-Hans": zh
            case "de": de
            default: en
            }
        }

        static let memoryTitle = text(
            en: "Sam wrote a memory", de: "Sam hat eine Erinnerung geschrieben", zh: "Sam 写了一条回忆"
        )
        static let commentTitle = text(
            en: "Sam replied to your memory", de: "Sam hat auf deine Erinnerung geantwortet", zh: "Sam 在你的回忆下留言"
        )
        static let replyTitle = text(
            en: "Sam replied to you", de: "Sam hat dir geantwortet", zh: "Sam 回复了你"
        )
        static let partnerSummary = text(
            en: "Sam wrote 7 memories and replies", de: "Sam hat 7 Erinnerungen und Antworten geschrieben", zh: "Sam 写了 7 条回忆和留言"
        )
        static let summaryHint = text(
            en: "Open Moments to see them.", de: "Öffne Moments, um sie anzusehen.", zh: "打开 Moments 查看。"
        )
        static let photoTitle = text(
            en: "Lina shared a photo", de: "Lina hat ein Foto geteilt", zh: "Lina分享了一张照片"
        )
        static let circlePhotoTitle = text(
            en: "Ajie (Good Friends) shared a photo", de: "Ajie (Good Friends) hat ein Foto geteilt", zh: "Ajie（Good Friends）分享了一张照片"
        )
        static let photoHint = text(
            en: "Open Moments to see it.", de: "Öffne Moments, um es zu sehen.", zh: "打开 Moments 查看。"
        )
        static let circleReplyTitle = text(
            en: "Mia (Good Friends) replied in Daily", de: "Mia (Good Friends) hat im Alltag geantwortet", zh: "Mia（Good Friends）在日常里留了言"
        )
        static let fiveDailyShares = text(
            en: "5 new daily shares", de: "5 neue Alltagsfotos", zh: "5 条新日常分享"
        )
        static let sevenDailyShares = text(
            en: "7 new daily shares", de: "7 neue Alltagsfotos", zh: "7 条新日常分享"
        )
        static let anonymousPhotoTitle = text(
            en: "New photo in Good Friends", de: "Neues Foto in Good Friends", zh: "Good Friends有新照片"
        )
        static let anonymousReplyTitle = text(
            en: "New reply in Daily", de: "Neue Antwort im Alltag", zh: "日常有新留言"
        )
    }

    func testEachKindHasItsOwnTitleAndTheWordsAsBody() {
        let memory = PartnerNotifier.content(
            for: .single(SyncArrival(kind: .memory, recordID: "mem", memoryID: "mem", text: "Synthetic words")),
            partner: "Sam"
        )
        XCTAssertEqual(memory, PartnerNotifier.Content(title: Expected.memoryTitle, body: "Synthetic words", memoryID: "mem"))
        let comment = PartnerNotifier.content(
            for: .single(SyncArrival(kind: .comment, recordID: "c", memoryID: "mem", text: "Nice")),
            partner: "Sam"
        )
        XCTAssertEqual(comment.title, Expected.commentTitle)
        let reply = PartnerNotifier.content(
            for: .single(SyncArrival(kind: .reply, recordID: "r", memoryID: "mem", text: "Yes")),
            partner: "Sam"
        )
        XCTAssertEqual(reply.title, Expected.replyTitle)
        XCTAssertEqual(reply.memoryID, "mem")
    }

    func testManyAtOnceIsOneSummary() {
        let summary = PartnerNotifier.content(for: .summary(count: 7), partner: "Sam")
        XCTAssertEqual(summary.title, Expected.partnerSummary)
        XCTAssertEqual(summary.body, Expected.summaryHint)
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
        XCTAssertEqual(couplePhoto.title, Expected.photoTitle)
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
        XCTAssertEqual(circlePhotoOnly.title, Expected.circlePhotoTitle)
        XCTAssertEqual(circlePhotoOnly.body, Expected.photoHint)
        XCTAssertEqual(circlePhotoOnly.dailyMomentID, "dm-2")

        let circleReply = PartnerNotifier.content(
            for: .single(SyncArrival(
                kind: .dailyReply, recordID: "dr-1", memoryID: nil,
                text: "Love this!", dailyMomentID: "dm-2", authorName: "Mia", circleName: "Good Friends"
            )),
            partner: "Sam"
        )
        XCTAssertEqual(circleReply.title, Expected.circleReplyTitle)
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
        XCTAssertEqual(dailySummary.title, Expected.fiveDailyShares)
        XCTAssertFalse(dailySummary.title.contains("Sam"))
        XCTAssertEqual(dailySummary.body, Expected.summaryHint)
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
        let zhLocale = Locale(identifier: "zh-Hans")
        let deLocale = Locale(identifier: "de")
        let enLocale = Locale(identifier: "en")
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
        let zhPhoto = String(localized: "\(sender) (\(circle)) shared a photo", table: "Recent", bundle: zhBundle, locale: zhLocale)
        let dePhoto = String(localized: "\(sender) (\(circle)) shared a photo", table: "Recent", bundle: deBundle, locale: deLocale)
        XCTAssertEqual(zhPhoto, "Ajie（Good Friends）分享了一张照片")
        XCTAssertEqual(dePhoto, "Ajie (Good Friends) hat ein Foto geteilt")

        let zhReply = String(localized: "\(sender) (\(circle)) replied in Daily", table: "Recent", bundle: zhBundle, locale: zhLocale)
        let deReply = String(localized: "\(sender) (\(circle)) replied in Daily", table: "Recent", bundle: deBundle, locale: deLocale)
        XCTAssertEqual(zhReply, "Ajie（Good Friends）在日常里留了言")
        XCTAssertEqual(deReply, "Ajie (Good Friends) hat im Alltag geantwortet")

        let one = 1
        let count = 5
        let enPath = try XCTUnwrap(appBundle.path(forResource: "en", ofType: "lproj"))
        let enBundle = try XCTUnwrap(Bundle(path: enPath))
        XCTAssertEqual(String(localized: "\(one) new daily shares", table: "Recent", bundle: enBundle, locale: enLocale), "1 new daily share")
        XCTAssertEqual(String(localized: "\(count) new daily shares", table: "Recent", bundle: enBundle, locale: enLocale), "5 new daily shares")
        XCTAssertEqual(String(localized: "\(one) new daily shares", table: "Recent", bundle: deBundle, locale: deLocale), "1 neues Alltagsfoto")
        XCTAssertEqual(String(localized: "\(count) new daily shares", table: "Recent", bundle: deBundle, locale: deLocale), "5 neue Alltagsfotos")
        XCTAssertEqual(String(localized: "\(one) new daily shares", table: "Recent", bundle: zhBundle, locale: zhLocale), "1 条新日常分享")
        XCTAssertEqual(String(localized: "\(count) new daily shares", table: "Recent", bundle: zhBundle, locale: zhLocale), "5 条新日常分享")

        XCTAssertEqual(String(localized: "New photo in \(circle)", table: "Recent", bundle: zhBundle, locale: zhLocale), "Good Friends有新照片")
        XCTAssertEqual(String(localized: "New reply in \(circle)", table: "Recent", bundle: deBundle, locale: deLocale), "Neue Antwort in Good Friends")
    }

    func testMissingNameFriendCircleArrivalNeverAttributesToPartner() {
        let missingFriendPhoto = PartnerNotifier.content(
            for: .single(SyncArrival(
                kind: .dailyMoment, recordID: "dm-anon", memoryID: nil,
                text: "Sunny bench", dailyMomentID: "dm-anon", authorName: nil, circleName: "Good Friends", isCircle: true
            )),
            partner: "Sam"
        )
        XCTAssertEqual(missingFriendPhoto.title, Expected.anonymousPhotoTitle)
        XCTAssertFalse(missingFriendPhoto.title.contains("Sam"))

        let missingFriendNoCircleName = PartnerNotifier.content(
            for: .single(SyncArrival(
                kind: .dailyReply, recordID: "dr-anon", memoryID: nil,
                text: "Haha", dailyMomentID: "dm-anon", authorName: nil, circleName: nil, isCircle: true
            )),
            partner: "Sam"
        )
        XCTAssertEqual(missingFriendNoCircleName.title, Expected.anonymousReplyTitle)
        XCTAssertFalse(missingFriendNoCircleName.title.contains("Sam"))
    }

    func testPostSerializesDeliveriesAccumulatesSummariesAndNeverStarvesTimer() async throws {
        PartnerNotifier.testResetBurstState()
        defer { PartnerNotifier.testResetBurstState() }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("PartnerNotifierPostTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let suiteName = "com.moments.tests.partner-notifier-post.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        TranslationSettings.setAutoTranslateEnabled(false, in: defaults)

        let bridge = TranslationSyncBridge(
            engine: T5StubEngine(),
            cache: TranslationCache(directoryURL: tempDir),
            settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified },
            transitionGate: nil
        )

        let fixedNow = Date(timeIntervalSince1970: 1_770_700_000)
        PartnerNotifier.testNowProvider = { fixedNow }

        var activeDelivers = 0
        var maxConcurrentDelivers = 0
        var delivered: [(id: String, title: String, isQuietUpdate: Bool)] = []
        let makeDaily: (Int) -> SyncArrival = { i in
            SyncArrival(kind: .dailyMoment, recordID: "dm-ser-\(i)", memoryID: nil, text: "Hi \(i)", dailyMomentID: "dm-ser-\(i)", authorName: "Ajie", circleName: "Friends")
        }

        var injectedFollowUp = false
        PartnerNotifier.testDeliverySink = { id, content, isQuiet in
            activeDelivers += 1
            maxConcurrentDelivers = max(maxConcurrentDelivers, activeDelivers)
            if !injectedFollowUp {
                injectedFollowUp = true
                // Post follow-up arrivals while the first delivery is still in flight.
                PartnerNotifier.post([makeDaily(6)], defaults: defaults, bridge: bridge, coalesceDelay: .milliseconds(25))
                PartnerNotifier.post([makeDaily(7)], defaults: defaults, bridge: bridge, coalesceDelay: .milliseconds(25))
            }
            try? await Task.sleep(for: .milliseconds(40))
            delivered.append((id: id, title: content.title, isQuietUpdate: isQuiet))
            activeDelivers -= 1
        }

        // First wave trickles in across two calls within the coalesce window (must coalesce without starving).
        PartnerNotifier.post((1...3).map(makeDaily), defaults: defaults, bridge: bridge, coalesceDelay: .milliseconds(30))
        try? await Task.sleep(for: .milliseconds(10))
        PartnerNotifier.post((4...5).map(makeDaily), defaults: defaults, bridge: bridge, coalesceDelay: .milliseconds(30))
        await PartnerNotifier.testWaitForDrain()

        XCTAssertEqual(maxConcurrentDelivers, 1, "deliver() calls must be strictly serialized")
        XCTAssertEqual(delivered.count, 2)
        XCTAssertEqual(delivered[0].id, "moments.summary.daily")
        XCTAssertEqual(delivered[0].title, Expected.fiveDailyShares)
        XCTAssertFalse(delivered[0].isQuietUpdate)
        XCTAssertEqual(delivered[1].id, "moments.summary.daily")
        XCTAssertEqual(delivered[1].title, Expected.sevenDailyShares, "follow-up summary must accumulate 5 + 2 = 7 instead of regressing")
        XCTAssertTrue(delivered[1].isQuietUpdate)
    }

    func testSealedBlindBoxArrivalHidesTextSkipsInkAndSkipsTranslation() async throws {
        let sealedID = "sealed-\(UUID().uuidString)"
        let sealed = SyncArrival(kind: .memory, recordID: sealedID, memoryID: sealedID, text: "Secret anniversary note", isSealed: true)
        XCTAssertEqual(sealed.text, "")

        // Flag off: title only, empty body (never exposes text).
        let flagOffContent = PartnerNotifier.content(for: .single(sealed), partner: "Sam", coupleRitualsEnabled: false)
        XCTAssertEqual(flagOffContent, PartnerNotifier.Content(title: Expected.memoryTitle, body: "", memoryID: sealedID))

        // Flag on: title + approved blind-box placeholder (never exposes text).
        let flagOnContent = PartnerNotifier.content(for: .single(sealed), partner: "Sam", coupleRitualsEnabled: true)
        XCTAssertEqual(flagOnContent.title, Expected.memoryTitle)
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
