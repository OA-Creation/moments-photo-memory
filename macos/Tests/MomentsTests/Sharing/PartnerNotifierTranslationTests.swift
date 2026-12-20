import Foundation
import MomentsCore
import XCTest
@testable import Moments

@MainActor
final class PartnerNotifierTranslationTests: XCTestCase {
    private var tempRoot: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("Moments-NotifierTranslationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        suiteName = "com.moments.tests.partner-notifier-translation.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        try super.tearDownWithError()
    }

    // The app language determines the notification text independently of the translation target.
    private func expectedText(en: String, de: String, zh: String) -> String {
        switch Bundle.main.preferredLocalizations.first {
        case "zh-Hans": zh
        case "de": de
        default: en
        }
    }

    private func makeBridge(engine: any TranslationEngine) -> TranslationSyncBridge {
        let cache = TranslationCache(directoryURL: tempRoot.appendingPathComponent(UUID().uuidString, isDirectory: true))
        return TranslationSyncBridge(
            engine: engine, cache: cache, settingsDefaults: defaults,
            targetLanguageProvider: { .chineseSimplified }, transitionGate: nil
        )
    }

    func testDefaultTimeoutIsOneSecondAndTranslatesPartnerWithL0CacheHit() async {
        XCTAssertEqual(PartnerNotifier.translationTimeout, .seconds(1))
        let engine = T5StubEngine { _ in "今天在湖边散步非常开心。" }
        let bridge = makeBridge(engine: engine)
        let arrival = SyncArrival(kind: .memory, recordID: "mem-1", memoryID: "mem-1", text: "Der Spaziergang am See war heute wunderbar.")

        let contents = await PartnerNotifier.prepareContents(
            for: [.single(arrival)], partner: "Sam", defaults: defaults, timeout: .seconds(1), bridge: bridge
        )
        XCTAssertEqual(contents, [PartnerNotifier.Content(
            title: expectedText(
                en: "Sam wrote a memory",
                de: "Sam hat eine Erinnerung geschrieben",
                zh: "Sam 写了一条回忆"
            ),
            body: "今天在湖边散步非常开心。",
            memoryID: "mem-1"
        )])
        XCTAssertEqual(engine.batchCallCount, 1)

        // Repeat hits L0 TranslationCache with zero additional engine calls.
        let cached = await PartnerNotifier.translatedBody(
            for: arrival.text, id: arrival.recordID, author: .partner, partnerName: "Sam",
            defaults: defaults, timeout: .seconds(1), bridge: bridge
        )
        XCTAssertEqual(cached, "今天在湖边散步非常开心。")
        XCTAssertEqual(engine.batchCallCount, 1)
    }

    func testFallsBackToOriginalTextWhenTimeoutExpires() async {
        let slowEngine = T5StubEngine(delay: .seconds(3)) { _ in "超时后不应返回" }
        let bridge = makeBridge(engine: slowEngine)
        let original = "Wir haben am Abend gemeinsam gekocht und lange geredet."

        let started = ContinuousClock.now
        let body = await PartnerNotifier.translatedBody(
            for: original, id: "mem-slow", author: .partner, partnerName: "Sam",
            defaults: defaults, timeout: .milliseconds(150), bridge: bridge
        )
        XCTAssertEqual(body, original)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
    }

    func testOnlyTranslatesPartnerAndDoesZeroTranslationWhenSwitchOff() async {
        let engine = T5StubEngine()
        let bridge = makeBridge(engine: engine)

        let ownText = "Das habe ich selbst auf Deutsch aufgeschrieben."
        let ownBody = await PartnerNotifier.translatedBody(
            for: ownText, id: "own-1", author: .own, partnerName: "Sam",
            defaults: defaults, timeout: .seconds(1), bridge: bridge
        )
        XCTAssertEqual(ownBody, ownText)
        XCTAssertEqual(engine.batchCallCount, 0)

        TranslationSettings.setAutoTranslateEnabled(false, in: defaults)
        let arrival = SyncArrival(kind: .comment, recordID: "com-off", memoryID: "mem-1", text: "Nächstes Wochenende fahren wir wieder in die Berge!")
        let offContents = await PartnerNotifier.prepareContents(
            for: [.single(arrival)], partner: "Sam", defaults: defaults, timeout: .seconds(1), bridge: bridge
        )
        XCTAssertEqual(offContents.first?.body, arrival.text)
        XCTAssertEqual(engine.batchCallCount, 0)
    }

    func testProtectsPersonNamesAndNicknamesInTitleAndBody() async {
        defaults.set("小满", forKey: AuthorNames.myNameKey)
        defaults.set("Lukas", forKey: AuthorNames.partnerNameKey)

        let appleEngine = AppleTranslationEngine(
            preferHighFidelity: true, hostBridge: nil, backend: T5FakeAppleBackend(availabilityStatus: .installed)
        )
        let bridge = makeBridge(engine: appleEngine)
        let arrival = SyncArrival(kind: .memory, recordID: "mem-names", memoryID: "mem-names", text: "Lukas und 小满 trinken Kaffee in München.")

        let contents = await PartnerNotifier.prepareContents(
            for: [.single(arrival)], partner: "Lukas", defaults: defaults, timeout: .seconds(1), bridge: bridge
        )
        XCTAssertEqual(contents.first?.title, expectedText(
            en: "Lukas wrote a memory",
            de: "Lukas hat eine Erinnerung geschrieben",
            zh: "Lukas 写了一条回忆"
        ))
        let body = contents.first?.body ?? ""
        XCTAssertTrue(body.contains("Lukas") && body.contains("小满"))
        XCTAssertFalse(body.contains("WRONG-LUKAS") || body.contains("WRONG-NICK"))
        XCTAssertTrue(body.contains("慕尼黑"))
    }

    func testSkipsMissingPackCloudAISummaryAndShortensLongTranslation() async {
        let original = "Das Wetter am Meer war heute traumhaft schön."

        let missingEngine = T5StubEngine(availabilityStatus: .supported)
        let missingBody = await PartnerNotifier.translatedBody(for: original, defaults: defaults, bridge: makeBridge(engine: missingEngine))
        XCTAssertEqual(missingBody, original)
        XCTAssertEqual(missingEngine.batchCallCount, 0)

        let cloudEngine = T5StubEngine(tier: .cloudAI(modelID: "cloud"), providerDisplayName: "Cloud")
        let cloudBody = await PartnerNotifier.translatedBody(for: original, defaults: defaults, bridge: makeBridge(engine: cloudEngine))
        XCTAssertEqual(cloudBody, original)
        XCTAssertEqual(cloudEngine.batchCallCount, 0)

        let longEngine = T5StubEngine { _ in String(repeating: "在湖边喝咖啡看夕阳", count: 30) + "\n第二行" }
        let longBridge = makeBridge(engine: longEngine)
        let summary = await PartnerNotifier.prepareContents(for: [.summary(count: 6)], partner: "Sam", defaults: defaults, bridge: longBridge)
        XCTAssertEqual(summary.first?.body, expectedText(
            en: "Open Moments to see them.",
            de: "Öffne Moments, um sie anzusehen.",
            zh: "打开 Moments 查看。"
        ))
        XCTAssertEqual(longEngine.batchCallCount, 0)

        let shortened = await PartnerNotifier.translatedBody(for: "Heute haben wir am See einen langen Spaziergang gemacht.", defaults: defaults, bridge: longBridge)
        XCTAssertLessThanOrEqual(shortened.count, PartnerNotifier.bodyLimit)
        XCTAssertTrue(shortened.hasSuffix("…"))
        XCTAssertFalse(shortened.contains("\n"))
    }

    func testConcurrentSameTextNoticesShareSingleInFlightTranslation() async {
        let engine = T5StubEngine(delay: .milliseconds(60)) { _ in "非常感谢，真好看！" }
        let bridge = makeBridge(engine: engine)
        let text = "Vielen Dank, das sieht wirklich wunderschön aus!"
        let notices: [SyncArrivalNotices.Notice] = [
            .single(SyncArrival(kind: .comment, recordID: "com-dup-1", memoryID: "mem-1", text: text)),
            .single(SyncArrival(kind: .comment, recordID: "com-dup-2", memoryID: "mem-2", text: text)),
        ]

        let contents = await PartnerNotifier.prepareContents(
            for: notices, partner: "Sam", defaults: defaults, timeout: .seconds(1), bridge: bridge
        )
        XCTAssertEqual(contents.count, 2)
        XCTAssertEqual(contents[0].body, "非常感谢，真好看！")
        XCTAssertEqual(contents[1].body, "非常感谢，真好看！")
        XCTAssertEqual(engine.batchCallCount, 1)
        XCTAssertEqual(engine.ranOnMainThreadFlags, [false])
    }

    func testTimeoutFallbackFollowedByPrewarmRetriesAndPopulatesCache() async {
        defaults.set("Sam", forKey: AuthorNames.partnerNameKey)
        let text = "Heute Abend kochen wir zusammen Pasta am Meer."
        let unwindLock = NSLock()
        var firstCallUnwound = false
        var secondCallSawFirstUnwound = false
        let engine = T5StubEngine(customBatchHandler: { callIndex, requests in
            if callIndex == 1 {
                // Simulate an engine call that takes longer than the notification
                // timeout and unwinds cancellation asynchronously so the in-flight
                // slot is still registered when prewarm immediately starts.
                do {
                    try await Task.sleep(for: .seconds(2))
                } catch {
                    await Task.detached { try? await Task.sleep(for: .milliseconds(40)) }.value
                    unwindLock.lock(); firstCallUnwound = true; unwindLock.unlock()
                    throw error
                }
            }
            unwindLock.lock(); secondCallSawFirstUnwound = firstCallUnwound; unwindLock.unlock()
            return requests.map {
                TranslationResult(
                    id: $0.id, translatedText: "今晚我们一起在海边做意面。",
                    sourceLanguage: $0.sourceLanguage, targetLanguage: $0.targetLanguage,
                    engineTier: .appleHighFidelity, providerDisplayName: "Apple"
                )
            }
        })
        let bridge = makeBridge(engine: engine)
        let arrival = SyncArrival(kind: .memory, recordID: "mem-retry", memoryID: "mem-retry", text: text)

        let fallback = await PartnerNotifier.translatedBody(
            for: text, id: arrival.recordID, author: .partner, partnerName: "Sam",
            defaults: defaults, timeout: .milliseconds(50), bridge: bridge
        )
        XCTAssertEqual(fallback, text)

        // Immediately trigger prewarm (mirroring PartnerNotifier.post after prepareContents).
        let outcome = await bridge.prewarm(arrivals: [arrival], defaults: defaults, waitForTransition: false)
        XCTAssertEqual(outcome.translatedCount, 1)
        XCTAssertEqual(outcome.translationsByID[arrival.recordID], "今晚我们一起在海边做意面。")
        XCTAssertEqual(engine.batchCallCount, 2)
        XCTAssertTrue(secondCallSawFirstUnwound)

        // Next notification hits L0 cache immediately.
        let cached = await PartnerNotifier.translatedBody(
            for: text, id: arrival.recordID, author: .partner, partnerName: "Sam",
            defaults: defaults, timeout: .seconds(1), bridge: bridge
        )
        XCTAssertEqual(cached, "今晚我们一起在海边做意面。")
        XCTAssertEqual(engine.batchCallCount, 2)
    }

    func testDailyArrivalReusesNotificationTranslationHookAndPreservesDailyMomentID() async {
        let engine = T5StubEngine { _ in "海边晚霞把整条街染暖了。" }
        let bridge = makeBridge(engine: engine)
        let arrival = SyncArrival(
            kind: .dailyMoment, recordID: "dm-tr-1", memoryID: nil,
            text: "Der Sonnenuntergang hat die ganze Straße warm gefärbt.",
            dailyMomentID: "dm-tr-1", authorName: "Lina", circleName: nil
        )
        let contents = await PartnerNotifier.prepareContents(
            for: [.single(arrival)], partner: "Lina", defaults: defaults, bridge: bridge
        )
        XCTAssertEqual(contents, [PartnerNotifier.Content(
            title: expectedText(
                en: "Lina shared a photo",
                de: "Lina hat ein Foto geteilt",
                zh: "Lina分享了一张照片"
            ),
            body: "海边晚霞把整条街染暖了。",
            memoryID: nil,
            dailyMomentID: "dm-tr-1"
        )])
    }
}
