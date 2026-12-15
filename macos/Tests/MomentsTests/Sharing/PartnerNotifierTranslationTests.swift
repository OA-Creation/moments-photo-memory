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
        XCTAssertEqual(contents, [PartnerNotifier.Content(title: "Sam wrote a memory", body: "今天在湖边散步非常开心。", memoryID: "mem-1")])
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
        XCTAssertEqual(contents.first?.title, "Lukas wrote a memory")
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
        XCTAssertEqual(summary.first?.body, "Open Moments to see them.")
        XCTAssertEqual(longEngine.batchCallCount, 0)

        let shortened = await PartnerNotifier.translatedBody(for: "Heute haben wir am See einen langen Spaziergang gemacht.", defaults: defaults, bridge: longBridge)
        XCTAssertLessThanOrEqual(shortened.count, PartnerNotifier.bodyLimit)
        XCTAssertTrue(shortened.hasSuffix("…"))
        XCTAssertFalse(shortened.contains("\n"))
    }
}
